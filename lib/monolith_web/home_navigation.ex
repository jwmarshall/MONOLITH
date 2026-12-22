defmodule MonolithWeb.HomeNavigation do
  @moduledoc "Local, account-scoped destinations shared by links and LiveView navigation."

  def workspace_path(id), do: "/workspaces/" <> segment(id)
  def account_path(id), do: "/accounts/" <> segment(id) <> "/mail"

  def github_activity_path(workspace_id, organization_id),
    do: workspace_path(workspace_id) <> "/github/" <> segment(organization_id)

  def connections_path(provider \\ :index)
  def connections_path(:index), do: "/connections"
  def connections_path(provider), do: "/connections/#{provider}"

  def mail_path(mail, changes \\ %{}) do
    changed_thread? =
      Map.has_key?(changes, :thread_id) && changes.thread_id != Map.get(mail, :thread_id)

    mail = Map.merge(mail, changes)

    base =
      if mail.scope == :home,
        do: account_path(mail.account_id),
        else:
          workspace_path(mail.workspace_id) <> "/accounts/" <> segment(mail.account_id) <> "/mail"

    thread_id = Map.get(mail, :thread_id)
    base = if thread_id, do: base <> "/threads/" <> segment(thread_id), else: base
    draft = !changed_thread? && thread_id && Map.get(mail, :draft)

    if draft do
      query(base, draft: draft, membership: Map.get(mail, :draft_membership))
    else
      query(base, q: Map.get(mail, :query), page_token: Map.get(mail, :page_token))
    end
  end

  def current(%{assigns: %{destination: destination}}), do: path(destination)

  def path(%{action: :index}), do: "/"
  def path(%{action: :workspaces}), do: "/workspaces"
  def path(%{action: :settings}), do: "/settings"
  def path(%{action: :setting, section: section}), do: "/settings/#{section}"
  def path(%{action: :connections}), do: connections_path()
  def path(%{action: :connection, provider: provider}), do: connections_path(provider)

  def path(%{action: :scenes, page: page, attempt_page: attempt_page}) do
    query("/scenes",
      page: if(page > 1, do: page),
      attempt_page: if(attempt_page > 1, do: attempt_page)
    )
  end

  def path(%{action: :workspace, workspace_id: id}), do: workspace_path(id)

  def path(%{action: :workspace_github, workspace_id: workspace, organization_id: organization}),
    do: github_activity_path(workspace, organization)

  def path(%{action: :integration_add, workspace_id: id}),
    do: workspace_path(id) <> "/integrations"

  def path(%{action: action} = destination)
      when action in [:inbox, :thread, :workspace_inbox, :workspace_thread] do
    destination
    |> Map.put(:scope, if(action in [:inbox, :thread], do: :home, else: :workspace))
    |> mail_path()
  end

  @doc "Projects compatibility flags from the one authoritative parsed destination."
  def put(socket, action, params) when is_atom(action) do
    {:ok, destination} = destination(action, params)
    put(socket, destination)
  end

  def put(socket, action) when is_atom(action), do: put(socket, action, %{})

  def put(socket, %{action: action} = destination) do
    Phoenix.Component.assign(socket,
      destination: destination,
      home: action == :index,
      settings: action in [:settings, :setting],
      settings_view: if(action == :setting, do: destination.section, else: :index),
      scenes: action == :scenes,
      github_activity: action == :workspace_github,
      connections: action in [:connections, :connection],
      connection_view: if(action == :connection, do: destination.provider, else: :index)
    )
  end

  def directory?(%{action: action}), do: action in [:index, :workspaces]

  @doc "Parses accepted mail navigation context; invalid context fails without changing destination."
  def from_mail(socket) do
    mail = socket.assigns.mail

    action = mail_action(mail, socket.assigns.destination.action)

    if action in [
         :workspace,
         :integration_add,
         :inbox,
         :thread,
         :workspace_inbox,
         :workspace_thread
       ] do
      params = %{
        "workspace_id" => mail.workspace_id,
        "account_id" => mail.account_id,
        "draft" => Map.get(mail, :draft),
        "membership" => Map.get(mail, :draft_membership),
        "thread_id" => mail.thread_id,
        "q" => mail.query,
        "page_token" => mail.page_token
      }

      case destination(action, params) do
        {:ok, destination} -> {:ok, put(socket, destination)}
        _ -> :error
      end
    else
      {:ok, socket}
    end
  end

  defp mail_action(%{account_id: id, scope: :home, thread_id: nil}, _fallback)
       when not is_nil(id),
       do: :inbox

  defp mail_action(%{account_id: id, scope: :home}, _fallback) when not is_nil(id),
    do: :thread

  defp mail_action(%{account_id: id, thread_id: nil}, _fallback) when not is_nil(id),
    do: :workspace_inbox

  defp mail_action(%{account_id: id}, _fallback) when not is_nil(id),
    do: :workspace_thread

  defp mail_action(%{adding: true, workspace_id: id}, _fallback) when not is_nil(id),
    do: :integration_add

  defp mail_action(%{workspace_id: id}, _fallback) when not is_nil(id), do: :workspace
  defp mail_action(_mail, fallback), do: fallback

  # Accept old bookmarks, but never generate query-string navigation again.
  def destination(:index, %{"connections" => provider})
      when provider in ["gmail", "calendar", "gemini", "github"],
      do: destination(:connection, %{"provider" => provider})

  def destination(:index, %{"calendar" => _}),
    do: destination(:connection, %{"provider" => "calendar"})

  def destination(:index, %{"workspace" => id}),
    do: destination(:workspace, %{"workspace_id" => id})

  def destination(:index, %{"gmail" => _}),
    do: destination(:connection, %{"provider" => "gmail"})

  def destination(action, params) do
    params = Map.take(params, keys(action))

    with {:ok, provider} <- provider(params),
         {:ok, section} <- section(params),
         {:ok, page} <- page(params),
         {:ok, attempt_page} <- attempt_page(params),
         {:ok, query} <- text(params["q"], 1024),
         {:ok, token} <- text(params["page_token"], 2048),
         {:ok, thread} <- thread(params["thread_id"]),
         {:ok, workspace} <- uuid(params["workspace_id"]),
         {:ok, draft} <- locator(params["draft"]),
         {:ok, membership} <- locator(params["membership"]),
         true <- is_nil(membership) || (action == :workspace_thread && is_binary(draft)),
         true <- action != :workspace_thread || is_nil(draft) || is_binary(membership),
         {:ok, account} <- uuid(params["account_id"]),
         {:ok, organization} <- uuid(params["organization_id"]) do
      {:ok,
       %{
         action: action,
         provider: if(action == :connections, do: :index, else: provider),
         section: section,
         page: page,
         attempt_page: attempt_page,
         workspace_id: workspace,
         account_id: account,
         organization_id: organization,
         query: if(is_nil(draft), do: query),
         page_token: if(is_nil(draft), do: token),
         draft: draft,
         draft_membership: membership,
         thread_id: thread
       }}
    else
      _ -> :error
    end
  end

  defp keys(:connection), do: ["provider"]
  defp keys(:setting), do: ["section"]
  defp keys(:scenes), do: ["page", "attempt_page"]
  defp keys(action) when action in [:workspace, :integration_add], do: ["workspace_id"]
  defp keys(:workspace_github), do: ["workspace_id", "organization_id"]
  defp keys(:inbox), do: ["account_id", "q", "page_token"]
  defp keys(:thread), do: ["account_id", "thread_id", "q", "page_token", "draft", "membership"]
  defp keys(:workspace_inbox), do: ["workspace_id", "account_id", "q", "page_token"]

  defp keys(:workspace_thread),
    do: ["workspace_id", "account_id", "thread_id", "q", "page_token", "draft", "membership"]

  defp keys(_action), do: []

  defp provider(%{"provider" => provider})
       when provider in ["google", "gmail", "gemini", "calendar", "github"],
       do:
         {:ok,
          Map.fetch!(
            %{
              "google" => :google,
              "gmail" => :gmail,
              "gemini" => :gemini,
              "calendar" => :calendar,
              "github" => :github
            },
            provider
          )}

  defp provider(%{"provider" => _}), do: :error
  defp provider(_), do: {:ok, :gmail}

  defp section(%{"section" => section}) when section in ["focus", "startup", "cache"],
    do: {:ok, Map.fetch!(%{"focus" => :focus, "startup" => :startup, "cache" => :cache}, section)}

  defp section(%{"section" => _}), do: :error
  defp section(_), do: {:ok, :index}

  defp page(%{"page" => page}) when is_binary(page) and byte_size(page) <= 8 do
    case Integer.parse(page) do
      {number, ""} when number > 0 and number <= 1_000_000 -> {:ok, number}
      _ -> :error
    end
  end

  defp page(%{"page" => _}), do: :error
  defp page(_), do: {:ok, 1}

  defp attempt_page(%{"attempt_page" => value}), do: page(%{"page" => value})
  defp attempt_page(_), do: {:ok, 1}

  defp thread(nil), do: {:ok, nil}

  defp thread(value) when is_binary(value) do
    if byte_size(value) <= 128 && Regex.match?(~r/\A[a-zA-Z0-9_-]+\z/, value),
      do: {:ok, value},
      else: :error
  end

  defp thread(_), do: :error

  defp text(nil, _max), do: {:ok, nil}

  defp text(value, max) when is_binary(value) and byte_size(value) <= max * 4 do
    if String.valid?(value) && String.length(value) <= max &&
         !String.contains?(value, ["\u0000", "\r", "\n"]),
       do: {:ok, if(value == "", do: nil, else: value)},
       else: :error
  end

  defp text(_, _), do: :error
  defp locator(nil), do: {:ok, nil}
  defp locator(value) when is_binary(value) and byte_size(value) == 36, do: Ecto.UUID.cast(value)
  defp locator(_), do: :error

  defp uuid(nil), do: {:ok, nil}
  defp uuid(value) when is_binary(value), do: Ecto.UUID.cast(value)
  defp uuid(_), do: :error

  defp segment(value), do: URI.encode(value, &URI.char_unreserved?/1)

  defp query(path, values) do
    case Enum.reject(values, fn {_key, value} -> is_nil(value) end) do
      [] -> path
      values -> path <> "?" <> URI.encode_query(values)
    end
  end
end
