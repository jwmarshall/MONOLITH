defmodule Monolith.MailTest do
  use Monolith.DataCase
  use Oban.Testing, repo: Monolith.Repo, engine: Oban.Engines.Lite
  alias Ecto.Adapters.SQL.Sandbox
  alias Monolith.Mail
  alias Monolith.Mail.{CacheEntry, DisconnectWorker, Operations, PollWorker, SweepWorker}
  alias Monolith.TestGoogleGrant, as: Grant
  require Ash.Query

  @owner %{role: :local_owner}

  setup do
    {:ok, _pid} = Monolith.TestMail.start()

    previous =
      for key <- [:gmail_provider, :gmail_vault],
          into: %{},
          do: {key, Application.get_env(:monolith, key)}

    Application.put_env(:monolith, :gmail_provider, Monolith.TestGoogle)
    Application.put_env(:monolith, :gmail_vault, Monolith.TestMailVault)

    on_exit(fn ->
      Enum.each(previous, fn {k, v} ->
        if v, do: Application.put_env(:monolith, k, v), else: Application.delete_env(:monolith, k)
      end)
    end)

    workspace = Monolith.Workspaces.create_workspace!("Mail fixture", actor: @owner)

    {:ok, a} =
      Grant.accept(workspace.id, %{subject: "sub-a", email: "a@example.invalid"}, "token-a")

    {:ok, b} =
      Grant.accept(workspace.id, %{subject: "sub-b", email: "b@example.invalid"}, "token-b")

    %{workspace: workspace, a: a, b: b}
  end

  test "Calendar consent reuses the identity and Gmail reconnect requires fresh Calendar consent",
       %{
         workspace: w,
         a: a
       } do
    refute a.calendar_enabled

    assert {:ok, enabled} =
             Grant.consent(w.id, a, "calendar-refresh", :calendar)

    assert enabled.id == a.id
    assert enabled.calendar_enabled
    assert enabled.status == :ready
    assert {:ok, "calendar-refresh"} = Monolith.TestMailVault.get(enabled.credential_slot)

    assert {:ok, reconnected} =
             Grant.consent(w.id, enabled, "gmail-refresh")

    refute reconnected.calendar_enabled
    assert reconnected.id == a.id
  end

  test "late Calendar consent cannot resurrect a disconnected account or overwrite its vault", %{
    workspace: w,
    a: a
  } do
    assert {:ok,
            %{
              operation_id: operation_id,
              state: :pending,
              local_removed: true,
              credentials: :pending,
              credentials_removed: false,
              remote: :pending,
              revoked: false
            }} = Mail.disconnect(a.id, actor: @owner)

    assert {:error, _} = Grant.consent(w.id, a, "late-calendar-refresh", :calendar)

    assert {:ok, "token-a"} = Monolith.TestMailVault.get(a.credential_slot)
    assert :ok = perform_job(DisconnectWorker, %{"operation_id" => operation_id})

    assert {:ok,
            %{
              operation_id: ^operation_id,
              state: :complete,
              local_removed: true,
              credentials: :removed,
              credentials_removed: true,
              remote: :revoked,
              revoked: true
            }} = Mail.disconnect_status(a.id, actor: @owner)

    assert {:error, :not_found} = Monolith.TestMailVault.get(a.credential_slot)
    assert Mail.get_account!(a.id, actor: @owner).status == :disconnected
    assert Mail.workspace_accounts!(w.id, actor: @owner) |> Enum.all?(&(&1.account_id != a.id))
  end

  test "unreadable prior credentials are never overwritten or treated as absent", %{
    workspace: w,
    a: a
  } do
    Application.put_env(:monolith, :gmail_vault, Monolith.TestMailReadDenied)

    # No new reusable token was returned: Gmail consent must prove the selected
    # source. Failure cannot publish a replacement or overwrite the old slot.
    assert {:error, _} = Grant.consent(w.id, a, nil)

    assert {:ok, "token-a"} = Monolith.TestMailVault.get(a.credential_slot)
    assert Mail.get_account!(a.id, actor: @owner).generation == a.generation
  end

  test "connections reuse across workspaces without duplicate identities", %{workspace: w, a: a} do
    other = Monolith.Workspaces.create_workspace!("Other", actor: @owner)
    assert {:ok, true} = Mail.link(other.id, a.id, actor: @owner)

    assert {:ok, again} =
             Grant.consent(w.id, a, "token-new")

    assert again.id == a.id
    assert length(Mail.list_accounts!(actor: @owner)) == 2
    assert [%{account_id: id}] = Mail.workspace_accounts!(other.id, actor: @owner)
    assert id == a.id

    assert_enqueued(
      worker: PollWorker,
      args: %{
        account_id: again.id,
        generation: again.generation,
        mailbox_revision: again.mailbox_revision
      }
    )
  end

  test "workspace connection overview is owner-only metadata", %{workspace: w, a: a, b: b} do
    other = Monolith.Workspaces.create_workspace!("Another area", actor: @owner)
    assert {:ok, true} = Mail.link(other.id, a.id, actor: @owner)

    rows = Mail.list_workspace_accounts!(actor: @owner)

    assert MapSet.new(rows, &{&1.workspace_id, &1.account_id}) ==
             MapSet.new([{w.id, a.id}, {w.id, b.id}, {other.id, a.id}])

    assert {:error, _} = Mail.list_workspace_accounts()

    assert {:error, _} =
             Mail.list_workspace_accounts(actor: %{role: :mail_service, account_id: a.id})

    assert Monolith.TestMail.calls() == []
  end

  test "same provider IDs are namespaced and reads never mutate Gmail", %{
    workspace: w,
    a: a,
    b: b
  } do
    assert {:ok, first} = Mail.thread(w.id, a.id, "same-id", actor: @owner)
    assert {:ok, second} = Mail.thread(w.id, b.id, "same-id", actor: @owner)
    assert first.error == nil
    assert second.error == nil
    assert hd(first.data["messages"])["subject"] == "access:token-a"
    assert hd(second.data["messages"])["subject"] == "access:token-b"
    assert Monolith.TestMail.calls() |> Enum.all?(fn {kind, _} -> kind == :refresh end)
  end

  test "unattached accounts, nil actors and incorrectly scoped services are rejected", %{
    workspace: w,
    a: a,
    b: b
  } do
    other = Monolith.Workspaces.create_workspace!("Unattached", actor: @owner)
    assert {:ok, %{data: nil}} = Mail.mail_page(other.id, a.id, actor: @owner)
    assert {:error, _} = Mail.mail_page(w.id, a.id)

    assert {:ok, %{error: :unavailable}} =
             Mail.poll(a.id, a.generation, actor: %{role: :mail_service, account_id: b.id})

    assert {:error, _} =
             CacheEntry
             |> Ash.Query.for_read(:read, %{account_id: a.id},
               actor: %{role: :mail_service, account_id: b.id}
             )
             |> Ash.read()

    assert Monolith.TestMail.calls() == []
  end

  test "an A-scoped service cannot upsert B through a conflicting Google subject", %{a: a, b: b} do
    assert {:error, _} =
             Monolith.Mail.Account
             |> Ash.Changeset.for_create(
               :connect,
               %{
                 id: a.id,
                 subject: b.subject,
                 email: a.email,
                 generation: Ash.UUID.generate(),
                 grant_version: a.grant_version,
                 client_epoch: a.client_epoch,
                 credential_slot: a.credential_slot,
                 credential_version: a.credential_version
               },
               actor: %{role: :mail_service, account_id: a.id}
             )
             |> Ash.create()

    current_a = Mail.get_account!(a.id, actor: @owner)
    current_b = Mail.get_account!(b.id, actor: @owner)

    assert {current_a.subject, current_a.email, current_a.generation} ==
             {a.subject, a.email, a.generation}

    assert {current_b.subject, current_b.email, current_b.generation} ==
             {b.subject, b.email, b.generation}
  end

  test "pagination and whole-account search retain account and query", %{workspace: w, a: a} do
    assert {:ok, %{data: %{"next_page_token" => "second"}}} =
             Mail.mail_page(w.id, a.id, %{query: "in:sent", page_token: nil}, actor: @owner)

    assert {:ok, %{data: %{"next_page_token" => nil}}} =
             Mail.mail_page(w.id, a.id, %{query: "in:sent", page_token: "second"}, actor: @owner)

    assert {:page, "access:token-a", "in:sent", "second"} in Monolith.TestMail.calls()
  end

  test "provider failure returns honestly stale cache, invalid grant requires reconnection", %{
    workspace: w,
    a: a
  } do
    assert {:ok, %{error: nil}} = Mail.mail_page(w.id, a.id, actor: @owner)
    Monolith.TestMail.response({:error, :rate_limited})

    assert {:ok, %{stale: true, error: :rate_limited, data: data}} =
             Mail.mail_page(w.id, a.id, %{force: true}, actor: @owner)

    assert data
    current = Mail.get_account!(a.id, actor: @owner)

    Mail.update_account!(
      current,
      %{
        expected_generation: current.generation,
        next_poll_at: DateTime.add(DateTime.utc_now(), -1)
      },
      actor: @owner
    )

    Monolith.TestMail.response({:error, :invalid_grant})

    assert {:ok, %{error: :reconnect, data: nil}} =
             Mail.mail_page(w.id, a.id, %{force: true}, actor: @owner)

    assert Mail.get_account!(a.id, actor: @owner).status == :reconnect

    unrelated = Monolith.Workspaces.create_workspace!("No access here", actor: @owner)

    assert {:ok, %{error: :unavailable, data: nil}} =
             Mail.mail_page(unrelated.id, a.id, actor: @owner)
  end

  test "legacy cached threads retry for attachment metadata and preserve the body offline", %{
    a: a
  } do
    payload = %{
      "id" => "same-id",
      "messages" => [%{"id" => "message", "subject" => "cached", "text" => "body"}]
    }

    CacheEntry
    |> Ash.Changeset.for_create(
      :store,
      %{
        account_id: a.id,
        key: "thread:same-id",
        generation: a.generation,
        payload: payload,
        bytes: byte_size(Jason.encode!(payload)),
        fetched_at: DateTime.utc_now(),
        expires_at: DateTime.add(DateTime.utc_now(), 60_000)
      },
      actor: @owner
    )
    |> Ash.create!()

    Monolith.TestMail.response({:error, :offline})

    assert %{error: :unavailable, stale: true, data: ^payload} =
             Mail.account_thread!(a.id, "same-id", actor: @owner)

    Monolith.TestMail.response(:ok)

    assert %{error: nil, cached: false, data: %{"messages" => [message]}} =
             Mail.account_thread!(a.id, "same-id", actor: @owner)

    assert [%{"attachment_id" => "part-a"}] = message["attachments"]
  end

  test "a recent cached reopen preserves a known refresh failure until real recovery", %{
    workspace: w,
    a: a
  } do
    assert %{error: nil} = Mail.mail_page!(w.id, a.id, actor: @owner)
    Monolith.TestMail.response({:error, :offline})

    assert %{error: :unavailable, stale: true} =
             Mail.mail_page!(w.id, a.id, %{force: true}, actor: @owner)

    calls = Monolith.TestMail.calls()
    Monolith.TestMail.response(:ok)

    assert %{error: :unavailable, stale: true, cached: true} =
             Mail.mail_page!(w.id, a.id, actor: @owner)

    assert Monolith.TestMail.calls() == calls

    assert %{error: nil, stale: false, cached: false} =
             Mail.mail_page!(w.id, a.id, %{force: true}, actor: @owner)

    assert Mail.get_account!(a.id, actor: @owner).last_error == nil
  end

  test "detach preserves shared connection; global disconnect clears all memberships/cache/token",
       %{workspace: w, a: a} do
    other = Monolith.Workspaces.create_workspace!("Shared", actor: @owner)
    Mail.link!(other.id, a.id, actor: @owner)
    Mail.thread!(w.id, a.id, "same-id", actor: @owner)
    member = Mail.find_membership!(w.id, a.id, actor: @owner)
    assert {:ok, true} = Mail.unlink(w.id, a.id, member.id, actor: @owner)
    assert {:ok, %{data: data}} = Mail.thread(other.id, a.id, "same-id", actor: @owner)
    assert data

    assert {:ok,
            %{
              operation_id: operation_id,
              state: :pending,
              local_removed: true,
              credentials: :pending,
              credentials_removed: false,
              remote: :pending,
              revoked: false
            }} = Mail.disconnect(a.id, actor: @owner)

    assert Mail.workspace_accounts!(other.id, actor: @owner) == []
    assert {:ok, "token-a"} = Monolith.TestMailVault.get(a.credential_slot)
    refute {:revoke, "token-a"} in Monolith.TestMail.calls()

    assert [] ==
             CacheEntry
             |> Ash.Query.for_read(:read, %{account_id: a.id}, actor: @owner)
             |> Ash.read!()

    assert :ok = perform_job(DisconnectWorker, %{"operation_id" => operation_id})

    assert {:ok,
            %{
              operation_id: ^operation_id,
              state: :complete,
              local_removed: true,
              credentials: :removed,
              credentials_removed: true,
              remote: :revoked,
              revoked: true
            }} = Mail.disconnect_status(a.id, actor: @owner)

    assert {:error, :not_found} = Monolith.TestMailVault.get(a.credential_slot)

    assert {:ok, %{skipped: true}} =
             Mail.poll(a.id, a.generation, actor: %{role: :mail_service, account_id: a.id})
  end

  test "expired cache is pruned and not served offline", %{workspace: w, a: a} do
    Mail.mail_page!(w.id, a.id, actor: @owner)

    entry =
      CacheEntry
      |> Ash.Query.for_read(:read, %{account_id: a.id}, actor: @owner)
      |> Ash.read_one!()

    CacheEntry
    |> Ash.Changeset.for_create(
      :store,
      %{
        account_id: a.id,
        key: entry.key,
        generation: a.generation,
        payload: entry.payload,
        bytes: entry.bytes,
        fetched_at: DateTime.add(DateTime.utc_now(), -700_000),
        expires_at: DateTime.add(DateTime.utc_now(), -1)
      },
      actor: @owner
    )
    |> Ash.create!()

    Monolith.TestMail.response({:error, :offline})
    assert {:ok, %{data: nil, error: :unavailable}} = Mail.mail_page(w.id, a.id, actor: @owner)
  end

  test "owner refresh controls cache reuse without hiding errors or changing explicit Refresh", %{
    workspace: w,
    a: a
  } do
    Monolith.Caching.save_preferences!(:gmail, 10, 168, actor: @owner)
    Mail.mail_page!(w.id, a.id, actor: @owner)
    entry = cached_entry(a)
    fetched_at = DateTime.add(DateTime.utc_now(), -300)
    store_entry(a, entry, fetched_at)
    calls = Monolith.TestMail.calls()

    assert %{cached: true, stale: false, refresh_seconds: 600, fetched_at: ^fetched_at} =
             Mail.mail_page!(w.id, a.id, actor: @owner)

    assert Monolith.TestMail.calls() == calls
    Monolith.TestMail.response({:error, :offline})

    assert %{stale: true, error: :unavailable, fetched_at: ^fetched_at} =
             Mail.mail_page!(w.id, a.id, %{force: true}, actor: @owner)

    calls = Monolith.TestMail.calls()

    assert %{cached: true, stale: true, error: :unavailable} =
             Mail.mail_page!(w.id, a.id, actor: @owner)

    assert Monolith.TestMail.calls() == calls

    Monolith.TestMail.response(:ok)

    assert %{cached: false, stale: false, error: nil} =
             Mail.mail_page!(w.id, a.id, %{force: true}, actor: @owner)

    current = Mail.get_account!(a.id, actor: @owner)
    assert DateTime.diff(current.next_poll_at, current.last_success_at) == 600
  end

  test "shortening then lengthening retention never revives an untouched account cache", %{
    a: a,
    b: b
  } do
    Mail.account_page!(a.id, actor: @owner)
    Mail.account_page!(b.id, actor: @owner)
    old = DateTime.add(DateTime.utc_now(), -7200)
    store_entry(a, cached_entry(a), old)

    Monolith.Caching.save_preferences!(:gmail, 10, 1, actor: @owner)
    assert cached_entry(a).fetched_at == old
    Monolith.Caching.save_preferences!(:gmail, 10, 168, actor: @owner)
    assert cached_entry(a).fetched_at == old
    Monolith.TestMail.response({:error, :offline})

    assert %{data: nil, error: :unavailable} = Mail.account_page!(a.id, actor: @owner)
    assert cached_entry(a) == nil
    calls = Monolith.TestMail.calls()
    assert %{data: data, cached: true, stale: false} = Mail.account_page!(b.id, actor: @owner)
    assert data
    assert Monolith.TestMail.calls() == calls
    assert Mail.get_account!(b.id, actor: @owner).last_error == nil
  end

  test "retention filters paired unread values on summary and scrubs them on normal cleanup", %{
    a: a,
    b: b
  } do
    old = DateTime.add(DateTime.utc_now(), -7200)

    for account <- [a, b] do
      Mail.update_account!(
        account,
        %{
          expected_generation: account.generation,
          inbox_unread_count: 17,
          inbox_unread_recent_count: 4,
          inbox_unread_at: if(account.id == a.id, do: old, else: DateTime.utc_now()),
          inbox_unread_error: :provider
        },
        actor: @owner
      )
    end

    Monolith.Caching.save_preferences!(:gmail, 10, 1, actor: @owner)
    summary = Mail.home_summary!(actor: @owner)
    expired = Enum.find(summary.accounts, &(&1.id == a.id))
    fresh = Enum.find(summary.accounts, &(&1.id == b.id))
    assert expired.inbox_unread_count == nil
    assert expired.inbox_unread_recent_count == nil
    assert expired.inbox_unread_at == old
    assert expired.inbox_unread_error == :provider
    assert expired.refresh_seconds == 600
    assert fresh.inbox_unread_count == 17
    assert fresh.inbox_unread_recent_count == 4
    assert Mail.get_account!(a.id, actor: @owner).inbox_unread_count == 17

    Monolith.Caching.save_preferences!(:gmail, 10, 168, actor: @owner)
    Operations.prune(a.id, @owner)
    expired = Mail.get_account!(a.id, actor: @owner)
    assert expired.inbox_unread_count == nil
    assert expired.inbox_unread_recent_count == nil
    assert expired.inbox_unread_at == old
    assert expired.inbox_unread_error == :provider
    assert Mail.get_account!(b.id, actor: @owner).inbox_unread_count == 17
  end

  test "normal poll evaluation applies changed refresh to persisted success deadlines", %{a: a} do
    now = DateTime.utc_now()

    account =
      Mail.update_account!(
        a,
        %{
          expected_generation: a.generation,
          last_success_at: DateTime.add(now, -300),
          next_poll_at: DateTime.add(now, -120)
        },
        actor: @owner
      )

    Monolith.Caching.save_preferences!(:gmail, 10, 168, actor: @owner)
    refute PollWorker.due?(account, Monolith.Caching.policy!(:gmail))
    calls = Monolith.TestMail.calls()
    job = %Oban.Job{args: %{"account_id" => a.id, "generation" => a.generation}, attempt: 1}
    assert :ok = PollWorker.perform(job)
    assert Monolith.TestMail.calls() == calls

    Monolith.Caching.save_preferences!(:gmail, 3, 168, actor: @owner)
    assert PollWorker.due?(account, Monolith.Caching.policy!(:gmail))
    assert :ok = PollWorker.perform(job)
    assert Monolith.TestMail.calls() != calls
    current = Mail.get_account!(a.id, actor: @owner)
    assert DateTime.diff(current.next_poll_at, current.last_success_at) == 180

    limited = %{current | last_error: :rate_limited, next_poll_at: DateTime.add(now, 300)}
    refute PollWorker.due?(limited, Monolith.Caching.policy!(:gmail))
  end

  test "minute sweeps use current refresh without contacting Gmail", %{a: a, b: b} do
    now = DateTime.utc_now()

    for {account, age} <- [{a, 300}, {b, 0}] do
      Mail.update_account!(
        account,
        %{
          expected_generation: account.generation,
          last_success_at: DateTime.add(now, -age),
          next_poll_at: DateTime.add(now, 180 - age)
        },
        actor: @owner
      )
    end

    Repo.delete_all(Oban.Job)
    calls = Monolith.TestMail.calls()
    Monolith.Caching.save_preferences!(:gmail, 10, 168, actor: @owner)
    assert :ok = SweepWorker.perform(%Oban.Job{})
    assert all_enqueued(worker: PollWorker) == []

    Monolith.Caching.save_preferences!(:gmail, 3, 168, actor: @owner)
    assert :ok = SweepWorker.perform(%Oban.Job{})

    assert [%Oban.Job{args: %{"account_id" => id, "generation" => generation}}] =
             all_enqueued(worker: PollWorker)

    assert id == a.id
    assert generation == a.generation
    assert Monolith.TestMail.calls() == calls
  end

  test "interrupted vault cleanup remains durably visible and retryable", %{a: a} do
    Application.put_env(:monolith, :gmail_vault, Monolith.TestMailDeleteFailure)

    assert {:ok,
            %{
              operation_id: operation_id,
              state: :pending,
              local_removed: true,
              credentials: :pending,
              credentials_removed: false,
              remote: :pending,
              revoked: false
            }} = Mail.disconnect(a.id, actor: @owner)

    assert :ok = perform_job(DisconnectWorker, %{"operation_id" => operation_id})

    assert {:ok,
            %{
              operation_id: ^operation_id,
              state: :complete,
              local_removed: true,
              credentials: :failed,
              credentials_removed: false,
              remote: :revoked,
              revoked: true
            }} = Mail.disconnect_status(a.id, actor: @owner)

    assert Enum.count(Monolith.TestMail.calls(), &match?({:revoke, "token-a"}, &1)) == 1

    assert %{status: :disconnected, last_error: :keychain} =
             Mail.get_account!(a.id, actor: @owner)

    assert {:ok, "token-a"} = Monolith.TestMailVault.get(a.credential_slot)
    Application.put_env(:monolith, :gmail_vault, Monolith.TestMailVault)

    assert {:ok,
            %{
              operation_id: ^operation_id,
              state: :pending,
              local_removed: true,
              credentials: :failed,
              credentials_removed: false,
              remote: :revoked,
              revoked: true
            }} = Mail.disconnect(a.id, actor: @owner)

    assert :ok = perform_job(DisconnectWorker, %{"operation_id" => operation_id})

    assert {:ok,
            %{
              operation_id: ^operation_id,
              state: :complete,
              local_removed: true,
              credentials: :removed,
              credentials_removed: true,
              remote: :revoked,
              revoked: true
            }} = Mail.disconnect_status(a.id, actor: @owner)

    assert Enum.count(Monolith.TestMail.calls(), &match?({:revoke, "token-a"}, &1)) == 1
    assert Mail.get_account!(a.id, actor: @owner).last_error == nil
    assert {:error, :not_found} = Monolith.TestMailVault.get(a.credential_slot)
  end

  test "disconnect fences a thread response already in flight", %{workspace: w, a: a} do
    Monolith.TestMail.response({:wait_thread, self()})

    task =
      Task.async(fn ->
        receive do
          :go -> Mail.thread(w.id, a.id, "same-id", actor: @owner)
        end
      end)

    Sandbox.allow(Monolith.Repo, self(), task.pid)
    send(task.pid, :go)
    assert_receive {:thread_waiting, provider}, 2000

    assert {:ok,
            %{
              operation_id: operation_id,
              state: :pending,
              local_removed: true,
              credentials: :pending,
              credentials_removed: false,
              remote: :pending,
              revoked: false
            }} = Mail.disconnect(a.id, actor: @owner)

    send(provider, :continue)
    assert {:ok, %{data: nil, error: :unavailable}} = Task.await(task)

    assert [] ==
             CacheEntry
             |> Ash.Query.for_read(:read, %{account_id: a.id}, actor: @owner)
             |> Ash.read!()

    assert :ok = perform_job(DisconnectWorker, %{"operation_id" => operation_id})

    assert {:ok,
            %{
              operation_id: ^operation_id,
              state: :complete,
              local_removed: true,
              credentials: :removed,
              credentials_removed: true,
              remote: :revoked,
              revoked: true
            }} = Mail.disconnect_status(a.id, actor: @owner)
  end

  test "stale account status updates cannot undo a new connection generation", %{
    a: a,
    workspace: w
  } do
    {:ok, current} = Grant.consent(w.id, a, "new-credential")

    assert {:error, _} =
             Mail.update_account(a, %{expected_generation: a.generation, status: :reconnect},
               actor: @owner
             )

    assert Mail.get_account!(a.id, actor: @owner).generation == current.generation
    assert Mail.get_account!(a.id, actor: @owner).status == :ready
  end

  test "retention bounds are per account and evict oldest entries", %{a: a, b: b} do
    for i <- 1..122 do
      CacheEntry
      |> Ash.Changeset.for_create(
        :store,
        %{
          account_id: a.id,
          key: "entry-#{i}",
          generation: a.generation,
          payload: %{"fixture" => i},
          bytes: 4,
          fetched_at: DateTime.add(DateTime.utc_now(), i - 123),
          expires_at: DateTime.add(DateTime.utc_now(), 60)
        },
        actor: @owner
      )
      |> Ash.create!()
    end

    CacheEntry
    |> Ash.Changeset.for_create(
      :store,
      %{
        account_id: b.id,
        key: "other",
        generation: b.generation,
        payload: %{},
        bytes: 2,
        fetched_at: DateTime.utc_now(),
        expires_at: DateTime.add(DateTime.utc_now(), 60)
      },
      actor: @owner
    )
    |> Ash.create!()

    Operations.prune(a.id, @owner)

    entries =
      CacheEntry |> Ash.Query.for_read(:read, %{account_id: a.id}, actor: @owner) |> Ash.read!()

    assert length(entries) == 120
    refute Enum.any?(entries, &(&1.key in ["entry-1", "entry-2"]))

    assert [_] =
             CacheEntry
             |> Ash.Query.for_read(:read, %{account_id: b.id}, actor: @owner)
             |> Ash.read!()
  end

  test "mail SQL reads and writes emit no payload-bearing query telemetry or logs", %{
    workspace: w,
    a: a
  } do
    pid = self()
    handler = "mail-sql-privacy-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:monolith, :repo, :query],
      fn _, _, metadata, _ -> send(pid, {:sql_payload, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    previous_level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: previous_level) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{data: data} = Mail.thread!(w.id, a.id, "same-id", actor: @owner)
        assert data
        assert %{cached: true} = Mail.thread!(w.id, a.id, "same-id", actor: @owner)
      end)

    refute log =~ "synthetic"
    refute log =~ "token-a"
    refute_receive {:sql_payload, _}
  end

  test "owner account reads work with no memberships without weakening workspace reads", %{
    workspace: w,
    a: a,
    b: b
  } do
    for account <- [a, b] do
      member = Mail.find_membership!(w.id, account.id, actor: @owner)
      Mail.unlink!(w.id, account.id, member.id, actor: @owner)
    end

    assert %{error: :unavailable} = Mail.mail_page!(w.id, a.id, actor: @owner)
    assert %{error: :unavailable} = Mail.thread!(w.id, a.id, "same-id", actor: @owner)
    assert Monolith.TestMail.calls() == []

    assert %{error: nil, data: page} = Mail.account_page!(a.id, actor: @owner)
    assert hd(page["threads"])["subject"] == "access:token-a"

    assert %{error: nil, data: search} =
             Mail.account_page!(a.id, %{query: "in:sent", page_token: "second"}, actor: @owner)

    assert search["next_page_token"] == nil
    assert {:page, "access:token-a", "in:sent", "second"} in Monolith.TestMail.calls()
    assert %{error: nil, data: first} = Mail.account_thread!(a.id, "same-id", actor: @owner)
    assert %{error: nil, data: second} = Mail.account_thread!(b.id, "same-id", actor: @owner)
    assert hd(first["messages"])["subject"] == "access:token-a"
    assert hd(second["messages"])["subject"] == "access:token-b"

    assert %{cached: true, data: ^first} =
             Mail.account_thread!(a.id, "same-id", actor: @owner)
  end

  test "attachment bytes require account-scoped thread metadata and stay out of the mail cache",
       %{
         a: a,
         b: b
       } do
    assert %{error: nil} = Mail.account_thread!(a.id, "same-id", actor: @owner)

    assert %{bytes: "synthetic file", filename: "note.txt", size: 14} =
             Mail.attachment!(a.id, "same-id", "message", "part-a", actor: @owner)

    assert {:attachment, "access:token-a", "message", "part-a"} in Monolith.TestMail.calls()

    assert %{error: :unavailable} =
             Mail.attachment!(b.id, "same-id", "message", "part-a", actor: @owner)

    # Both accounts reuse provider thread, message and attachment IDs; B must use B's token.
    assert %{error: nil} = Mail.account_thread!(b.id, "same-id", actor: @owner)

    assert %{bytes: "synthetic file"} =
             Mail.attachment!(b.id, "same-id", "message", "part-a", actor: @owner)

    assert {:attachment, "access:token-b", "message", "part-a"} in Monolith.TestMail.calls()

    assert %{error: :unavailable} =
             Mail.attachment!(a.id, "same-id", "message", "message", actor: @owner)

    cached =
      CacheEntry
      |> Ash.Query.for_read(:read, %{account_id: a.id}, actor: @owner)
      |> Ash.Query.filter(key == "thread:same-id")
      |> Ash.read_one!()

    refute inspect(cached.payload) =~ "synthetic file"
  end

  test "attachment bytes are discarded when the account reconnects during provider fetch", %{
    a: a,
    workspace: w
  } do
    assert %{error: nil} = Mail.account_thread!(a.id, "same-id", actor: @owner)
    Monolith.TestMail.response({:wait_attachment, self()})

    task =
      Task.async(fn ->
        receive do
          :go -> Mail.attachment(a.id, "same-id", "message", "part-a", actor: @owner)
        end
      end)

    Sandbox.allow(Monolith.Repo, self(), task.pid)
    send(task.pid, :go)
    assert_receive {:attachment_waiting, provider}, 2000

    {:ok, connected} = Grant.consent(w.id, a, "new-credential")

    send(provider, :continue)
    assert {:ok, %{error: :unavailable, data: nil}} = Task.await(task)
    assert Mail.get_account!(a.id, actor: @owner).generation == connected.generation
  end

  test "direct account reads require the owner, never a service or anonymous actor", %{a: a} do
    for actor <- [nil, %{role: :mail_service, account_id: a.id}] do
      assert {:error, _} = Mail.account_page(a.id, actor: actor)
      assert {:error, _} = Mail.account_thread(a.id, "same-id", actor: actor)
    end

    assert Monolith.TestMail.calls() == []
  end

  test "direct account reads reject reconnect and disconnected identities before provider work",
       %{
         a: a,
         b: b
       } do
    for {account, status, error} <- [
          {a, :reconnect, :reconnect},
          {b, :disconnected, :unavailable}
        ] do
      Mail.update_account!(account, %{expected_generation: account.generation, status: status},
        actor: @owner
      )

      assert %{error: ^error, data: nil} = Mail.account_page!(account.id, actor: @owner)

      assert %{error: ^error, data: nil} =
               Mail.account_thread!(account.id, "same-id", actor: @owner)
    end

    assert Monolith.TestMail.calls() == []
  end

  test "direct account thread responses are fenced across a new connection generation", %{
    a: a,
    workspace: w
  } do
    Monolith.TestMail.response({:wait_thread, self()})

    task =
      Task.async(fn ->
        receive do
          :go -> Mail.account_thread(a.id, "same-id", actor: @owner)
        end
      end)

    Sandbox.allow(Monolith.Repo, self(), task.pid)
    send(task.pid, :go)
    assert_receive {:thread_waiting, provider}, 2000

    {:ok, connected} = Grant.consent(w.id, a, "new-credential")

    send(provider, :continue)
    assert {:ok, %{error: :unavailable, data: nil}} = Task.await(task)
    assert Mail.get_account!(a.id, actor: @owner).generation == connected.generation

    assert [] ==
             CacheEntry
             |> Ash.Query.for_read(:read, %{account_id: a.id}, actor: @owner)
             |> Ash.read!()
  end

  test "direct account pages delayed at token refresh are fenced by disconnect", %{a: a} do
    Monolith.TestMail.response({:wait, self()})

    task =
      Task.async(fn ->
        receive do
          :go -> Mail.account_page(a.id, actor: @owner)
        end
      end)

    Sandbox.allow(Monolith.Repo, self(), task.pid)
    send(task.pid, :go)
    assert_receive {:provider_waiting, provider}, 2000

    assert {:ok, %{local_removed: true}} = Mail.disconnect(a.id, actor: @owner)

    send(provider, :continue)
    assert {:ok, %{error: :unavailable, data: nil}} = Task.await(task)
    refute Enum.any?(Monolith.TestMail.calls(), &match?({:page, _, _, _}, &1))
  end

  test "polling publishes only account identity and stores credential-free jobs", %{a: a} do
    Phoenix.PubSub.subscribe(Monolith.PubSub, "mail:#{a.id}")

    assert {:ok, %{data: data, error: nil}} =
             Mail.poll(a.id, a.generation, actor: %{role: :mail_service, account_id: a.id})

    assert data
    assert_receive {:mail_changed, id}
    assert id == a.id
  end

  defp cached_entry(account) do
    CacheEntry
    |> Ash.Query.for_read(:read, %{account_id: account.id}, actor: @owner)
    |> Ash.read_one!()
  end

  defp store_entry(account, entry, fetched_at) do
    CacheEntry
    |> Ash.Changeset.for_create(
      :store,
      %{
        account_id: account.id,
        key: entry.key,
        generation: account.generation,
        payload: entry.payload,
        bytes: entry.bytes,
        fetched_at: fetched_at,
        expires_at: entry.expires_at
      },
      actor: @owner
    )
    |> Ash.create!()
  end
end
