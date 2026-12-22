defmodule Monolith.Mail.WriteStore do
  @moduledoc false
  require Ash.Query
  alias Monolith.Mail.{DraftLink, MediaWorker, SendIntent, WriteAttempt, WriteWorker}

  @actor %{role: :mail_writer}
  @scope [
    :account_id,
    :generation,
    :grant_version,
    :client_epoch,
    :workspace_id,
    :membership_id,
    :session_digest,
    :original_thread_id
  ]
  @live [:blocked, :queued, :preparing, :claimed]
  @save [:create, :update]
  @retryable [
    :too_large,
    :invalid_response,
    :rate_limited,
    :transport_error,
    :unavailable,
    :timeout,
    :not_attempted,
    :busy,
    :provider_error
  ]

  # AshSqlite transactions acquire BEGIN IMMEDIATE. Counts, link/receipt CASes and Oban inserts
  # therefore have a single commit point even when different browser/worker processes race.
  def transaction(fun) do
    Ash.transact([DraftLink, SendIntent, WriteAttempt], fun)
  rescue
    _ -> {:error, :unavailable}
  catch
    {:receipt_refused, reason} -> {:error, reason}
  end

  def check(true, _), do: :ok
  def check(_, why), do: throw({:receipt_refused, why})
  def scope(row), do: Map.take(row, @scope)
  def matches?(row, current), do: scope(row) == scope(current)
  def new_id, do: Ash.UUID.generate()
  def now, do: DateTime.utc_now()
  def get(_resource, nil), do: nil
  def get(resource, id), do: Ash.get!(resource, id, actor: @actor, not_found_error?: false)
  def read(query), do: Ash.read!(query, actor: @actor)
  def count(query), do: Ash.count!(query, actor: @actor)
  def destroy(record), do: Ash.destroy!(record, actor: @actor)

  def create(resource, action, attrs),
    do: resource |> Ash.Changeset.for_create(action, attrs, actor: @actor) |> Ash.create!()

  def update(record, attrs),
    do: record |> Ash.Changeset.for_update(:record, attrs, actor: @actor) |> Ash.update!()

  def capacity(:gmail_media, _, amount) do
    used = WriteAttempt |> Ash.Query.filter(lane == :gmail_media and state in ^@live) |> count()
    # At most eight issued intents: each reserves at least one slot, no independent backlog.
    reserved =
      SendIntent
      |> Ash.Query.filter(state == :issued)
      |> Ash.Query.limit(8)
      |> read()
      |> Enum.sum_by(& &1.reserved_slots)

    check(used + reserved + amount <= 8, :editor_busy)
  end

  def capacity(:labels, account, _) do
    # Label discovery is a read, not a short-write slot. Bound it separately.
    all = WriteAttempt |> Ash.Query.filter(kind == :labels and state in ^@live)

    check(
      count(all) < 8 and count(Ash.Query.filter(all, account_id == ^account)) < 2,
      :filing_busy
    )
  end

  def capacity(:gmail, account, amount) do
    all = WriteAttempt |> Ash.Query.filter(lane == :gmail and kind != :labels and state in ^@live)

    check(
      count(all) + amount <= 8 and
        count(Ash.Query.filter(all, account_id == ^account)) + amount <= 4,
      :filing_busy
    )
  end

  def admit(scope, attrs) do
    attrs = scope |> Map.take(@scope) |> Map.merge(attrs)
    check(is_nil(attrs.workspace_id) == is_nil(attrs.membership_id), :revoked)
    create(WriteAttempt, :admit, attrs)
  end

  def enqueue(row, due \\ nil) do
    worker = if row.lane == :gmail_media, do: MediaWorker, else: WriteWorker
    opts = if due && DateTime.after?(due, now()), do: [scheduled_at: due], else: []
    job = Oban.insert!(worker.new(%{attempt_id: row.id}, opts))
    update(row, %{job_id: job.id, state: :queued, due_at: due})
  end

  defp reschedule(%{job_id: nil} = row, _), do: row

  defp reschedule(row, due) do
    {:ok, _} = Oban.update_job(row.job_id, %{scheduled_at: due || now()})
    update(row, %{due_at: due})
  end

  def public(row), do: %{attempt_id: row.id, kind: row.kind, state: row.state, reason: row.reason}

  def link!(id, scope) do
    row = get(DraftLink, id)

    check(
      row && row.account_id == scope.account_id &&
        row.original_thread_id == scope.original_thread_id,
      :unavailable
    )

    row
  end

  defp editor_fields(link, data) do
    %{
      incarnation: data.incarnation,
      editor_handle_id: data.handle,
      attachment_epoch: data.epoch,
      link_id: link.id,
      source_message_id: link.source_message_id,
      compose_kind: link.kind,
      revision: link.head_revision,
      expected_draft_id: link.gmail_draft_id,
      expected_message_id: link.gmail_message_id,
      lane: :gmail_media
    }
  end

  def open(scope, data) do
    capacity(:gmail_media, scope.account_id, 1)
    resume = Map.get(data, :resume?, false)

    link =
      if resume do
        link = link!(data.link_id, scope)

        check(
          link.disposition in [:linked, :save_unknown] and not is_nil(link.gmail_draft_id),
          :unavailable
        )

        link
      else
        check(
          Enum.any?(scope.messages, &(&1.id == data.source_message_id and &1.eligible?)),
          :invalid_request
        )

        create(DraftLink, :open, %{
          id: data.link_id,
          account_id: scope.account_id,
          original_thread_id: scope.original_thread_id,
          source_message_id: data.source_message_id,
          kind: data.kind
        })
      end

    kind = if resume, do: :observe_draft, else: :inspect_source

    attrs =
      Map.merge(editor_fields(link, data), %{
        id: data.attempt_id,
        kind: kind,
        state: :queued,
        expected_link_version: link.row_version
      })

    source = source_descriptor(scope, link.source_message_id)
    row = admit(scope, attrs) |> enqueue()

    %{
      link_id: link.id,
      revision: link.head_revision,
      attempt_id: row.id,
      draft_id: link.gmail_draft_id,
      source_descriptor: source,
      message_id: link.gmail_message_id,
      original_thread_id: link.original_thread_id,
      source_message_id: link.source_message_id,
      kind: link.kind,
      read_only: busy?(link)
    }
  end

  defp source_descriptor(scope, source_id) do
    row = Enum.find(scope.messages, &(&1.id == source_id))
    check(row && row.eligible? && is_integer(row.position) && row.position > 0, :unavailable)
    %{message_id: row.id, position: row.position, sender: row.sender}
  end

  defp busy?(link),
    do:
      Enum.any?(
        [link.active_save_id, link.pending_save_id, link.frozen_intent_id],
        &(not is_nil(&1))
      )

  defp writable!(link), do: check(link.disposition in [:provisional, :linked], :conflict)

  def check_head(scope, d) do
    link = link!(d.link_id, scope)
    writable!(link)

    check(
      is_nil(link.frozen_intent_id) and link.head_revision == d.revision and
        link.gmail_message_id == d.observed_message_id,
      :conflict
    )

    %{}
  end

  def edit(scope, d) do
    link = link!(d.link_id, scope)
    writable!(link)

    check(
      is_nil(link.frozen_intent_id) and link.head_revision == d.base_revision and
        d.revision == link.head_revision + 1 and link.gmail_message_id == d.observed_message_id,
      :conflict
    )

    if d[:reuse_attempt_id], do: check(d.reuse_attempt_id == link.pending_save_id, :editor_busy)
    first = link.first_unsaved_at || now()
    latest = now()
    due = due_time(first, latest, link.last_upload_started_at, d[:encoded_size])
    row = pending_save(get(WriteAttempt, link.pending_save_id), link, scope, d, due)

    update(link, %{
      head_revision: d.revision,
      pending_save_id: row.id,
      pending_revision: d.revision,
      first_unsaved_at: first,
      last_edited_at: latest,
      due_at: due
    })

    %{attempt_id: row.id, revision: d.revision}
  end

  # A new explicit gesture may reattempt the exact latest, proved-not-applied
  # save. It can neither manufacture a revision nor reopen its old Send.
  def retry_save(scope, d) do
    link = link!(d.link_id, scope)
    writable!(link)

    check(
      not busy?(link) and link.head_revision == d.revision and
        link.gmail_message_id == d.observed_message_id,
      :conflict
    )

    latest =
      WriteAttempt
      |> Ash.Query.filter(link_id == ^link.id and revision == ^d.revision and kind in ^@save)
      |> Ash.Query.sort(created_at: :desc, id: :desc)
      |> Ash.Query.limit(1)
      |> read()
      |> List.first()

    check(
      owned?(latest, scope, d) and latest.id == d.failed_attempt_id and
        retryable?(latest, link, scope, d),
      :conflict
    )

    row = pending_save(nil, link, scope, d, nil)
    update(link, %{pending_save_id: row.id, pending_revision: d.revision, due_at: nil})
    %{attempt_id: row.id, revision: d.revision}
  end

  defp retryable?(
         %{state: :stopped, reason: :prerequisite_failed, job_id: nil} = row,
         link,
         scope,
         d
       ) do
    # The newer revision never left the blocked slot. Its parent's durable
    # terminal state, not the child's generic stop reason, proves safe retry.
    parent = get(WriteAttempt, row.prerequisite_id)

    owned?(parent, scope, d) and parent.kind in @save and parent.revision < row.revision and
      proved_refusal?(parent, link) and same_expected?(row, link)
  end

  defp retryable?(row, link, _, _), do: proved_refusal?(row, link)

  defp proved_refusal?(row, link),
    do:
      row.state in [:stopped, :rejected] and row.reason in @retryable and
        same_expected?(row, link)

  defp same_expected?(row, link),
    do:
      row.expected_draft_id == link.gmail_draft_id and
        row.expected_message_id == link.gmail_message_id

  defp pending_save(%{state: state} = pending, _, scope, d, due)
       when state in [:queued, :blocked] do
    check(owned?(pending, scope, d), :conflict)

    update(pending, %{revision: d.revision, due_at: due, large_media: large?(d)})
    |> reschedule(due)
  end

  defp pending_save(nil, link, scope, d, due) do
    capacity(:gmail_media, scope.account_id, 1)
    behind = link.active_save_id
    if behind, do: check(owned?(get(WriteAttempt, behind), scope, d), :conflict)

    attrs =
      Map.merge(editor_fields(link, d), %{
        id: d.attempt_id,
        revision: d.revision,
        large_media: large?(d),
        state: if(behind, do: :blocked, else: :queued),
        prerequisite_id: behind,
        due_at: due,
        kind: if(behind || link.gmail_draft_id, do: :update, else: :create)
      })

    row = admit(scope, attrs)
    if behind, do: row, else: enqueue(row, due)
  end

  defp pending_save(_, _, _, _, _), do: check(false, :conflict)
  defp large?(%{encoded_size: n}) when is_integer(n), do: n > 1_048_576
  defp large?(_), do: false

  def due_time(first, latest, previous_start, size) do
    base = earlier(DateTime.add(first, 15), DateTime.add(latest, 2))

    if is_integer(size) and size > 1_048_576 and previous_start,
      do: later(base, DateTime.add(previous_start, 30)),
      else: base
  end

  defp earlier(a, b), do: if(DateTime.before?(a, b), do: a, else: b)
  defp later(a, b), do: if(DateTime.after?(a, b), do: a, else: b)

  def issue(scope, d) do
    link = link!(d.link_id, scope)
    writable!(link)

    check(
      is_nil(link.frozen_intent_id) and link.head_revision == d.revision and
        link.gmail_message_id == d.observed_message_id,
      :conflict
    )

    proof_id = d[:unchanged_proof_id]
    if proof_id, do: proof!(link, scope, d.incarnation, proof_id, d.revision)
    pending = matching_save(link, d.revision)

    if pending,
      do: check(matches?(pending, scope) and pending.incarnation == d.incarnation, :conflict)

    proof_id = proof_id || (pending && pending.id)
    slots = if proof_id, do: 1, else: 2
    capacity(:gmail_media, scope.account_id, slots)
    secret = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

    attrs =
      Map.merge(scope(scope), %{
        id: new_id(),
        verifier: digest(secret),
        click_id: d.click_id,
        link_id: link.id,
        source_message_id: link.source_message_id,
        editor_handle_id: d.handle,
        attachment_epoch: d.epoch,
        incarnation: d.incarnation,
        revision: d.revision,
        proof_id: proof_id,
        expected_draft_id: link.gmail_draft_id,
        expected_message_id: link.gmail_message_id,
        reserved_slots: slots,
        expires_at: DateTime.add(now(), 120)
      })

    intent = create(SendIntent, :issue, attrs)
    update(link, %{frozen_intent_id: intent.id})
    %{intent: secret, intent_id: intent.id, reserve_count: slots}
  end

  defp digest(secret), do: :crypto.hash(:sha256, secret)

  defp matching_save(link, rev) do
    Enum.find_value([link.pending_save_id, link.active_save_id], fn id ->
      case get(WriteAttempt, id) do
        %{kind: k, state: s, revision: ^rev} = row when k in @save and s in @live -> row
        _ -> nil
      end
    end)
  end

  defp proof!(link, scope, incarnation, id, rev) do
    proof = get(WriteAttempt, id)

    check(
      valid_proof?(proof, link, rev) and matches?(proof, scope) and
        proof.incarnation == incarnation,
      :conflict
    )

    proof
  end

  defp valid_proof?(
         %{
           kind: k,
           state: :confirmed,
           link_id: id,
           revision: rev,
           draft_id: draft,
           message_id: message
         },
         %{id: id, gmail_draft_id: draft, gmail_message_id: message},
         rev
       )
       when k in [:create, :update, :observe_draft] and is_binary(draft) and is_binary(message),
       do: true

  defp valid_proof?(_, _, _), do: false

  def consume(scope, d) do
    check(is_binary(d.intent) and byte_size(d.intent) == 43, :expired)
    verifier = digest(d.intent)
    i = SendIntent |> Ash.Query.filter(verifier == ^verifier) |> read() |> List.first()
    check(owned?(i, scope, d) and i.click_id == d.click_id and i.revision == d.revision, :expired)

    if i.state == :used do
      existing_send(i)
    else
      accept_send(scope, d, i)
    end
  end

  defp existing_send(i) do
    existing = get(WriteAttempt, i.send_attempt_id)
    check(not is_nil(existing) and visible?(existing), :expired)
    %{attempt_id: existing.id, state: existing.state, prerequisite_id: existing.prerequisite_id}
  end

  defp accept_send(scope, d, i) do
    check(i.state == :issued and DateTime.after?(i.expires_at, now()), :expired)
    link = link!(i.link_id, scope)
    writable!(link)
    check(link.frozen_intent_id == i.id and link.head_revision == i.revision, :conflict)
    prereq = final_save(link, scope, i, d)

    attrs =
      Map.merge(editor_fields(link, d), %{
        id: d.send_id,
        state: :blocked,
        kind: :send,
        intent_id: i.id,
        prerequisite_id: prereq.id
      })

    send_row = admit(scope, attrs)
    update(i, %{state: :used, send_attempt_id: send_row.id, reserved_slots: 0})
    send_row = if prereq.state == :confirmed, do: release_send(send_row, prereq), else: send_row
    %{attempt_id: send_row.id, state: send_row.state, prerequisite_id: prereq.id}
  end

  defp final_save(link, scope, %{proof_id: id} = i, _d) when not is_nil(id) do
    case get(WriteAttempt, id) do
      %{state: :confirmed} ->
        proof!(link, scope, i.incarnation, id, i.revision)

      %{kind: k, state: phase} = row when k in @save and phase in @live ->
        check(matches?(row, scope) and current_save?(link, row, i), :conflict)
        expedite_save(phase, row, link)

      _ ->
        check(false, :prerequisite_failed)
    end
  end

  defp final_save(link, scope, i, d) do
    check(is_nil(link.pending_save_id), :conflict)
    behind = link.active_save_id

    attrs =
      Map.merge(editor_fields(link, d), %{
        id: d.save_id,
        state: if(behind, do: :blocked, else: :queued),
        kind: if(behind || link.gmail_draft_id, do: :update, else: :create),
        prerequisite_id: behind
      })

    row = admit(scope, attrs)
    update(link, %{pending_save_id: row.id, pending_revision: i.revision, due_at: nil})
    if behind, do: row, else: enqueue(row)
  end

  defp current_save?(link, row, i),
    do:
      row.link_id == link.id and row.incarnation == i.incarnation and
        row.revision == i.revision and row.id in [link.pending_save_id, link.active_save_id]

  defp expedite_save(phase, row, link) when phase in [:queued, :blocked] do
    update(link, %{due_at: nil})
    reschedule(update(row, %{due_at: nil}), nil)
  end

  defp expedite_save(_, row, _), do: row

  def release_send(row, proof) do
    link = get(DraftLink, row.link_id)

    check(
      row.kind == :send and row.state == :blocked and row.prerequisite_id == proof.id,
      :conflict
    )

    check(
      valid_proof?(proof, link, row.revision) and matches?(row, proof) and
        row.incarnation == proof.incarnation,
      :conflict
    )

    check(link.disposition == :linked and link.frozen_intent_id == row.intent_id, :conflict)

    update(row, %{expected_draft_id: proof.draft_id, expected_message_id: proof.message_id})
    |> enqueue()
  end

  def retire(scope, d) do
    rows =
      SendIntent
      |> Ash.Query.filter(
        editor_handle_id == ^d.handle and attachment_epoch == ^d.epoch and state == :issued
      )
      |> Ash.Query.limit(1)
      |> read()

    Enum.each(rows, fn i ->
      check(matches?(i, scope) and i.incarnation == d.incarnation, :revoked)
      close_intent(i, :retired)
    end)

    click_status(scope, d)
  end

  def close_intent(i, state) do
    link = get(DraftLink, i.link_id)
    if link && link.frozen_intent_id == i.id, do: update(link, %{frozen_intent_id: nil})
    update(i, %{state: state, reserved_slots: 0})
  end

  defp owned?(nil, _, _), do: false

  defp owned?(row, scope, d),
    do:
      matches?(row, scope) and row.link_id == d.link_id and
        row.editor_handle_id == d.handle and row.attachment_epoch == d.epoch and
        row.incarnation == d.incarnation

  # Ambiguous commit reconciliation only reads an exact matching owner. No admission,
  # scheduling, replay, new bearer, or inference from a chronological neighbour.
  def resolve_admission(:open, scope, d) do
    row = get(WriteAttempt, d.attempt_id)
    check(owned?(row, scope, d) and row.kind in [:inspect_source, :observe_draft], :not_admitted)
    link = link!(row.link_id, scope)

    %{
      link_id: link.id,
      revision: row.revision,
      attempt_id: row.id,
      draft_id: row.expected_draft_id,
      message_id: row.expected_message_id,
      source_descriptor: source_descriptor(scope, link.source_message_id),
      original_thread_id: link.original_thread_id,
      source_message_id: link.source_message_id,
      kind: link.kind,
      read_only: busy?(link)
    }
  end

  def resolve_admission(:seal, scope, d) do
    row =
      if d[:reuse_attempt_id],
        do: get(WriteAttempt, d.reuse_attempt_id),
        else: resolved_save(scope, d)

    check(
      owned?(row, scope, d) and row.kind in @save and row.revision == d.revision,
      :not_admitted
    )

    %{attempt_id: row.id, revision: row.revision}
  end

  def resolve_admission(:retry_save, scope, d) do
    row = get(WriteAttempt, d.attempt_id)

    check(
      owned?(row, scope, d) and row.kind in @save and row.revision == d.revision,
      :not_admitted
    )

    %{attempt_id: row.id, revision: row.revision}
  end

  def resolve_admission(:accept_send, scope, d) do
    row = get(WriteAttempt, d.send_id)

    check(
      owned?(row, scope, d) and row.kind == :send and row.revision == d.revision,
      :not_admitted
    )

    i = get(SendIntent, row.intent_id)

    check(
      i.state == :used and i.send_attempt_id == row.id and i.click_id == d.click_id and
        is_binary(d.intent) and byte_size(d.intent) == 43 and digest(d.intent) == i.verifier,
      :not_admitted
    )

    %{attempt_id: row.id, state: row.state, prerequisite_id: row.prerequisite_id}
  end

  def resolve_admission(:retire, scope, d) do
    remaining =
      SendIntent
      |> Ash.Query.filter(
        editor_handle_id == ^d.handle and attachment_epoch == ^d.epoch and state == :issued
      )
      |> count()

    check(remaining == 0, :not_admitted)
    click_status(scope, d)
  end

  defp resolved_save(scope, d) do
    query =
      Ash.Query.filter(
        WriteAttempt,
        link_id == ^d.link_id and revision == ^d.revision and
          kind in ^@save and editor_handle_id == ^d.handle and attachment_epoch == ^d.epoch and
          incarnation == ^d.incarnation
      )

    Enum.find(read(Ash.Query.limit(query, 2)), &matches?(&1, scope))
  end

  def click_status(scope, d) do
    base = if d[:link_id], do: link_status(link!(d.link_id, scope)), else: %{}
    if d[:click_id], do: Map.merge(base, click_outcome(scope, d)), else: base
  end

  defp link_status(link),
    do: %{
      revision: link.head_revision,
      message_id: link.gmail_message_id,
      disposition: link.disposition,
      read_only: busy?(link),
      pending_attempt_id: link.pending_save_id || link.active_save_id
    }

  defp click_outcome(scope, d) do
    i =
      SendIntent
      |> Ash.Query.filter(
        editor_handle_id == ^d.handle and attachment_epoch == ^d.epoch and click_id == ^d.click_id
      )
      |> read()
      |> List.first()

    if owned?(i, scope, d) and i.state == :used,
      do: send_status(get(WriteAttempt, i.send_attempt_id)),
      else: %{state: :not_sent}
  end

  defp send_status(nil), do: %{state: :expired}

  defp send_status(row) do
    if visible?(row), do: public(row), else: %{state: :expired}
  end

  def visible?(%{terminal_at: nil}), do: true
  def visible?(%{terminal_at: at}), do: DateTime.after?(DateTime.add(at, 86_400), now())
end
