defmodule Monolith.Mail.WriteOutcomes do
  @moduledoc false
  require Ash.Query

  alias Monolith.Mail.{
    DraftBuffer,
    DraftLink,
    MailboxRevision,
    SendIntent,
    WriteAttempt,
    Writes
  }

  alias Monolith.Mail.WriteStore, as: S
  @saves [:create, :update]
  @observations [:inspect_source, :observe_draft, :labels]
  @terminal [:confirmed, :stopped, :rejected, :unknown]
  @live [:blocked, :queued, :preparing, :claimed]

  # Runs only inside the receipt transaction. Return every detached owner so RAM can be
  # released AFTER commit. Never call into the buffer while holding the SQLite writer lock.
  def settle(row, state, reason, result, on_success \\ :advance) do
    S.check(row.state in @live and state in @terminal, :conflict)
    S.check(state != :confirmed or row.state == :claimed or row.kind in @observations, :conflict)
    {state, reason, result} = publication(row, state, reason, result)
    attrs = Map.take(result, [:draft_id, :message_id, :thread_id, :label_id])
    row = S.update(row, Map.merge(attrs, %{state: state, reason: reason, terminal_at: S.now()}))
    settle_link(row)
    detached = Enum.flat_map(dependents(row), &settle_edge(&1, row, on_success))

    if row.kind not in @observations and state in [:confirmed, :unknown] do
      :ok = MailboxRevision.invalidate(row.account_id, row.generation)
    end

    [row | detached]
  end

  defp settle_edge(
         %{kind: :apply_label} = child,
         %{state: :confirmed, kind: :create_label, label_id: id},
         :stop
       ) do
    child |> S.update(%{label_id: id}) |> settle(:stopped, :not_attempted, %{})
  end

  defp settle_edge(child, %{state: :confirmed}, :stop),
    do: settle(child, :stopped, :not_attempted, %{})

  defp settle_edge(child, %{state: :confirmed} = parent, :advance), do: advance(child, parent)
  defp settle_edge(child, _, _), do: failed(child)

  defp dependents(row),
    do:
      WriteAttempt
      |> Ash.Query.filter(prerequisite_id == ^row.id and state == :blocked)
      |> Ash.Query.limit(3)
      |> S.read()

  def advance_current(id) do
    case S.get(WriteAttempt, id) do
      %{state: :blocked} = child -> advance(child, S.get(WriteAttempt, child.prerequisite_id))
      _ -> []
    end
  end

  defp advance(child, %{state: :confirmed} = parent) do
    cond do
      not available?(child) -> settle(child, :stopped, :revoked, %{})
      same_edge?(child, parent) -> release(child, parent)
      true -> failed(child)
    end
  end

  defp advance(_, %{state: s}) when s in @live, do: []
  defp advance(child, _), do: failed(child)
  defp failed(child), do: settle(child, :stopped, :prerequisite_failed, %{})

  defp available?(row),
    do:
      Writes.authorized?(row) and row.incarnation == DraftBuffer.incarnation() and
        (row.lane != :gmail_media or DraftBuffer.live?(row.id))

  defp same_edge?(child, parent),
    do:
      S.matches?(child, parent) and child.incarnation == parent.incarnation and
        child.link_id == parent.link_id

  defp release(%{kind: :send} = child, parent) do
    S.release_send(child, parent)
    []
  end

  defp release(%{kind: :apply_label} = child, %{kind: :create_label, label_id: label})
       when is_binary(label) do
    S.update(child, %{label_id: label}) |> S.enqueue()
    []
  end

  defp release(%{kind: :update, revision: later} = child, %{kind: k, revision: earlier} = parent)
       when k in @saves and later > earlier do
    link = S.get(DraftLink, child.link_id)

    S.check(
      link.pending_save_id == child.id and is_nil(link.active_save_id) and
        link.gmail_draft_id == parent.draft_id,
      :conflict
    )

    S.update(child, %{expected_draft_id: parent.draft_id, expected_message_id: parent.message_id})
    |> S.enqueue(link.due_at)

    []
  end

  defp release(child, _), do: failed(child)

  defp publication(%{kind: k} = row, state, reason, result) when k in @observations do
    cond do
      not Writes.authorized?(row) or row.incarnation != DraftBuffer.incarnation() ->
        {:stopped, :revoked, %{}}

      k == :labels and not Writes.inventory_current?(row) ->
        {:stopped, :expired, %{}}

      k == :observe_draft and not current_observation?(row, S.get(DraftLink, row.link_id)) ->
        {:stopped, :conflict, %{}}

      true ->
        {state, reason, result}
    end
  end

  defp publication(_, state, reason, result), do: {state, reason, result}

  defp current_observation?(
         %{expected_link_version: v, revision: rev, expected_draft_id: d, expected_message_id: m},
         %{
           row_version: v,
           head_revision: rev,
           gmail_draft_id: d,
           gmail_message_id: m,
           disposition: disposition
         }
       )
       when disposition in [:linked, :save_unknown], do: true

  defp current_observation?(_, _), do: false

  defp settle_link(%{link_id: nil}), do: :ok

  defp settle_link(%{kind: k} = row) when k in @saves,
    do: settle_save(row, S.get(DraftLink, row.link_id))

  defp settle_link(%{kind: :send} = row) do
    link = S.get(DraftLink, row.link_id)
    S.check(link.frozen_intent_id == row.intent_id, :conflict)
    S.update(link, %{frozen_intent_id: nil, disposition: send_disposition(row, link)})
  end

  defp settle_link(%{kind: :observe_draft} = row),
    do: settle_observation(row, S.get(DraftLink, row.link_id))

  defp settle_link(_), do: :ok
  defp send_disposition(%{state: :confirmed}, _), do: :sent
  defp send_disposition(%{state: :unknown}, _), do: :send_unknown
  defp send_disposition(%{reason: :not_found}, _), do: :gone
  defp send_disposition(_, link), do: link.disposition

  defp settle_observation(%{state: :confirmed} = row, link) do
    # A fresh tab may inspect Gmail while another tab is dirty. The observation then exists
    # on its own receipt, but may not replace that editor's head or intervening comparison ID.
    if idle_link?(link) do
      S.check(row.draft_id == link.gmail_draft_id and is_binary(row.message_id), :conflict)

      S.update(link, %{
        gmail_message_id: row.message_id,
        confirmed_revision: row.revision,
        prerequisite_id: row.id,
        disposition: :linked
      })
    end
  end

  defp settle_observation(%{reason: :not_found}, link) do
    if idle_link?(link), do: S.update(link, %{disposition: :gone})
  end

  defp settle_observation(_, _), do: :ok

  defp idle_link?(link),
    do:
      is_nil(link.active_save_id) and is_nil(link.pending_save_id) and
        is_nil(link.frozen_intent_id)

  defp settle_save(row, link) do
    attrs = own_slots(row, link) |> Map.merge(save_result(row, link))
    link = S.update(link, attrs)
    if row.state != :confirmed, do: retire_failed_click(link)
  end

  defp own_slots(%{id: id}, %{active_save_id: id}), do: %{active_save_id: nil}

  defp own_slots(%{id: id}, %{pending_save_id: id}),
    do: %{
      pending_save_id: nil,
      pending_revision: nil,
      first_unsaved_at: nil,
      last_edited_at: nil,
      due_at: nil
    }

  defp own_slots(_, _), do: S.check(false, :conflict)

  defp save_result(%{state: :confirmed} = row, link) do
    S.check(
      link.active_save_id == row.id and is_binary(row.draft_id) and is_binary(row.message_id),
      :conflict
    )

    S.check(
      link.gmail_draft_id == row.draft_id or (is_nil(link.gmail_draft_id) and row.kind == :create),
      :conflict
    )

    %{
      disposition: :linked,
      gmail_draft_id: row.draft_id,
      gmail_message_id: row.message_id,
      confirmed_revision: row.revision,
      prerequisite_id: row.id
    }
  end

  defp save_result(%{state: :unknown, kind: :create}, _), do: %{disposition: :create_unknown}
  defp save_result(%{state: :unknown}, _), do: %{disposition: :save_unknown}
  defp save_result(%{kind: :update, reason: :not_found}, _), do: %{disposition: :gone}
  defp save_result(_, _), do: %{}

  defp retire_failed_click(link) do
    case S.get(SendIntent, link.frozen_intent_id) do
      %{state: :issued} = i -> S.close_intent(i, :retired)
      _ -> :ok
    end
  end
end
