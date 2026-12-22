defmodule MonolithWeb.HomeNavigationTest do
  use ExUnit.Case, async: true

  alias MonolithWeb.HomeNavigation

  test "current URL reads only the parsed destination, not conflicting page or mail projections" do
    {:ok, destination} = HomeNavigation.destination(:settings, %{})

    socket = %{
      assigns: %{
        destination: destination,
        home: true,
        settings: false,
        scenes: true,
        connections: true,
        connection_view: :github,
        selected: %{id: Ash.UUID.generate()},
        mail: %{account_id: Ash.UUID.generate()}
      }
    }

    assert HomeNavigation.current(socket) == "/settings"
  end

  test "parsed destinations generate the existing deep-link paths and query context" do
    workspace = Ash.UUID.generate()
    account = Ash.UUID.generate()

    params = %{
      "workspace_id" => workspace,
      "account_id" => account,
      "thread_id" => "synthetic-thread",
      "q" => "from:sender@example.test",
      "page_token" => "synthetic-page"
    }

    for {action, path} <- [
          {:index, "/"},
          {:workspaces, "/workspaces"},
          {:settings, "/settings"},
          {:connections, "/connections"},
          {:workspace, "/workspaces/#{workspace}"},
          {:integration_add, "/workspaces/#{workspace}/integrations"}
        ] do
      assert {:ok, destination} = HomeNavigation.destination(action, params)
      assert HomeNavigation.path(destination) == path
    end

    assert {:ok, thread} = HomeNavigation.destination(:workspace_thread, params)
    uri = URI.parse(HomeNavigation.path(thread))

    assert uri.path ==
             "/workspaces/#{workspace}/accounts/#{account}/mail/threads/synthetic-thread"

    assert URI.decode_query(uri.query) == %{
             "q" => params["q"],
             "page_token" => params["page_token"]
           }

    assert {:ok, scenes} =
             HomeNavigation.destination(:scenes, %{"page" => "2", "attempt_page" => "3"})

    assert HomeNavigation.path(scenes) == "/scenes?page=2&attempt_page=3"
    assert {:ok, provider} = HomeNavigation.destination(:connection, %{"provider" => "calendar"})
    assert HomeNavigation.path(provider) == "/connections/calendar"
  end

  test "draft history contains only the opaque link and exact workspace membership; list navigation drops both" do
    params = %{
      "workspace_id" => Ash.UUID.generate(),
      "account_id" => Ash.UUID.generate(),
      "thread_id" => "original-thread",
      "draft" => Ash.UUID.generate(),
      "membership" => Ash.UUID.generate(),
      "q" => "private-sentinel",
      "page_token" => "private-token"
    }

    assert {:ok, reader} = HomeNavigation.destination(:workspace_thread, params)
    uri = URI.parse(HomeNavigation.path(reader))
    assert URI.decode_query(uri.query) == Map.take(params, ["draft", "membership"])
    assert is_nil(reader.query) && is_nil(reader.page_token)
    mail = Map.put(reader, :scope, :workspace)
    assert is_nil(URI.parse(HomeNavigation.mail_path(mail, %{thread_id: nil})).query)
    local_mail = Map.merge(mail, %{query: "is:starred", page_token: "previous-page"})
    assert HomeNavigation.mail_path(local_mail) == HomeNavigation.mail_path(mail)
    back = HomeNavigation.mail_path(local_mail, %{thread_id: nil})

    assert URI.decode_query(URI.parse(back).query) == %{
             "q" => "is:starred",
             "page_token" => "previous-page"
           }

    refute HomeNavigation.mail_path(mail, %{thread_id: "another-thread"}) =~ params["draft"]

    assert :error =
             HomeNavigation.destination(:workspace_thread, Map.delete(params, "membership"))

    assert :error =
             HomeNavigation.destination(
               :thread,
               Map.put(params, "draft", "recipient@example.test")
             )

    assert :error = HomeNavigation.destination(:thread, params)
    assert {:ok, home} = HomeNavigation.destination(:thread, Map.delete(params, "membership"))

    assert URI.decode_query(URI.parse(HomeNavigation.path(home)).query) ==
             Map.take(params, ["draft"])
  end

  test "Settings children have strict canonical destinations and reset their projection" do
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}}

    for section <- [:focus, :startup, :cache] do
      assert {:ok, destination} =
               HomeNavigation.destination(:setting, %{
                 "section" => Atom.to_string(section),
                 "q" => "discard",
                 "workspace" => Ash.UUID.generate()
               })

      assert HomeNavigation.path(destination) == "/settings/#{section}"
      child = HomeNavigation.put(socket, destination)
      assert child.assigns.settings
      assert child.assigns.settings_view == section
      refute child.assigns.home || child.assigns.connections || child.assigns.scenes
      assert HomeNavigation.current(child) == "/settings/#{section}"
      overview = HomeNavigation.put(child, :settings)
      assert overview.assigns.settings_view == :index
      assert HomeNavigation.current(overview) == "/settings"
      other = HomeNavigation.put(child, :connections)
      refute other.assigns.settings
      assert other.assigns.settings_view == :index
    end

    for section <- [nil, "", "unknown", "Focus", "../startup", :startup, %{}] do
      assert :error = HomeNavigation.destination(:setting, %{"section" => section})
    end
  end

  test "destination changes replace every derived page flag in one projection" do
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}}

    socket = HomeNavigation.put(socket, :connection, %{"provider" => "github"})
    assert socket.assigns.connections
    assert socket.assigns.connection_view == :github
    refute socket.assigns.home || socket.assigns.settings || socket.assigns.scenes

    socket = HomeNavigation.put(socket, :settings)
    assert socket.assigns.settings
    assert socket.assigns.connection_view == :index
    refute socket.assigns.home || socket.assigns.connections || socket.assigns.scenes
    assert HomeNavigation.current(socket) == "/settings"
  end

  test "GitHub activity has an owner-scoped canonical URL and replaces other page projections" do
    workspace = Ash.UUID.generate()
    organization = Ash.UUID.generate()
    params = %{"workspace_id" => workspace, "organization_id" => organization}

    assert {:ok, destination} = HomeNavigation.destination(:workspace_github, params)
    assert HomeNavigation.path(destination) == "/workspaces/#{workspace}/github/#{organization}"

    assert HomeNavigation.github_activity_path(workspace, organization) ==
             HomeNavigation.path(destination)

    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}}
    socket = HomeNavigation.put(socket, destination)
    assert socket.assigns.github_activity
    refute socket.assigns.home || socket.assigns.connections || socket.assigns.scenes
    assert socket.assigns.destination.organization_id == organization
    refute HomeNavigation.directory?(destination)

    socket = HomeNavigation.put(socket, :index)
    refute socket.assigns.github_activity
    assert socket.assigns.destination.organization_id == nil

    assert :error =
             HomeNavigation.destination(:workspace_github, %{
               "workspace_id" => workspace,
               "organization_id" => "../other"
             })
  end

  test "activity selection accepts only a ready owner attached to the selected workspace" do
    workspace = Ash.UUID.generate()
    organization = Ash.UUID.generate()
    other = Ash.UUID.generate()

    {:ok, destination} =
      HomeNavigation.destination(:workspace_github, %{
        "workspace_id" => workspace,
        "organization_id" => organization
      })

    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        selected: %{id: workspace},
        github_organizations: [%{id: organization, login: "synthetic-owner", status: :ready}],
        github_memberships: [%{workspace_id: workspace, organization_id: organization}]
      }
    }

    assert {:ok, selected} = MonolithWeb.HomeGitHub.select_activity(socket, destination)
    assert selected.assigns.page_title == "synthetic-owner · GitHub"

    assert :error =
             MonolithWeb.HomeGitHub.select_activity(socket, %{
               destination
               | organization_id: other
             })

    assert :error =
             MonolithWeb.HomeGitHub.select_activity(socket, %{destination | workspace_id: other})

    unavailable = Phoenix.Component.assign(socket, github_memberships: [])
    assert :error = MonolithWeb.HomeGitHub.select_activity(unavailable, destination)

    revoked =
      Phoenix.Component.assign(socket,
        github_organizations: [
          %{id: organization, login: "synthetic-owner", status: :reauthorization}
        ]
      )

    assert :error = MonolithWeb.HomeGitHub.select_activity(revoked, destination)
  end
end
