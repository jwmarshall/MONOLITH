defmodule Monolith.CalendarTest.Provider do
  @behaviour Monolith.Calendar.Provider
  @impl true
  def calendars(token) do
    Monolith.TestMail.record({:calendars, token})

    case Agent.get(__MODULE__, & &1.response) do
      :ok ->
        {:ok, %{calendars: Agent.get(__MODULE__, & &1.calendars), truncated: false}}

      {:catalog_read, pid} ->
        result = {:ok, %{calendars: Agent.get(__MODULE__, & &1.calendars), truncated: false}}
        send(pid, {:catalog_received, self()})

        receive do
          :continue -> result
        end

      error ->
        error
    end
  end

  @impl true
  def events(token, id, from, to) do
    Monolith.TestMail.record({:events, token, id, from, to})

    case Agent.get(__MODULE__, & &1.events) do
      {:wait_error, pid, reason} ->
        send(pid, {:calendar_waiting, self()})

        receive do
          :continue -> {:error, reason}
        end

      {:wait, pid, events} ->
        send(pid, {:calendar_waiting, self()})

        receive do
          :continue -> {:ok, %{events: events, truncated: false}}
        end

      events ->
        {:ok, %{events: events, truncated: false}}
    end
  end
end

defmodule Monolith.CalendarTest do
  use Monolith.DataCase, async: false
  use Oban.Testing, repo: Monolith.Repo, engine: Oban.Engines.Lite
  alias Ash.Resource.Info
  alias Ecto.Adapters.SQL.Sandbox
  alias Monolith.Calendar
  alias Monolith.Calendar.{PollWorker, State, SweepWorker}
  alias Monolith.CalendarTest.Provider
  alias Monolith.Google
  alias Monolith.Google.{Access, Scopes}
  alias Monolith.Mail
  alias Monolith.Mail.PollWorker, as: MailPollWorker
  alias Monolith.TestGoogleGrant
  @owner %{role: :local_owner}

  setup do
    {:ok, _} = Monolith.TestMail.start()
    keys = [:calendar_provider, :gmail_provider, :gmail_vault, :gmail_writes_enabled]
    previous = Map.new(keys, &{&1, Application.get_env(:monolith, &1)})
    Application.put_env(:monolith, :calendar_provider, Provider)
    Application.put_env(:monolith, :gmail_provider, Monolith.TestGoogle)
    Application.put_env(:monolith, :gmail_vault, Monolith.TestMailVault)

    on_exit(fn ->
      for {key, value} <- previous do
        if is_nil(value),
          do: Application.delete_env(:monolith, key),
          else: Application.put_env(:monolith, key, value)
      end
    end)

    workspace = Monolith.Workspaces.create_workspace!("Calendar fixture", actor: @owner)

    {:ok, a} =
      TestGoogleGrant.accept(
        workspace.id,
        %{subject: "calendar-a", email: "a@example.invalid"},
        "token-a",
        :calendar
      )

    {:ok, b} =
      TestGoogleGrant.accept(
        workspace.id,
        %{subject: "calendar-b", email: "b@example.invalid"},
        "token-b",
        :calendar
      )

    date = Date.utc_today()
    from = DateTime.new!(date, ~T[00:00:00], "Etc/UTC") |> DateTime.to_iso8601()
    to = DateTime.new!(Date.add(date, 1), ~T[00:00:00], "Etc/UTC") |> DateTime.to_iso8601()

    event = %{
      id: "same",
      title: "Synthetic agenda",
      start: from,
      end: to,
      all_day: false,
      url: "https://calendar.google.com/calendar/event?eid=synthetic"
    }

    {:ok, _} =
      Agent.start_link(
        fn ->
          %{
            response: :ok,
            events: [event],
            calendars: [
              %{id: "primary", name: "Primary", selected: true},
              %{id: "shared", name: "Shared", selected: false}
            ]
          }
        end,
        name: Provider
      )

    %{
      a: a,
      b: b,
      workspace: workspace,
      from: from,
      to: to,
      date: Date.to_iso8601(date),
      event: event
    }
  end

  defp datetime(iso) do
    {:ok, time, _} = DateTime.from_iso8601(iso)
    time
  end

  defp prepare(c, account) do
    Calendar.prepare!(account.id, c.from, c.to, c.date, "UTC", actor: @owner)
  end

  defp snapshot(c, account),
    do: Calendar.snapshot!(account.id, c.from, c.to, c.date, actor: @owner)

  defp poll(account, revision),
    do: Calendar.poll!(account.id, account.generation, revision, actor: @owner)

  defp state(account),
    do:
      State
      |> Ash.Query.for_read(:read, %{account_id: account.id}, actor: @owner)
      |> Ash.read_one!()

  defp update_state(account, changes) do
    attrs =
      state(account)
      |> Map.from_struct()
      |> Map.take(Info.action(State, :store).accept)

    State
    |> Ash.Changeset.for_create(:store, Map.merge(attrs, changes), actor: @owner)
    |> Ash.create!()
  end

  test "client replacement joins catalog before events; new epoch can poll with writes off", c do
    Monolith.TestGoogleWire.install_client()
    Monolith.TestGoogleWire.env(:gmail_writes_enabled, false)
    prepared = prepare(c, c.a)
    observer = self()
    Agent.update(Provider, &%{&1 | response: {:catalog_read, observer}})
    task = Task.async(fn -> poll(c.a, prepared.revision) end)
    assert_receive {:catalog_received, owner}, 2_000

    assert {:ok, true} =
             Monolith.Google.save_client_credentials("replacement-client", "replacement-secret",
               actor: @owner
             )

    refute Process.alive?(owner)
    send(owner, :continue)
    Task.await(task)
    refute Enum.any?(Monolith.TestMail.calls(), &match?({:events, _, _, _, _}, &1))
    Agent.update(Provider, &%{&1 | response: :ok})
    suspended = Mail.get_account!(c.a.id, actor: @owner)
    assert {:ok, renewed} = TestGoogleGrant.consent(c.workspace.id, suspended, "new-epoch-token")

    assert {:ok, calendar} =
             TestGoogleGrant.consent(c.workspace.id, renewed, "new-calendar-token", :calendar)

    poll(calendar, prepare(c, calendar).revision)

    assert Enum.any?(
             Monolith.TestMail.calls(),
             &match?({:events, "access:new-calendar-token", _, _, _}, &1)
           )
  end

  test "owner-only, no HTTP during prepare/snapshot, opaque jobs and mutation returns", c do
    assert {:error, _} = Calendar.prepare(c.a.id, c.from, c.to, c.date, "UTC")
    assert {:error, _} = Calendar.snapshot(c.a.id, c.from, c.to, c.date)
    assert {:error, _} = Calendar.catalog(c.a.id)

    assert {:error, _} =
             Calendar.catalog(c.a.id, actor: %{role: :mail_service, account_id: c.a.id})

    assert {:error, _} = Calendar.sweep()
    result = prepare(c, c.a)
    assert result.loading and result.enabled and is_binary(result.revision)
    refute Map.has_key?(result, :events)
    assert Monolith.TestMail.calls() == []
    assert snapshot(c, c.a).pending

    assert_enqueued(
      worker: PollWorker,
      args: %{account_id: c.a.id, generation: c.a.generation, revision: result.revision}
    )

    assert {:error, _} = State |> Ash.Query.for_read(:read, %{account_id: c.a.id}) |> Ash.read()
  end

  test "authorized catalog is day-independent metadata and never exposes cached events", c do
    prepared = prepare(c, c.a)
    poll(c.a, prepared.revision)
    before = Monolith.TestMail.calls()
    catalog = Calendar.catalog!(c.a.id, actor: @owner)
    assert catalog.account_id == c.a.id
    assert catalog.generation == c.a.generation
    assert catalog.selection_limit == 20
    assert catalog.available? and catalog.catalog_fresh?

    assert catalog.calendars == [
             %{id: "primary", name: "Primary"},
             %{id: "shared", name: "Shared"}
           ]

    assert catalog.selected_ids == ["primary"]
    refute Map.has_key?(catalog, :events)
    refute Map.has_key?(catalog, :fetched_at)
    refute Map.has_key?(catalog, :from_at)
    assert Monolith.TestMail.calls() == before

    update_state(c.a, %{catalog_at: DateTime.add(DateTime.utc_now(), -86_401)})
    stale = Calendar.catalog!(c.a.id, actor: @owner)
    refute stale.available?
    refute stale.catalog_fresh?
    assert stale.calendars == []
    assert stale.selected_ids == []
    assert snapshot(c, c.a).events != []
  end

  test "write consent rebinds retained Calendar context and rejects old consent", c do
    Application.put_env(:monolith, :gmail_writes_enabled, true)
    prepared = prepare(c, c.a)
    poll(c.a, prepared.revision)
    Calendar.select_calendars!(c.a.id, c.a.generation, [], actor: @owner)
    deadline = DateTime.add(DateTime.utc_now(), 300)
    update_state(c.a, %{cooldown_until: deadline})
    old = state(c.a)

    assert {:ok, replacement} =
             TestGoogleGrant.consent(c.workspace.id, c.a, "replacement-token", :write)

    assert replacement.write_enabled and replacement.calendar_enabled
    assert replacement.generation != c.a.generation
    rebound = state(replacement)
    assert rebound.generation == replacement.generation
    refute rebound.revision == old.revision
    assert rebound.explicit_selection
    assert rebound.selected_ids == []
    assert rebound.cooldown_until == deadline

    assert {rebound.from_at, rebound.to_at, rebound.timezone} ==
             {old.from_at, old.to_at, old.timezone}

    assert rebound.calendars == []
    assert rebound.events == []
    assert is_nil(rebound.catalog_at) and is_nil(rebound.fetched_at)
    refute rebound.loading
    refute Access.current?(c.a.id, c.a.generation)
    assert Access.current?(replacement.id, replacement.generation)
    assert poll(c.a, prepared.revision).skipped
    assert {:ok, "replacement-token"} = Access.vault().get(replacement.credential_slot)
    assert {:error, :not_found} = Access.vault().get(c.a.credential_slot)

    assert_enqueued(
      worker: MailPollWorker,
      args: %{account_id: replacement.id, generation: replacement.generation}
    )

    assert {:error, :wrong_account} =
             TestGoogleGrant.consent(c.workspace.id, c.a, "obsolete-token", :calendar)

    assert {:ok, "replacement-token"} = Access.vault().get(replacement.credential_slot)
    assert Mail.get_account!(replacement.id, actor: @owner).generation == replacement.generation
  end

  test "narrowed active grants clear observations, not explicit choices, including none", c do
    for {account, ids} <- [{c.a, []}, {c.b, ["shared"]}] do
      Monolith.TestMail.response(:ok)
      prepared = prepare(c, account)
      assert poll(account, prepared.revision).error == nil
      Calendar.select_calendars!(account.id, account.generation, ids, actor: @owner)
      previous = state(account)

      Monolith.TestMail.response(
        {:ok, %{access_token: "narrow", scopes: Scopes.list(%{write: false, calendar: false})}}
      )

      assert {:error, :reconnect} = Google.read(account, :grant_health, @owner)
      current = Mail.get_account!(account.id, actor: @owner)
      refute current.calendar_enabled
      assert current.status == :ready
      dormant = state(current)
      assert dormant.explicit_selection and dormant.selected_ids == ids
      assert dormant.generation == current.generation and dormant.revision != previous.revision
      assert dormant.calendars == [] and dormant.events == []
      assert is_nil(dormant.catalog_at) and is_nil(dormant.fetched_at)
      assert poll(account, prepared.revision).skipped

      assert {:ok, restored} =
               TestGoogleGrant.consent(c.workspace.id, current, "calendar-again", :calendar)

      assert restored.calendar_enabled
      assert state(restored).explicit_selection and state(restored).selected_ids == ids
    end
  end

  test "shared Gmail grant publication fences stale callbacks but admits a deliberate reconnect",
       c do
    prepared = prepare(c, c.a)
    poll(c.a, prepared.revision)

    assert {:error, :wrong_account} =
             TestGoogleGrant.consent(
               c.workspace.id,
               %{c.a | generation: Ash.UUID.generate()},
               "obsolete-token"
             )

    assert {:ok, "token-a"} = Access.vault().get(c.a.credential_slot)
    assert state(c.a).revision == prepared.revision

    assert {:ok, operation} = Mail.disconnect(c.a.id, actor: @owner)

    assert :ok =
             Mail.DisconnectWorker.perform(%Oban.Job{
               args: %{"operation_id" => operation.operation_id}
             })

    disconnected = Mail.get_account!(c.a.id, actor: @owner)
    assert disconnected.status == :disconnected

    assert {:ok, reconnected} =
             TestGoogleGrant.consent(c.workspace.id, disconnected, "deliberate-reconnect-token")

    assert reconnected.status == :ready
    refute reconnected.calendar_enabled
    assert reconnected.generation != disconnected.generation
    assert state(reconnected) == nil
    assert {:ok, "deliberate-reconnect-token"} = Access.vault().get(reconnected.credential_slot)
  end

  test "per-account selected defaults, shared overrides and explicit empty selection", c do
    first = prepare(c, c.a)
    assert poll(c.a, first.revision).error == nil
    result = snapshot(c, c.a)
    assert [%{title: "Synthetic agenda", calendar_id: "primary"}] = result.events
    assert result.selected_ids == ["primary"]
    assert result.fetched_at && not result.pending
    refute Map.has_key?(poll(c.a, first.revision), :events)
    assert snapshot(c, c.b).events == []
    override = Calendar.select_calendars!(c.a.id, c.a.generation, ["shared"], actor: @owner)
    assert override.revision != first.revision
    assert snapshot(c, c.a).events == []
    poll(c.a, override.revision)
    assert [%{calendar_id: "shared"}] = snapshot(c, c.a).events
    empty = Calendar.select_calendars!(c.a.id, c.a.generation, [], actor: @owner)
    poll(c.a, empty.revision)
    assert snapshot(c, c.a).events == []
    assert snapshot(c, c.a).explicit_selection

    assert {:error, _} =
             Calendar.select_calendars(c.a.id, c.a.generation, ["unknown"], actor: @owner)
  end

  test "a displayed selection cannot cross a reconnect with overlapping calendar IDs", c do
    first = prepare(c, c.a)
    poll(c.a, first.revision)
    displayed_generation = c.a.generation

    assert {:ok, current} =
             TestGoogleGrant.consent(c.workspace.id, c.a, "replacement-calendar-token", :calendar)

    refute current.generation == displayed_generation
    prepared = prepare(c, current)
    poll(current, prepared.revision)
    before = state(current)
    assert before.generation == current.generation
    assert before.selected_ids == ["primary"]
    assert before.events != []
    jobs = all_enqueued(worker: PollWorker)
    calls = Monolith.TestMail.calls()

    for ids <- [["shared"], []],
        generation <- [displayed_generation, Ash.UUID.generate(), nil, "forged-generation"] do
      assert {:error, _} =
               Calendar.select_calendars(current.id, generation, ids, actor: @owner)

      assert state(current) == before
      assert all_enqueued(worker: PollWorker) == jobs
      assert Monolith.TestMail.calls() == calls
    end

    assert {:error, _} =
             Calendar.select_calendars(current.id, current.generation, ["shared"],
               actor: %{role: :mail_service, account_id: current.id}
             )

    assert state(current) == before
    assert all_enqueued(worker: PollWorker) == jobs

    assert {:ok, selected} =
             Calendar.select_calendars(current.id, current.generation, ["shared"], actor: @owner)

    refute selected.revision == before.revision
    assert state(current).selected_ids == ["shared"]
    assert state(current).events == []
  end

  test "exact overlap includes ongoing/multiday but excludes cancelled and exclusive ends", c do
    date = Date.from_iso8601!(c.date)

    events = [
      c.event,
      %{c.event | id: "boundary", start: c.to, end: c.to},
      Map.put(%{c.event | id: "cancelled"}, :status, "cancelled"),
      %{
        c.event
        | id: "all",
          all_day: true,
          start: Date.to_iso8601(Date.add(date, -1)),
          end: Date.to_iso8601(Date.add(date, 1))
      },
      %{
        c.event
        | id: "ended",
          all_day: true,
          start: Date.to_iso8601(Date.add(date, -1)),
          end: c.date
      }
    ]

    Agent.update(Provider, &%{&1 | events: events})
    result = prepare(c, c.a)
    poll(c.a, result.revision)
    assert MapSet.new(snapshot(c, c.a).events, & &1.id) == MapSet.new(["same", "all"])
    {:events, _, _, from, to} = Enum.find(Monolith.TestMail.calls(), &(elem(&1, 0) == :events))
    assert DateTime.diff(datetime(c.from), datetime(from)) == 26 * 3600
    assert DateTime.diff(datetime(to), datetime(c.to)) == 26 * 3600
  end

  test "window mismatch, expiry and invalid windows never expose another day's content", c do
    result = prepare(c, c.a)
    poll(c.a, result.revision)
    other_date = Date.from_iso8601!(c.date) |> Date.add(1) |> Date.to_iso8601()
    other_to = datetime(c.to) |> DateTime.add(86_400) |> DateTime.to_iso8601()
    assert Calendar.snapshot!(c.a.id, c.to, other_to, other_date, actor: @owner).events == []

    update_state(c.a, %{
      fetched_at: DateTime.add(DateTime.utc_now(), -86_401),
      catalog_at: DateTime.add(DateTime.utc_now(), -86_401)
    })

    assert snapshot(c, c.a).events == []
    assert snapshot(c, c.a).calendars == []
    assert {:error, _} = Calendar.prepare(c.a.id, c.from, other_to, c.date, "UTC", actor: @owner)
  end

  test "failure preserves known events and timestamps without changing Gmail health", c do
    prepared = prepare(c, c.a)
    poll(c.a, prepared.revision)
    before = snapshot(c, c.a)
    Agent.update(Provider, &%{&1 | response: {:error, :forbidden}})
    assert poll(c.a, prepared.revision).error == :reconnect
    after_failure = snapshot(c, c.a)
    assert after_failure.events == before.events
    assert after_failure.fetched_at == before.fetched_at
    assert after_failure.stale
    assert Mail.get_account!(c.a.id, actor: @owner).status == :ready
    assert Mail.get_account!(c.a.id, actor: @owner).last_error == nil
  end

  test "429 cooldown cannot be bypassed by refresh, revision changes or queued polls", c do
    prepared = prepare(c, c.a)
    poll(c.a, prepared.revision)
    Agent.update(Provider, &%{&1 | response: {:error, :rate_limited}})
    assert poll(c.a, prepared.revision).error == :rate_limited
    calls = Monolith.TestMail.calls()
    until = state(c.a).cooldown_until
    Calendar.refresh!(c.a.id, actor: @owner)
    revised = Calendar.select_calendars!(c.a.id, c.a.generation, ["shared"], actor: @owner)
    assert poll(c.a, revised.revision).skipped
    assert state(c.a).cooldown_until == until
    assert Monolith.TestMail.calls() == calls
  end

  test "Gmail cooldown gates Calendar without mutating Gmail errors", c do
    prepared = prepare(c, c.a)

    Mail.update_account!(
      c.a,
      %{
        expected_generation: c.a.generation,
        last_error: :rate_limited,
        next_poll_at: DateTime.add(DateTime.utc_now(), 300)
      },
      actor: @owner
    )

    assert poll(c.a, prepared.revision).skipped
    Calendar.refresh!(c.a.id, actor: @owner)
    assert Monolith.TestMail.calls() == []
  end

  test "wrong service, generation and revision are fenced before HTTP", c do
    prepared = prepare(c, c.a)

    assert Calendar.poll!(c.a.id, c.a.generation, prepared.revision,
             actor: %{role: :mail_service, account_id: c.b.id}
           ).skipped

    assert Calendar.poll!(c.a.id, Ash.UUID.generate(), prepared.revision, actor: @owner).skipped
    assert Calendar.poll!(c.a.id, c.a.generation, Ash.UUID.generate(), actor: @owner).skipped
    assert Monolith.TestMail.calls() == []
    assert :ok = Access.serial(c.a.id, fn -> Calendar.clear(c.a.id) end)
    assert :ok = Access.serial(c.a.id, fn -> Calendar.clear(c.a.id) end)
    assert poll(c.a, prepared.revision).skipped
  end

  test "delayed HTTP is discarded when selection revision changes", c do
    prepared = prepare(c, c.a)
    poll(c.a, prepared.revision)
    test = self()
    Agent.update(Provider, &%{&1 | events: {:wait, test, [c.event]}})
    task = Task.async(fn -> poll(c.a, prepared.revision) end)
    Sandbox.allow(Monolith.Repo, self(), task.pid)
    assert_receive {:calendar_waiting, pid}, 2000

    revision =
      Calendar.select_calendars!(c.a.id, c.a.generation, ["shared"], actor: @owner).revision

    send(pid, :continue)
    assert Task.await(task).skipped
    assert state(c.a).revision == revision
    assert snapshot(c, c.a).events == []
  end

  test "a received 429 survives a newer browser-day context and blocks its queued poll", c do
    prepared = prepare(c, c.a)
    test = self()
    Agent.update(Provider, &%{&1 | events: {:wait_error, test, :rate_limited}})
    task = Task.async(fn -> poll(c.a, prepared.revision) end)
    Sandbox.allow(Monolith.Repo, self(), task.pid)
    assert_receive {:calendar_waiting, pid}, 2000
    earlier = datetime(c.from) |> DateTime.add(-3600) |> DateTime.to_iso8601()
    revised = Calendar.prepare!(c.a.id, earlier, c.to, c.date, "UTC-01", actor: @owner)
    send(pid, :continue)
    assert Task.await(task).error == :rate_limited
    current = state(c.a)
    assert current.revision == revised.revision
    assert DateTime.diff(current.cooldown_until, DateTime.utc_now()) in 295..300
    assert current.events == []
    calls = Monolith.TestMail.calls()
    assert poll(c.a, revised.revision).skipped
    Calendar.refresh!(c.a.id, actor: @owner)
    assert Monolith.TestMail.calls() == calls
    assert state(c.b) == nil
  end

  test "a received 429 survives selection changes and cannot shorten an existing cooldown", c do
    prepared = prepare(c, c.a)
    poll(c.a, prepared.revision)
    test = self()
    Agent.update(Provider, &%{&1 | events: {:wait_error, test, :rate_limited}})
    task = Task.async(fn -> poll(c.a, prepared.revision) end)
    Sandbox.allow(Monolith.Repo, self(), task.pid)
    assert_receive {:calendar_waiting, pid}, 2000
    revised = Calendar.select_calendars!(c.a.id, c.a.generation, ["shared"], actor: @owner)
    deadline = DateTime.add(DateTime.utc_now(), 600)
    update_state(c.a, %{cooldown_until: deadline, next_poll_at: deadline})
    send(pid, :continue)
    assert Task.await(task).error == :rate_limited
    assert state(c.a).revision == revised.revision
    assert state(c.a).cooldown_until == deadline
    assert state(c.a).selected_ids == ["shared"]
    assert poll(c.a, revised.revision).skipped
  end

  test "reconnect joins the pending Calendar request without imposing cooldown on the new grant",
       c do
    prepared = prepare(c, c.a)
    test = self()
    Agent.update(Provider, &%{&1 | events: {:wait_error, test, :rate_limited}})
    task = Task.async(fn -> poll(c.a, prepared.revision) end)
    Sandbox.allow(Monolith.Repo, self(), task.pid)
    assert_receive {:calendar_waiting, pid}, 2000
    monitor = Process.monitor(pid)

    {:ok, current} =
      TestGoogleGrant.consent(c.workspace.id, c.a, "new-generation-refresh", :calendar)

    assert_receive {:DOWN, ^monitor, :process, ^pid, _}
    fresh = prepare(c, current)

    assert Task.await(task).skipped
    assert state(current).revision == fresh.revision
    assert state(current).cooldown_until == nil
    assert state(current).error == nil
  end

  test "sweep enqueues due contexts and prunes expired private payloads", c do
    assert Ecto.Changeset.get_field(SweepWorker.new(%{}), :queue) == "calendar"
    assert Ecto.Changeset.get_field(PollWorker.new(%{}), :queue) == "calendar"
    prepared = prepare(c, c.a)
    poll(c.a, prepared.revision)
    update_state(c.a, %{next_poll_at: DateTime.add(DateTime.utc_now(), -1)})
    before = Monolith.TestMail.calls()
    assert :ok = SweepWorker.perform(%Oban.Job{})
    assert state(c.a).loading

    assert_enqueued(
      worker: PollWorker,
      args: %{account_id: c.a.id, generation: c.a.generation, revision: prepared.revision}
    )

    assert Monolith.TestMail.calls() == before

    update_state(c.a, %{
      fetched_at: DateTime.add(DateTime.utc_now(), -86_401),
      catalog_at: DateTime.add(DateTime.utc_now(), -86_401)
    })

    assert :ok = SweepWorker.perform(%Oban.Job{})
    assert state(c.a).events == []
    assert state(c.a).calendars == []
    assert state(c.a).fetched_at == nil
    assert state(c.a).catalog_at == nil
  end

  test "shorter retention hides both accounts without purging on save or reviving on increase",
       c do
    for account <- [c.a, c.b] do
      prepared = prepare(c, account)
      poll(account, prepared.revision)
      observed = DateTime.add(DateTime.utc_now(), -7200)

      update_state(account, %{
        fetched_at: observed,
        catalog_at: observed,
        context_at: observed,
        last_poll_at: observed,
        next_poll_at: DateTime.add(observed, 180),
        explicit_selection: true
      })
    end

    calls = Monolith.TestMail.calls()
    Monolith.Caching.save_preferences!(:calendar, 3, 1, actor: @owner)
    assert Monolith.TestMail.calls() == calls
    assert state(c.a).events != []
    assert state(c.b).calendars != []

    for account <- [c.a, c.b] do
      assert snapshot(c, account).events == []
      assert snapshot(c, account).pending
      refute Calendar.catalog!(account.id, actor: @owner).available?

      assert {:error, _} =
               Calendar.select_calendars(account.id, account.generation, ["shared"],
                 actor: @owner
               )
    end

    Monolith.Caching.save_preferences!(:calendar, 3, 24, actor: @owner)
    assert snapshot(c, c.a).events == []
    refute Calendar.catalog!(c.a.id, actor: @owner).available?
    assert :ok = SweepWorker.perform(%Oban.Job{})

    for account <- [c.a, c.b] do
      assert state(account).events == []
      assert state(account).calendars == []
      assert state(account).selected_ids == ["primary"]
      assert state(account).explicit_selection
      assert state(account).loading
    end

    # The independent 24-hour context is still eligible, despite expired data.
    Calendar.refresh!(c.a.id, actor: @owner)
    assert state(c.a).loading
    assert Monolith.TestMail.calls() == calls
    poll(c.a, state(c.a).revision)
    assert snapshot(c, c.a).events != []
    assert snapshot(c, c.b).events == []
  end

  test "selected cadence controls freshness and successful and failed schedules", c do
    Monolith.Caching.save_preferences!(:calendar, 30, 24, actor: @owner)
    prepared = prepare(c, c.a)
    poll(c.a, prepared.revision)
    observed = state(c.a)
    assert DateTime.diff(observed.next_poll_at, observed.last_poll_at) == 1800
    assert snapshot(c, c.a).refresh_seconds == 1800

    update_state(c.a, %{fetched_at: DateTime.add(DateTime.utc_now(), -600)})
    refute snapshot(c, c.a).stale
    update_state(c.a, %{fetched_at: DateTime.add(DateTime.utc_now(), -1801)})
    assert snapshot(c, c.a).stale

    Agent.update(Provider, &%{&1 | response: {:error, :provider}})
    poll(c.a, prepared.revision)
    failed = state(c.a)
    assert DateTime.diff(failed.next_poll_at, failed.last_poll_at) == 1800
    assert failed.fetched_at != failed.last_poll_at
    assert snapshot(c, c.a).stale
  end

  test "normal evaluation retunes existing schedules without provider work on save", c do
    prepared = prepare(c, c.a)
    poll(c.a, prepared.revision)
    attempted = DateTime.add(DateTime.utc_now(), -600)
    update_state(c.a, %{last_poll_at: attempted, next_poll_at: DateTime.add(attempted, 180)})
    calls = Monolith.TestMail.calls()

    Monolith.Caching.save_preferences!(:calendar, 60, 24, actor: @owner)
    assert :ok = SweepWorker.perform(%Oban.Job{})
    refute state(c.a).loading
    Monolith.Caching.save_preferences!(:calendar, 3, 24, actor: @owner)
    assert :ok = SweepWorker.perform(%Oban.Job{})
    assert state(c.a).loading
    assert Monolith.TestMail.calls() == calls

    # Manual requests bypass even the longest selected frequency.
    poll(c.a, prepared.revision)
    Monolith.Caching.save_preferences!(:calendar, 60, 24, actor: @owner)
    Calendar.refresh!(c.a.id, actor: @owner)
    assert state(c.a).loading
    Agent.update(Provider, &%{&1 | response: {:error, :rate_limited}})
    poll(c.a, prepared.revision)
    assert DateTime.diff(state(c.a).cooldown_until, state(c.a).last_poll_at) in 299..300
    calls = Monolith.TestMail.calls()
    Calendar.refresh!(c.a.id, actor: @owner)
    assert poll(c.a, prepared.revision).skipped
    assert Monolith.TestMail.calls() == calls
  end

  test "queued automatic work reevaluates cadence while manual refresh remains explicit", c do
    prepared = prepare(c, c.a)
    poll(c.a, prepared.revision)
    attempted = DateTime.add(DateTime.utc_now(), -600)

    update_state(c.a, %{
      last_poll_at: attempted,
      fetched_at: attempted,
      next_poll_at: DateTime.add(attempted, 180)
    })

    assert :ok = SweepWorker.perform(%Oban.Job{})
    assert state(c.a).loading
    calls = Monolith.TestMail.calls()
    Monolith.Caching.save_preferences!(:calendar, 60, 24, actor: @owner)

    job = %Oban.Job{
      args: %{
        "account_id" => c.a.id,
        "generation" => c.a.generation,
        "revision" => prepared.revision
      }
    }

    assert :ok = PollWorker.perform(job)
    assert Monolith.TestMail.calls() == calls
    refute state(c.a).loading
    assert state(c.a).fetched_at == attempted

    Calendar.refresh!(c.a.id, actor: @owner)
    assert :ok = PollWorker.perform(job)
    assert length(Monolith.TestMail.calls()) > length(calls)
    assert DateTime.compare(state(c.a).fetched_at, attempted) == :gt
  end

  test "observed legacy schedules use selected cadence and explicit due markers remain forced",
       c do
    prepared = prepare(c, c.a)
    poll(c.a, prepared.revision)
    observed = DateTime.add(DateTime.utc_now(), -600)

    update_state(c.a, %{
      fetched_at: observed,
      last_poll_at: nil,
      next_poll_at: DateTime.add(observed, 180)
    })

    calls = Monolith.TestMail.calls()
    Monolith.Caching.save_preferences!(:calendar, 60, 24, actor: @owner)
    assert :ok = SweepWorker.perform(%Oban.Job{})
    refute state(c.a).loading

    Monolith.Caching.save_preferences!(:calendar, 3, 24, actor: @owner)
    assert :ok = SweepWorker.perform(%Oban.Job{})
    assert state(c.a).loading
    assert Monolith.TestMail.calls() == calls
    poll(c.a, prepared.revision)

    Monolith.Caching.save_preferences!(:calendar, 60, 24, actor: @owner)
    observed = state(c.a).fetched_at
    update_state(c.a, %{last_poll_at: nil, next_poll_at: observed})
    prepare(c, c.a)
    assert state(c.a).loading
  end

  test "generation changes and disabling Calendar discard delayed results", c do
    prepared = prepare(c, c.a)
    poll(c.a, prepared.revision)
    test = self()
    Agent.update(Provider, &%{&1 | events: {:wait, test, [c.event]}})
    task = Task.async(fn -> poll(c.a, prepared.revision) end)
    Sandbox.allow(Monolith.Repo, self(), task.pid)
    assert_receive {:calendar_waiting, pid}, 2000
    monitor = Process.monitor(pid)

    assert {:ok, disabled} = TestGoogleGrant.consent(c.workspace.id, c.a, "gmail-only")
    refute disabled.calendar_enabled

    assert_receive {:DOWN, ^monitor, :process, ^pid, _}
    assert Task.await(task).skipped
    assert snapshot(c, c.a).events == []
    refute snapshot(c, c.a).enabled

    assert {:ok, current} =
             TestGoogleGrant.consent(c.workspace.id, disabled, "calendar", :calendar)

    assert Calendar.poll!(c.a.id, current.generation, prepared.revision, actor: @owner).skipped
    assert snapshot(c, current).events == []
  end

  test "a late success cannot clear a newer Calendar 429", c do
    prepared = prepare(c, c.a)
    poll(c.a, prepared.revision)
    before = snapshot(c, c.a)
    test = self()
    Agent.update(Provider, &%{&1 | events: {:wait, test, [c.event]}})
    task = Task.async(fn -> poll(c.a, prepared.revision) end)
    Sandbox.allow(Monolith.Repo, self(), task.pid)
    assert_receive {:calendar_waiting, pid}, 2000
    Agent.update(Provider, &%{&1 | response: {:error, :rate_limited}})
    assert poll(c.a, prepared.revision).error == :rate_limited
    until = state(c.a).cooldown_until
    send(pid, :continue)
    assert Task.await(task).error == :rate_limited
    assert state(c.a).cooldown_until == until
    assert snapshot(c, c.a).fetched_at == before.fetched_at
    assert snapshot(c, c.a).events == before.events
  end

  test "revising the browser window fences delayed work and broadcasts identifiers only", c do
    id = c.a.id
    Phoenix.PubSub.subscribe(Monolith.PubSub, "mail:" <> id)
    prepared = prepare(c, c.a)
    assert_receive {:calendar_changed, ^id}
    poll(c.a, prepared.revision)
    assert_receive {:calendar_changed, ^id}
    test = self()
    Agent.update(Provider, &%{&1 | events: {:wait, test, [c.event]}})
    task = Task.async(fn -> poll(c.a, prepared.revision) end)
    Sandbox.allow(Monolith.Repo, self(), task.pid)
    assert_receive {:calendar_waiting, pid}, 2000
    earlier = datetime(c.from) |> DateTime.add(-3600) |> DateTime.to_iso8601()
    revised = Calendar.prepare!(id, earlier, c.to, c.date, "UTC-01", actor: @owner)
    assert revised.revision != prepared.revision
    assert snapshot(c, c.a).events == []
    send(pid, :continue)
    assert Task.await(task).skipped
    assert Calendar.snapshot!(id, earlier, c.to, c.date, actor: @owner).events == []
  end

  test "escaped calendar text also obeys the total JSON byte budget", c do
    calendars =
      Enum.map(
        1..100,
        &%{id: "large-#{&1}", name: String.duplicate("\u0001", 1024), selected: true}
      )

    Agent.update(Provider, &%{&1 | calendars: calendars})
    prepared = prepare(c, c.a)
    poll(c.a, prepared.revision)
    assert snapshot(c, c.a).truncated
    stored = state(c.a)

    assert byte_size(
             Jason.encode!(%{
               calendars: stored.calendars,
               events: stored.events,
               selected_ids: stored.selected_ids
             })
           ) <= 512 * 1024
  end

  test "bounded payload and selected calendar caps report truncation", c do
    calendars = Enum.map(1..25, &%{id: "calendar-#{&1}", name: "Synthetic", selected: true})
    events = Enum.map(1..100, &%{c.event | id: "e#{&1}", title: String.duplicate("x", 4096)})
    Agent.update(Provider, &%{&1 | calendars: calendars, events: events})
    prepared = prepare(c, c.a)
    poll(c.a, prepared.revision)
    result = snapshot(c, c.a)
    assert result.truncated and result.selection_truncated
    assert length(result.selected_ids) == 20
    assert length(result.events) <= 500

    assert byte_size(
             Jason.encode!(%{
               calendars: state(c.a).calendars,
               events: state(c.a).events,
               selected_ids: state(c.a).selected_ids
             })
           ) <= 512 * 1024
  end
end
