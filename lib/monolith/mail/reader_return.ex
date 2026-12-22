defmodule Monolith.Mail.ReaderReturn do
  @moduledoc "Short-lived, vault-owned search/page positions for returning from write consent."
  use GenServer

  alias Monolith.Mail
  alias Monolith.Owner
  alias Monolith.Security.Secret

  @ttl 600_000
  @limit 256

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def remember(_, nil, nil), do: {:ok, nil}

  def remember(scope, query, page_token) do
    if valid_text?(query, 1024) and valid_text?(page_token, 2048) do
      call({:remember, scope, %Secret{value: %{query: query, page_token: page_token}}})
    else
      {:error, :invalid_context}
    end
  end

  # Transfer the verified render's reference to the attempt with a fresh consent TTL.
  def claim(nil, _scope), do: {:ok, nil}
  def claim(ref, scope), do: call({:claim, ref, scope})

  # SQL checks belong to the leased caller, never the holder process. Only the
  # post-consent generation is accepted at landing; the old one binds the claim.
  def land(ref, scope, {notice, generation}) do
    landing = Map.merge(scope, %{notice: notice, generation: generation})
    if current?(landing), do: call({:land, ref, scope, landing}), else: {:error, :stale}
  end

  def redeem(ref, %{role: :local_owner, session_digest: digest})
      when is_binary(ref) and byte_size(ref) == 36 and is_binary(digest) do
    with {:ok, raw} <- Base.decode16(digest, case: :lower),
         {:ok, %{digest: ^digest}} <-
           Owner.verify_digest(digest, actor: %{role: :owner_auth_service}),
         {:ok, scope, %Secret{value: context}} <- call({:redeem, ref, raw}),
         true <- current?(scope) do
      {:ok, scope |> Map.delete(:session_digest) |> Map.merge(context)}
    else
      _ -> {:error, :stale}
    end
  end

  def redeem(_, _), do: {:error, :stale}

  defp current?(scope) do
    case Mail.get_account(scope.account_id, actor: %{role: :local_owner}) do
      {:ok, %{status: :ready} = account} ->
        account.generation == scope.generation and
          (scope.notice != :enabled or account.write_enabled) and member?(scope)

      _ ->
        false
    end
  end

  defp member?(%{origin: :home, workspace_id: nil, membership_id: nil}), do: true

  defp member?(%{origin: :workspace, workspace_id: ws, membership_id: mem, account_id: id}) do
    match?(
      {:ok, %{workspace_id: ^ws, account_id: ^id, id: ^mem}},
      Mail.get_membership(mem, actor: %{role: :local_owner})
    )
  end

  defp member?(_), do: false

  defp call(message) do
    GenServer.call(__MODULE__, message)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @impl true
  def init(_), do: {:ok, %{}}

  @impl true
  def handle_call({:remember, scope, context}, _, entries) when map_size(entries) < @limit do
    store(scope, context, :reader, entries)
  end

  def handle_call({:remember, _, _}, _, entries), do: {:reply, {:error, :busy}, entries}

  def handle_call({:claim, ref, scope}, _, entries) do
    now = System.monotonic_time(:millisecond)

    case entries[ref] do
      {:reader, ^scope, context, expires} when expires > now ->
        store(scope, context, :attempt, Map.delete(entries, ref))

      _ ->
        {:reply, {:error, :invalid_context}, entries}
    end
  end

  def handle_call({:land, nil, _, landing}, _, entries) when map_size(entries) < @limit,
    do: store(landing, %Secret{value: %{query: nil, page_token: nil}}, :landing, entries)

  def handle_call({:land, ref, scope, landing}, _, entries) do
    now = System.monotonic_time(:millisecond)

    case entries[ref] do
      {:attempt, ^scope, context, expires} when expires > now ->
        store(landing, context, :landing, Map.delete(entries, ref))

      _ ->
        {:reply, {:error, :invalid_context}, entries}
    end
  end

  def handle_call({:redeem, ref, digest}, _, entries) do
    now = System.monotonic_time(:millisecond)

    case entries[ref] do
      {:landing, %{session_digest: ^digest} = scope, context, expires} when expires > now ->
        {:reply, {:ok, scope, context}, Map.delete(entries, ref)}

      _ ->
        {:reply, {:error, :invalid_context}, entries}
    end
  end

  @impl true
  def handle_info({:expire, ref}, entries), do: {:noreply, Map.delete(entries, ref)}

  @impl true
  def format_status(_), do: %{state: :redacted, message: :redacted, reason: :redacted}

  defp store(scope, context, phase, entries) do
    ref = Ash.UUID.generate()
    expires = System.monotonic_time(:millisecond) + @ttl
    Process.send_after(self(), {:expire, ref}, expires, abs: true)
    {:reply, {:ok, ref}, Map.put(entries, ref, {phase, scope, context, expires})}
  end

  defp valid_text?(nil, _), do: true

  defp valid_text?(value, max) when is_binary(value) and byte_size(value) <= max * 4 do
    String.valid?(value) and String.length(value) <= max and
      not String.contains?(value, ["\0", "\r", "\n"])
  end

  defp valid_text?(_, _), do: false
end
