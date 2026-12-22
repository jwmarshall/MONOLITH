defmodule Monolith.Mail.OAuthExchange do
  @moduledoc "Google consent exchange executed exclusively by the admitted OAuth worker."
  alias Monolith.Google.Access
  alias Monolith.Mail.ConnectionDiagnostics
  @owner %{role: :local_owner}

  def execute(attempt, params, session) do
    with :ok <- step(:consent, fn -> consent(params) end),
         :ok <- step(:account_binding, fn -> current_onboarding(attempt) end),
         {:ok, code} <- step(:code, fn -> required(params, "code", 4096) end),
         {:ok, account} <- exchange(attempt, code, session),
         :ok <- step(:connection, fn -> continue_onboarding(attempt) end) do
      {:ok, Map.put(public(attempt), :published_generation, account.generation)}
    else
      {:error, failure} -> {:error, failure, public(attempt)}
    end
  rescue
    _ -> attempt_failure(attempt)
  catch
    _, _ -> attempt_failure(attempt)
  end

  defp exchange(attempt, code, session) do
    result =
      Access.exchange(attempt, code, fn ->
        with :ok <- current_onboarding(attempt),
             {:ok, _} <- Monolith.Owner.verify_session(session),
             do: :ok
      end)

    case result do
      {:ok, _} = success ->
        success

      {:error, r} when r in [:wrong_account, :revoked] ->
        ConnectionDiagnostics.failure(:account_binding, :wrong_account)

      {:error, :forbidden} ->
        ConnectionDiagnostics.failure(:consent, :forbidden)

      {:error, :reconnect} ->
        ConnectionDiagnostics.failure(:refresh_token, :reconnect)

      {:error, {:identity, r}} ->
        ConnectionDiagnostics.failure(:identity, r)

      {:error, {:keychain, r}} ->
        ConnectionDiagnostics.failure(:keychain, r)

      {:error, r} ->
        ConnectionDiagnostics.failure(:token_exchange, r)

      _ ->
        ConnectionDiagnostics.failure(:connection, :unavailable)
    end
  end

  defp attempt_failure(attempt) do
    {:error, failure} = ConnectionDiagnostics.failure(:callback, :unexpected)
    {:error, failure, public(attempt)}
  end

  defp continue_onboarding(%{origin: :onboarding} = attempt) do
    case Ash.transact(Monolith.Onboarding.State, fn -> advance_onboarding(attempt) end) do
      {:ok, result} -> result
      {:error, _} -> {:error, :unavailable}
    end
  end

  defp continue_onboarding(_), do: :ok

  defp advance_onboarding(attempt) do
    with :ok <- onboarding_workspace(attempt),
         {:ok, _} <- Monolith.Onboarding.continue(:connect, actor: @owner) do
      :ok
    end
  end

  defp current_onboarding(%{origin: :onboarding, capability: :calendar} = attempt) do
    with :ok <- onboarding_workspace(attempt),
         {:ok, %{id: id, generation: generation}} <-
           Monolith.Onboarding.connection(actor: @owner),
         true <- id == attempt.expected_account_id and generation == attempt.expected_generation do
      :ok
    else
      _ -> {:error, :wrong_account}
    end
  end

  defp current_onboarding(%{origin: :onboarding} = attempt), do: onboarding_workspace(attempt)
  defp current_onboarding(_), do: :ok

  defp onboarding_workspace(%{workspace_id: workspace_id}) do
    case Monolith.Onboarding.progress(actor: @owner) do
      {:ok, %{workspace_id: ^workspace_id}} -> :ok
      _ -> {:error, :wrong_account}
    end
  end

  defp step(stage, fun), do: ConnectionDiagnostics.step(stage, fun)

  defp consent(params), do: if(is_nil(params["error"]), do: :ok, else: {:error, :denied})

  defp required(params, key, max) do
    case params[key] do
      value when is_binary(value) and byte_size(value) >= 1 and byte_size(value) <= max ->
        {:ok, value}

      _ ->
        {:error, :invalid_callback}
    end
  end

  defp public(attempt),
    do:
      Map.take(attempt, [
        :workspace_id,
        :membership_id,
        :capability,
        :origin,
        :expected_account_id,
        :expected_generation
      ])
end
