defmodule Monolith.GoogleDispatchGateTest do
  use Monolith.DataCase, async: false

  alias Monolith.{Google, Mail, Owner, TestGoogleGrant, TestGoogleWire}
  alias Monolith.Google.DispatchGate
  alias Monolith.Mail.WriteRecovery
  @owner %{role: :local_owner}

  setup do
    TestGoogleWire.install()
    assert {:ok, _} = Owner.Actions.configure_or_authenticate("synthetic owner password")
    digest = Owner.Actions.digest("synthetic wire session")

    Owner.issue_session!(digest, DateTime.add(DateTime.utc_now(), 600),
      actor: %{role: :owner_auth_service}
    )

    {account, scope} = TestGoogleWire.linked(digest)
    %{account: account, scope: scope}
  end

  for phase <- [:before, :during], boundary <- [:detach, :disconnect, :client] do
    @phase phase
    @boundary boundary
    test "#{boundary} joins the registered socket #{phase} the terminal media PUT", c do
      wire = TestGoogleWire.pending_send(c.scope, @phase)
      retire(@boundary, c)
      TestGoogleWire.assert_joined(wire)
      assert {:error, _} = Google.read(c.account, :grant_health, Map.merge(@owner, c.scope))
      assert :ok = WriteRecovery.sweep()
      assert %{state: :unknown} = Monolith.TestMailWrite.attempt(wire.attempt_id)
      refute_receive {:terminal_put, _}
    end
  end

  test "revocation before the first mutation leaves a durable not-attempted outcome", c do
    wire = TestGoogleWire.pending_send(c.scope, :before_claim)
    assert %{state: :preparing, claimed_at: nil} = Monolith.TestMailWrite.attempt(wire.attempt_id)
    retire(:detach, c)
    TestGoogleWire.assert_joined(wire)
    assert :ok = WriteRecovery.sweep()

    assert %{state: :stopped, reason: :not_attempted, claimed_at: nil} =
             Monolith.TestMailWrite.attempt(wire.attempt_id)

    refute_receive {:terminal_put, _}
  end

  test "worker death closes the independently owned socket and cannot cause a replay", c do
    wire = TestGoogleWire.pending_send(c.scope, :during)
    ref = Process.monitor(wire.owner)
    Process.unlink(wire.task.pid)
    Process.exit(wire.task.pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}, 2_000
    assert {:error, :closed} = :gen_tcp.recv(wire.socket, 0, 1_000)
    assert {:error, :timeout} = :gen_tcp.accept(wire.listener, 50)
    :gen_tcp.close(wire.socket)
    :gen_tcp.close(wire.listener)
  end

  test "unconfirmed local retirement keeps the scope closed until successful repair", c do
    key = {:membership, c.scope.membership_id}
    assert {:error, :unavailable} = DispatchGate.barrier(key, fn -> {:error, :unavailable} end)
    assert {:error, _} = Google.read(c.account, :grant_health, Map.merge(@owner, c.scope))
    assert {:ok, :accessible} = Google.read(c.account, :grant_health, @owner)
    assert :ok = DispatchGate.barrier(key, fn -> :ok end)
    assert {:ok, :accessible} = Google.read(c.account, :grant_health, Map.merge(@owner, c.scope))
  end

  defp retire(:detach, %{scope: scope, account: account}) do
    other = Monolith.Workspaces.create_workspace!("Other membership", actor: @owner)
    peer = Mail.attach_account!(%{workspace_id: other.id, account_id: account.id}, actor: @owner)

    assert {:ok, true} =
             Mail.unlink(scope.workspace_id, account.id, scope.membership_id, actor: @owner)

    new =
      Mail.attach_account!(%{workspace_id: scope.workspace_id, account_id: account.id},
        actor: @owner
      )

    refute new.id == scope.membership_id

    assert {:ok, :accessible} =
             Google.read(account, :grant_health, %{
               role: :local_owner,
               workspace_id: other.id,
               membership_id: peer.id,
               session_digest: scope.session_digest
             })
  end

  defp retire(:disconnect, %{account: a}),
    do: assert({:ok, _} = Mail.disconnect(a.id, actor: @owner))

  defp retire(:client, %{account: old, scope: scope}) do
    assert {:ok, true} =
             Google.save_client_credentials("replacement-client", "replacement-secret",
               actor: @owner
             )

    TestGoogleWire.env(:gmail_writes_enabled, false)
    suspended = Mail.get_account!(old.id, actor: @owner)
    refute suspended.generation == old.generation

    assert {:ok, renewed} =
             TestGoogleGrant.consent(scope.workspace_id, suspended, "replacement-refresh")

    refute renewed.client_epoch == old.client_epoch
    assert {:ok, :accessible} = Google.read(renewed, :grant_health, @owner)
  end
end
