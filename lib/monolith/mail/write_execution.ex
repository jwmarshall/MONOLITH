defmodule Monolith.Mail.WriteExecution do
  @moduledoc false
  alias Monolith.Google

  alias Monolith.Mail.{
    DraftBuffer,
    DraftLink,
    MailboxRevision,
    SendIntent,
    WriteAttempt,
    WriteOutcomes,
    Writes
  }

  alias Monolith.Mail.WriteStore, as: S
  @saves [:create, :update]
  @observations [:inspect_source, :observe_draft, :labels]
  @effects %{
    create: :create_draft,
    update: :update_draft,
    send: :send_draft,
    create_label: :create_label,
    apply_label: :apply_label,
    important: :important,
    spam: :spam,
    trash: :trash,
    star: :star
  }
  @known_errors [
    :invalid_request,
    :invalid_response,
    :busy,
    :editor_busy,
    :expired,
    :invalid_recipients,
    :invalid_nodes,
    :invalid_part,
    :read_only,
    :edit_in_gmail,
    :identity_review,
    :conflict,
    :gone,
    :not_found,
    :invalid_address,
    :remove_required,
    :protected_body,
    :part_dependency,
    :missing_reply_headers,
    :invalid_model,
    :too_large,
    :preparation_failed,
    :forbidden,
    :revoked,
    :locked,
    :unavailable,
    :timeout,
    :rate_limited,
    :response_too_large,
    :invalid_grant,
    :unauthorized,
    :provider_error,
    :transport_error,
    :not_attempted
  ]

  def perform(id, lane, job) do
    token = S.new_id()
    key = {__MODULE__, id, token}
    # The registry is only executor liveness/identity, never the durable dispatch claim.
    :yes = :global.register_name(key, self())

    try do
      inc = DraftBuffer.incarnation()

      case DraftBuffer.with_ownership(fn ->
             S.transaction(fn -> take(id, lane, job, token, inc) end)
           end) do
        {:ok, {:run, row}} -> execute(row)
        {:ok, :skip} -> :ok
        {:error, _} -> {:error, :unavailable}
      end
    after
      :global.unregister_name(key)
    end
  end

  def owner(%{id: id, executor_token: token}) when is_binary(token),
    do: :global.whereis_name({__MODULE__, id, token})

  def owner(_), do: :undefined

  defp take(id, lane, job, token, inc) do
    case S.get(WriteAttempt, id) do
      %{state: :queued, lane: ^lane, job_id: ^job} = row when is_integer(job) ->
        take_ready(row, token, inc)

      _ ->
        :skip
    end
  end

  defp take_ready(row, token, inc) do
    due = eligible_at(row)

    if due && DateTime.after?(due, S.now()) do
      # The old due job may have been staged before the owner superseded it.
      S.enqueue(row, due)
      :skip
    else
      if row.kind in @saves, do: take_save(row)

      {:run,
       S.update(row, %{state: :preparing, executor_token: token, executor_incarnation: inc})}
    end
  end

  defp eligible_at(%{kind: k, large_media: true} = row) when k in @saves do
    link = S.get(DraftLink, row.link_id)

    if link.last_upload_started_at && not final_revision?(link, row.revision) do
      latest(DateTime.add(link.last_upload_started_at, 30), row.due_at)
    else
      row.due_at
    end
  end

  defp eligible_at(row), do: row.due_at
  defp latest(a, nil), do: a
  defp latest(a, b), do: if(DateTime.after?(a, b), do: a, else: b)

  defp take_save(row) do
    link = S.get(DraftLink, row.link_id)

    S.check(
      link.disposition in [:provisional, :linked] and row.expected_draft_id == link.gmail_draft_id and
        row.expected_message_id == link.gmail_message_id,
      :conflict
    )

    if link.active_save_id != row.id do
      S.check(
        is_nil(link.active_save_id) and link.pending_save_id == row.id and
          link.pending_revision == row.revision,
        :conflict
      )

      S.update(link, %{
        active_save_id: row.id,
        pending_save_id: nil,
        pending_revision: nil,
        first_unsaved_at: nil,
        last_edited_at: nil,
        due_at: nil
      })
    end
  end

  defp execute(row) do
    result =
      if row.incarnation == row.executor_incarnation and Writes.authorized?(row) do
        work(row)
      else
        {:error, :revoked}
      end

    finish(row, result)
  rescue
    _ -> finish(row, :lost_owner)
  catch
    _, _ -> finish(row, :lost_owner)
  end

  defp work(%{kind: kind} = row) when kind in [:inspect_source, :observe_draft] do
    DraftBuffer.inspect_source(row, fn cmd, params ->
      Google.mailbox(row.id, :observe, cmd, params)
    end)
  end

  defp work(%{kind: :labels} = row) do
    with true <- Writes.inventory_current?(row),
         {:ok, labels} when is_list(labels) <- Google.mailbox(row.id, :observe, :labels, %{}),
         true <- Writes.inventory_current?(row),
         :ok <-
           DraftBuffer.store_labels(
             row.id,
             labels,
             Map.put(S.scope(row), :mailbox_revision, row.mailbox_revision)
           ) do
      {:ok, %{}}
    else
      {:error, why} -> {:error, why}
      _ -> {:error, :unavailable}
    end
  end

  defp work(row) do
    with {:ok, params} <- effect_input(row),
         true <- Writes.authorized?(row) do
      Google.mailbox(row.id, :effect, Map.fetch!(@effects, row.kind), params)
    else
      {:error, why} -> {:error, why}
      _ -> {:error, :revoked}
    end
  end

  defp effect_input(%{kind: k} = row) when k in [:create, :update, :send] do
    deadline = System.monotonic_time(:millisecond) + 300_000

    with {:ok, seal} <- DraftBuffer.media(row),
         true <- System.monotonic_time(:millisecond) < deadline do
      thread = if row.compose_kind == :forward, do: nil, else: row.original_thread_id

      {:ok,
       %{
         seal: seal,
         thread_id: thread,
         draft_id: row.expected_draft_id,
         message_id: row.expected_message_id,
         deadline: deadline
       }}
    else
      false -> {:error, :timeout}
      error -> error
    end
  end

  defp effect_input(%{kind: :create_label, id: id}) do
    with {:ok, name} <- DraftBuffer.label(id), do: {:ok, %{name: name}}
  end

  defp effect_input(%{kind: :star} = row),
    do: {:ok, %{message_id: row.source_message_id, desired: row.desired}}

  defp effect_input(%{kind: :trash} = row), do: {:ok, %{thread_id: row.original_thread_id}}

  defp effect_input(%{kind: :apply_label} = row),
    do: {:ok, %{thread_id: row.original_thread_id, label_id: row.label_id, desired: row.desired}}

  defp effect_input(row), do: {:ok, %{thread_id: row.original_thread_id, desired: row.desired}}

  # The Google socket owner invokes this once immediately before emitting the first
  # potentially effective request, after its last authority check and read preflight.
  def claim_dispatch(id, cmd) do
    caller = Google.dispatch_caller()
    incarnation = DraftBuffer.incarnation()

    S.transaction(fn ->
      row = S.get(WriteAttempt, id)
      S.check(is_pid(caller) and owner(row) == caller, :revoked)
      S.check(row.state == :preparing and @effects[row.kind] == cmd, :revoked)
      S.check(row.incarnation == incarnation and Writes.authorized?(row), :revoked)
      claim_target(row)
      mark_claimed(row)
    end)
    |> case do
      {:ok, :claimed} -> :ok
      _ -> {:error, :revoked}
    end
  end

  defp claim_target(%{kind: k} = row) when k in @saves do
    link = S.get(DraftLink, row.link_id)

    S.check(
      link.active_save_id == row.id and link.gmail_draft_id == row.expected_draft_id and
        link.gmail_message_id == row.expected_message_id,
      :conflict
    )

    S.update(link, %{last_upload_started_at: S.now()})
  end

  defp claim_target(%{kind: :send} = row) do
    proof = S.get(WriteAttempt, row.prerequisite_id)
    link = S.get(DraftLink, row.link_id)

    S.check(
      proof.state == :confirmed and proof.revision == row.revision and
        proof.link_id == row.link_id,
      :conflict
    )

    S.check(S.matches?(proof, row) and proof.incarnation == row.incarnation, :conflict)
    S.check(link.frozen_intent_id == row.intent_id and link.disposition == :linked, :conflict)

    S.check(
      proof.draft_id == row.expected_draft_id and proof.message_id == row.expected_message_id,
      :conflict
    )

    S.check(
      link.gmail_draft_id == proof.draft_id and link.gmail_message_id == proof.message_id,
      :conflict
    )
  end

  defp claim_target(_), do: :ok
  defp final_revision?(%{frozen_intent_id: nil}, _), do: false

  defp final_revision?(link, revision) do
    match?(%{state: :used, revision: ^revision}, S.get(SendIntent, link.frozen_intent_id))
  end

  defp mark_claimed(row) do
    S.update(row, %{state: :claimed, claimed_at: S.now()})
    :claimed
  end

  defp exact!(row) do
    fresh = S.get(WriteAttempt, row.id)

    S.check(
      fresh && fresh.executor_token == row.executor_token &&
        fresh.executor_incarnation == row.executor_incarnation,
      :revoked
    )

    fresh
  end

  def dispatch_scope(id, mode, command) do
    row = S.get(WriteAttempt, id)

    with true <- not is_nil(row) and allowed?(row, mode, command),
         pid when is_pid(pid) <- owner(row),
         true <- pid == self() or Google.dispatch_caller() == pid,
         true <- Writes.authorized?(row) and DraftBuffer.incarnation() == row.incarnation do
      {:ok, Map.put(S.scope(row), :receipt_id, row.id)}
    else
      _ -> {:error, :revoked}
    end
  rescue
    _ -> {:error, :revoked}
  catch
    _, _ -> {:error, :revoked}
  end

  defp allowed?(%{state: :preparing, kind: k}, :effect, cmd), do: @effects[k] == cmd

  defp allowed?(%{state: :claimed, kind: k} = row, :effect, cmd),
    do: @effects[k] == cmd and owner(row) == Google.dispatch_caller()

  defp allowed?(%{state: :preparing, kind: :labels}, :observe, :labels), do: true

  defp allowed?(%{state: :preparing, kind: :inspect_source}, :observe, cmd),
    do: cmd in [:send_as, :raw_message]

  defp allowed?(%{state: :preparing, kind: :observe_draft}, :observe, cmd),
    do: cmd in [:send_as, :raw_draft]

  defp allowed?(_, _, _), do: false

  defp finish(row, result) do
    case DraftBuffer.with_ownership(fn -> settle_result(row, result) end) do
      {:ok, rows} ->
        after_commit(rows)
        :ok

      _ ->
        {:error, :unavailable}
    end
  end

  defp settle_result(row, result) do
    case record_result(row, result, :advance) do
      {:ok, _} = committed -> committed
      # A child job insertion may have rolled the whole settlement back.
      # Re-record the *known result*, not the Google call. If the dependent
      # cannot safely be admitted, close it in the same commit as its parent.
      _ -> record_result(row, result, :stop)
    end
  end

  defp record_result(row, result, mode) do
    S.transaction(fn ->
      fresh = exact!(row)

      if fresh.state in [:confirmed, :stopped, :rejected, :unknown] do
        [fresh]
      else
        {state, reason, ids} = classify(fresh, result)
        WriteOutcomes.settle(fresh, state, reason, ids, mode)
      end
    end)
  end

  def after_commit(rows) do
    Enum.each(rows, &release_pin/1)

    rows
    |> Enum.reject(&(&1.kind in @observations))
    |> Enum.filter(&(&1.state in [:confirmed, :unknown]))
    |> Enum.map(&{&1.account_id, &1.generation})
    |> Enum.uniq()
    |> Enum.each(fn {id, generation} -> MailboxRevision.reconcile(id, generation) end)
  end

  def release_pin(%{lane: :gmail_media} = row) do
    result =
      case row.state do
        :confirmed -> {:ok, Map.take(row, [:draft_id, :message_id, :thread_id])}
        :unknown -> :unknown
        _ -> {:error, row.reason}
      end

    DraftBuffer.complete(row.id, result)
  end

  def release_pin(%{kind: :create_label, id: id}), do: DraftBuffer.release(id)
  def release_pin(_), do: :ok

  def classify(%{state: :preparing, kind: k}, {:ok, _}) when k not in @observations,
    do: {:stopped, :not_attempted, %{}}

  def classify(row, {:ok, ids}) when is_map(ids) do
    if valid_result?(row, ids), do: {:confirmed, nil, ids}, else: classify(row, :lost_owner)
  end

  def classify(%{state: :claimed}, :unknown), do: {:unknown, :unknown, %{}}
  def classify(%{state: :claimed}, :lost_owner), do: {:unknown, :unknown, %{}}

  def classify(%{state: :claimed}, {:error, why}) when why in @known_errors,
    do: {:rejected, why, %{}}

  def classify(%{state: :claimed}, _), do: {:unknown, :unknown, %{}}
  def classify(_, {:error, why}) when why in @known_errors, do: {:stopped, why, %{}}
  def classify(_, _), do: {:stopped, :not_attempted, %{}}

  defp valid_result?(%{kind: :create_label}, r), do: id?(r[:label_id])

  defp valid_result?(%{kind: k} = row, r) when k in [:create, :update, :observe_draft] do
    id?(r[:draft_id]) and id?(r[:message_id]) and id?(r[:thread_id]) and
      (k == :create or row.expected_draft_id == r.draft_id) and
      (k != :update or row.expected_message_id != r.message_id) and
      (row.compose_kind == :forward or r.thread_id == row.original_thread_id)
  end

  defp valid_result?(%{kind: :inspect_source} = row, r),
    do: row.source_message_id == r[:message_id] and row.original_thread_id == r[:thread_id]

  defp valid_result?(%{kind: :send} = row, r),
    do:
      id?(r[:message_id]) and id?(r[:thread_id]) and
        (row.compose_kind == :forward or r.thread_id == row.original_thread_id)

  defp valid_result?(_, r), do: map_size(r) == 0

  defp id?(id),
    do: is_binary(id) and byte_size(id) in 1..128 and Regex.match?(~r/\A[a-zA-Z0-9_-]+\z/, id)
end
