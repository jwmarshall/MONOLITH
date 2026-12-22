defmodule Monolith.TestSupport.OnboardingKeychain do
  @moduledoc false
  use Agent

  def start_link(_opts),
    do:
      Agent.start_link(fn -> %{items: %{}, writes: 0, failure: nil, calls: []} end,
        name: __MODULE__
      )

  def put(account, value, service) do
    Agent.get_and_update(__MODULE__, fn state ->
      if state.failure do
        {{:error, state.failure}, state}
      else
        {:ok,
         %{
           state
           | items: Map.put(state.items, {account, service}, value),
             writes: state.writes + 1
         }}
      end
    end)
  end

  def get(account, service) do
    Agent.get(__MODULE__, fn state ->
      if state.failure,
        do: {:error, state.failure},
        else: Map.fetch(state.items, {account, service}) |> found()
    end)
  end

  def delete(account, service),
    do: Agent.update(__MODULE__, &%{&1 | items: Map.delete(&1.items, {account, service})})

  def writes, do: Agent.get(__MODULE__, & &1.writes)
  def fail(reason), do: Agent.update(__MODULE__, &%{&1 | failure: reason})
  def calls, do: Agent.get(__MODULE__, & &1.calls)
  def record(call), do: Agent.update(__MODULE__, &%{&1 | calls: &1.calls ++ [call]})
  defp found({:ok, value}), do: {:ok, value}
  defp found(:error), do: {:error, :not_found}
end

defmodule Monolith.TestSupport.OnboardingGoogleTransport do
  @moduledoc false
  @behaviour Monolith.Integrations.Google.Transport

  alias Monolith.TestSupport.OnboardingKeychain

  @base_scope "openid email https://www.googleapis.com/auth/gmail.readonly"
  @calendar_scope @base_scope <>
                    " https://www.googleapis.com/auth/calendar.calendarlist.readonly" <>
                    " https://www.googleapis.com/auth/calendar.events.readonly"
  @mail_refresh "synthetic-mail-refresh"
  @calendar_refresh "synthetic-refresh"

  @impl true
  def request(%{host: "oauth2.googleapis.com", path: "/token", method: "POST", body: body}, _opts) do
    case URI.decode_query(body) do
      %{"grant_type" => "authorization_code", "code" => "synthetic-code"} ->
        token(:exchange, "synthetic-mail-access", @base_scope, @mail_refresh)

      %{"grant_type" => "authorization_code", "code" => "synthetic-calendar-code"} ->
        token(:exchange, "synthetic-calendar-access", @calendar_scope, @calendar_refresh)

      %{"grant_type" => "refresh_token", "refresh_token" => @mail_refresh} ->
        token(:refresh, "refreshed-mail-access", @base_scope)

      %{"grant_type" => "refresh_token", "refresh_token" => @calendar_refresh} ->
        token(:refresh, "refreshed-calendar-access", @calendar_scope)

      _ ->
        json(%{error: "invalid_grant"}, 400)
    end
  end

  def request(
        %{host: "openidconnect.googleapis.com", path: "/v1/userinfo", method: "GET"} = req,
        _opts
      ) do
    OnboardingKeychain.record(:identity)

    case bearer(req) do
      token
      when token in [
             "synthetic-mail-access",
             "synthetic-calendar-access",
             "refreshed-mail-access",
             "refreshed-calendar-access"
           ] ->
        json(%{
          sub: "synthetic-onboarding-subject",
          email: "synthetic@example.invalid",
          email_verified: true
        })

      _ ->
        json(%{error: "invalid_token"}, 401)
    end
  end

  def request(
        %{
          host: "www.googleapis.com",
          path: "/calendar/v3/users/me/calendarList?" <> _,
          method: "GET"
        } = req,
        _opts
      ) do
    OnboardingKeychain.record(:calendars)

    calendar_json(req, %{
      items: [
        %{id: "primary", summary: "Synthetic primary", selected: true},
        %{id: "shared@example.invalid", summary: "Synthetic shared", selected: false}
      ]
    })
  end

  def request(
        %{host: "www.googleapis.com", path: "/calendar/v3/calendars/" <> _, method: "GET"} = req,
        _opts
      ) do
    OnboardingKeychain.record(:events)
    calendar_json(req, %{items: []})
  end

  def request(_request, _opts) do
    OnboardingKeychain.record(:unexpected_request)
    {:error, :transport_error}
  end

  defp token(call, access, scope, refresh \\ nil) do
    OnboardingKeychain.record(call)
    data = %{access_token: access, scope: scope, expires_in: 3600, token_type: "Bearer"}
    json(if refresh, do: Map.put(data, :refresh_token, refresh), else: data)
  end

  defp calendar_json(req, data) do
    if bearer(req) in ["synthetic-calendar-access", "refreshed-calendar-access"],
      do: json(data),
      else: json(%{error: "insufficient_scope"}, 403)
  end

  defp bearer(%{headers: headers}) do
    case List.keyfind(headers, "authorization", 0) do
      {_, "Bearer " <> token} -> token
      _ -> nil
    end
  end

  defp json(value, status \\ 200) do
    {:ok,
     %{
       status: status,
       headers: [{"content-type", "application/json"}],
       body: Jason.encode!(value)
     }}
  end
end
