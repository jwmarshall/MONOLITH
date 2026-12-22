defmodule Monolith.GoogleTest do
  use Monolith.DataCase, async: false

  import ExUnit.CaptureLog

  alias Exqlite.Sqlite3
  alias Monolith.Calendar.State, as: CalendarState
  alias Monolith.ConnectionDiagnostics.State
  alias Monolith.Google
  alias Monolith.Google.{ClientState, DispatchGate}
  alias Monolith.Google.Credentials, as: ClientCredentials
  alias Monolith.{Mail, TestGoogleGrant, Workspaces}
  alias Monolith.Security.{CipherKey, Database, DatabaseMigration}

  @owner [actor: %{role: :local_owner}]
  @id "synthetic-shared-google-client"
  @secret "synthetic-shared-google-secret"
  @account "710dd510-61ed-4e6a-975c-78ce13f5d6e2"
  @service "MONOLITH Google OAuth"

  defmodule Keychain do
    def get(account, service) do
      send(self(), {:keychain_read, account, service})
      respond(:get, {:error, :not_found})
    end

    def put(account, value, service) do
      send(self(), {:keychain_write, account, value, service})

      case respond(:put, :ok) do
        :ok ->
          store(value, :ok)

        :uncertain ->
          store(value, {:error, :unavailable})

        :unchanged ->
          :ok

        :wrong_pair ->
          value
          |> Jason.decode!()
          |> Map.replace!("client_secret", "other-synthetic-secret")
          |> Jason.encode!()
          |> store(:ok)

        error ->
          error
      end
    end

    def delete(account, service) do
      send(self(), {:keychain_delete, account, service})

      case respond(:delete, :ok) do
        :ok ->
          Process.delete({__MODULE__, :get})
          :ok

        :unchanged ->
          :ok

        error ->
          error
      end
    end

    defp store(value, result) do
      Process.put({__MODULE__, :get}, {:ok, value})
      result
    end

    defp respond(operation, default) do
      case Process.get({__MODULE__, operation}, default) do
        :raise -> raise "synthetic-shared-google-secret"
        :throw -> throw("synthetic-shared-google-secret")
        :exit -> exit("synthetic-shared-google-secret")
        result -> result
      end
    end
  end

  setup do
    previous = Application.fetch_env(:monolith, :google_client_keychain)
    Application.put_env(:monolith, :google_client_keychain, Keychain)

    on_exit(fn ->
      if DispatchGate.client_recovery_pending?(), do: DispatchGate.barrier(:client, fn -> :ok end)

      case previous do
        {:ok, value} -> Application.put_env(:monolith, :google_client_keychain, value)
        :error -> Application.delete_env(:monolith, :google_client_keychain)
      end
    end)
  end

  test "status distinguishes absent, invalid, stored, locked and unavailable without values" do
    valid = Jason.encode!(%{client_id: @id, client_secret: @secret})

    for {response, expected} <- [
          {{:error, :not_found}, :not_connected},
          {{:ok, valid}, :stored},
          {{:ok, "not json"}, :invalid},
          {{:ok, "{}"}, :invalid},
          {{:ok, Jason.encode!(%{client_id: @id, client_secret: "has space"})}, :invalid},
          {{:ok, String.duplicate("x", 16_385)}, :invalid},
          {{:ok, nil}, :invalid},
          {{:ok, <<255>>}, :invalid},
          {{:error, :locked}, :locked},
          {{:error, @secret}, :unavailable},
          {nil, :unavailable}
        ] do
      Process.put({Keychain, :get}, response)
      assert ClientCredentials.status() == expected
      assert {:ok, ^expected} = Google.client_status(@owner)
    end

    Process.put({Keychain, :get}, {:error, :not_found})
    assert {:error, :invalid_configuration} = ClientCredentials.read()
    Process.put({Keychain, :get}, {:ok, valid})
    assert {:ok, %{client_id: @id, client_secret: @secret}} = ClientCredentials.read()
  end

  test "first credential save initializes an absent diagnostic slot without changing its namespace" do
    assert {:ok, nil} =
             Ash.get(State, :google,
               actor: %{role: :connection_diagnostics},
               not_found_error?: false
             )

    assert {:ok, true} = Google.save_client_credentials(@id, @secret, @owner)
    assert_received {:keychain_write, @account, json, @service}

    assert %{"client_id" => @id, "client_secret" => @secret, "epoch" => epoch} =
             Jason.decode!(json)

    assert_received {:keychain_read, @account, @service}
    assert {:ok, ^epoch} = ClientCredentials.active_epoch()

    assert Ash.get!(State, :google, actor: %{role: :connection_diagnostics}).status ==
             :unavailable
  end

  test "only the local owner can inspect status or save credentials" do
    for actor <- [
          nil,
          %{},
          %{role: "local_owner"},
          %{role: :mail_service},
          %{role: :owner_auth_service},
          %{role: :stage_designer}
        ] do
      assert {:error, %Ash.Error.Forbidden{}} = Google.client_status(actor: actor)

      assert {:error, %Ash.Error.Forbidden{}} =
               Google.save_client_credentials(@id, @secret, actor: actor)
    end

    refute_received {:keychain_read, _, _}
    refute_received {:keychain_write, _, _, _}
  end

  test "malformed or oversized pairs never reach storage or expose values" do
    log =
      capture_log(fn ->
        for value <- [
              "",
              " " <> @secret,
              @secret <> "\n",
              @secret <> <<255>>,
              String.duplicate(@secret, 400),
              String.duplicate("é", 4097)
            ] do
          for {id, secret} <- [{value, @secret}, {@id, value}] do
            assert {:error, error} = Google.save_client_credentials(id, secret, @owner)
            refute inspect(error) =~ @id
            refute inspect(error) =~ @secret
            refute Exception.message(error) =~ @secret
          end
        end
      end)

    refute log =~ @secret
    refute_received {:keychain_write, _, _, _}
  end

  test "native errors and exceptions expose no credential or diagnostic" do
    log =
      capture_log(fn ->
        for response <- [:raise, :throw, :exit, {:error, @secret}, {:error, :locked}, :unexpected] do
          Process.put({Keychain, :get}, response)
          Process.put({Keychain, :put}, response)
          assert {:ok, status} = Google.client_status(@owner)
          assert status in [:locked, :unavailable]
          assert {:error, error} = Google.save_client_credentials(@id, @secret, @owner)
          refute inspect(error) =~ @secret
          refute Exception.message(error) =~ @secret
          Process.delete({Keychain, :put})
          assert {:ok, true} = Google.save_client_credentials(@id, @secret, @owner)
        end
      end)

    refute log =~ @secret
  end

  test "a matching installing marker settles only behind the joined recovery barrier" do
    # Store completed, but the installer died before observing native success.
    Process.put({Keychain, :put}, :uncertain)
    assert {:error, _} = Google.save_client_credentials(@id, @secret, @owner)
    assert %{phase: :installing, epoch: epoch} = marker()
    assert_received {:keychain_write, @account, json, @service}

    assert %{"client_id" => @id, "client_secret" => @secret, "epoch" => ^epoch} =
             Jason.decode!(json)

    assert DispatchGate.client_recovery_pending?()

    assert ClientCredentials.status() == :invalid
    assert {:error, :invalid_configuration} = ClientCredentials.read()
    assert {:error, :invalid_configuration} = ClientCredentials.active_epoch()
    refute_received {:keychain_read, @account, @service}
    assert marker().phase == :installing
    assert DispatchGate.client_recovery_pending?()

    assert :ok = Google.reconcile_grants()
    assert %{phase: :active, epoch: ^epoch} = marker()
    refute DispatchGate.client_recovery_pending?()
    assert {:ok, ^epoch} = ClientCredentials.active_epoch()

    # Recovery can also die immediately after SQL commit and before :finish.
    assert {:error, :unavailable} =
             DispatchGate.barrier(:client, fn -> {:error, :unavailable} end)

    Process.put({Keychain, :get}, {:ok, native(Ash.UUID.generate())})
    assert {:error, _} = Google.reconcile_grants()
    assert DispatchGate.client_recovery_pending?()
    Process.put({Keychain, :get}, {:ok, json})
    assert :ok = Google.reconcile_grants()
    refute DispatchGate.client_recovery_pending?()
  end

  test "a successful native write with the right epoch but the wrong pair cannot be recovered" do
    Process.put({Keychain, :put}, :wrong_pair)
    assert {:error, _} = Google.save_client_credentials(@id, @secret, @owner)
    assert_received {:keychain_write, @account, json, @service}
    assert %{"epoch" => rejected} = Jason.decode!(json)
    assert %{phase: :installing, epoch: pending} = marker()
    assert pending != rejected
    assert {:error, :invalid_configuration} = ClientCredentials.read()
    assert {:error, :invalid_configuration} = Google.reconcile_grants()
    assert DispatchGate.client_recovery_pending?()
    assert %{phase: :installing, epoch: ^pending} = marker()
  end

  test "a failed replacement fences old accounts while retaining links and Calendar choices" do
    workspace = Workspaces.create_workspace!("Synthetic client workspace", @owner)

    account =
      TestGoogleGrant.create!(%{
        subject: "client-test",
        email: "client@example.invalid",
        write_enabled: true,
        calendar_enabled: true
      })

    link = Mail.attach_account!(%{account_id: account.id, workspace_id: workspace.id}, @owner)
    original = seed_calendar(account)
    legacy = Jason.encode!(%{client_id: @id, client_secret: @secret})
    Process.put({Keychain, :get}, {:ok, legacy})
    Process.put({Keychain, :put}, :unchanged)

    assert {:error, _} = Google.save_client_credentials(@id, @secret, @owner)
    assert %{phase: :installing, epoch: epoch} = marker()
    suspended = Mail.get_account!(account.id, @owner)
    assert suspended.generation == epoch
    assert suspended.generation != account.generation
    assert suspended.grant_version != account.grant_version
    assert suspended.client_epoch == account.client_epoch
    assert suspended.status == :reconnect
    refute suspended.write_enabled
    refute suspended.calendar_enabled
    assert Mail.get_membership!(link.id, @owner).id == link.id
    retained = calendar(account.id)
    assert retained.generation == epoch
    assert retained.revision != original.revision
    assert retained.explicit_selection
    assert retained.selected_ids == original.selected_ids
    assert retained.cooldown_until == original.cooldown_until
    assert retained.local_date == original.local_date
    assert retained.calendars == [] and retained.events == []
    refute retained.fetched_at
    refute retained.loading

    for response <- [{:error, :not_found}, {:ok, legacy}, {:ok, native(account.client_epoch)}] do
      Process.put({Keychain, :get}, response)
      assert {:error, _} = Google.reconcile_grants()
      assert %{phase: :installing, epoch: ^epoch} = marker()
      assert DispatchGate.client_recovery_pending?()
    end

    Process.delete({Keychain, :put})
    assert {:ok, true} = Google.save_client_credentials(@id, @secret, @owner)
    assert %{phase: :active, epoch: active} = marker()
    refute active in [epoch, account.client_epoch]
    refute DispatchGate.client_recovery_pending?()

    for response <- [{:error, :not_found}, {:ok, legacy}, {:ok, native(epoch)}] do
      Process.put({Keychain, :get}, response)
      assert ClientCredentials.status() == :invalid
      assert {:error, :invalid_configuration} = ClientCredentials.active_epoch()
    end
  end

  test "removal requires confirmed native absence and never adopts a reappearing singleton" do
    assert {:ok, true} = Google.save_client_credentials(@id, @secret, @owner)
    assert_received {:keychain_write, @account, old, @service}
    Process.put({Keychain, :delete}, :unchanged)
    assert {:error, :invalid_configuration} = ClientCredentials.delete()
    assert %{phase: :removing, epoch: epoch} = marker()
    assert DispatchGate.client_recovery_pending?()

    for response <- [{:error, :locked}, {:error, :unavailable}, {:ok, old}, {:ok, "bad"}] do
      Process.put({Keychain, :get}, response)
      assert {:error, _} = Google.reconcile_grants()
      assert %{phase: :removing, epoch: ^epoch} = marker()
      assert {:error, :invalid_configuration} = ClientCredentials.read()
      assert DispatchGate.client_recovery_pending?()
    end

    Process.put({Keychain, :get}, {:error, :not_found})
    assert :ok = Google.reconcile_grants()
    assert %{phase: :absent, epoch: ^epoch} = marker()
    refute DispatchGate.client_recovery_pending?()
    Process.put({Keychain, :get}, {:ok, old})
    assert ClientCredentials.status() == :not_connected
    assert {:error, :invalid_configuration} = ClientCredentials.read()
  end

  @tag :tmp_dir
  test "stopped import requires absent client schema or one valid legacy marker", %{tmp_dir: dir} do
    path = Path.join(dir, "synthetic-backup.db")
    key = String.duplicate("cd", 32)
    epoch = Ash.UUID.generate()
    {:ok, db} = Sqlite3.open(path)

    try do
      assert :ok =
               Sqlite3.execute(
                 db,
                 "PRAGMA key = #{CipherKey.new!(key)}; CREATE TABLE fixture(id INTEGER)"
               )

      assert :ok = DatabaseMigration.authorize_legacy_import(path, key)
      assert {:error, _} = DatabaseMigration.authorize_legacy_import(path, nil)

      assert :ok =
               Sqlite3.execute(db, "CREATE VIEW google_client_states AS SELECT id FROM fixture")

      assert {:error, _} = DatabaseMigration.authorize_legacy_import(path, key)
      assert :ok = Sqlite3.execute(db, "DROP VIEW google_client_states")

      assert :ok =
               Sqlite3.execute(
                 db,
                 "CREATE TABLE google_client_states(id INTEGER, phase TEXT, epoch TEXT)"
               )

      assert {:error, _} = DatabaseMigration.authorize_legacy_import(path, key)

      assert {:ok, []} =
               Database.rows(db, "INSERT INTO google_client_states VALUES (1,'legacy',?)", [epoch])

      assert :ok = DatabaseMigration.authorize_legacy_import(path, key)

      for phase <- ["active", "absent", "installing", "removing", "unexpected"] do
        assert {:ok, []} = Database.rows(db, "UPDATE google_client_states SET phase=?", [phase])
        assert {:error, _} = DatabaseMigration.authorize_legacy_import(path, key)
      end

      assert :ok =
               Sqlite3.execute(db, "UPDATE google_client_states SET phase='legacy', epoch='bad'")

      assert {:error, _} = DatabaseMigration.authorize_legacy_import(path, key)

      assert {:error, _} =
               DatabaseMigration.authorize_legacy_import(path, String.duplicate("ab", 32))
    after
      Sqlite3.close(db)
    end
  end

  defp marker, do: Ash.get!(ClientState, 1, actor: %{role: :google_authority})
  defp native(epoch), do: Jason.encode!(%{client_id: @id, client_secret: @secret, epoch: epoch})

  defp seed_calendar(account) do
    now = DateTime.utc_now()

    attrs = %{
      account_id: account.id,
      generation: account.generation,
      revision: Ash.UUID.generate(),
      explicit_selection: true,
      selected_ids: ["synthetic-calendar"],
      calendars: [%{id: "synthetic-calendar"}],
      events: [%{id: "synthetic-event"}],
      timezone: "UTC",
      local_date: DateTime.to_date(now),
      context_at: now,
      from_at: now,
      to_at: DateTime.add(now, 86_400),
      next_poll_at: now,
      cooldown_until: DateTime.add(now, 900),
      fetched_at: now,
      loading: true
    }

    CalendarState |> Ash.Changeset.for_create(:store, attrs, @owner) |> Ash.create!()
  end

  defp calendar(id) do
    CalendarState |> Ash.Query.for_read(:read, %{account_id: id}, @owner) |> Ash.read_one!()
  end
end
