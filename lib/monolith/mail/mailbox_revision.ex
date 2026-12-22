defmodule Monolith.Mail.MailboxRevision do
  @moduledoc false
  alias Monolith.Mail.{Account, CacheEntry, PollWorker}

  # Called inside the transaction that records a confirmed or indeterminate effect.
  # A retired generation may settle its receipt, never invalidate its replacement.
  def invalidate(account_id, generation) do
    actor = %{role: :mail_service, account_id: account_id}

    case Account
         |> Ash.Query.for_read(:scoped, %{account_id: account_id}, actor: actor)
         |> Ash.read_one!() do
      %{generation: ^generation, status: :ready} = account ->
        now = DateTime.utc_now()

        limited =
          account.last_error == :rate_limited and match?(%DateTime{}, account.next_poll_at) and
            DateTime.after?(account.next_poll_at, now)

        args = %{
          expected_generation: generation,
          expected_revision: account.mailbox_revision,
          refresh_at: if(limited, do: account.next_poll_at, else: now),
          read_error: if(limited, do: :rate_limited)
        }

        # The cache is already bounded per account; select identifiers, not message bodies.
        CacheEntry
        |> Ash.Query.for_read(:read, %{account_id: account_id}, actor: actor)
        |> Ash.Query.select([:id, :account_id])
        |> Ash.read!()
        |> Enum.each(fn row ->
          row |> Ash.Changeset.for_destroy(:evict, %{}, actor: actor) |> Ash.destroy!()
        end)

        account
        |> Ash.Changeset.for_update(:advance_mailbox, args, actor: actor)
        |> Ash.update!()

        # next_poll_at is the durable refresh obligation. Oban failure after
        # Gmail acknowledges a write must not roll back the receipt or revision.
        :ok

      _ ->
        :ok
    end
  end

  def reconcile(id, generation) do
    case Monolith.Mail.get_account(id, actor: %{role: :local_owner}) do
      {:ok, %{generation: ^generation} = account} ->
        if PollWorker.due?(account, Monolith.Caching.policy!(:gmail)),
          do: PollWorker.enqueue(account)

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  after
    Monolith.Mail.notify_change(id)
  end
end
