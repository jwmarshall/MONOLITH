defmodule Monolith.Google.DispatchGate do
  @moduledoc """
  Protected lifetime of Google socket owners. The coordinator sees only local scope
  identifiers. Credentials, callbacks, input and results travel directly between
  the admitted worker and its short-lived, monitored socket owner. A barrier
  closes admission before killing every matching owner and joining their DOWNs.
  """
  use GenServer

  alias Monolith.{Calendar, Mail, Owner}
  alias Monolith.Google.{Access, Dispatch}
  alias Monolith.Security.Vault

  @table __MODULE__
  @turn {__MODULE__, :turn}
  @mutation {__MODULE__, :mutation}
  @join_ms 5_000
  @owner_service [actor: %{role: :owner_auth_service}]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc false
  def open(epoch), do: call({:open, epoch})

  @doc false
  def seal_vault do
    case Process.whereis(__MODULE__) do
      nil -> {:ok, []}
      _ -> call({:seal, :vault, make_ref()})
    end
  end

  @doc "Seal a scope, join existing socket owners, then perform the fenced lifecycle transition."
  def barrier(scope, fun) when is_function(fun, 0) do
    cond do
      Process.get({__MODULE__, :barrier, scope}) ->
        fun.()

      Vault.dispatch_epoch() == false and is_nil(Process.whereis(__MODULE__)) ->
        # No protected runtime yet (initialization/maintenance). No Google owner exists.
        fun.()

      true ->
        scoped_barrier(scope, fun)
    end
  end

  defp scoped_barrier(scope, fun) do
    key = make_ref()

    with {:ok, owners} <- call({:seal, scope, key}),
         :ok <- join(owners) do
      Process.put({__MODULE__, :barrier, scope}, true)
      result = fun.()

      committed =
        result == :ok or (is_tuple(result) and tuple_size(result) > 1 and elem(result, 0) == :ok)

      with :ok <- call({:finish, scope, key, committed}), do: result
    else
      _ -> {:error, :revocation_pending}
    end
  after
    # An exception or ambiguous local commit cannot reopen the scope. A later
    # lifecycle caller may retry the transition, not the revoked wire operation.
    Process.delete({__MODULE__, :barrier, scope})
    call({:abandon, scope, self()})
  end

  @doc false
  def receipt_idle?(id), do: call({:receipt_idle?, id}) == true

  @doc false
  def client_recovery_pending? do
    if Process.whereis(__MODULE__),
      do: call(:client_recovery_pending?) != false,
      else: Vault.dispatch_epoch() != false
  end

  @doc false
  def oauth(binding, fun), do: run(binding, :oauth, nil, fun, 120_000, {:error, :revoked})

  @doc false
  def disconnect(binding, fun),
    do: run(binding, :disconnect, nil, fun, 30_000, {:error, :revoked})

  @doc false
  def session_open?(digest) do
    if Process.whereis(__MODULE__),
      do: call({:session_open?, digest}) == true,
      else: Vault.dispatch_epoch() == false
  end

  @doc false
  def read(binding, kind, request) when kind in [:read, :calendar] do
    result =
      run(
        binding,
        kind,
        read_claim(kind, binding),
        fn ->
          Dispatch.observed(binding, kind, request)
        end,
        90_000,
        {:error, :unavailable}
      )

    case result do
      {:error, :revoked} -> {:error, :unavailable}
      other -> other
    end
  end

  defp read_claim(:calendar, %{calendar_read_scope: args}),
    do: fn -> Calendar.read_current?(args) end

  defp read_claim(:read, %{read_request_id: id} = binding) when is_binary(id),
    do: fn -> Mail.read_dispatch_current?(id, binding) end

  defp read_claim(:read, _), do: nil

  @doc false
  def mailbox(binding, id, mode, command, params) when mode in [:observe, :effect] do
    claim = fn -> Mail.dispatch_scope(id, mode, command) == {:ok, binding} end
    lost = if mode == :effect, do: :unknown, else: {:error, :unavailable}

    timeout =
      if mode == :effect and command in [:create_draft, :update_draft, :send_draft] do
        now = System.monotonic_time(:millisecond)
        min(300_000, Map.fetch!(params, :deadline) - now)
      else
        120_000
      end

    run(
      binding,
      :write,
      claim,
      fn ->
        if mode == :effect, do: Process.put(@mutation, {:preparing, id, command})
        Dispatch.mailbox_callback(binding, mode, command, params)
      end,
      timeout,
      lost
    )
  end

  @doc "Claim a registered effect once, immediately before emitting its first mutation request."
  def before_mutation do
    with :ok <- check_turn(:write), do: claim_mutation(Process.get(@mutation))
  end

  defp claim_mutation(:claimed), do: :ok

  defp claim_mutation({:preparing, id, command}) do
    case Mail.claim_dispatch(id, command) do
      :ok ->
        Process.put(@mutation, :claimed)
        check_turn(:write)

      _ ->
        {:error, :revoked}
    end
  end

  defp claim_mutation(_), do: {:error, :revoked}

  defp run(binding, kind, claim, fun, timeout, lost) do
    key = make_ref()

    with {:ok, lifetime} <- session_lifetime(Map.get(binding, :session_digest)),
         deadline = System.monotonic_time(:millisecond) + min(timeout, lifetime),
         {:ok, pid} <- call({:register, binding, key, deadline}) do
      monitor = Process.monitor(pid)

      receive do
        {^key, ^pid, :ready} ->
          send(pid, {:execute, key, binding, kind, claim, fun})
          await_result(pid, key, monitor, lost)

        {:DOWN, ^monitor, :process, ^pid, _} ->
          lost
      end
    end
  end

  defp await_result(pid, key, monitor, lost) do
    receive do
      {^key, ^pid, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, _} ->
        lost
    end
  end

  @doc false
  def owned?, do: not is_nil(Process.get(@turn))

  @doc false
  def bind_oauth_account(id) do
    with {_, :oauth, _} <- Process.get(@turn),
         :ok <- live_turn(),
         do: call({:bind_oauth_account, id})
  end

  @doc false
  def issuer?(%{id: id, generation: gen}, kind) do
    case Process.get(@turn) do
      {%{account_id: ^id, generation: ^gen}, ^kind, _} -> live_turn() == :ok
      _ -> false
    end
  end

  def issuer?(_, _), do: false

  @doc false
  def check_turn(kind) do
    case Process.get(@turn) do
      {_, ^kind, _} -> check_turn()
      _ -> {:error, :revoked}
    end
  end

  @doc "Called by the socket owner directly before connecting and emitting each bounded send."
  def check_turn do
    with :ok <- live_turn(),
         {binding, kind, _} <- Process.get(@turn),
         true <- Access.wire_current?(binding, kind) == true,
         true <- registered?() do
      :ok
    else
      _ -> {:error, :revoked}
    end
  rescue
    _ -> {:error, :revoked}
  end

  defp live_turn do
    with {binding, kind, claim} <- Process.get(@turn),
         true <- registered?(),
         true <- authorized?(binding, kind),
         true <- is_nil(claim) or claim.(),
         true <- registered?() do
      :ok
    else
      _ -> {:error, :revoked}
    end
  rescue
    _ -> {:error, :revoked}
  catch
    _, _ -> {:error, :revoked}
  end

  @doc false
  def authorized?(binding, kind) do
    call({:admitted?, binding}) == true and session_live?(Map.get(binding, :session_digest), kind) and
      Access.authorized?(binding, kind) == true
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  @doc false
  def registered?, do: is_pid(caller())

  @doc false
  def caller do
    case :ets.lookup(@table, self()) do
      [{_, epoch, pid}] -> if Vault.dispatch_epoch() == epoch, do: pid
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp session_live?(nil, kind), do: kind not in [:write, :oauth]
  defp session_live?(digest, _), do: match?({:ok, _}, session_lifetime(digest))

  defp session_lifetime(nil), do: {:ok, 300_000}

  defp session_lifetime(digest) when is_binary(digest) do
    with {:ok, %{expires_at: until}} <- Owner.verify_digest(digest, @owner_service),
         ms when ms > 0 <- DateTime.diff(until, DateTime.utc_now(), :millisecond) do
      {:ok, ms}
    else
      _ -> {:error, :revoked}
    end
  end

  defp session_lifetime(_), do: {:error, :revoked}

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])
    {:ok, %{epoch: initial_epoch(opts), seals: %{}, owners: %{}, monitors: %{}}}
  end

  if Mix.env() == :test do
    defp initial_epoch(opts) do
      if opts[:unmanaged] == true and not Vault.enabled?(), do: Vault.dispatch_epoch()
    end
  else
    defp initial_epoch(_opts), do: nil
  end

  @impl true
  def handle_call({:open, epoch}, {vault, _}, %{epoch: nil} = state) do
    if vault == Process.whereis(Vault) and is_reference(epoch) and Vault.dispatch_epoch() == epoch,
      do: {:reply, {:ok, self()}, %{state | epoch: epoch}},
      else: {:reply, {:error, :locked}, state}
  end

  def handle_call(:client_recovery_pending?, _, state),
    do: {:reply, Map.has_key?(state.seals, :client), state}

  def handle_call({:receipt_idle?, id}, _, state) do
    idle = Enum.all?(state.owners, fn {_pid, owner} -> owner.binding[:receipt_id] != id end)
    {:reply, idle, state}
  end

  def handle_call({:session_open?, digest}, _, state) do
    {:reply, epoch_open?(state) and not Map.has_key?(state.seals, {:session, digest}), state}
  end

  def handle_call({:admitted?, binding}, _, state), do: {:reply, admitted?(state, binding), state}

  def handle_call({:bind_oauth_account, id}, {pid, _}, state) when is_binary(id) do
    with %{binding: %{account_id: nil} = binding} = owner <- Map.get(state.owners, pid),
         true <- :ets.member(@table, pid),
         false <- Map.has_key?(state.seals, {:account, id}) do
      owner = %{owner | binding: Map.put(binding, :account_id, id)}
      {:reply, :ok, %{state | owners: Map.put(state.owners, pid, owner)}}
    else
      _ -> {:reply, {:error, :revoked}, state}
    end
  end

  def handle_call({:register, binding, key, deadline}, {worker, _}, state) do
    lifetime = deadline - System.monotonic_time(:millisecond)

    if lifetime > 0 and admitted?(state, binding) do
      {pid, ref} = :erlang.spawn_opt(fn -> owner(worker, key) end, [:link, :monitor])
      worker_ref = Process.monitor(worker)
      timer = Process.send_after(self(), {:expire_owner, pid}, lifetime)
      :ets.insert(@table, {pid, state.epoch, worker})
      owner = %{binding: binding, ref: ref, worker_ref: worker_ref, timer: timer}

      {:reply, {:ok, pid},
       %{
         state
         | owners: Map.put(state.owners, pid, owner),
           monitors: Map.put(state.monitors, worker_ref, pid)
       }}
    else
      {:reply, {:error, :revoked}, state}
    end
  end

  def handle_call({:seal, scope, key}, {revoker, _}, state) do
    case state.seals[scope] do
      {_, live} when is_pid(live) and live != revoker ->
        if Process.alive?(live),
          do: {:reply, {:error, :revocation_pending}, state},
          else: seal(scope, key, revoker, state)

      _ ->
        seal(scope, key, revoker, state)
    end
  end

  def handle_call({:finish, scope, key, committed}, {revoker, _}, state) do
    if state.seals[scope] == {key, revoker} do
      seals =
        if committed,
          do: Map.delete(state.seals, scope),
          else: Map.put(state.seals, scope, :closed)

      {:reply, :ok, %{state | seals: seals}}
    else
      {:reply, {:error, :revocation_pending}, state}
    end
  end

  def handle_call({:abandon, scope, pid}, {pid, _}, state) do
    seals =
      case state.seals[scope] do
        {_, ^pid} -> Map.put(state.seals, scope, :closed)
        _ -> state.seals
      end

    {:reply, :ok, %{state | seals: seals}}
  end

  def handle_call(_, _, state), do: {:reply, {:error, :revoked}, state}

  defp epoch_open?(state), do: not is_nil(state.epoch) and state.epoch == Vault.dispatch_epoch()

  defp admitted?(state, binding),
    do:
      epoch_open?(state) and not Enum.any?(state.seals, fn {key, _} -> matches?(key, binding) end)

  defp seal(scope, key, revoker, state) do
    pids =
      for {pid, %{binding: binding}} <- state.owners, matches?(scope, binding) do
        :ets.delete(@table, pid)
        # An issuer discovering a downgrade may itself be the revoker, after its
        # transport returned and closed. Retire its permit; allow only local settlement.
        unless pid == revoker, do: Process.exit(pid, :kill)
        pid
      end

    {:reply, {:ok, List.delete(pids, revoker)},
     %{state | seals: Map.put(state.seals, scope, {key, revoker})}}
  end

  defp matches?(:vault, _), do: true
  defp matches?(:client, _), do: true
  defp matches?({:account, id}, binding), do: Map.get(binding, :account_id) == id
  defp matches?({:membership, id}, binding), do: Map.get(binding, :membership_id) == id
  defp matches?({:session, id}, binding), do: Map.get(binding, :session_digest) == id

  defp owner(worker, key) do
    :erlang.process_flag(:sensitive, true)
    send(worker, {key, self(), :ready})

    receive do
      {:execute, ^key, binding, kind, claim, fun} ->
        Process.put(@turn, {binding, kind, claim})
        result = Vault.with_access(fn -> with :ok <- live_turn(), do: fun.() end)
        send(worker, {key, self(), result})
    end
  catch
    # No private values, exception inspection or crash reports. A caller treats
    # an unconfirmed effect as unknown; never substitute an error that permits replay.
    _, _ -> :ok
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} ->
        if match?(%{ref: ^ref}, state.owners[pid]),
          do: {:noreply, retire_owner(pid, state)},
          else: {:noreply, state}

      {owner, monitors} ->
        :ets.delete(@table, owner)
        Process.exit(owner, :kill)
        {:noreply, %{state | monitors: monitors}}
    end
  end

  def handle_info({:expire_owner, pid}, state) do
    if Map.has_key?(state.owners, pid) do
      :ets.delete(@table, pid)
      Process.exit(pid, :kill)
    end

    {:noreply, state}
  end

  def handle_info({:EXIT, _, _}, state), do: {:noreply, state}

  defp retire_owner(pid, state) do
    case Map.pop(state.owners, pid) do
      {nil, _} ->
        state

      {owner, owners} ->
        :ets.delete(@table, pid)
        Process.cancel_timer(owner.timer)
        Process.demonitor(owner.worker_ref, [:flush])
        %{state | owners: owners, monitors: Map.delete(state.monitors, owner.worker_ref)}
    end
  end

  defp join(pids) do
    deadline = System.monotonic_time(:millisecond) + @join_ms
    refs = Enum.map(pids, &Process.monitor/1)

    try do
      Enum.reduce_while(refs, :ok, fn ref, _ ->
        remaining = max(deadline - System.monotonic_time(:millisecond), 0)

        receive do
          {:DOWN, ^ref, :process, _, _} -> {:cont, :ok}
        after
          remaining -> {:halt, {:error, :revocation_pending}}
        end
      end)
    after
      Enum.each(refs, &Process.demonitor(&1, [:flush]))
    end
  end

  defp call(request) do
    GenServer.call(__MODULE__, request, @join_ms)
  catch
    :exit, _ -> {:error, :revocation_pending}
  end

  @impl true
  def terminate(_, state) do
    pids = Map.keys(state.owners)
    Enum.each(pids, &Process.exit(&1, :kill))
    join(pids)
  end

  @impl true
  def format_status(_), do: %{state: :redacted, message: :redacted, reason: :redacted}
end
