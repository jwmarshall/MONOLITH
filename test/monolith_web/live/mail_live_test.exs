defmodule MonolithWeb.MailLiveTest do
  use MonolithWeb.ConnCase, async: false
  use Oban.Testing, repo: Monolith.Repo, engine: Oban.Engines.Lite

  import Phoenix.LiveViewTest
  import Monolith.TestSupport.BackgroundWork, only: [complete: 1]

  alias Monolith.Mail
  alias Monolith.Mail.{CacheEntry, DisconnectWorker, PollWorker, ReadWorker, ViewData}
  alias Monolith.TestSupport.OAuthJobs
  alias MonolithWeb.{HomeMail, MailComponents}

  defmodule FakeProvider do
    @moduledoc false
    alias Monolith.Google.Scopes

    defdelegate authorization_url(params), to: Monolith.TestGoogle
    def exchange_code("reader-grant-code", _, _), do: {:ok, write_tokens()}
    def identity("fake-access"), do: {:ok, %{subject: "fake-first", email: "first@example.test"}}

    @spec refresh(binary()) :: {:ok, Monolith.Google.OAuthProvider.tokens()}
    def refresh("fake-refresh"), do: {:ok, %{access_token: "fake-access", expires_in: 3600}}
    def refresh("reader-write-refresh"), do: {:ok, write_tokens()}

    defp write_tokens do
      %{
        access_token: "fake-access",
        refresh_token: "reader-write-refresh",
        expires_in: 3600,
        scopes: Scopes.list(%{write: true, calendar: false})
      }
    end

    @spec inbox(binary(), Monolith.Mail.Provider.page_token()) ::
            {:ok, Monolith.Mail.Provider.page()}
    def inbox("fake-access", token),
      do: page(if(token, do: "Next page", else: "Private inbox subject"))

    @spec search(binary(), binary(), Monolith.Mail.Provider.page_token()) ::
            {:ok, Monolith.Mail.Provider.page()}
    def search("fake-access", "everywhere", nil), do: page("Account-wide match")
    def search("fake-access", "everywhere", "next"), do: page("Second search page")

    @spec thread(binary(), binary()) :: {:ok, Monolith.Mail.Provider.thread()}
    def thread("fake-access", "t1") do
      {:ok,
       %{
         id: "t1",
         messages: [
           %{
             id: "m1",
             draft: false,
             subject: "Private conversation subject",
             from: "sender@example.test",
             to: "first@example.test",
             date: "Yesterday",
             text: "Private body <img src=\"https://remote.test/pixel\">",
             attachments: []
           }
         ]
       }}
    end

    defp page(subject),
      do:
        {:ok,
         %{
           threads: [
             %{
               id: "t1",
               subject: subject,
               from: "sender@example.test",
               snippet: "Private snippet",
               date: "Yesterday",
               unread: true
             }
           ],
           next_page_token: "next"
         }}
  end

  defmodule EmptyProvider do
    @moduledoc false
    defdelegate refresh(token), to: FakeProvider
    def inbox(_token, _page), do: {:ok, %{threads: [], next_page_token: nil}}
  end

  defmodule OfflineProvider do
    @moduledoc false
    defdelegate refresh(token), to: FakeProvider
    def inbox(_token, _page), do: {:error, :transport_error}
  end

  defmodule FailedCleanupVault do
    @moduledoc false
    defdelegate get(slot), to: Monolith.TestMailVault
    def delete(_id), do: {:error, :unavailable}
  end

  defmodule UncertainRevocationProvider do
    @moduledoc false
    def revoke(_token), do: {:error, :transport_error}
  end

  @owner %{role: :local_owner}

  setup %{conn: conn} do
    {:ok, _} = Monolith.TestMail.start()
    previous_provider = Application.fetch_env(:monolith, :gmail_provider)
    previous_vault = Application.fetch_env(:monolith, :gmail_vault)
    Application.put_env(:monolith, :gmail_provider, FakeProvider)
    Application.put_env(:monolith, :gmail_vault, Monolith.TestMailVault)

    on_exit(fn ->
      restore(:gmail_provider, previous_provider)
      restore(:gmail_vault, previous_vault)
    end)

    workspace = Monolith.Workspaces.create_workspace!("Mail test", actor: @owner)
    other_workspace = Monolith.Workspaces.create_workspace!("Other mail test", actor: @owner)
    first = account("first")
    second = account("second")
    assert {:ok, true} = Mail.link(workspace.id, first.id, actor: @owner)
    assert {:ok, true} = Mail.link(workspace.id, second.id, actor: @owner)
    conn = authenticate_owner(conn)
    token = get_session(conn, :owner_session_token)
    {:ok, %{digest: digest}} = Monolith.Owner.verify_session(token)
    actor = %{role: :local_owner, session_digest: digest}

    socket =
      HomeMail.init(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, current_actor: actor}})

    socket = HomeMail.open_workspace(socket, workspace)

    %{
      conn: conn,
      token: token,
      workspace: workspace,
      other_workspace: other_workspace,
      first: first,
      second: second,
      socket: socket
    }
  end

  test "consent carries only the authenticated original thread, never its search, method or body",
       ctx do
    old = Application.fetch_env(:monolith, :gmail_writes_enabled)
    Application.put_env(:monolith, :gmail_writes_enabled, true)
    on_exit(fn -> restore(:gmail_writes_enabled, old) end)

    socket =
      select(ctx.socket, ctx.first.id) |> change(%{thread_id: "t1", query: "private search"})

    before = panel(socket, ctx.workspace) |> LazyHTML.from_fragment()
    assert LazyHTML.query(before, "input[name=reader_return]") |> LazyHTML.to_tree() == []
    socket = socket |> pending(ctx.first.id, %{kind: :thread, thread_id: "t1"}) |> settle()
    doc = panel(socket, ctx.workspace) |> LazyHTML.from_fragment()
    [sealed] = LazyHTML.query(doc, "input[name=reader_return]") |> LazyHTML.attribute("value")

    assert {:ok, destination} =
             Phoenix.Token.decrypt(MonolithWeb.Endpoint, "gmail-reader-return-v1", sealed,
               max_age: 60
             )

    assert is_binary(destination.result_ref)
    refute inspect(destination) =~ "private search"

    assert Map.delete(destination, :result_ref) == %{
             session_digest: :crypto.hash(:sha256, ctx.token),
             account_id: ctx.first.id,
             generation: ctx.first.generation,
             origin: :workspace,
             workspace_id: ctx.workspace.id,
             membership_id: socket.assigns.mail.membership_instances[ctx.first.id],
             thread_id: "t1"
           }
  end

  test "declining consent from a paginated search returns to the same reader and result page",
       ctx do
    {returned, base} = consent_from_search(ctx, %{error: "access_denied"}) |> land_reader()
    assert has_element?(returned, "form.mail-grant-form button", "Enable Gmail actions")
    refute has_element?(returned, "[data-filing], [data-mail-compose]")

    assert render(returned) =~
             "Gmail actions were not enabled. You can keep reading this account."

    returned
    |> element("#mail-back[href='#{base}?q=everywhere&page_token=next']")
    |> render_click()

    assert complete(returned) =~ "Second search page"
    assert has_element?(returned, ".mail-search input[type=search][value=everywhere]")
  end

  test "accepting reader consent enables the bound controls without sending or opening a draft",
       ctx do
    {returned, base} = consent_from_search(ctx, %{code: "reader-grant-code"}) |> land_reader()
    assert render(returned) =~ "Gmail actions are available for this account."
    refute has_element?(returned, "form.mail-grant-form")

    assert has_element?(
             returned,
             "#mail-message-m1 button[data-mail-compose=reply]:not([disabled])"
           )

    assert has_element?(returned, "[phx-hook=MailEditor] [data-editor-panel][hidden]")
    assert has_element?(returned, "#mail-draft-chooser", "No linked draft is available here.")
    assert [] == all_enqueued(worker: Monolith.Mail.MediaWorker)
    assert has_element?(returned, "#mail-back[href='#{base}?q=everywhere&page_token=next']")
  end

  test "replaced membership between OAuth redirect and browser landing cannot restore the private result",
       ctx do
    {callback, destination, _base} = consent_from_search(ctx, %{error: "access_denied"})
    replace_membership(ctx)
    {:ok, denied, _} = live(recycle(callback), destination)
    html = render(denied)
    refute html =~ "Private conversation subject"
    refute has_element?(denied, ".mail-search input[value=everywhere], a[href*='q=everywhere']")
    refute has_element?(denied, "#mail-back, [phx-hook=MailEditor]")
    assert [] == all_enqueued(worker: ReadWorker)
  end

  defp consent_from_search(ctx, callback_params) do
    Monolith.TestGoogleWire.env(:gmail_writes_enabled, true)
    base = "/workspaces/#{ctx.workspace.id}/accounts/#{ctx.first.id}/mail"
    {:ok, reader, _} = live(ctx.conn, base)
    complete(reader)
    reader |> form(".mail-search", mail_search: %{query: "everywhere"}) |> render_submit()
    assert complete(reader) =~ "Account-wide match"
    reader |> element(".mail-pagination a", "Next page") |> render_click()
    assert complete(reader) =~ "Second search page"
    reader |> element("#mail-thread-t1") |> render_click()
    assert complete(reader) =~ "Private conversation subject"

    grant = reader |> element("form.mail-grant-form") |> render() |> LazyHTML.from_fragment()
    [action] = grant |> LazyHTML.query("form[method=post]") |> LazyHTML.attribute("action")

    params =
      Map.new(LazyHTML.query(grant, "input[name]"), fn input ->
        [name] = LazyHTML.attribute(input, "name")
        [value] = LazyHTML.attribute(input, "value")
        {name, value}
      end)

    authorization = ctx.conn |> post(action, params) |> redirected_to(303) |> URI.parse()
    assert authorization.host == "accounts.google.com"
    assert %{"state" => state} = query = URI.decode_query(authorization.query)
    assert Map.keys(query) == ["state"]

    callback =
      OAuthJobs.get(
        ctx.conn,
        "/oauth/google/callback?" <> URI.encode_query(Map.put(callback_params, :state, state))
      )

    destination = redirected_to(callback, 303)
    assert %URI{path: "/connections/gmail", query: encoded} = URI.parse(destination)
    assert [{"reader_return", ref}] = URI.query_decoder(encoded) |> Enum.to_list()
    assert {:ok, ^ref} = Ecto.UUID.cast(ref)
    {callback, destination, base}
  end

  defp land_reader({callback, destination, base}) do
    {:ok, returned, _} = live(recycle(callback), destination)
    assert has_element?(returned, "#mail-back[href='#{base}?q=everywhere&page_token=next']")
    assert complete(returned) =~ "Private conversation subject"
    {returned, base}
  end

  test "landing lists attached accounts separately and uses CSRF-protected POST connect",
       context do
    html = panel(context.socket, context.workspace)
    assert html =~ context.first.email
    assert html =~ context.second.email
    assert {:noreply, socket} = HomeMail.handle_event("mail:add", %{}, context.socket)
    html = panel(socket, context.workspace)
    assert html =~ ~s(action="/oauth/google/start")
    assert html =~ ~s(method="post")
    assert html =~ ~s(name="_csrf_token")
    assert html =~ ~s(name="workspace_id" value="#{context.workspace.id}")
    refute html =~ "Disconnect everywhere"
    refute html =~ "mail-search"
    refute html =~ "Send"
  end

  test "switching accounts immediately clears content, search, page, loading and timestamp",
       context do
    socket = select(context.socket, context.first.id)
    ref = ViewData.put(%{"threads" => [%{"id" => "old", "subject" => "Private first account"}]})

    socket =
      change(socket, %{
        data_ref: ref,
        query: "secret",
        page_token: "old-page",
        fetched_at: DateTime.utc_now(),
        loading: true,
        task: Ash.UUID.generate()
      })

    socket = select(socket, context.second.id)
    mail = socket.assigns.mail
    assert mail.account_id == context.second.id
    assert mail.data_ref == nil
    assert ViewData.get(ref) == nil
    assert mail.query == nil
    assert mail.page_token == nil
    assert mail.fetched_at == nil
    refute mail.loading
    refute panel(socket, context.workspace) =~ "Private first account"
  end

  test "late operations cannot populate a different account or reopened workspace", context do
    old = pending(context.socket, context.first.id)
    operation = old.assigns.mail.task
    socket = select(old, context.second.id)
    assert {:noreply, ^socket} = HomeMail.handle_info({:mail_operation, operation}, socket)
    assert socket.assigns.mail.data_ref == nil

    socket = HomeMail.open_workspace(socket, context.other_workspace)
    assert {:noreply, ^socket} = HomeMail.handle_info({:mail_operation, operation}, socket)
    assert socket.assigns.mail.account_id == nil

    socket = HomeMail.open_workspace(socket, context.workspace)
    socket = pending(socket, context.first.id)
    refute socket.assigns.mail.task == operation
    assert {:noreply, ^socket} = HomeMail.handle_info({:mail_operation, operation}, socket)
    socket = settle(socket)
    assert panel(socket, context.workspace) =~ "Private inbox subject"
    refute inspect(socket.assigns) =~ "Private inbox subject"
  end

  test "completion rechecks membership, discarding results detached while in flight", context do
    socket = pending(context.socket, context.first.id)
    operation = socket.assigns.mail.task
    membership = socket.assigns.mail.membership_instances[context.first.id]

    assert {:ok, true} =
             Mail.unlink(context.workspace.id, context.first.id, membership, actor: @owner)

    assert :ok = perform_job(ReadWorker, %{operation_id: operation})
    assert {:noreply, socket} = HomeMail.handle_info({:mail_changed, context.first.id}, socket)
    assert {:noreply, socket} = HomeMail.handle_info({:mail_operation, operation}, socket)
    assert socket.assigns.mail.account_id == nil
    assert socket.assigns.mail.data_ref == nil
    refute socket.assigns.mail.loading
  end

  test "an operation from an old connection generation cannot publish a conversation", context do
    socket = pending(context.socket, context.first.id)

    assert {:ok, _} =
             Monolith.TestGoogleGrant.consent(context.workspace.id, context.first, "fake-refresh")

    socket = settle(socket)
    assert socket.assigns.mail.error == :unavailable
    assert socket.assigns.mail.data_ref == nil
    refute panel(socket, context.workspace) =~ "Private inbox subject"
  end

  test "loading is an announced indeterminate status, distinct from actionable warnings",
       context do
    socket = pending(context.socket, context.first.id)
    document = socket |> panel(context.workspace) |> LazyHTML.from_fragment()

    assert Enum.any?(
             LazyHTML.query(
               document,
               "#mail-status[role=status][aria-live=polite][aria-atomic=true]"
             )
           )

    assert LazyHTML.query(document, "#mail-loading") |> LazyHTML.text() =~ "Loading messages"

    assert Enum.any?(
             LazyHTML.query(document, "#mail-loading [data-state=active] svg[aria-hidden=true]")
           )

    assert Enum.empty?(LazyHTML.query(document, ".mail-warning, [role=progressbar]"))

    socket =
      change(socket, %{thread_id: "t1", error: :rate_limited, stale: true, data_loaded: true})

    document = socket |> panel(context.workspace) |> LazyHTML.from_fragment()
    assert LazyHTML.query(document, "#mail-loading") |> LazyHTML.text() =~ "Loading conversation"
    assert LazyHTML.query(document, ".mail-warning") |> LazyHTML.text() =~ "rate limit"
    assert LazyHTML.query(document, ".mail-warning") |> LazyHTML.text() =~ "stale local mail"

    document =
      socket |> change(%{loading: false}) |> panel(context.workspace) |> LazyHTML.from_fragment()

    assert Enum.empty?(LazyHTML.query(document, "#mail-loading"))
    assert Enum.any?(LazyHTML.query(document, ".mail-warning"))
  end

  test "completed reads expose only an opaque render reference and truthful cache metadata",
       context do
    socket = context.socket |> pending(context.first.id) |> settle()
    ref = socket.assigns.mail.data_ref
    assert is_reference(ref)
    assert %DateTime{} = socket.assigns.mail.fetched_at
    assert socket.assigns.mail.next_page_token == "next"
    refute socket.assigns.mail.loading
    refute socket.assigns.mail.cached
    refute socket.assigns.mail.stale
    assert panel(socket, context.workspace) =~ "Private inbox subject"
    refute inspect(socket.assigns) =~ "Private inbox subject"

    socket = socket |> pending(context.first.id) |> settle()
    assert socket.assigns.mail.cached
    assert panel(socket, context.workspace) =~ "Local copy"
    refute inspect(socket.assigns) =~ "Private snippet"
  end

  test "rendered lists stay bounded and expose stale-copy metadata without socket payloads",
       context do
    socket = select(context.socket, context.first.id)
    threads = for n <- 1..25, do: %{"id" => "thread#{n}", "subject" => "Subject #{n}"}
    ref = ViewData.put(%{"threads" => threads, "next_page_token" => "next"})

    socket =
      socket
      |> change(%{
        data_ref: ref,
        data_loaded: true,
        fetched_at: ~U[2026-11-01 12:00:00Z],
        cached: true,
        stale: true,
        error: :rate_limited,
        next_page_token: "next"
      })

    html = panel(socket, context.workspace)
    assert html =~ "Subject 1"
    refute html =~ "Subject 25"
    assert html =~ "rate limit"
    assert html =~ "stale local mail"
    assert html =~ "2026-11-01 12:00:00 UTC"
    assert html =~ "Local copy"
    refute inspect(socket.assigns) =~ "Subject"
  end

  test "empty and offline are distinct, and refresh failure preserves an existing copy",
       context do
    Application.put_env(:monolith, :gmail_provider, EmptyProvider)
    socket = context.socket |> pending(context.first.id) |> settle()
    assert panel(socket, context.workspace) =~ "Your inbox is empty"
    fetched_at = socket.assigns.mail.fetched_at

    Application.put_env(:monolith, :gmail_provider, OfflineProvider)
    socket = socket |> pending(context.first.id, %{force: true}) |> settle()
    assert socket.assigns.mail.fetched_at == fetched_at
    assert panel(socket, context.workspace) =~ "Offline or Gmail unavailable"
    assert socket.assigns.mail.stale
    assert socket.assigns.mail.data_loaded
  end

  test "read-only filters never imply consent and star state is not guessed", ctx do
    socket = select(ctx.socket, ctx.first.id)
    inbox = panel(socket, ctx.workspace)
    assert inbox =~ "is%3Astarred"
    assert inbox =~ "is%3Aimportant"
    refute inbox =~ "data-filing="

    ref =
      ViewData.put(%{
        "id" => "t1",
        "importance" => "unknown",
        "messages" => [
          %{"id" => "older", "draft" => false, "starred" => nil},
          %{"id" => "draft", "draft" => true, "starred" => true}
        ]
      })

    html =
      socket
      |> change(%{thread_id: "t1", data_loaded: true, data_ref: ref})
      |> panel(ctx.workspace)

    assert html =~ "Star unknown"
    assert html =~ "Unknown"
    refute html =~ "data-mail-compose="
    refute html =~ "data-filing="

    assert [] ==
             html
             |> LazyHTML.from_fragment()
             |> LazyHTML.query(".mail-message-row:last-of-type .mail-message-star")
             |> LazyHTML.to_tree()
  end

  test "reader renders explicit conversation effects and only the eligible selected source",
       ctx do
    old = Application.fetch_env(:monolith, :gmail_writes_enabled)
    Application.put_env(:monolith, :gmail_writes_enabled, true)
    on_exit(fn -> restore(:gmail_writes_enabled, old) end)
    socket = select(ctx.socket, ctx.first.id)

    accounts =
      Enum.map(socket.assigns.mail.accounts, fn
        %{id: id} = row when id == ctx.first.id -> Map.put(row, :write_enabled, true)
        row -> row
      end)

    ref =
      ViewData.put(%{
        "importance" => "mixed",
        "messages" => [
          %{"id" => "first", "draft" => false, "starred" => true},
          %{"id" => "second", "draft" => false, "starred" => false},
          %{"id" => "uncertain"}
        ]
      })

    socket =
      change(socket, %{
        accounts: accounts,
        thread_id: "thread",
        data_loaded: true,
        data_ref: ref,
        binding: Ash.UUID.generate(),
        binding_ready: true
      })

    doc = panel(socket, ctx.workspace) |> LazyHTML.from_fragment()

    for selector <- [
          "[data-filing=important][data-desired=true]",
          "[data-filing=important][data-desired=false]",
          "[data-filing=star][data-source=first][data-desired=false]",
          "[data-filing=star][data-source=second][data-desired=true]",
          "#mail-message-first [data-mail-compose=reply_all][data-source=first]",
          "#mail-message-second [data-mail-compose=forward][data-source=second]"
        ],
        do: assert(LazyHTML.query(doc, selector) |> LazyHTML.to_tree() != [])

    assert [] == LazyHTML.query(doc, "[data-source=uncertain]") |> LazyHTML.to_tree()

    assert [] ==
             LazyHTML.query(doc, "[data-filing][phx-click], [data-label-search][phx-change]")
             |> LazyHTML.to_tree()

    only_draft =
      ViewData.put(%{
        "importance" => "not_applicable",
        "messages" => [%{"id" => "draft", "draft" => true}]
      })

    draft_doc =
      socket
      |> change(%{data_ref: only_draft})
      |> panel(ctx.workspace)
      |> LazyHTML.from_fragment()

    assert LazyHTML.query(draft_doc, "#mail-filing-unavailable") |> LazyHTML.text() =~
             "no non-draft message"

    assert LazyHTML.query(
             draft_doc,
             "[aria-describedby=mail-filing-unavailable] [data-filing=labels][disabled]"
           )
           |> LazyHTML.to_tree() != []

    assert {:noreply, unchanged} =
             HomeMail.handle_event(
               "mail:draft_location",
               %{"link_id" => Ash.UUID.generate()},
               socket
             )

    refute unchanged.assigns.mail.resume_link
  end

  test "conversation text is escaped, without remote links, images or raw HTML", context do
    socket = select(context.socket, context.first.id)

    ref =
      ViewData.put(%{
        "messages" => [
          %{
            "id" => "m1",
            "from" => "sender@example.test",
            "to" => "first@example.test",
            "date" => "Yesterday",
            "subject" => "<script>bad()</script>",
            "text" => "<img src=\"https://remote.test/pixel\">\nhttps://remote.test/"
          }
        ]
      })

    socket = change(socket, %{thread_id: "t1", data_loaded: true, data_ref: ref})
    refute inspect(socket.assigns) =~ "remote.test"
    html = panel(socket, context.workspace)
    assert html =~ "&lt;script&gt;"
    assert html =~ "&lt;img"
    assert html =~ "mail-message-text"
    refute html =~ "<script>"
    refute html =~ "<img"
    refute html =~ "href=\"https://"
  end

  test "reader has one title, native message disclosures and full metadata without hiding body text",
       context do
    messages =
      for n <- 1..3 do
        %{
          "id" => "m#{n}",
          "subject" => if(n == 2, do: "A different subject", else: "Conversation title"),
          "from" => "Sender <sender@example.test>",
          "to" => "first@example.test, colleague@example.test",
          "date" => "Mon, 2 Nov 2026 09:15:00 +0000",
          "text" =>
            "Reply #{n}\n\n> Quoted history\nSignature <img src='https://remote.test/pixel'>",
          "attachments" =>
            if(n == 3,
              do: [
                %{
                  "attachment_id" => "photo-1",
                  "filename" => "photo.png",
                  "mime_type" => "image/png",
                  "size" => 2048
                }
              ],
              else: []
            )
        }
      end

    socket = select(context.socket, context.first.id)
    ref = ViewData.put(%{"messages" => messages})
    socket = change(socket, %{thread_id: "t1", data_loaded: true, data_ref: ref})

    html = panel(socket, context.workspace)
    document = LazyHTML.from_fragment(html)
    assert ViewData.get(ref) == %{"messages" => messages}
    assert html =~ "Conversation title"

    assert LazyHTML.query(document, "#mail-conversation-heading")
           |> LazyHTML.text()
           |> String.trim() ==
             "Conversation title"

    assert length(LazyHTML.query(document, ".mail-message[open]") |> LazyHTML.to_tree()) == 1

    assert LazyHTML.query(document, "#mail-message-m3[open][data-mail-latest=true]")
           |> LazyHTML.to_tree() != []

    assert LazyHTML.query(document, "#mail-message-m1[open], #mail-message-m2[open]")
           |> LazyHTML.to_tree() == []

    assert LazyHTML.query(document, ".mail-message-subject") |> LazyHTML.text() |> String.trim() ==
             "A different subject"

    assert LazyHTML.query(document, "#mail-message-details-m3 dd") |> LazyHTML.text() =~
             "colleague@example.test"

    assert LazyHTML.query(document, "#mail-message-m3 .mail-message-text") |> LazyHTML.text() =~
             "> Quoted history\nSignature <img"

    assert LazyHTML.query(document, ".mail-attachment img, .mail-attachment [src]")
           |> LazyHTML.to_tree() == []

    membership = socket.assigns.mail.membership_instances[context.first.id]
    scope = %{"membership" => membership, "workspace" => context.workspace.id}

    preview =
      LazyHTML.query(document, ".mail-attachment a[target='_blank'][rel='noopener noreferrer']")

    download = LazyHTML.query(document, ".mail-attachment a[download]")

    for {link, query} <- [{preview, scope}, {download, Map.put(scope, "download", "1")}] do
      [href] = LazyHTML.attribute(link, "href")
      uri = URI.parse(href)
      assert String.ends_with?(uri.path, "/photo-1")
      assert URI.decode_query(uri.query) == query
    end

    assert LazyHTML.query(document, "#mail-threads, script, .mail-message-text a")
           |> LazyHTML.to_tree() == []

    refute inspect(socket.assigns) =~ "Quoted history"
    assert html =~ "ignore_attrs"
  end

  test "reader return retains query and page while new list intents rotate client context",
       context do
    socket = select(context.socket, context.first.id)
    initial_key = socket.assigns.mail.list_key

    form = search_form(panel(socket, context.workspace), "everywhere")

    {:noreply, socket} =
      HomeMail.handle_event("mail:search", %{"mail_search" => form}, socket)

    refute socket.assigns.mail.list_key == initial_key

    socket = change(socket, %{next_page_token: "second-page"})
    search_key = socket.assigns.mail.list_key
    {:noreply, socket} = HomeMail.handle_event("mail:next", %{}, socket)
    page_key = socket.assigns.mail.list_key
    refute page_key == search_key

    ref = ViewData.put(%{"threads" => [%{"id" => "t1"}]})
    socket = change(socket, %{data_loaded: true, data_ref: ref})
    {:noreply, socket} = HomeMail.handle_event("mail:thread", %{"id" => "t1"}, socket)
    assert socket.assigns.mail.list_key == page_key
    assert socket.assigns.mail.thread_id == "t1"
    assert ViewData.get(ref) == nil

    # Traversing to a privacy-safe draft URL in this tab still keeps its prior
    # list, even while the opaque locator awaits authorization.
    socket =
      HomeMail.navigate(socket, %{
        account_id: context.first.id,
        workspace_id: context.workspace.id,
        thread_id: "t1",
        draft: Ash.UUID.generate(),
        draft_membership: socket.assigns.mail.membership_instances[context.first.id],
        query: nil,
        page_token: nil
      })

    assert socket.assigns.mail.query == "everywhere"
    assert socket.assigns.mail.page_token == "second-page"

    {:noreply, socket} = HomeMail.handle_event("mail:back", %{}, socket)
    assert socket.assigns.mail.list_key == page_key
    assert socket.assigns.mail.thread_id == nil
    assert socket.assigns.mail.query == "everywhere"
    assert socket.assigns.mail.page_token == "second-page"
    refute socket.assigns.mail.data_loaded

    {:noreply, socket} = HomeMail.handle_event("mail:first", %{}, socket)
    refute socket.assigns.mail.list_key == page_key
    assert socket.assigns.mail.page_token == nil
    page_key = socket.assigns.mail.list_key
    socket = select(socket, context.second.id)
    refute socket.assigns.mail.list_key == page_key
    assert socket.assigns.mail.query == nil
  end

  test "reconnect binds the exact expected identity", context do
    socket = select(context.socket, context.first.id) |> change(%{error: :reconnect})
    html = panel(socket, context.workspace)
    assert html =~ "Reconnect Google"
    assert html =~ ~s(name="expected_account_id" value="#{context.first.id}")
    assert html =~ "Google access expired"
  end

  test "detach is workspace-local; account remains reusable", context do
    attach = %{"id" => context.first.id, "workspace_id" => context.workspace.id}

    detach =
      Map.put(
        attach,
        "membership_id",
        context.socket.assigns.mail.membership_instances[context.first.id]
      )

    assert {:noreply, socket} =
             HomeMail.handle_event("mail:detach", detach, context.socket)

    refute context.first.id in socket.assigns.mail.memberships
    assert Enum.any?(socket.assigns.mail.accounts, &(&1.id == context.first.id))

    assert {:noreply, socket} =
             HomeMail.handle_event("mail:attach", attach, socket)

    assert context.first.id in socket.assigns.mail.memberships
    new_id = socket.assigns.mail.membership_instances[context.first.id]
    refute new_id == detach["membership_id"]
    assert {:noreply, socket} = HomeMail.handle_event("mail:detach", detach, socket)
    assert socket.assigns.mail.membership_instances[context.first.id] == new_id

    other = HomeMail.open_workspace(socket, context.other_workspace)
    assert {:noreply, other} = HomeMail.handle_event("mail:attach", attach, other)
    refute context.first.id in other.assigns.mail.memberships
    assert {:ok, []} = Mail.workspace_accounts(context.other_workspace.id, actor: @owner)
  end

  test "refocusing after detach and reattach discards the old search, page and thread before any new read",
       ctx do
    base = "/workspaces/#{ctx.workspace.id}/accounts/#{ctx.first.id}/mail"
    {:ok, reader, _} = live(ctx.conn, base <> "/threads/t1?q=everywhere&page_token=next")
    assert complete(reader) =~ "Private conversation subject"
    replace_membership(ctx)
    assert :sys.get_state(reader.pid).socket.assigns.mail.account_id == ctx.first.id
    render_click(reader, "mail:refocus", %{})
    mail = :sys.get_state(reader.pid).socket.assigns.mail

    assert {mail.account_id, mail.query, mail.page_token, mail.thread_id, mail.binding, mail.task} ==
             {nil, nil, nil, nil, nil, nil}

    refute render(reader) =~ "everywhere"
    assert [] == all_enqueued(worker: ReadWorker)
  end

  defp replace_membership(ctx) do
    {:ok, old} = Mail.find_membership(ctx.workspace.id, ctx.first.id, actor: @owner)
    # Change the edge without publishing an application signal; this is the
    # missed-notification case the HTTP landing and refocus must both fence.
    assert :ok = Mail.detach_account(old, actor: @owner)
    assert {:ok, true} = Mail.link(ctx.workspace.id, ctx.first.id, actor: @owner)
    {:ok, current} = Mail.find_membership(ctx.workspace.id, ctx.first.id, actor: @owner)
    refute old.id == current.id
  end

  test "delayed search cannot send private terms under a different account, origin or generation",
       ctx do
    Application.put_env(:monolith, :gmail_provider, Monolith.TestGoogle)
    workspace = "/workspaces/#{ctx.workspace.id}/accounts/#{ctx.first.id}/mail"
    home = "/accounts/#{ctx.first.id}/mail"
    {:ok, view, _} = live(ctx.conn, workspace)
    terms = "synthetic private search"
    saved = search_form(complete(view), terms)
    ids = search_ids(render(view))

    for path <- ["/accounts/#{ctx.second.id}/mail", home, workspace] do
      render_patch(view, path)
      current = search_form(complete(view), terms)

      if path != workspace,
        do: assert(Enum.all?(Enum.zip(ids, search_ids(render(view))), fn {a, b} -> a != b end))

      stale =
        if path == workspace do
          [
            Map.put(current, "generation", Ash.UUID.generate()),
            Map.put(current, "membership_id", Ash.UUID.generate())
          ]
        else
          [saved]
        end

      before = Monolith.TestMail.calls()

      for form <- stale do
        render_submit(view, "mail:search", %{"mail_search" => form})
        assert [] == all_enqueued(worker: ReadWorker)
        refute render(view) =~ terms
        assert :sys.get_state(view.pid).socket.assigns.navigation_path == path
      end

      assert Monolith.TestMail.calls() == before
    end
  end

  test "leaving drops all mail and ignores late results, PubSub and unknown callbacks", context do
    socket = pending(context.socket, context.first.id)
    name = socket.assigns.mail.task
    socket = HomeMail.leave_workspace(socket)
    assert socket.assigns.mail.workspace_id == nil
    assert socket.assigns.mail.account_id == nil
    assert socket.assigns.mail.accounts == []
    assert {:noreply, ^socket} = HomeMail.handle_info({:mail_operation, name}, socket)
    assert {:noreply, ^socket} = HomeMail.handle_info({:mail_changed, context.first.id}, socket)
    assert {:noreply, ^socket} = HomeMail.handle_event("mail:unknown", %{}, socket)

    assert {:noreply, ^socket} =
             HomeMail.handle_info({:mail_operation, Ash.UUID.generate()}, socket)
  end

  test "global disconnect reports partial credential or revocation outcomes truthfully",
       context do
    Application.put_env(:monolith, :gmail_provider, UncertainRevocationProvider)
    Application.put_env(:monolith, :gmail_vault, FailedCleanupVault)

    assert {:ok, %{operation_id: operation, state: :pending}} =
             Mail.disconnect(context.first.id, actor: @owner)

    socket = change(context.socket, %{command: {context.first.id, operation}})
    assert :ok = perform_job(DisconnectWorker, %{operation_id: operation})
    assert {:noreply, socket} = HomeMail.handle_info({:mail_operation, operation}, socket)
    assert socket.assigns.mail.command == nil
    assert socket.assigns.mail.notice =~ "credentials could not be removed"
    assert socket.assigns.mail.notice =~ "revocation could not be confirmed"
  end

  test "Oban-owned reads paginate, search and render bodies without socket payloads",
       context do
    telemetry_id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        telemetry_id,
        [:phoenix, :live_view, :render, :start],
        &__MODULE__.capture_render/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(telemetry_id) end)

    {:ok, view, _} = live(context.conn, "/workspaces/#{context.workspace.id}")

    assert has_element?(
             view,
             "#mail-account-#{context.first.id} a[href='/workspaces/#{context.workspace.id}/accounts/#{context.first.id}/mail'][data-phx-link=patch]"
           )

    render_click(view, "mail:select", %{"id" => context.first.id})
    assert complete(view) =~ "Private inbox subject"

    assert has_element?(
             view,
             ".mail-inbox-heading .mail-search input[type=search][aria-label='Search Gmail']"
           )

    assert has_element?(view, ".mail-search button[type=submit]", "Search")

    assert has_element?(
             view,
             ".mail-register-row a[href='/workspaces/#{context.workspace.id}'][data-phx-link=patch]",
             "All accounts"
           )

    refute has_element?(view, "#mail-panel button", "Home")
    refute render(view) =~ "Search this entire Gmail account"
    refute inspect(:sys.get_state(view.pid).socket.assigns) =~ "Private inbox subject"

    assert has_element?(
             view,
             ".mail-pagination a[href='/workspaces/#{context.workspace.id}/accounts/#{context.first.id}/mail?page_token=next'][data-phx-link=patch]",
             "Next page"
           )

    render_click(view, "mail:next", %{})
    assert complete(view) =~ "Next page"
    view |> form(".mail-search", mail_search: %{query: "everywhere"}) |> render_submit()
    assert complete(view) =~ "Account-wide match"

    assert has_element?(
             view,
             "a#mail-thread-t1[href='/workspaces/#{context.workspace.id}/accounts/#{context.first.id}/mail/threads/t1?q=everywhere'][data-phx-link=patch]"
           )

    render_click(view, "mail:thread", %{"id" => "t1"})
    html = complete(view)
    assert html =~ "Private body &lt;img"
    assigns = :sys.get_state(view.pid).socket.assigns
    refute inspect(assigns) =~ "Private body"
    refute inspect(assigns) =~ "Private snippet"
    refute inspect(assigns) =~ "Private conversation subject"
    assert assigns.mail.thread_id == "t1"
    assert has_element?(view, "#mail-message-m1[open]")
    refute has_element?(view, "#mail-threads")

    assert has_element?(
             view,
             "a#mail-back[href='/workspaces/#{context.workspace.id}/accounts/#{context.first.id}/mail?q=everywhere'][data-phx-link=patch]"
           )

    render_click(view, "mail:back", %{})
    assert complete(view) =~ "Account-wide match"
    assert :sys.get_state(view.pid).socket.assigns.mail.query == "everywhere"
    assert has_element?(view, "#mail-thread-t1[data-mail-open-thread]")

    Phoenix.PubSub.broadcast(
      Monolith.PubSub,
      "mail:#{context.second.id}",
      {:mail_changed, context.second.id}
    )

    assert :sys.get_state(view.pid).socket.assigns.mail.account_id == context.first.id
    render_click(view, "mail:accounts", %{})
    assert ViewData.get(assigns.mail.data_ref) == nil
    rendered_sockets = drain_render_sockets([])
    assert rendered_sockets != []
    refute inspect(rendered_sockets) =~ "Private body"
    refute inspect(rendered_sockets) =~ "Private snippet"
    refute inspect(rendered_sockets) =~ "Private inbox subject"
    refute inspect(rendered_sockets) =~ "Private conversation subject"
  end

  test "reader expiry refetches without removing the active editor; authority loss removes it",
       ctx do
    old = Application.fetch_env(:monolith, :gmail_writes_enabled)
    Application.put_env(:monolith, :gmail_writes_enabled, true)
    on_exit(fn -> restore(:gmail_writes_enabled, old) end)

    {:ok, account} =
      Monolith.TestGoogleGrant.accept(
        ctx.workspace.id,
        %{subject: "writer", email: "writer@example.test"},
        "fake-refresh",
        :write
      )

    path = "/workspaces/#{ctx.workspace.id}/accounts/#{account.id}/mail/threads/t1"
    {:ok, view, _} = live(ctx.conn, path)
    complete(view)
    %{mail: mail, current_actor: actor} = :sys.get_state(view.pid).socket.assigns
    assert mail.binding_ready
    selector = "##{mail.editor_dom_id}"
    assert has_element?(view, selector)

    assert {:ok, %{handle: handle, epoch: epoch}} =
             Mail.mailbox_request(
               :open_editor,
               %{"binding" => mail.binding, "kind" => "reply", "source" => "m1"},
               actor: actor
             )

    send(ViewData, {:expire, mail.data_ref})

    assert {:ok, %{error: :reader_expired}} =
             Mail.mailbox_request(:links, %{binding: mail.binding}, actor: actor)

    render_click(view, "mail:refocus", %{})
    assert has_element?(view, selector)
    assert [read] = all_enqueued(worker: ReadWorker)
    render_click(view, "mail:refocus", %{})
    assert [%{id: read_id}] = all_enqueued(worker: ReadWorker)
    assert read_id == read.id
    complete(view)
    assert has_element?(view, selector)
    assert :sys.get_state(view.pid).socket.assigns.mail.binding == mail.binding

    # Interrupted first seal: no Gmail draft exists, the hook retires the
    # handle and the browser DOM is the owner's only copy. On the next expiry
    # the old binding *is* revoked; it must never become writable again.
    params = %{"handle" => handle, "epoch" => epoch, "binding" => mail.binding}
    assert {:ok, retired} = Mail.mailbox_request(:retire_editor, params, actor: actor)
    refute Map.has_key?(retired, :error)
    fresh = :sys.get_state(view.pid).socket.assigns.mail
    send(ViewData, {:expire, fresh.data_ref})

    assert {:ok, %{error: :revoked}} =
             Mail.mailbox_request(:links, %{binding: mail.binding}, actor: actor)

    render_click(view, "mail:refocus", %{})
    assert has_element?(view, selector)
    assert [_] = all_enqueued(worker: ReadWorker)
    assert {:ok, %{error: :revoked}} = Mail.mailbox_request(:prepare_send, params, actor: actor)
    complete(view)
    assert has_element?(view, selector)
    refute :sys.get_state(view.pid).socket.assigns.mail.binding == mail.binding

    membership = mail.membership_instances[account.id]
    assert {:ok, true} = Mail.unlink(ctx.workspace.id, account.id, membership, actor: actor)
    render_click(view, "mail:refocus", %{})
    refute has_element?(view, selector)

    assert {:ok, %{error: :revoked}} =
             Mail.mailbox_request(:links, %{binding: mail.binding}, actor: actor)
  end

  test "refocusing after a missed revision signal requests one fresh read, never another account's data",
       ctx do
    {:ok, view, _} = live(ctx.conn, "/workspaces/#{ctx.workspace.id}")

    unrelated = DisconnectWorker.new(%{operation_id: Ash.UUID.generate()}) |> Oban.insert!()
    render_click(view, "mail:select", %{"id" => ctx.first.id})
    assert complete(view) =~ "Private inbox subject"

    advance = fn account ->
      account
      |> Ash.Changeset.for_update(
        :advance_mailbox,
        %{
          expected_generation: account.generation,
          expected_revision: account.mailbox_revision,
          refresh_at: DateTime.utc_now()
        },
        actor: %{role: :mail_service, account_id: account.id}
      )
      |> Ash.update!()
    end

    advance.(ctx.second)
    render_click(view, "mail:refocus", %{})
    assert [] == all_enqueued(worker: ReadWorker)

    advance.(ctx.first)
    refute render_click(view, "mail:refocus", %{}) =~ "Private inbox subject"
    assert [first_read] = all_enqueued(worker: ReadWorker)
    render_click(view, "mail:refocus", %{})
    assert [same_read] = all_enqueued(worker: ReadWorker)
    assert same_read.id == first_read.id
    assert complete(view) =~ "Private inbox subject"
    assert Monolith.Repo.get!(Oban.Job, unrelated.id).state == "available"
  end

  test "429 PubSub updates and manual Refresh cannot start another provider call", context do
    Monolith.TestMailVault.put(context.first.credential_slot, "synthetic-ui-cooldown")
    Application.put_env(:monolith, :gmail_provider, Monolith.TestGoogle)

    {:ok, view, _} = live(context.conn, "/workspaces/#{context.workspace.id}")

    render_click(view, "mail:select", %{"id" => context.first.id})
    assert complete(view) =~ "synthetic-ui-cooldown"

    entry =
      CacheEntry
      |> Ash.Query.for_read(:read, %{account_id: context.first.id}, actor: @owner)
      |> Ash.read_one!()

    CacheEntry
    |> Ash.Changeset.for_create(
      :store,
      %{
        account_id: entry.account_id,
        key: entry.key,
        generation: entry.generation,
        payload: entry.payload,
        bytes: entry.bytes,
        fetched_at: DateTime.add(DateTime.utc_now(), -181),
        expires_at: entry.expires_at
      },
      actor: @owner
    )
    |> Ash.create!()

    Mail.update_account!(
      context.first,
      %{
        expected_generation: context.first.generation,
        last_success_at: DateTime.add(DateTime.utc_now(), -181)
      },
      actor: @owner
    )

    Monolith.TestMail.response({:error, :rate_limited})

    assert :ok =
             PollWorker.perform(%Oban.Job{
               args: %{"account_id" => context.first.id, "generation" => context.first.generation}
             })

    calls = Monolith.TestMail.calls()
    render(view)
    assert complete(view) =~ "rate limit"
    assert Monolith.TestMail.calls() == calls
    view |> element("#mail-account-view button", "Refresh") |> render_click()
    assert complete(view) =~ "rate limit"
    assert Monolith.TestMail.calls() == calls
  end

  def capture_render(_, _, %{socket: socket}, recipient),
    do: send(recipient, {:mail_render_socket, socket.assigns})

  defp drain_render_sockets(acc) do
    receive do
      {:mail_render_socket, assigns} -> drain_render_sockets([assigns | acc])
    after
      0 -> acc
    end
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:monolith, key, value)
  defp restore(key, :error), do: Application.delete_env(:monolith, key)

  defp account(name) do
    account =
      Monolith.TestGoogleGrant.create!(%{subject: "fake-#{name}", email: "#{name}@example.test"})

    :ok = Monolith.TestMailVault.put(account.credential_slot, "fake-refresh")
    account
  end

  defp search_ids(html) do
    document = LazyHTML.from_fragment(html)

    for selector <- [".mail-search", ".mail-search input[type=search]"] do
      [id] = LazyHTML.query(document, selector) |> LazyHTML.attribute("id")
      id
    end
  end

  defp search_form(html, query) do
    document = LazyHTML.from_fragment(html)

    Map.new(~w(account_id generation origin workspace_id membership_id), fn key ->
      control = LazyHTML.query(document, ".mail-search input[name='mail_search[#{key}]']")
      [value] = LazyHTML.attribute(control, "value")
      {key, value}
    end)
    |> Map.put("query", query)
  end

  defp select(socket, id) do
    {:noreply, socket} = HomeMail.handle_event("mail:select", %{"id" => id}, socket)
    socket
  end

  defp pending(socket, id, options \\ %{}) do
    socket = if socket.assigns.mail.account_id == id, do: socket, else: select(socket, id)

    args =
      Map.merge(
        %{
          account_id: id,
          workspace_id: socket.assigns.mail.workspace_id,
          generation: Enum.find(socket.assigns.mail.accounts, &(&1.id == id)).generation,
          membership_id: socket.assigns.mail.membership_instances[id],
          owner: self(),
          kind: :page,
          query: nil,
          page_token: nil,
          thread_id: nil,
          force: false
        },
        options
      )

    assert {:ok, %{operation_id: operation}} =
             Mail.request_read(args, actor: socket.assigns.current_actor)

    change(socket, %{task: operation, loading: true})
  end

  defp settle(socket) do
    operation = socket.assigns.mail.task
    assert :ok = perform_job(ReadWorker, %{operation_id: operation})
    assert {:noreply, socket} = HomeMail.handle_info({:mail_operation, operation}, socket)
    socket
  end

  defp change(socket, values),
    do: Phoenix.Component.assign(socket, :mail, Map.merge(socket.assigns.mail, values))

  defp panel(socket, workspace),
    do: render_component(&MailComponents.panel/1, mail: socket.assigns.mail, workspace: workspace)
end
