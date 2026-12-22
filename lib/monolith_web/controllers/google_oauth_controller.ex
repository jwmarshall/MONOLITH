defmodule MonolithWeb.GoogleOAuthController do
  @moduledoc "Explicit, CSRF-protected connection intent; callback bypasses request instrumentation."
  use MonolithWeb, :controller
  alias Monolith.Mail
  alias Monolith.Mail.{OAuth, ReaderReturn}
  alias Monolith.Security.Vault

  def create(conn, _params) do
    case Vault.with_access(fn -> start(conn) end) do
      {:error, :locked} -> redirect(conn, to: "/unlock")
      response -> response
    end
  end

  defp start(conn) do
    workspace = conn.body_params["workspace_id"]
    expected = conn.body_params["expected_account_id"]
    session = get_session(conn, :owner_session_token)

    with {:ok, capability} <- capability(conn.body_params["capability"]),
         {:ok, origin} <- origin(conn.body_params["origin"]),
         :ok <- workspace_scope(workspace, capability, origin, conn.assigns.current_actor),
         {:ok, generation} <- expected_account(expected, conn.assigns.current_actor, capability),
         {:ok, reader} <-
           reader_context(capability, origin, conn.body_params, generation, session),
         {:ok, url} <-
           OAuth.authorization_url(
             workspace,
             session,
             expected,
             capability,
             generation,
             origin,
             conn.body_params["membership_id"],
             reader
           ),
         %URI{scheme: "https", host: "accounts.google.com", userinfo: nil} <- URI.parse(url) do
      conn |> put_resp_header("location", url) |> send_resp(303, "")
    else
      _ ->
        conn
        |> put_flash(
          :error,
          "Google connection is unavailable. Complete the local Google setup first."
        )
        |> redirect(to: failure_path(conn.body_params))
    end
  end

  # Without a reader proof the account mailbox is the only possible return.
  defp reader_context(:write, _, %{"generation" => generation} = params, generation, _)
       when is_binary(generation) and not is_map_key(params, "reader_return"), do: {:ok, nil}

  defp reader_context(:write, origin, params, generation, session) do
    expected = %{
      session_digest: :crypto.hash(:sha256, session),
      account_id: params["expected_account_id"],
      generation: generation,
      origin: origin,
      workspace_id: params["workspace_id"],
      membership_id: params["membership_id"]
    }

    with true <- is_binary(generation) and generation == params["generation"],
         token when is_binary(token) and byte_size(token) in 1..2048 <- params["reader_return"],
         {:ok, %{thread_id: thread, result_ref: ref} = payload} <-
           Phoenix.Token.decrypt(MonolithWeb.Endpoint, "gmail-reader-return-v1", token,
             max_age: 600
           ),
         scope = Map.delete(payload, :result_ref),
         true <- Map.delete(scope, :thread_id) == expected,
         true <- is_binary(thread) and Regex.match?(~r/\A[A-Za-z0-9_-]{1,128}\z/, thread),
         {:ok, claimed} <- ReaderReturn.claim(ref, scope) do
      {:ok, %{thread_id: thread, result_ref: claimed}}
    else
      _ -> {:error, :invalid_request}
    end
  end

  defp reader_context(_, _, _, _, _), do: {:ok, nil}

  defp failure_path(params) do
    case {origin(params["origin"]), capability(params["capability"])} do
      {{:ok, :onboarding}, {:ok, :calendar}} ->
        "/onboarding/calendar?notice=calendar_failed"

      {{:ok, :onboarding}, {:ok, :gmail}} ->
        "/onboarding/connect?notice=connection_failed"

      _ ->
        if params["capability"] == "calendar",
          do: "/connections/calendar",
          else: "/connections/gmail"
    end
  end

  defp workspace_scope(nil, :write, :home, _), do: :ok

  defp workspace_scope(id, _, origin, actor)
       when origin in [:workspace, :connections, :onboarding] and is_binary(id) do
    case Monolith.Workspaces.get_workspace(id, actor: actor) do
      {:ok, %{id: ^id}} -> :ok
      _ -> {:error, :invalid_request}
    end
  end

  defp workspace_scope(_, _, _, _), do: {:error, :invalid_request}

  defp capability(nil), do: {:ok, :gmail}
  defp capability("gmail"), do: {:ok, :gmail}
  defp capability("calendar"), do: {:ok, :calendar}
  defp capability("write"), do: {:ok, :write}
  defp capability(_), do: {:error, :invalid_request}

  defp origin(nil), do: {:ok, :connections}
  defp origin("onboarding"), do: {:ok, :onboarding}
  defp origin("workspace"), do: {:ok, :workspace}
  defp origin("home"), do: {:ok, :home}
  defp origin(_), do: {:error, :invalid_request}

  defp expected_account(value, _, :gmail) when value in [nil, ""], do: {:ok, nil}
  defp expected_account(value, _, :calendar) when value in [nil, ""], do: {:error, :unavailable}

  defp expected_account(id, actor, capability) do
    case Mail.get_account(id, actor: actor) do
      {:ok, %{status: :disconnected}} when capability == :calendar -> {:error, :unavailable}
      {:ok, %{generation: generation}} -> {:ok, generation}
      _ -> {:error, :unavailable}
    end
  end
end
