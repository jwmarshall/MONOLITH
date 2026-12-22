defmodule Monolith.MailCompensationTest.Vault do
  @moduledoc false

  def start do
    Agent.start_link(fn -> %{tokens: %{}, calls: [], failure: nil} end, name: __MODULE__)
  end

  def failure(mode), do: Agent.update(__MODULE__, &Map.put(&1, :failure, mode))
  def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))

  def get(id) do
    Agent.get(__MODULE__, fn state ->
      case Map.fetch(state.tokens, id) do
        {:ok, token} -> {:ok, token}
        :error -> {:error, :not_found}
      end
    end)
  end

  def put(id, token) do
    Agent.get_and_update(__MODULE__, fn state ->
      state = %{state | calls: [{:put, id, token} | state.calls]}

      {:ok, %{state | tokens: Map.put(state.tokens, id, token)}}
    end)
  end

  def delete(id) do
    result =
      Agent.get_and_update(__MODULE__, fn state ->
        state = %{state | calls: [{:delete, id} | state.calls]}

        case state.failure do
          :cleanup ->
            {{:error, :locked}, state}

          {:after_delete, observer} ->
            {{:deleted, observer}, %{state | tokens: Map.delete(state.tokens, id)}}

          _ ->
            {:ok, %{state | tokens: Map.delete(state.tokens, id)}}
        end
      end)

    case result do
      {:deleted, observer} ->
        send(observer, {:deleted, id, self()})

        receive do
          :continue -> :ok
        end

      other ->
        other
    end
  end
end

defmodule Monolith.MailCompensationTest do
  use Monolith.DataCase, async: false
  use Oban.Testing, repo: Monolith.Repo, engine: Oban.Engines.Lite

  alias Ecto.Adapters.SQL
  alias Monolith.Google
  alias Monolith.Google.GrantSwitch
  alias Monolith.Mail
  alias Monolith.Mail.PollWorker
  alias Monolith.MailCompensationTest.Vault
  alias Monolith.TestGoogleGrant, as: Grant

  @owner %{role: :local_owner}
  @issuer %{role: :google_authority}

  setup do
    {:ok, _} = Vault.start()
    {:ok, _} = Monolith.TestMail.start()
    previous = Keyword.take(Application.get_all_env(:monolith), [:gmail_provider, :gmail_vault])
    Application.put_env(:monolith, :gmail_provider, Monolith.TestGoogle)
    Application.put_env(:monolith, :gmail_vault, Vault)

    on_exit(fn ->
      for key <- [:gmail_provider, :gmail_vault] do
        case Keyword.fetch(previous, key) do
          {:ok, value} -> Application.put_env(:monolith, key, value)
          :error -> Application.delete_env(:monolith, key)
        end
      end
    end)

    workspace = Monolith.Workspaces.create_workspace!("Compensation fixture", actor: @owner)
    other = Monolith.Workspaces.create_workspace!("Shared compensation fixture", actor: @owner)

    {:ok, account} =
      Grant.accept(
        workspace.id,
        %{subject: "compensation-subject", email: "compensation@example.invalid"},
        "synthetic-prior"
      )

    assert {:ok, true} = Mail.link(other.id, account.id, actor: @owner)
    Phoenix.PubSub.subscribe(Monolith.PubSub, "mail:#{account.id}")

    %{
      workspace: workspace,
      other: other,
      account: Mail.get_account!(account.id, actor: @owner),
      jobs: all_enqueued(worker: PollWorker)
    }
  end

  test "a reserved or distinct staged credential is discarded without restoring bytes", c do
    for phase <- [:reserved, :staged_distinct] do
      row = reserve(c.account, phase, %{requested_write: true})
      assert :ok = Vault.put(row.candidate_slot, "unpublished")
      assert :ok = Google.reconcile_grants()
      assert {:error, :not_found} = Vault.get(row.candidate_slot)
      assert {:ok, "synthetic-prior"} = Vault.get(c.account.credential_slot)
      assert_unchanged(c)
    end
  end

  test "delayed transitions and cleanup cannot consume a new reservation at the same phase", c do
    old = reserve(c.account, :reserved, %{})
    assert :ok = Google.reconcile_grants()
    current = reserve(c.account, :reserved, %{})
    fence = %{expected_phase: :reserved, expected_candidate: old.candidate_slot}

    assert {:error, _} =
             old
             |> Ash.Changeset.for_update(:advance, Map.put(fence, :phase, :exposed),
               actor: @issuer
             )
             |> Ash.update()

    assert {:error, _} =
             old |> Ash.Changeset.for_destroy(:finish, fence, actor: @issuer) |> Ash.destroy()

    assert Ash.get!(GrantSwitch, c.account.id, actor: @issuer).candidate_slot ==
             current.candidate_slot
  end

  for phase <- [:exposed, :exchanging] do
    test "#{phase} without a verified stage requires same-sub reconnection", c do
      s = reserve(c.account, unquote(phase), %{})
      assert :ok = Vault.put(s.candidate_slot, "unverified")
      assert :ok = Google.reconcile_grants()
      a = Mail.get_account!(c.account.id, actor: @owner)
      assert a.status == :reconnect and not a.write_enabled and not a.calendar_enabled
      refute a.generation == c.account.generation
      assert {:ok, "synthetic-prior"} = Vault.get(a.credential_slot)
      assert {:error, :not_found} = Vault.get(s.candidate_slot)
      assert {:error, :unavailable} = Google.read(a, :grant_health, @owner)
      assert Monolith.TestMail.calls() == []
    end
  end

  test "verified active rotation rolls forward without the abandoned upgrade", c do
    s =
      reserve(c.account, :staged_active, %{
        rotated: true,
        surviving_read: true,
        requested_write: true
      })

    assert :ok = Vault.put(s.candidate_slot, "rotated")
    unrelated = Ash.UUID.generate()
    assert :ok = Vault.put(unrelated, "unrelated")
    assert :ok = Google.reconcile_grants()
    a = Mail.get_account!(c.account.id, actor: @owner)
    refute a.write_enabled
    assert a.generation == c.account.generation and a.grant_version == c.account.grant_version
    assert a.credential_version == c.account.credential_version + 1
    assert a.credential_slot == s.candidate_slot
    assert {:ok, "rotated"} = Vault.get(a.credential_slot)
    assert {:error, :not_found} = Vault.get(c.account.credential_slot)
    assert {:ok, "unrelated"} = Vault.get(unrelated)
    assert Monolith.TestMail.calls() == []
  end

  test "retired-slot cleanup is bounded, retryable and accepts already removed items", c do
    retired = Ash.UUID.generate()
    s = reserve(c.account, :published, %{retired_slot: retired})
    Vault.failure(:cleanup)
    assert {:error, :unavailable} = Google.reconcile_grants()
    assert Ash.get!(GrantSwitch, c.account.id, actor: @issuer).candidate_slot == s.candidate_slot
    assert {:ok, "synthetic-prior"} = Vault.get(c.account.credential_slot)
    Vault.failure(nil)
    assert :ok = Google.reconcile_grants()

    assert {:ok, nil} =
             Ash.get(GrantSwitch, c.account.id, actor: @issuer, not_found_error?: false)

    assert :ok = Google.reconcile_grants()
    assert_unchanged(c)
  end

  test "death after native deletion cannot strand a sealed account or erase its selected credential",
       c do
    retired = Ash.UUID.generate()
    :ok = Vault.put(retired, "synthetic-retired")
    reserve(c.account, :published, %{retired_slot: retired})
    Vault.failure({:after_delete, self()})
    {settler, monitor} = spawn_monitor(fn -> Google.reconcile_grants() end)
    assert_receive {:deleted, ^retired, ^settler}, 2_000
    Process.exit(settler, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^settler, :killed}

    assert {:error, :not_found} = Vault.get(retired)
    assert Ash.get!(GrantSwitch, c.account.id, actor: @issuer).phase == :published
    Vault.failure(nil)
    assert Monolith.TestMail.calls() == []
    assert {:ok, :accessible} = Google.read(c.account, :grant_health, @owner)
    assert [{:refresh, "synthetic-prior"}] = Monolith.TestMail.calls()

    assert {:ok, nil} =
             Ash.get(GrantSwitch, c.account.id, actor: @issuer, not_found_error?: false)

    assert {:ok, "synthetic-prior"} = Vault.get(c.account.credential_slot)
  end

  test "membership and grant publication roll back together on a real SQL fault", c do
    destination = Monolith.Workspaces.create_workspace!("Rejected destination", actor: @owner)

    reject_membership(fn ->
      assert {:error, _} = Grant.consent(destination.id, c.account, "unpublished")
    end)

    assert :ok = Google.reconcile_grants()
    assert [] == Mail.workspace_accounts!(destination.id, actor: @owner)
    assert {:ok, "synthetic-prior"} = Vault.get(c.account.credential_slot)
    assert_unchanged(c)
  end

  defp reserve(a, phase, observed) do
    attrs = %{
      account_id: a.id,
      subject: a.subject,
      generation: a.generation,
      client_epoch: a.client_epoch,
      old_slot: a.credential_slot,
      old_version: a.credential_version,
      candidate_slot: Ash.UUID.generate(),
      intent: :write
    }

    s = GrantSwitch |> Ash.Changeset.for_create(:reserve, attrs, actor: @issuer) |> Ash.create!()

    if phase == :reserved do
      s
    else
      s
      |> Ash.Changeset.for_update(
        :advance,
        Map.merge(
          %{expected_phase: :reserved, expected_candidate: s.candidate_slot, phase: phase},
          observed
        ),
        actor: @issuer
      )
      |> Ash.update!()
    end
  end

  defp reject_membership(fun) do
    # Synthetic infrastructure fault: RAISE(ABORT) cancels this INSERT only, not
    # the preceding successful account upsert. Connections' outer transaction
    # must roll that write back. Both valid-email cases fail if it is removed.
    SQL.query!(
      Repo,
      "CREATE TEMP TRIGGER monolith_reject_test_membership BEFORE INSERT ON workspace_gmail_accounts BEGIN SELECT RAISE(ABORT, 'synthetic membership failure'); END",
      [],
      log: false,
      telemetry_event: nil
    )

    try do
      fun.()
    after
      SQL.query!(Repo, "DROP TRIGGER IF EXISTS monolith_reject_test_membership", [],
        log: false,
        telemetry_event: nil
      )
    end
  end

  defp assert_unchanged(context) do
    assert Mail.get_account!(context.account.id, actor: @owner) == context.account
    assert [%{account_id: id}] = Mail.workspace_accounts!(context.workspace.id, actor: @owner)
    assert id == context.account.id
    assert [%{account_id: ^id}] = Mail.workspace_accounts!(context.other.id, actor: @owner)
    assert all_enqueued(worker: PollWorker) == context.jobs
    assert length(Mail.list_accounts!(actor: @owner)) == 1
    assert Monolith.TestMail.calls() == []
    refute_receive {:mail_changed, _}
  end
end
