defmodule Monolith.MailConnectionBoundariesTest.Vault do
  @moduledoc false
  use Agent

  def start_link(_),
    do:
      Agent.start_link(fn -> %{tokens: %{}, read: :normal, write: :normal, calls: []} end,
        name: __MODULE__
      )

  def mode(key, value), do: Agent.update(__MODULE__, &Map.put(&1, key, value))
  def tokens, do: Agent.get(__MODULE__, & &1.tokens)
  def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))
  def reset_calls, do: Agent.update(__MODULE__, &Map.put(&1, :calls, []))

  def get(id) do
    Agent.get_and_update(__MODULE__, fn state ->
      result =
        case state.read do
          :normal ->
            stored_token(state.tokens, id)

          result ->
            result
        end

      {result, %{state | calls: [{:get, id} | state.calls]}}
    end)
  end

  def put(id, token) do
    Agent.get_and_update(__MODULE__, fn state ->
      state = %{state | calls: [{:put, id} | state.calls]}

      case state.write do
        :normal -> {:ok, %{state | tokens: Map.put(state.tokens, id, token)}}
        result -> {result, state}
      end
    end)
  end

  def delete(id),
    do: Agent.update(__MODULE__, &%{&1 | tokens: Map.delete(&1.tokens, id)})

  defp stored_token(tokens, id) do
    case Map.fetch(tokens, id) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, :not_found}
    end
  end
end

defmodule Monolith.MailConnectionBoundariesTest.RaisingProvider do
  @moduledoc false
  def refresh(_), do: raise("synthetic private refresh credential")
end

defmodule Monolith.MailConnectionBoundariesTest do
  use Monolith.DataCase, async: false
  use Oban.Testing, repo: Monolith.Repo, engine: Oban.Engines.Lite

  alias Monolith.Google
  alias Monolith.Google.Scopes
  alias Monolith.Mail
  alias Monolith.Mail.PollWorker
  alias Monolith.MailConnectionBoundariesTest.{RaisingProvider, Vault}
  alias Monolith.TestGoogleGrant, as: Grant

  @owner %{role: :local_owner}

  setup do
    start_supervised!(Vault)
    {:ok, _} = Monolith.TestMail.start()
    keys = [:gmail_vault, :gmail_provider, :gmail_writes_enabled]
    previous = Keyword.take(Application.get_all_env(:monolith), keys)
    Application.put_env(:monolith, :gmail_vault, Vault)
    Application.put_env(:monolith, :gmail_provider, Monolith.TestGoogle)
    Application.put_env(:monolith, :gmail_writes_enabled, true)

    on_exit(fn ->
      for key <- keys do
        case Keyword.fetch(previous, key) do
          {:ok, value} -> Application.put_env(:monolith, key, value)
          :error -> Application.delete_env(:monolith, key)
        end
      end
    end)

    workspace = Monolith.Workspaces.create_workspace!("Connection boundary", actor: @owner)
    identity = %{subject: "boundary-subject", email: "boundary@example.invalid"}
    {:ok, account} = Grant.accept(workspace.id, identity, "synthetic-prior-refresh")
    account = Mail.get_account!(account.id, actor: @owner)
    Phoenix.PubSub.subscribe(Monolith.PubSub, "mail:#{account.id}")
    Vault.reset_calls()

    %{
      workspace: workspace,
      identity: identity,
      account: account,
      tokens: Vault.tokens(),
      jobs: all_enqueued(worker: PollWorker)
    }
  end

  test "an unsolicited wider code never widens ordinary local consent", c do
    scopes = Scopes.list(%{write: true, calendar: true})

    assert {:ok, a} =
             Grant.consent(c.workspace.id, c.account, "new-token", :gmail, scopes: scopes)

    refute a.write_enabled
    refute a.calendar_enabled
    assert a.credential_slot != c.account.credential_slot
    assert a.generation != c.account.generation
    assert Vault.tokens() == %{a.credential_slot => "new-token"}
  end

  test "a write upgrade requires its exact scope set, same subject and release flag", c do
    assert {:error, :forbidden} =
             Grant.consent(c.workspace.id, c.account, "new-token", :write,
               scopes: Scopes.list(%{write: false, calendar: false})
             )

    assert {:error, :wrong_account} =
             Grant.consent(c.workspace.id, c.account, "new-token", :write,
               subject: "different-subject"
             )

    assert Vault.tokens() == c.tokens
    assert current(c) == c.account
    Application.put_env(:monolith, :gmail_writes_enabled, false)

    assert {:error, :invalid_request} =
             Grant.consent(c.workspace.id, c.account, "new-token", :write)

    assert current(c) == c.account
  end

  test "each optional upgrade preserves and requires every previously enabled capability", c do
    {:ok, writable} = Grant.consent(c.workspace.id, c.account, "write-only", :write)

    assert {:error, :forbidden} =
             Grant.consent(c.workspace.id, writable, "incomplete", :calendar,
               scopes: Scopes.list(%{calendar: true, write: false})
             )

    assert current(c) == writable
    assert {:ok, both} = Grant.consent(c.workspace.id, writable, "both", :calendar)
    assert both.write_enabled and both.calendar_enabled

    partial =
      List.delete(
        Scopes.list(%{calendar: true, write: true}),
        "https://www.googleapis.com/auth/calendar.events.readonly"
      )

    assert {:error, :forbidden} =
             Grant.consent(c.workspace.id, both, "incomplete", :write, scopes: partial)

    assert current(c) == both
    assert {:ok, read} = Grant.consent(c.workspace.id, both, "read-only")
    refute read.calendar_enabled or read.write_enabled
    assert read.status == :ready
  end

  test "proof without explicit scope cannot enable writing but rotates a proven reusable token",
       c do
    proof = %{access_token: "proof", refresh_token: "replacement"}

    assert {:error, :forbidden} =
             Grant.consent(c.workspace.id, c.account, nil, :write, proof: proof)

    a = current(c)
    refute a.write_enabled
    assert a.generation == c.account.generation
    assert a.grant_version == c.account.grant_version
    assert a.credential_version == c.account.credential_version + 1
    assert Vault.tokens() == %{a.credential_slot => "replacement"}
    proof = %{access_token: "proof", scopes: Scopes.list(%{write: true, calendar: false})}
    assert {:ok, upgraded} = Grant.consent(c.workspace.id, a, nil, :write, proof: proof)
    assert upgraded.write_enabled
    assert upgraded.credential_slot == a.credential_slot
    refute upgraded.generation == a.generation
  end

  test "a rejected distinct staging write does not change the selected grant", c do
    Vault.mode(:write, {:error, :locked})
    assert {:error, :locked} = Grant.consent(c.workspace.id, c.account, "replacement")
    assert :ok = Google.reconcile_grants()
    assert Vault.tokens() == c.tokens
    assert current(c) == c.account
    assert all_enqueued(worker: PollWorker) == c.jobs
    refute_receive {:mail_changed, _}
  end

  test "stale, disconnected and nonexistent accounts cannot refresh", c do
    for a <- [
          %{c.account | generation: Ash.UUID.generate()},
          %{c.account | id: Ash.UUID.generate()}
        ] do
      assert {:error, :unavailable} = health(a)
    end

    assert {:ok, _} = Mail.disconnect(c.account.id, actor: @owner)
    assert {:error, :unavailable} = health(c.account)
    assert Vault.calls() == []
    assert Monolith.TestMail.calls() == []
  end

  test "missing selected bytes require reconnection; unreadable bytes do not", c do
    for value <- [{:error, :locked}, {:private_payload, "synthetic credential"}] do
      Vault.mode(:read, value)
      assert {:error, :keychain} = health(c.account)
      assert current(c).generation == c.account.generation
    end

    Vault.mode(:read, {:error, :not_found})
    assert {:error, :reconnect} = health(c.account)
    assert current(c).status == :reconnect
    assert Monolith.TestMail.calls() == []
  end

  for failure <- [:malformed, :exception] do
    test "#{failure} after exposure cannot leak a bearer or retry the old source", c do
      case unquote(failure) do
        :malformed -> Monolith.TestMail.response({:ok, %{access_token: nil}})
        :exception -> Application.put_env(:monolith, :gmail_provider, RaisingProvider)
      end

      assert {:error, reason} = health(c.account)
      assert reason in [:invalid_response, :unavailable]
      assert current(c).status == :reconnect
      assert {:error, :unavailable} = health(c.account)
      assert Vault.tokens() == c.tokens
    end
  end

  test "a failed active rotation cannot release the access token or restore old authority", c do
    Monolith.TestMail.response({:ok, %{access_token: "access", refresh_token: "new-refresh"}})
    Vault.mode(:write, {:error, :locked})
    assert {:error, :keychain} = health(c.account)
    assert Vault.tokens() == c.tokens
    assert current(c).status == :reconnect
    Vault.mode(:write, :normal)
    assert {:error, :unavailable} = health(c.account)
    assert length(Monolith.TestMail.calls()) == 1
  end

  test "explicit narrower grants persist before later omitted scope", c do
    {:ok, a} = Grant.consent(c.workspace.id, c.account, "writable", :write)

    Monolith.TestMail.response(
      {:ok, %{access_token: "readable", scopes: Scopes.list(%{write: false, calendar: false})}}
    )

    assert {:error, :reconnect} = health(a)
    narrowed = current(c)
    assert narrowed.status == :ready and not narrowed.write_enabled
    refute narrowed.grant_version == a.grant_version
    Monolith.TestMail.response({:ok, %{access_token: "readable"}})
    assert {:ok, :accessible} = health(narrowed)
    refute current(c).write_enabled
  end

  defp health(a), do: Google.read(a, :grant_health, @owner)
  defp current(c), do: Mail.get_account!(c.account.id, actor: @owner)
end
