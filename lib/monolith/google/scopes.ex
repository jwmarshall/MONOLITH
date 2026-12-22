defmodule Monolith.Google.Scopes do
  @moduledoc "Exact Google consent sets. A wider remote grant never widens local authority."
  @base ["openid", "email", "https://www.googleapis.com/auth/gmail.readonly"]
  @write "https://www.googleapis.com/auth/gmail.modify"
  @calendar [
    "https://www.googleapis.com/auth/calendar.calendarlist.readonly",
    "https://www.googleapis.com/auth/calendar.events.readonly"
  ]
  @email "https://www.googleapis.com/auth/userinfo.email"

  def request(:gmail, _), do: %{write: false, calendar: false}
  def request(:write, account), do: %{write: true, calendar: account.calendar_enabled}
  def request(:calendar, account), do: %{write: account.write_enabled, calendar: true}

  def list(%{write: write, calendar: calendar}) when is_boolean(write) and is_boolean(calendar),
    do: @base ++ if(write, do: [@write], else: []) ++ if(calendar, do: @calendar, else: [])

  def covers?(%{scopes: scopes}, required) when is_list(scopes) do
    normalized = MapSet.new(scopes, fn scope -> if scope == @email, do: "email", else: scope end)
    Enum.all?(list(required), &MapSet.member?(normalized, &1))
  end

  def covers?(_, _), do: false

  def surviving(account, %{scopes: _} = tokens) do
    read = covers?(tokens, %{write: false, calendar: false})

    %{
      read: read,
      write: account.write_enabled and covers?(tokens, %{write: true, calendar: false}),
      calendar: account.calendar_enabled and covers?(tokens, %{write: false, calendar: true})
    }
  end

  def surviving(account, _),
    do: %{read: true, write: account.write_enabled, calendar: account.calendar_enabled}
end
