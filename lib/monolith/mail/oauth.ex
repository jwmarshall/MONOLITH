defmodule Monolith.Mail.OAuth do
  @moduledoc "Bounded protected OAuth secrets; jobs own execution, this process only admits/claims/fences."
  use GenServer
  alias Monolith.Google.{Access, Credentials, Scopes}
  alias Monolith.Mail.{Account, ConnectionDiagnostics, OAuthExchange}
  alias Monolith.Security.Secret
  @ttl 600_000
  @owner %{role: :local_owner}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def client_change(fun) do
    if Process.whereis(__MODULE__) do
      with {:ok, ticket} <- call({:client_changing, self()}) do
        try do
          fun.()
        after
          call({:client_changed, ticket})
        end
      end
    else
      fun.()
    end
  end

  def begin(
        workspace,
        session,
        expected \\ nil,
        capability \\ :gmail,
        generation \\ nil,
        origin \\ :connections
      ) do
    with {:ok, state, verifier, _} <-
           start(workspace, session, expected, capability, generation, origin, nil, nil),
         do: {:ok, state, verifier}
  end

  def authorization_url(
        workspace,
        session,
        expected,
        capability,
        generation,
        origin,
        membership,
        reader
      ) do
    with {:ok, state, verifier, requested} <-
           start(workspace, session, expected, capability, generation, origin, membership, reader) do
      Access.provider().authorization_url(%{
        state: state,
        verifier: verifier,
        redirect_uri: callback_url(),
        capability: capability,
        requested: requested
      })
    end
  end

  defp start(workspace, session, expected, capability, generation, origin, membership, reader) do
    expected = if expected == "", do: nil, else: expected

    with true <- capability in [:gmail, :calendar, :write],
         {:ok, account} <- target(expected, generation, capability),
         {:ok, epoch} <- Credentials.active_epoch(),
         meta = %{
           membership_id: membership,
           thread_id: reader && reader.thread_id,
           result_ref: reader && reader.result_ref,
           client_epoch: epoch,
           requested: Scopes.request(capability, account)
         },
         true <-
           Access.authorized?(
             Map.merge(meta, %{
               account_id: expected,
               generation: generation,
               workspace_id: workspace,
               capability: capability,
               origin: origin
             }),
             :oauth
           ),
         {:ok, snapshot} <- connection_snapshot(expected) do
      call(
        {:begin, workspace, digest(session), expected, capability, generation, origin, snapshot,
         meta}
      )
    else
      false -> {:error, :invalid_request}
      error -> error
    end
  end

  defp target(nil, nil, :gmail), do: {:ok, nil}

  defp target(id, generation, _) when is_binary(id) and is_binary(generation) do
    case Monolith.Mail.get_account(id, actor: @owner) do
      {:ok, %{generation: ^generation}} = current -> current
      _ -> {:error, :wrong_account}
    end
  end

  defp target(_, _, _), do: {:error, :invalid_request}

  def cancel(state, session), do: call({:cancel, digest(state), digest(session)})

  def complete(state, session, params) do
    with {:ok, %{id: id}} <- admit(state, session, params),
         do: Monolith.OAuth.await(id, __MODULE__)
  end

  def admit(state, session, params) do
    with {:ok, _} <- Monolith.Owner.verify_session(session),
         {:ok, id} <- call({:prepare, digest(state), %Secret{value: {session, params}}}),
         {:ok, reference} <- enqueue(id) do
      {:ok, reference}
    else
      {:error, {_, _}} = error -> error
      _ -> ConnectionDiagnostics.failure(:state, :invalid_state)
    end
  end

  defp enqueue(id) do
    case Monolith.OAuth.exchange(id, :google, actor: @owner) do
      {:ok, _} = accepted ->
        accepted

      _ ->
        call({:settle, id, {:error, {:connection, :unavailable}}})
        {:error, :unavailable}
    end
  end

  def result(id), do: call({:result, id})

  def exchanging?(attempt),
    do: call({:authorized, attempt.id, proof_binding(attempt), :check}) == :ok

  def authorize_publication(attempt),
    do: call({:authorized, attempt.id, proof_binding(attempt), :consume})

  defp proof_binding(attempt),
    do:
      Map.take(attempt, [
        :session_digest,
        :expected_account_id,
        :workspace_id,
        :membership_id,
        :client_epoch,
        :expected_generation,
        :requested,
        :origin,
        :capability,
        :connection_snapshot,
        :callback_url,
        :result_ref,
        :thread_id
      ])

  def execute(id) do
    result =
      case call({:claim, id}) do
        {:ok, %Secret{value: attempt}} ->
          OAuthExchange.execute(attempt, attempt.params, attempt.session)

        _ ->
          ConnectionDiagnostics.failure(:state, :reconnect)
      end

    call({:settle, id, result})
    result
  rescue
    _ -> ConnectionDiagnostics.failure(:callback, :unexpected)
  catch
    _, _ -> ConnectionDiagnostics.failure(:state, :reconnect)
  end

  @impl true
  def init(_), do: {:ok, %{}}

  @impl true
  def handle_call({:client_changing, owner}, _, attempts) do
    if changing?() do
      {:reply, {:error, :unavailable}, attempts}
    else
      ticket = make_ref()
      Process.put(:client_change, {ticket, Process.monitor(owner)})
      {:reply, {:ok, ticket}, %{}}
    end
  end

  def handle_call({:client_changed, ticket}, _, attempts) do
    case Process.get(:client_change) do
      {^ticket, monitor} ->
        Process.demonitor(monitor, [:flush])
        Process.delete(:client_change)

      _ ->
        :ok
    end

    {:reply, :ok, attempts}
  end

  def handle_call(
        {:begin, workspace, session, expected, capability, generation, origin, snapshot, meta},
        _,
        attempts
      ) do
    attempts = live(attempts)

    if changing?() or map_size(attempts) >= 100 do
      {:reply, {:error, :busy}, attempts}
    else
      state = random()
      verifier = random()

      attempt = %{
        id: Ash.UUID.generate(),
        workspace_id: workspace,
        session_digest: session,
        expected_account_id: expected,
        capability: capability,
        expected_generation: generation,
        origin: origin,
        verifier: %Secret{value: verifier},
        connection_snapshot: snapshot,
        callback_url: callback_url(),
        status: :pending,
        expires: now() + @ttl
      }

      {:reply, {:ok, state, verifier, meta.requested},
       Map.put(attempts, digest(state), Map.merge(attempt, meta))}
    end
  end

  def handle_call({:cancel, state, session}, _, attempts) do
    case live(attempts)[state] do
      %{status: :connected} ->
        {:reply, {:error, :already_authorized}, attempts}

      %{status: :settled} ->
        {:reply, {:error, :invalid_state}, Map.delete(attempts, state)}

      attempt ->
        reply =
          if attempt && attempt.session_digest == session,
            do: {:ok, public(attempt)},
            else: {:error, :invalid_state}

        {:reply, reply, Map.delete(attempts, state)}
    end
  end

  def handle_call({:prepare, state, %Secret{value: {session, params}}}, _, attempts) do
    case live(attempts)[state] do
      %{status: :pending, session_digest: bound} = attempt ->
        if bound == digest(session) do
          prepared =
            Map.merge(attempt, %{
              status: :queued,
              session: %Secret{value: session},
              params: %Secret{value: params}
            })

          {:reply, {:ok, attempt.id}, Map.put(attempts, state, prepared)}
        else
          {:reply, {:error, :invalid_state}, Map.delete(attempts, state)}
        end

      _ ->
        {:reply, {:error, :invalid_state}, attempts}
    end
  end

  def handle_call({:claim, id}, _, attempts) do
    case find(live(attempts), id) do
      {key, %{status: :queued} = attempt} ->
        if current?(attempt) do
          secret =
            attempt
            |> Map.merge(%{
              verifier: attempt.verifier.value,
              session: attempt.session.value,
              params: attempt.params.value
            })

          claimed = Map.drop(attempt, [:verifier, :params]) |> Map.put(:status, :exchanging)
          {:reply, {:ok, %Secret{value: secret}}, Map.put(attempts, key, claimed)}
        else
          {:reply, {:error, :expired}, Map.delete(attempts, key)}
        end

      _ ->
        {:reply, {:error, :expired}, attempts}
    end
  end

  def handle_call({:authorized, id, proof, mode}, _, attempts) do
    case find(attempts, id) do
      {key, %{status: :exchanging} = attempt} ->
        authorize(attempt, proof, mode, attempts, key)

      _ ->
        {:reply, {:error, :expired}, attempts}
    end
  end

  def handle_call({:settle, id, result}, _, attempts) do
    case find(attempts, id) do
      {key, attempt} ->
        settled =
          public(attempt)
          |> Map.merge(%{
            id: id,
            session_digest: attempt.session_digest,
            status: :settled,
            result: safe_result(result, attempt),
            expires: now() + @ttl
          })

        {:reply, :ok, Map.put(attempts, key, settled)}

      _ ->
        {:reply, :ok, attempts}
    end
  end

  def handle_call({:result, id}, _, attempts) do
    result =
      case find(live(attempts), id) do
        {_, %{result: result}} -> result
        {_, _} -> :pending
        _ -> {:error, {:state, :reconnect}}
      end

    {:reply, result, live(attempts)}
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, _owner, _reason}, attempts) do
    case Process.get(:client_change) do
      {_, ^monitor} -> Process.delete(:client_change)
      _ -> :ok
    end

    {:noreply, attempts}
  end

  @impl true
  def format_status(_), do: %{state: :redacted, message: :redacted, reason: :redacted}

  defp authorize(attempt, proof, mode, attempts, key) do
    if current?(attempt) and proof_binding(attempt) == proof do
      next = if mode == :consume, do: Map.put(attempt, :status, :connected), else: attempt
      {:reply, :ok, Map.put(attempts, key, next)}
    else
      {:reply, {:error, :reconnect}, Map.delete(attempts, key)}
    end
  end

  defp safe_result({:ok, %{published_generation: generation}}, %{capability: :write} = attempt),
    do: {:ok, Map.put(public(attempt), :published_generation, generation)}

  defp safe_result({:ok, _}, attempt), do: {:ok, public(attempt)}
  defp safe_result({:error, failure, _}, attempt), do: {:error, failure, public(attempt)}
  defp safe_result({:error, failure}, attempt), do: {:error, failure, public(attempt)}
  defp safe_result(_, attempt), do: {:error, {:callback, :unavailable}, public(attempt)}

  defp public(attempt),
    do:
      Map.take(attempt, [
        :workspace_id,
        :membership_id,
        :result_ref,
        :thread_id,
        :capability,
        :origin,
        :expected_account_id,
        :expected_generation
      ])

  defp current?(attempt),
    do:
      attempt.expires > now() and callback_url() == attempt.callback_url and
        match?({:ok, _}, Monolith.Owner.verify_session(attempt.session.value))

  defp changing?, do: not is_nil(Process.get(:client_change))

  defp callback_url,
    do:
      Application.get_env(:monolith, :gmail, [])
      |> Keyword.get(:redirect_uri, "http://localhost:4000/oauth/google/callback")

  defp live(attempts), do: Map.filter(attempts, fn {_, a} -> a.expires > now() end)
  defp find(attempts, id), do: Enum.find(attempts, fn {_, a} -> a.id == id end)
  defp now, do: System.monotonic_time(:millisecond)
  defp random, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  defp digest(value) when is_binary(value), do: :crypto.hash(:sha256, value)
  defp digest(_), do: :crypto.hash(:sha256, "invalid")

  defp connection_snapshot(expected) when expected in [nil, ""] do
    case Account
         |> Ash.Query.select([:id, :subject, :generation])
         |> Ash.Query.limit(101)
         |> Ash.read(actor: @owner) do
      {:ok, accounts} when length(accounts) <= 100 ->
        snapshot =
          Map.new(accounts, fn account ->
            {digest(account.subject), %{id: account.id, generation: account.generation}}
          end)

        {:ok, %Secret{value: snapshot}}

      _ ->
        {:error, :unavailable}
    end
  end

  defp connection_snapshot(_expected), do: {:ok, %Secret{value: nil}}

  defp call(message) do
    GenServer.call(__MODULE__, message, 30_000)
  catch
    :exit, _ -> {:error, :unavailable}
  end
end
