defmodule Monolith.Google.Credentials do
  @moduledoc false
  use Ash.Resource.Actions.Implementation

  alias Monolith.{Calendar, ConnectionDiagnostics, Mail}
  alias Monolith.Google.{ClientState, DispatchGate}
  alias Monolith.Integrations.Google.ClientCredentials
  alias Monolith.Mail.{Account, OAuth}
  alias Monolith.Security.Vault

  @actor %{role: :google_authority}

  @impl true
  def run(input, opts, _context) do
    case opts[:operation] do
      :status -> {:ok, status()}
      :save -> save(input.arguments.client_id, input.arguments.client_secret)
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  def status do
    case selected() do
      {:ok, _, _} -> :stored
      {:error, :not_found} -> :not_connected
      {:error, :invalid_configuration} -> :invalid
      {:error, :locked} -> :locked
      _ -> :unavailable
    end
  end

  def active_epoch do
    with {:ok, epoch, _} <- selected(), do: {:ok, epoch}
  end

  def read do
    case selected() do
      {:ok, _, pair} -> {:ok, pair}
      {:error, :not_found} -> {:error, :invalid_configuration}
      error -> error
    end
  end

  # This selector is also called from inside the socket owner. It must never
  # reconcile, acquire a lifecycle barrier or modify either credential store.
  defp selected do
    with {:ok, state} <- state(), do: selected(state)
  end

  defp selected(%{phase: :absent}), do: {:error, :not_found}

  defp selected(%{phase: phase, epoch: epoch}) when phase in [:legacy, :active] do
    expected = if phase == :legacy, do: :legacy, else: epoch

    with {:ok, value} <- load_version(expected) do
      {:ok, epoch, Map.take(value, [:client_id, :client_secret])}
    end
  end

  defp selected(_state), do: {:error, :invalid_configuration}

  defp load_version(expected) do
    case ClientCredentials.load() do
      {:ok, %{epoch: ^expected}} = match -> match
      {:ok, _} -> {:error, :invalid_configuration}
      {:error, :not_found} when expected != :legacy -> {:error, :invalid_configuration}
      error -> error
    end
  end

  defp state do
    if Vault.open?(), do: read_state(), else: {:error, :locked}
  end

  defp read_state do
    case Ash.get(ClientState, 1, actor: @actor) do
      {:ok, %ClientState{}} = result -> result
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  @doc "Settle interrupted local client changes before admitting a new Google operation."
  def reconcile do
    with {:ok, state} <- state() do
      if state.phase in [:installing, :removing] or DispatchGate.client_recovery_pending?() do
        DispatchGate.barrier(:client, &settle_current/0)
      else
        :ok
      end
    end
  end

  # Reload *after* joining. A process can also die after committing the SQL
  # transition but before releasing its seal; verify its final state to reopen.
  defp settle_current do
    with {:ok, current} <- state(), do: settle(current)
  end

  defp settle(%{phase: :installing, epoch: epoch} = state) do
    with {:ok, _} <- load_version(epoch), do: finalize(state, :active)
  end

  defp settle(%{phase: :removing} = state) do
    with :ok <- confirm_absent(), do: finalize(state, :absent)
  end

  defp settle(%{phase: :absent}), do: :ok

  defp settle(state) do
    case selected(state) do
      {:ok, _, _} -> :ok
      {:error, :not_found} when state.phase == :legacy -> :ok
      error -> error
    end
  end

  defp save(id, secret) do
    case install(id, secret, :runtime) do
      :ok -> {:ok, true}
      {:error, reason} = error when reason in [:invalid_configuration, :locked] -> error
      _ -> {:error, :unavailable}
    end
  end

  def install_stopped(id, secret) do
    if is_nil(Process.whereis(Monolith.Supervisor)) and is_pid(Process.whereis(Vault)),
      do: install(id, secret, :stopped),
      else: {:error, :unavailable}
  end

  defp install(id, secret, mode) do
    epoch = Ash.UUID.generate()

    with {:ok, encoded} <- ClientCredentials.encode(id, secret, epoch) do
      change(mode, fn -> install_encoded(encoded, epoch, id, secret) end)
    end
  end

  defp install_encoded(encoded, epoch, id, secret) do
    with {:ok, marker} <- marker(:installing, epoch),
         :ok <- ClientCredentials.install(encoded),
         :ok <- verify_pair(epoch, id, secret),
         do: finalize(marker, :active)
  end

  defp verify_pair(epoch, id, secret) do
    case load_version(epoch) do
      {:ok, %{client_id: ^id, client_secret: ^secret}} ->
        :ok

      {:ok, _} ->
        # A well-formed item echoed the nonce but not the requested pair. Do
        # not let a recovery sweep later mistake this known mismatch for an
        # interrupted successful write.
        with {:ok, _} <- marker(:installing, Ash.UUID.generate()),
             do: {:error, :invalid_configuration}

      error ->
        error
    end
  end

  def delete do
    epoch = Ash.UUID.generate()

    change(:runtime, fn ->
      with {:ok, marker} <- marker(:removing, epoch),
           :ok <- ClientCredentials.delete(),
           :ok <- confirm_absent(),
           do: finalize(marker, :absent)
    end)
  end

  defp confirm_absent do
    case ClientCredentials.load() do
      {:error, :not_found} -> :ok
      {:ok, _} -> {:error, :invalid_configuration}
      error -> error
    end
  end

  defp change(mode, fun) do
    transition = fn -> fenced(mode, fun) end

    ConnectionDiagnostics.serial(:google, fn ->
      with :ok <- ConnectionDiagnostics.invalidate(:google),
           do: OAuth.client_change(transition)
    end)
  end

  defp fenced(:stopped, fun), do: fun.()
  defp fenced(:runtime, fun), do: DispatchGate.barrier(:client, fun)

  defp marker(phase, epoch) do
    with {:ok, {marker, accounts}} <-
           Ash.transact([ClientState, Account], fn -> suspend_accounts(phase, epoch) end) do
      Enum.each(accounts, &Mail.notify_change(&1.id))
      {:ok, marker}
    end
  end

  defp suspend_accounts(phase, epoch) do
    state = Ash.get!(ClientState, 1, actor: @actor)
    marker = Ash.update!(changeset(state, phase, epoch))

    accounts =
      Ash.bulk_update!(Account, :suspend_client, %{new_generation: epoch},
        read_action: :client_accounts,
        actor: @actor,
        strategy: [:atomic],
        return_records?: true,
        select: [:id]
      )

    Enum.each(accounts.records, fn account -> :ok = Calendar.rebind(account.id, epoch) end)
    {marker, accounts.records}
  end

  defp changeset(state, phase, epoch) do
    Ash.Changeset.for_update(
      state,
      :transition,
      %{phase: phase, epoch: epoch, expected_phase: state.phase, expected_epoch: state.epoch},
      actor: @actor
    )
  end

  defp finalize(state, phase) do
    case Ash.update(changeset(state, phase, state.epoch)) do
      {:ok, _} -> :ok
      _ -> {:error, :unavailable}
    end
  end
end
