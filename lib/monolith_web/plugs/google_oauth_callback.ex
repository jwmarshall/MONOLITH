defmodule MonolithWeb.Plugs.GoogleOAuthCallback do
  @moduledoc "Consumes OAuth before Phoenix instrumentation; the documented stock Bandit exception remains."
  import Plug.Conn
  alias Monolith.Mail.{ConnectionDiagnostics, OAuth, ReaderReturn}
  alias Monolith.Security.Vault
  alias MonolithWeb.Plugs.SensitivePath

  def init(opts), do: opts

  def call(conn, _) do
    if SensitivePath.matches?(conn, ["oauth", "google", "callback"]),
      do: callback(conn),
      else: conn
  end

  defp callback(conn) do
    path =
      case Vault.with_access(fn -> conn |> complete() |> destination() end) do
        {:error, :locked} -> destination(ConnectionDiagnostics.failure(:session, :locked))
        path -> path
      end

    conn = %{conn | query_string: "", params: %{}, query_params: %{}}

    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_resp_header("content-security-policy", "default-src 'none'; frame-ancestors 'none'")
    |> put_resp_header("location", path)
    |> send_resp(303, "")
    |> halt()
  end

  defp destination({:ok, %{capability: :write} = attempt}), do: reader(attempt, :enabled)
  defp destination({:error, _, %{capability: :write} = attempt}), do: reader(attempt, :declined)

  defp destination({:ok, %{capability: :gmail, origin: :onboarding}}),
    do: "/onboarding/calendar"

  defp destination({:ok, %{capability: :calendar, origin: :onboarding}}),
    do: "/onboarding/calendar"

  defp destination({:ok, %{capability: :calendar}}),
    do: "/connections/calendar?calendar=connected"

  defp destination({:ok, %{capability: :gmail, workspace_id: workspace}}),
    do: "/workspaces/" <> workspace <> "?gmail=connected"

  defp destination({:error, _failure, %{capability: :gmail, origin: :onboarding}}),
    do: "/onboarding/connect?notice=connection_failed"

  defp destination({:error, _failure, %{capability: :calendar, origin: :onboarding}}),
    do: "/onboarding/calendar?notice=calendar_failed"

  defp destination({:error, failure, _attempt}), do: destination({:error, failure})
  defp destination({:error, failure}), do: ConnectionDiagnostics.failure_path(failure)

  defp reader(attempt, notice) do
    generation =
      if notice == :enabled,
        do: Map.get(attempt, :published_generation),
        else: attempt.expected_generation

    with true <-
           is_binary(generation) and
             (notice != :enabled or generation != attempt.expected_generation),
         {:ok, ref} <-
           ReaderReturn.land(attempt.result_ref, reader_scope(attempt), {notice, generation}) do
      "/connections/gmail?reader_return=" <> ref
    else
      _ -> "/connections/gmail"
    end
  end

  defp reader_scope(attempt) do
    attempt
    |> Map.take([:session_digest, :workspace_id, :membership_id, :origin, :thread_id])
    |> Map.merge(%{
      account_id: attempt.expected_account_id,
      generation: attempt.expected_generation
    })
  end

  defp complete(%{method: "GET", query_string: query} = conn) when byte_size(query) <= 8192 do
    conn = fetch_session(conn)
    session = get_session(conn, :owner_session_token)
    params = URI.decode_query(query)

    with {:ok, _} <- verify(session),
         {:ok, state} <- step(:state, fn -> required(params, "state", 128) end),
         result = OAuth.complete(state, session, params),
         {:ok, _} <- verify(session) do
      bind_reader_session(result, session)
    end
  rescue
    _ -> ConnectionDiagnostics.failure(:callback, :unexpected)
  catch
    _, _ -> ConnectionDiagnostics.failure(:callback, :unexpected)
  end

  defp complete(_), do: ConnectionDiagnostics.failure(:callback, :invalid_callback)

  defp verify(session), do: step(:session, fn -> Monolith.Owner.verify_session(session) end)

  defp bind_reader_session({:ok, %{capability: :write} = attempt}, session),
    do: {:ok, Map.put(attempt, :session_digest, :crypto.hash(:sha256, session))}

  defp bind_reader_session({:error, failure, %{capability: :write} = attempt}, session),
    do: {:error, failure, Map.put(attempt, :session_digest, :crypto.hash(:sha256, session))}

  defp bind_reader_session(result, _), do: result

  defp step(stage, fun), do: ConnectionDiagnostics.step(stage, fun)

  defp required(params, key, max) do
    case params[key] do
      value when is_binary(value) and byte_size(value) >= 1 and byte_size(value) <= max ->
        {:ok, value}

      _ ->
        {:error, :invalid_callback}
    end
  end
end
