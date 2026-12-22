defmodule Monolith.Mail.ViewData do
  @moduledoc "Ephemeral render payloads: LiveView telemetry sees opaque references, never message bodies."
  use GenServer
  alias Monolith.Mail
  @limit 32 * 1024 * 1024
  @ttl 600_000
  @authority ~w(account_id generation mailbox_revision workspace_id membership_id session_digest)a

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def put(data, owner \\ self(), scope \\ nil),
    do: GenServer.call(__MODULE__, {:put, owner, scope, data})

  def get(nil), do: nil

  def get(ref) do
    # Check SQL on the consuming process. The memory owner must never wait for a
    # transaction held by a publisher waiting to register its protected result.
    case GenServer.call(__MODULE__, {:get, ref}) do
      {:ok, scope, data} -> if authorized?(scope), do: data
      _ -> nil
    end
  end

  def clear(owner \\ self()), do: GenServer.call(__MODULE__, {:clear, owner})

  def bind(ref, digest) when is_reference(ref) and is_binary(digest) do
    with {:ok, binding, scope, mode} <- GenServer.call(__MODULE__, {:bind, ref, digest}),
         true <- authorized?(scope, mode) do
      {:ok, %{binding: binding}}
    else
      _ -> {:error, :unavailable}
    end
  end

  def bind(_, _), do: {:error, :unavailable}

  def resolve(binding, digest), do: resolve(binding, digest, :current)

  def resolve(binding, digest, {:editor, _} = ownership)
      when is_binary(binding) and is_binary(digest),
      do: resolve_target(binding, digest, ownership, :editor)

  def resolve(binding, digest, mode)
      when is_binary(binding) and is_binary(digest) and mode in [:current, :observe, :editor],
      do: resolve_target(binding, digest, mode, mode)

  def resolve(_, _, _), do: {:error, :unavailable}

  defp resolve_target(binding, digest, mode, auth_mode) do
    with {:ok, target} <- GenServer.call(__MODULE__, {:resolve, binding, digest, mode}),
         true <- authorized?(target, auth_mode) do
      {:ok, target}
    else
      _ -> {:error, :unavailable}
    end
  end

  # The protected editor holder calls this while admitting a fresh inspection.
  # Only its small authority lease (never the render payload) survives eviction.
  def retain_editor(binding, digest, handle),
    do: GenServer.call(__MODULE__, {:retain, binding, digest, handle})

  def release_editor(handle), do: GenServer.cast(__MODULE__, {:release, handle})

  # The caller may retire the last active editor. Keep only its exact origin
  # until this response's publication check; a crash or navigation drops it.
  def with_retirement(binding, digest, handle, fun) do
    with :ok <- GenServer.call(__MODULE__, {:retiring, binding, digest, handle}) do
      try do
        fun.()
      after
        release_editor({:retiring, handle})
      end
    end
  end

  @impl true
  def init(_), do: {:ok, []}

  @impl true
  def handle_call({:put, owner, scope, data}, _from, entries) do
    ref = make_ref()
    monitor = Process.monitor(owner)
    at = System.monotonic_time(:millisecond)
    timer = Process.send_after(self(), {:expire, ref}, at + @ttl, abs: true)
    {binding, leases} = prior_binding(entries, owner, scope, data)

    entry = %{
      ref: ref,
      binding: binding,
      leases: leases,
      thread: thread_id(data),
      owner: owner,
      scope: if(is_map(scope), do: Map.take(scope, @authority)),
      monitor: monitor,
      data: data,
      bytes: :erlang.external_size(data),
      at: at,
      timer: timer
    }

    # A new protected observation replaces this view's authority to act on its old reader.
    prior = Enum.map(entries, &supersede(&1, owner, binding))

    retained = trim([entry | prior])
    {:reply, ref, retained}
  end

  def handle_call({:get, ref}, {caller, _}, entries) do
    now = System.monotonic_time(:millisecond)

    case Enum.find(entries, &(&1.ref == ref)) do
      %{at: at, data: data, owner: owner} = entry when now - at < @ttl and not is_nil(data) ->
        if owner == caller or entry.scope == nil,
          do: {:reply, {:ok, entry.scope, data}, entries},
          else: {:reply, nil, entries}

      _ ->
        {:reply, nil, expire(entries, ref)}
    end
  end

  def handle_call({:bind, ref, digest}, {caller, _}, entries) do
    case Enum.find(entries, &(&1.owner == caller)) do
      %{
        ref: ^ref,
        data: %{"id" => thread, "messages" => rows},
        scope: %{session_digest: ^digest} = scope
      } = entry
      when is_binary(thread) and byte_size(thread) in 1..512 and is_list(rows) ->
        bind_entry(entry, entries, scope)

      %{ref: ^ref, scope: %{session_digest: ^digest} = scope, binding: binding, leases: leases}
      when not is_nil(binding) and map_size(leases) > 0 ->
        {:reply, {:ok, binding, scope, :editor}, entries}

      _ ->
        {:reply, :error, entries}
    end
  end

  def handle_call({:resolve, binding, digest, mode}, _, entries) do
    case Enum.find(entries, &(&1.binding == binding)) do
      %{scope: %{session_digest: ^digest} = scope} = entry ->
        {:reply, target(entry, scope, mode), entries}

      _ ->
        {:reply, :error, entries}
    end
  end

  def handle_call({mode, binding, digest, handle}, {holder, _}, entries)
      when mode in [:retain, :retiring] do
    with %{scope: %{session_digest: ^digest}} = e <- Enum.find(entries, &(&1.binding == binding)),
         {:ok, key} <- lease_key(mode, e, handle) do
      leased = %{e | leases: Map.put(e.leases, key, Process.monitor(holder))}
      retained = Enum.map(entries, &replace_entry(&1, leased))
      {:reply, :ok, retained}
    else
      _ -> {:reply, {:error, :unavailable}, entries}
    end
  end

  def handle_call({:clear, owner}, _from, entries) do
    {:reply, :ok, discard(entries, &(&1.owner == owner))}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _}, entries) do
    alive = discard(entries, &(&1.owner == pid))
    {:noreply, unlease(alive, fn _, mon -> mon == ref end)}
  end

  def handle_info({:expire, ref}, entries),
    do: {:noreply, expire(entries, ref)}

  @impl true
  def handle_cast({:release, handle}, entries),
    do: {:noreply, unlease(entries, fn id, _ -> id == handle end)}

  @impl true
  def format_status(_), do: %{state: :redacted}

  defp bind_entry(entry, entries, scope) do
    cond do
      live?(entry) ->
        binding = entry.binding || Ash.UUID.generate()
        retained = Enum.map(entries, &replace_binding(&1, entry.ref, binding))
        {:reply, {:ok, binding, scope, :observe}, retained}

      map_size(entry.leases) > 0 ->
        {:reply, {:ok, entry.binding, scope, :editor}, expire(entries, entry.ref)}

      true ->
        {:reply, :error, expire(entries, entry.ref)}
    end
  end

  defp replace_binding(%{ref: ref} = entry, ref, binding), do: %{entry | binding: binding}
  defp replace_binding(entry, _, _), do: entry

  defp replace_entry(%{ref: ref}, %{ref: ref} = updated), do: updated
  defp replace_entry(prior, _), do: prior

  defp thread_id(%{"id" => id}) when is_binary(id) and byte_size(id) in 1..512,
    do: :binary.copy(id)

  defp thread_id(_), do: nil

  defp reader_target(scope, data) do
    messages =
      Enum.with_index(data["messages"], 1)
      |> Enum.map(fn {row, n} ->
        %{
          id: row["id"],
          eligible?: row["draft"] == false,
          starred: row["starred"],
          position: n,
          sender: bounded_sender(row["from"])
        }
      end)

    Map.merge(scope, %{
      original_thread_id: data["id"],
      messages: messages,
      importance: importance(data["importance"])
    })
  end

  defp bounded_sender(v) when is_binary(v) and byte_size(v) <= 1024 do
    if String.valid?(v), do: :binary.copy(v)
  end

  defp bounded_sender(_), do: nil

  defp target(e, scope, :editor) do
    if map_size(e.leases) > 0 and Process.alive?(e.owner),
      do: {:ok, Map.put(scope, :original_thread_id, e.thread)},
      else: :error
  end

  defp target(e, scope, {:editor, key}) do
    if Map.has_key?(e.leases, key), do: target(e, scope, :editor), else: :error
  end

  defp target(e, scope, _),
    do: if(live?(e), do: {:ok, reader_target(scope, e.data)}, else: :error)

  defp lease_key(:retain, e, handle) do
    if live?(e) and map_size(e.leases) < 4 and not Map.has_key?(e.leases, handle),
      do: {:ok, handle},
      else: :error
  end

  defp lease_key(:retiring, e, handle) do
    key = {:retiring, handle}

    if Map.has_key?(e.leases, handle) and not Map.has_key?(e.leases, key),
      do: {:ok, key},
      else: :error
  end

  defp prior_binding(entries, owner, scope, %{"id" => thread, "messages" => _})
       when is_map(scope) do
    case Enum.find(entries, &(&1.owner == owner)) do
      %{binding: binding, scope: prior, thread: ^thread} = entry when not is_nil(binding) ->
        keys = [:account_id, :generation, :workspace_id, :membership_id, :session_digest]

        if (live?(entry) or map_size(entry.leases) > 0) and
             Map.take(prior, keys) == Map.take(scope, keys),
           do: {binding, entry.leases},
           else: {nil, %{}}

      _ ->
        {nil, %{}}
    end
  end

  defp prior_binding(_, _, _, _), do: {nil, %{}}

  defp supersede(%{owner: owner} = e, owner, new_binding) do
    if new_binding != e.binding, do: release_monitors(e.leases)
    %{e | leases: %{}, binding: nil}
  end

  defp supersede(e, _, _), do: e

  defp live?(e),
    do:
      e.data != nil and Process.alive?(e.owner) and
        System.monotonic_time(:millisecond) - e.at < @ttl

  defp importance("all"), do: :all
  defp importance("none"), do: :none
  defp importance("mixed"), do: :mixed
  defp importance("not_applicable"), do: :not_applicable
  defp importance(_), do: :unknown

  defp authorized?(scope, mode \\ :current)
  defp authorized?(nil, _), do: true

  defp authorized?(scope, mode) do
    actor = %{role: :local_owner}

    with {:ok, %{generation: generation, mailbox_revision: revision, status: :ready}} <-
           Mail.get_account(scope.account_id, actor: actor),
         true <-
           generation == scope.generation and
             (mode in [:observe, :editor] or revision == scope.mailbox_revision),
         true <- valid_session?(scope.session_digest) do
      workspace_authorized?(scope, actor)
    else
      _ -> false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp valid_session?(nil), do: true

  defp valid_session?(digest),
    do:
      match?(
        {:ok, %{digest: ^digest}},
        Monolith.Owner.verify_digest(digest, actor: %{role: :owner_auth_service})
      )

  defp workspace_authorized?(%{workspace_id: nil}, _actor), do: true

  defp workspace_authorized?(scope, actor) do
    case Mail.get_membership(scope.membership_id, actor: actor) do
      {:ok, %{workspace_id: workspace, account_id: account}} ->
        workspace == scope.workspace_id and account == scope.account_id

      _ ->
        false
    end
  end

  defp trim(entries) do
    now = System.monotonic_time(:millisecond)

    {keep, _bytes, _counts} =
      Enum.reduce(entries, {[], 0, %{}}, fn e, {keep, bytes, counts} ->
        count = Map.get(counts, e.owner, 0)

        if (e.data != nil and bytes + e.bytes <= @limit) && count < 4 && now - e.at < @ttl do
          {[e | keep], bytes + e.bytes, Map.put(counts, e.owner, count + 1)}
        else
          {evict(e) ++ keep, bytes, counts}
        end
      end)

    Enum.reverse(keep)
  end

  defp expire(entries, ref),
    do: Enum.flat_map(entries, fn e -> if e.ref == ref, do: evict(e), else: [e] end)

  defp evict(%{leases: leases} = e) when map_size(leases) > 0 do
    cancel_timer(e.timer)
    [%{e | data: nil, bytes: 0, timer: nil}]
  end

  defp evict(e) do
    dispose(e)
    []
  end

  defp unlease(entries, predicate) do
    Enum.flat_map(entries, fn e ->
      {released, kept} = Enum.split_with(e.leases, fn {id, mon} -> predicate.(id, mon) end)
      release_monitors(released)
      e = %{e | leases: Map.new(kept)}
      if e.data == nil and kept == [], do: evict(e), else: [e]
    end)
  end

  defp release_monitors(leases),
    do: Enum.each(leases, fn {_, ref} -> Process.demonitor(ref, [:flush]) end)

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(ref), do: Process.cancel_timer(ref)

  defp discard(entries, predicate) do
    Enum.reject(entries, fn entry ->
      if predicate.(entry) do
        dispose(entry)
        true
      else
        false
      end
    end)
  end

  defp dispose(entry) do
    release_monitors(entry.leases)
    cancel_timer(entry.timer)
    Process.demonitor(entry.monitor, [:flush])
  end
end
