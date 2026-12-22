defmodule Monolith.Mail.Operations do
  @moduledoc false
  use Ash.Resource.Actions.Implementation
  require Ash.Query

  alias Monolith.Caching
  alias Monolith.Google
  alias Monolith.Google.Access
  alias Monolith.Mail
  alias Monolith.Mail.{Account, CacheEntry, Disconnects, Reads}
  alias Monolith.Security.Vault

  @max_entries 120
  @max_bytes 25 * 1024 * 1024

  @impl true
  def run(input, _, context) do
    Vault.with_access(fn ->
      execute(input.action.name, input.arguments, context.actor)
    end)
  rescue
    _ -> {:ok, failure(:unavailable)}
  catch
    _, _ -> {:ok, failure(:unavailable)}
  end

  defp execute(:link, args, actor) do
    with {:ok, _} <- Monolith.Workspaces.get_workspace(args.workspace_id, actor: actor),
         {:ok, %{status: :ready}} <- Mail.get_account(args.account_id, actor: actor),
         {:ok, _} <-
           Mail.attach_account(Map.take(args, [:workspace_id, :account_id]), actor: actor) do
      {:ok, true}
    else
      _ -> {:ok, false}
    end
  end

  defp execute(:unlink, args, actor) do
    case Mail.find_membership(args.workspace_id, args.account_id, actor: actor) do
      {:ok, %{id: id} = row} when id == args.membership_id ->
        case Mail.detach_account(row, actor: actor) do
          :ok ->
            broadcast(args.account_id)
            {:ok, true}

          _ ->
            {:error, :revocation_pending}
        end

      {:ok, _} ->
        {:ok, false}

      _ ->
        {:error, :unavailable}
    end
  end

  defp execute(:check_credentials, args, %{role: :local_owner} = actor) do
    {:ok, %{status: Access.check_credentials(args.account_id, args.generation, actor)}}
  end

  defp execute(:disconnect, args, actor), do: Disconnects.accept(args.account_id, actor)

  defp execute(:disconnect_status, args, actor), do: Disconnects.observe(args.account_id, actor)

  defp execute(:finish_disconnect, args, %{role: :mail_cleanup}),
    do: {:ok, Disconnects.perform(args.operation_id) == :ok}

  defp execute(:request_read, args, actor), do: Reads.request(args, actor)

  defp execute(:read_status, args, actor),
    do: Reads.observe(args.operation_id, actor)

  defp execute(:cancel_read, args, _actor),
    do: {:ok, Reads.cancel(args.operation_id)}

  defp execute(:perform_read, args, %{role: :mail_read}),
    do: {:ok, Reads.perform(args.operation_id) == :ok}

  defp execute(:poll, args, %{role: :mail_service, account_id: id} = actor)
       when id == args.account_id do
    case scoped_account(id, actor) do
      {:ok, %{status: :ready, generation: generation} = account}
      when generation == args.generation ->
        unread_error = fetch_unread(account, actor)

        result =
          account
          |> fetch(page_key(nil, nil), {:inbox, nil}, true, actor)
          |> poll_result(unread_error)

        broadcast(id)
        deliver(account, actor, result)

      _ ->
        {:ok, %{skipped: true}}
    end
  end

  defp execute(:poll, _, _), do: {:ok, failure(:unavailable)}

  defp execute(action, args, actor) when action in [:page, :thread] do
    with {:ok, %{status: status} = account} when status in [:ready, :reconnect] <-
           Mail.get_account(args.account_id, actor: actor),
         {:ok, actor} <- bind_membership(account, args.workspace_id, actor) do
      read_conversation(action, args, account, actor)
    else
      _ -> {:ok, failure(:unavailable)}
    end
  end

  defp execute(:attachment, args, %{role: :local_owner} = actor) do
    with {:ok, %{status: :ready} = account} <- Mail.get_account(args.account_id, actor: actor),
         {:ok, actor} <- attachment_actor(account, args, actor),
         {:ok, metadata} <-
           attachment_metadata(
             account,
             args.thread_id,
             args.message_id,
             args.attachment_id,
             actor
           ),
         true <- metadata["size"] <= 5 * 1024 * 1024,
         :ok <- admit_request(account, actor),
         {:ok, bytes} <-
           Google.read(account, {:attachment, args.message_id, args.attachment_id}, actor),
         true <- byte_size(bytes) <= 5 * 1024 * 1024,
         true <- metadata["size"] == 0 or metadata["size"] == byte_size(bytes),
         {:ok, _current} <- current_account(account, actor) do
      {:ok,
       %{
         scope: actor.mail_read_scope,
         attachment_id: metadata["attachment_id"],
         filename: metadata["filename"],
         mime_type: metadata["mime_type"],
         bytes: bytes,
         size: byte_size(bytes)
       }}
    else
      {:error, reason} -> {:ok, failure(safe_reason(reason))}
      false -> {:ok, failure(:unavailable)}
      _ -> {:ok, failure(:unavailable)}
    end
  end

  defp execute(action, args, %{role: :local_owner} = actor)
       when action in [:account_page, :account_thread] do
    case Mail.get_account(args.account_id, actor: actor) do
      {:ok, %{status: status} = account} when status in [:ready, :reconnect] ->
        kind = if action == :account_page, do: :page, else: :thread
        read_conversation(kind, args, account, actor)

      _ ->
        {:ok, failure(:unavailable)}
    end
  end

  defp read_conversation(_, _, %{status: :reconnect} = account, actor),
    do: deliver(account, actor, failure(:reconnect))

  defp read_conversation(action, args, account, actor) do
    {key, request} = request(action, args)
    result = fetch(account, key, request, args.force, actor)
    deliver(account, actor, result)
  end

  defp deliver(account, actor, result) do
    case scoped_account(account.id, actor) do
      {:ok, %{status: :ready} = current} ->
        {:ok, if(matches_read?(account, current, actor), do: result, else: failure(:unavailable))}

      {:ok, %{status: :reconnect}} ->
        # An invalid grant retires its generation. Report only the *current* status
        # to a still-authorized origin; never deliver data from the retired read.
        scope = actor[:mail_read_scope]

        origin =
          is_nil(scope) or (scope.account_id == account.id and active_origin?(scope, actor))

        visible = origin and session_current?(actor[:session_digest])
        {:ok, failure(if visible, do: :reconnect, else: :unavailable)}

      _ ->
        {:ok, failure(:unavailable)}
    end
  end

  defp attachment_actor(account, args, actor) do
    scope = %{
      account_id: account.id,
      generation: account.generation,
      mailbox_revision: account.mailbox_revision,
      workspace_id: Map.get(args, :workspace_id),
      membership_id: Map.get(args, :membership_id),
      session_digest: Map.get(actor, :session_digest)
    }

    if attachment_current?(scope, actor),
      do: {:ok, Map.put(actor, :mail_read_scope, scope)},
      else: :error
  end

  def attachment_current?(scope, %{role: :local_owner} = actor) do
    scope.session_digest == actor[:session_digest] and session_current?(scope.session_digest) and
      active_origin?(scope, actor) and
      match?(
        {:ok, %{generation: gen, mailbox_revision: rev, status: :ready}}
        when gen == scope.generation and rev == scope.mailbox_revision,
        Mail.get_account(scope.account_id, actor: actor)
      )
  end

  defp attachment_metadata(account, thread_id, message_id, attachment_id, actor) do
    policy = Caching.policy!(:gmail)

    with %{payload: %{"messages" => messages}} <-
           cache(account, "thread:" <> thread_id, actor, policy),
         message when is_map(message) <- Enum.find(messages, &(&1["id"] == message_id)),
         attachment when is_map(attachment) <-
           Enum.find(Map.get(message, "attachments", []), &(&1["attachment_id"] == attachment_id)) do
      {:ok, attachment}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp request(:page, args) do
    query = Map.get(args, :query)
    page = Map.get(args, :page_token)

    request = if query in [nil, ""], do: {:inbox, page}, else: {:search, query, page}
    {page_key(query, page), request}
  end

  defp request(:thread, args),
    do: {"thread:" <> args.thread_id, {:thread, args.thread_id}}

  defp page_key(query, page),
    do:
      "page:" <> Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary({query || "", page})))

  defp fetch(account, key, request, force, actor) do
    policy = Caching.policy!(:gmail)
    prune(account.id, actor, policy)
    cached = cache(account, key, actor, policy)

    case current_account(account, actor) do
      {:ok, current} ->
        cond do
          cooldown?(current) ->
            cached_failure(cached, :rate_limited, actor)

          cached && !force && !legacy_thread_cache?(key, cached) &&
              Caching.fresh?(policy, cached.fetched_at) ->
            cached_result(cached, true, current, policy)

          true ->
            fetch_remote(current, key, request, cached, actor, policy)
        end

      _ ->
        failure(:unavailable)
    end
  end

  defp fetch_remote(account, key, request, cached, actor, policy) do
    with :ok <- admit_request(account, actor),
         {:ok, payload} <- Google.read(account, request, actor),
         {:ok, entry} <- publish(account, key, payload, actor, policy),
         {:ok, current} <- current_account(account, actor) do
      cached_result(entry, false, current, policy)
    else
      # Admission refusal is not a fresh provider 429. In particular, if its
      # deadline expires before this branch runs, do not create a new cooldown.
      {:error, :cooldown} -> cached_failure(cached, :rate_limited, actor)
      {:error, reason} -> failed_fetch(account, cached, reason, actor)
      _ -> failed_fetch(account, cached, :unavailable, actor)
    end
  end

  # Count health belongs to this observation, not to whichever page/thread most
  # recently succeeded. HTTP and token access stay outside the short write transaction.
  defp fetch_unread(account, actor) do
    with :ok <- admit_request(account, actor),
         {:ok, count} <- request_unread(account, actor),
         {:ok, error} when error in [nil, :rate_limited] <- publish_unread(account, count, actor) do
      error
    else
      {:error, :cooldown} -> unread_failure(account, :rate_limited, actor, false)
      {:error, reason} -> unread_failure(account, reason, actor, true)
      _ -> unread_failure(account, :provider, actor, true)
    end
  end

  defp request_unread(account, actor) do
    case Google.read(account, :inbox_unread, actor) do
      {:ok, %{total: total, recent: recent} = counts}
      when is_integer(total) and total >= 0 and is_integer(recent) and recent >= 0 ->
        {:ok, counts}

      {:error, :cooldown} = refusal ->
        refusal

      {:error, reason} ->
        {:error, safe_reason(reason)}

      _ ->
        {:error, :provider}
    end
  rescue
    _ -> {:error, :provider}
  catch
    _, _ -> {:error, :provider}
  end

  defp publish_unread(account, count, actor) do
    result =
      Ash.transact(Account, fn -> publish_current_unread(account, count, actor) end)

    case result do
      {:ok, outcome} -> outcome
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp publish_current_unread(account, count, actor) do
    with {:ok, current} <- current_account(account, actor) do
      error = if cooldown?(current), do: :rate_limited

      case Mail.update_account(
             current,
             %{
               expected_generation: account.generation,
               inbox_unread_count: count.total,
               inbox_unread_recent_count: count.recent,
               inbox_unread_at: DateTime.utc_now(),
               inbox_unread_error: error
             },
             actor: actor
           ) do
        {:ok, _} -> {:ok, error}
        _ -> {:error, :unavailable}
      end
    end
  end

  defp unread_failure(account, reason, actor, persist?) do
    reason = safe_reason(reason)

    result =
      Ash.transact(Account, fn -> persist_unread_failure(account, reason, actor, persist?) end)

    case result do
      {:ok, {:ok, _}} -> reason
      _ -> :unavailable
    end
  end

  defp persist_unread_failure(account, reason, actor, persist?) do
    with {:ok, current} <- current_account(account, actor) do
      error = if cooldown?(current), do: :rate_limited, else: reason

      fields =
        if persist?,
          do: failure_fields(current, reason),
          else: %{expected_generation: account.generation}

      Mail.update_account(current, Map.put(fields, :inbox_unread_error, error), actor: actor)
    end
  end

  defp poll_result(result, nil), do: result

  defp poll_result(%{error: error} = result, unread_error) do
    # Rate limiting and reconnect remain terminal; other count failures use the
    # existing bounded worker retry path even when the inbox page succeeded.
    error =
      cond do
        error in [:rate_limited, :reconnect] -> error
        unread_error in [:rate_limited, :reconnect] -> unread_error
        true -> error || unread_error
      end

    Map.merge(result, %{error: error, stale: true})
  end

  defp admit_request(account, actor) do
    with {:ok, current} <- current_account(account, actor) do
      if cooldown?(current), do: {:error, :cooldown}, else: :ok
    end
  end

  defp cooldown?(account), do: Access.cooldown?(account)

  defp cached_result(entry, cached, %{last_error: error}, policy) when not is_nil(error),
    do: Map.merge(result(entry, cached, policy), %{error: error, stale: true})

  defp cached_result(entry, cached, _, policy), do: result(entry, cached, policy)

  defp cached_failure(nil, reason, _actor), do: failure(reason)

  defp cached_failure(entry, reason, actor) do
    # Provider/credential work may outlast retention, or Settings may shorten it.
    policy = Caching.policy!(:gmail)

    account = %{
      id: entry.account_id,
      generation: entry.generation,
      mailbox_revision: entry.mailbox_revision
    }

    case cache(account, entry.key, actor, policy) do
      nil -> failure(reason)
      retained -> Map.merge(result(retained, true, policy), %{error: reason, stale: true})
    end
  end

  defp failed_fetch(account, cached, reason, actor) do
    reason = safe_reason(reason)

    # Keep the latest failure/cooldown read and its write in one short SQLite
    # transaction, so a concurrent failure cannot overwrite a newer rate limit.
    Ash.transact(Account, fn -> persist_failure(account, reason, actor) end)
    cached_failure(cached, reason, actor)
  end

  defp persist_failure(account, reason, actor) do
    case current_account(account, actor) do
      {:ok, current} ->
        Mail.update_account(current, failure_fields(current, reason), actor: actor)

      _ ->
        :ok
    end
  end

  defp failure_fields(current, reason) do
    # Reads already in flight must not shorten or extend a known cooldown.
    if cooldown?(current) do
      %{
        expected_generation: current.generation,
        last_error: :rate_limited,
        next_poll_at: current.next_poll_at
      }
    else
      fields = %{
        expected_generation: current.generation,
        last_error: reason,
        next_poll_at:
          DateTime.add(DateTime.utc_now(), if(reason == :rate_limited, do: 300, else: 180))
      }

      if reason == :reconnect, do: Map.put(fields, :status, :reconnect), else: fields
    end
  end

  defp publish(account, key, payload, actor, policy) do
    json = Jason.encode!(payload)

    if byte_size(json) > 5 * 1024 * 1024 do
      {:error, :provider}
    else
      Ash.transact([Account, CacheEntry], fn ->
        publish_current(account, key, json, actor, policy)
      end)
    end
  end

  defp publish_current(account, key, json, actor, policy) do
    case current_account(account, actor) do
      {:ok, current} ->
        now = DateTime.utc_now()
        limited = cooldown?(current)

        entry =
          CacheEntry
          |> Ash.Changeset.for_create(
            :store,
            %{
              account_id: account.id,
              key: key,
              payload: Jason.decode!(json),
              bytes: byte_size(json),
              generation: account.generation,
              mailbox_revision: account.mailbox_revision,
              fetched_at: now,
              expires_at: DateTime.add(now, policy.retention_seconds)
            },
            actor: actor
          )
          |> Ash.create!()

        Mail.update_account!(
          account,
          %{
            expected_generation: account.generation,
            last_success_at: now,
            last_error: if(limited, do: :rate_limited, else: nil),
            next_poll_at:
              if(limited,
                do: current.next_poll_at,
                else: DateTime.add(now, policy.refresh_seconds)
              )
          },
          actor: actor
        )

        prune(account.id, actor, policy)
        entry

      _ ->
        {:error, :unavailable}
    end
  end

  defp result(entry, cached, policy),
    do: %{
      data: entry.payload,
      mailbox_revision: entry.mailbox_revision,
      fetched_at: entry.fetched_at,
      cached: cached,
      stale: not Caching.fresh?(policy, entry.fetched_at),
      refresh_seconds: policy.refresh_seconds,
      error: nil
    }

  defp failure(reason), do: %{data: nil, error: reason, stale: true, fetched_at: nil}

  # Thread cache entries from before attachment metadata was introduced can still
  # contain readable bodies. Revalidate them rather than treating them as fresh,
  # while retaining the stale body if Gmail is temporarily unavailable.
  defp legacy_thread_cache?("thread:" <> _thread_id, %{payload: %{"messages" => messages}})
       when is_list(messages) and messages != [] do
    Enum.any?(messages, fn message ->
      not is_map(message) or not is_list(Map.get(message, "attachments"))
    end)
  end

  defp legacy_thread_cache?(_, _), do: false

  defp cache(account, key, actor, policy) do
    entry =
      CacheEntry
      |> Ash.Query.for_read(:read, %{account_id: account.id}, actor: actor)
      |> Ash.Query.filter(
        key == ^key and generation == ^account.generation and
          mailbox_revision == ^account.mailbox_revision and expires_at > ^DateTime.utc_now()
      )
      |> Ash.read_one!()

    if entry && Caching.retained?(policy, entry.fetched_at), do: entry
  end

  @doc false
  def prune(account_id, actor, policy \\ Caching.policy!(:gmail)) do
    entries =
      CacheEntry
      |> Ash.Query.for_read(:read, %{account_id: account_id}, actor: actor)
      |> Ash.Query.sort(fetched_at: :desc, id: :desc)
      |> Ash.Query.select([:account_id, :bytes, :expires_at, :fetched_at])
      |> Ash.read!()

    _retained =
      Enum.reduce(entries, {0, 0}, fn entry, {count, bytes} = retained ->
        if DateTime.compare(entry.expires_at, DateTime.utc_now()) != :gt or
             not Caching.retained?(policy, entry.fetched_at) or
             count >= @max_entries or bytes + entry.bytes > @max_bytes do
          entry |> Ash.Changeset.for_destroy(:evict, %{}, actor: actor) |> Ash.destroy!()
          retained
        else
          {count + 1, bytes + entry.bytes}
        end
      end)

    prune_unread(account_id, actor, policy)

    :ok
  end

  defp prune_unread(account_id, actor, policy) do
    Ash.transact(Account, fn -> prune_current_unread(account_id, actor, policy) end)
    :ok
  end

  defp prune_current_unread(account_id, actor, policy) do
    with {:ok, account} <- scoped_account(account_id, actor),
         true <- not is_nil(account.inbox_unread_at),
         false <- Caching.retained?(policy, account.inbox_unread_at),
         true <-
           not is_nil(account.inbox_unread_count) or
             not is_nil(account.inbox_unread_recent_count) do
      Mail.update_account!(
        account,
        %{
          expected_generation: account.generation,
          inbox_unread_count: nil,
          inbox_unread_recent_count: nil
        },
        actor: actor
      )
    end

    :ok
  end

  defp bind_membership(account, workspace_id, actor) do
    case Map.fetch(actor, :mail_read_scope) do
      {:ok, %{workspace_id: ^workspace_id, account_id: id}} when id == account.id ->
        if same_connection?(account, actor), do: {:ok, actor}, else: :error

      :error ->
        with {:ok, %{id: id}} <- Mail.find_membership(workspace_id, account.id, actor: actor) do
          scope = %{
            account_id: account.id,
            workspace_id: workspace_id,
            membership_id: id,
            generation: account.generation,
            mailbox_revision: account.mailbox_revision
          }

          {:ok, Map.put(actor, :mail_read_scope, scope)}
        end

      _ ->
        :error
    end
  end

  @doc false
  def member?(workspace_id, account_id, actor),
    do: match?({:ok, %{id: _}}, Mail.find_membership(workspace_id, account_id, actor: actor))

  defp scoped_account(id, %{role: :local_owner} = actor), do: Mail.get_account(id, actor: actor)

  defp scoped_account(id, actor) do
    Account |> Ash.Query.for_read(:scoped, %{account_id: id}, actor: actor) |> Ash.read_one()
  end

  defp same_connection?(account, actor) do
    case scoped_account(account.id, actor) do
      {:ok, %{status: status} = current} when status in [:ready, :reconnect] ->
        matches_read?(account, current, actor)

      _ ->
        false
    end
  end

  defp current_account(account, actor) do
    case scoped_account(account.id, actor) do
      {:ok, %{status: :ready} = current} ->
        if matches_read?(account, current, actor),
          do: {:ok, current},
          else: {:error, :unavailable}

      _ ->
        {:error, :unavailable}
    end
  end

  defp matches_read?(account, current, actor) do
    scope = Map.get(actor, :mail_read_scope)

    account.generation == current.generation and
      account.mailbox_revision == current.mailbox_revision and
      session_current?(Map.get(actor, :session_digest)) and
      (is_nil(scope) or
         (scope.account_id == current.id and scope.generation == current.generation and
            scope.mailbox_revision == current.mailbox_revision and active_origin?(scope, actor)))
  end

  defp session_current?(nil), do: true

  defp session_current?(digest),
    do:
      match?(
        {:ok, %{digest: ^digest}},
        Monolith.Owner.verify_digest(digest, actor: %{role: :owner_auth_service})
      )

  defp active_origin?(%{workspace_id: nil, membership_id: nil}, _actor), do: true

  defp active_origin?(%{workspace_id: workspace, membership_id: id, account_id: account}, actor)
       when is_binary(workspace) and is_binary(id) do
    match?(
      {:ok, %{workspace_id: ^workspace, account_id: ^account}},
      Mail.get_membership(id, actor: actor)
    )
  end

  defp active_origin?(_, _), do: false

  @doc false
  def broadcast(id),
    do: Phoenix.PubSub.broadcast(Monolith.PubSub, "mail:#{id}", {:mail_changed, id})

  defp safe_reason(reason) when reason in [:invalid_grant, :unauthorized, :reconnect],
    do: :reconnect

  defp safe_reason(reason) when reason in [:rate_limited, :keychain, :provider], do: reason
  defp safe_reason(_), do: :unavailable
end
