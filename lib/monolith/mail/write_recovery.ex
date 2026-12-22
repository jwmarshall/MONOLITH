defmodule Monolith.Mail.WriteRecovery do
  @moduledoc false
  require Ash.Query
  alias Monolith.{Google, Repo}

  alias Monolith.Mail.{
    DraftBuffer,
    DraftLink,
    SendIntent,
    WriteAttempt,
    WriteExecution,
    WriteOutcomes,
    Writes
  }

  alias Monolith.Mail.WriteStore, as: S

  @live [:blocked, :queued, :preparing, :claimed]
  @terminal [:confirmed, :stopped, :rejected, :unknown]

  # Independent keyset cursors prevent a permanently live owner or retained fence from
  # starving later candidates. Supporting point lookups never scan the Oban history.
  def sweep do
    batch(:work, Ash.Query.filter(WriteAttempt, state in ^@live), :created_at, 20, &recover/1)
    batch(:issued, Ash.Query.filter(SendIntent, state == :issued), :expires_at, 8, &expire/1)

    batch(
      :terminal,
      Ash.Query.filter(WriteAttempt, state in ^@terminal),
      :terminal_at,
      36,
      &prune_attempt/1
    )

    batch(
      :closed,
      Ash.Query.filter(SendIntent, state in [:expired, :retired, :used]),
      :expires_at,
      16,
      &prune_intent/1
    )

    batch(
      :provisional,
      Ash.Query.filter(DraftLink, disposition == :provisional),
      :updated_at,
      20,
      &collect/1
    )

    :ok
  end

  defp batch(kind, query, field, limit, visit) do
    rows =
      query
      |> after_cursor(field, DraftBuffer.sweep_cursor(kind))
      |> Ash.Query.sort([{field, :asc}, {:id, :asc}])
      |> Ash.Query.limit(limit)
      |> S.read()

    Enum.each(rows, visit)

    cursor =
      if length(rows) == limit do
        last = List.last(rows)
        {Map.fetch!(last, field), last.id}
      end

    DraftBuffer.sweep_cursor(kind, cursor)
  end

  defp after_cursor(q, _, nil), do: q

  defp after_cursor(q, :created_at, {t, key}),
    do: Ash.Query.filter(q, created_at > ^t or (created_at == ^t and id > ^key))

  defp after_cursor(q, :expires_at, {t, key}),
    do: Ash.Query.filter(q, expires_at > ^t or (expires_at == ^t and id > ^key))

  defp after_cursor(q, :terminal_at, {t, key}),
    do: Ash.Query.filter(q, terminal_at > ^t or (terminal_at == ^t and id > ^key))

  defp after_cursor(q, :updated_at, {t, key}),
    do: Ash.Query.filter(q, updated_at > ^t or (updated_at == ^t and id > ^key))

  def recover(row) do
    if idle?(row), do: recover_idle(row)

    :ok
  end

  defp recover_idle(row) do
    case under_owner(fn -> recover_current(row) end) do
      {:ok, rows} -> WriteExecution.after_commit(rows)
      _ -> :ok
    end
  end

  defp idle?(row), do: WriteExecution.owner(row) == :undefined and Google.receipt_idle?(row.id)
  defp under_owner(fun), do: DraftBuffer.with_ownership(fn -> S.transaction(fun) end)

  defp recover_current(row) do
    fresh = S.get(WriteAttempt, row.id)

    cond do
      not same?(fresh, row) or fresh.state not in @live ->
        []

      lost?(fresh) ->
        {state, reason, ids} = WriteExecution.classify(fresh, :lost_owner)
        WriteOutcomes.settle(fresh, state, reason, ids)

      fresh.state == :blocked ->
        WriteOutcomes.advance_current(fresh.id)

      true ->
        []
    end
  end

  defp same?(nil, _), do: false

  defp same?(a, b),
    do:
      a.row_version == b.row_version and a.state == b.state and
        a.executor_token == b.executor_token and a.executor_incarnation == b.executor_incarnation

  defp lost?(%{state: state} = row) when state in [:preparing, :claimed],
    do: WriteExecution.owner(row) == :undefined

  defp lost?(row) do
    row.incarnation != DraftBuffer.incarnation() or not Writes.authorized?(row) or
      ((row.lane == :gmail_media or row.kind == :create_label) and not DraftBuffer.live?(row.id)) or
      orphan?(row)
  end

  defp orphan?(%{state: :queued, job_id: id}) when is_integer(id) do
    case Repo.get(Oban.Job, id) do
      %{state: phase} when phase in ["available", "scheduled", "executing", "retryable"] -> false
      _ -> true
    end
  end

  defp orphan?(%{state: :queued}), do: true

  defp orphan?(%{state: :blocked, prerequisite_id: id}) do
    case S.get(WriteAttempt, id) do
      %{state: s} when s in @live or s == :confirmed -> false
      _ -> true
    end
  end

  defp expire(candidate) do
    result = under_owner(fn -> expire_current(S.get(SendIntent, candidate.id)) end)
    if result == {:ok, true}, do: DraftBuffer.expire_intent(candidate.id)
  end

  defp expire_current(%{state: :issued} = i) do
    cond do
      not DateTime.after?(i.expires_at, S.now()) ->
        S.close_intent(i, :expired)
        true

      i.incarnation != DraftBuffer.incarnation() or not Writes.authorized?(i) ->
        S.close_intent(i, :retired)
        true

      true ->
        false
    end
  end

  defp expire_current(_), do: false

  defp prune_attempt(row) do
    if idle?(row), do: prune_idle(row)
  end

  defp prune_idle(row) do
    WriteExecution.release_pin(row)

    unless S.visible?(row),
      do: under_owner(fn -> prune_current(row, S.get(WriteAttempt, row.id)) end)
  end

  defp prune_current(%{row_version: v}, %{row_version: v, state: state} = row)
       when state in @terminal do
    edges = Ash.Query.filter(WriteAttempt, prerequisite_id == ^row.id)

    cond do
      referenced?(Ash.Query.filter(edges, state in ^@live)) ->
        :retain

      referenced?(Ash.Query.filter(SendIntent, proof_id == ^row.id and state == :issued)) ->
        :retain

      retain_proof?(S.get(DraftLink, row.link_id), row) ->
        :retain

      referenced?(edges) ->
        scrub_result(row)

      true ->
        S.destroy(row)
    end
  end

  defp prune_current(_, _), do: :ok

  defp retain_proof?(%{prerequisite_id: id} = link, %{id: id}) do
    if DraftBuffer.link_live?(link.id) do
      true
    else
      S.update(link, %{prerequisite_id: nil, confirmed_revision: nil})
      false
    end
  end

  defp retain_proof?(_, _), do: false

  defp scrub_result(row) do
    attrs =
      Map.new(
        [
          :expected_draft_id,
          :expected_message_id,
          :executor_token,
          :executor_incarnation,
          :claimed_at,
          :label_id,
          :draft_id,
          :message_id,
          :thread_id,
          :reason,
          :due_at,
          :job_id
        ],
        &{&1, nil}
      )

    if Enum.any?(attrs, fn {k, _} -> not is_nil(Map.fetch!(row, k)) end), do: S.update(row, attrs)
  end

  defp prune_intent(i) do
    # Keep an issued-click tombstone throughout its editor's lifetime, even if a
    # delayed browser replay appears after the two-minute acceptance window.
    under_owner(fn -> prune_closed(S.get(SendIntent, i.id)) end)
  end

  defp prune_closed(%{state: state} = i) when state != :issued do
    if not DraftBuffer.link_live?(i.link_id) and
         not referenced?(Ash.Query.filter(WriteAttempt, intent_id == ^i.id)),
       do: S.destroy(i)
  end

  defp prune_closed(_), do: :ok

  defp collect(candidate) do
    DraftBuffer.collect_link(candidate.id, fn ->
      S.transaction(fn -> collect_current(candidate, S.get(DraftLink, candidate.id)) end)
    end)
  end

  defp collect_current(
         %{row_version: v},
         %{
           row_version: v,
           disposition: :provisional,
           gmail_draft_id: nil,
           active_save_id: nil,
           pending_save_id: nil,
           prerequisite_id: nil,
           frozen_intent_id: nil
         } = link
       ) do
    unless referenced?(Ash.Query.filter(WriteAttempt, link_id == ^link.id)) or
             referenced?(Ash.Query.filter(SendIntent, link_id == ^link.id)),
           do: S.destroy(link)
  end

  defp collect_current(_, _), do: :ok

  defp referenced?(query),
    do: query |> Ash.Query.select([:id]) |> Ash.Query.limit(1) |> S.read() |> Enum.any?()
end
