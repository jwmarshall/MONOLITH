defmodule MonolithWeb.HomeMail do
  @moduledoc """
  Mail state and callbacks delegated by HomeLive after owner unlock.

  Call `init/1` at mount, `open_workspace/2` or `open_connections/1` on entry
  and `leave_workspace/1` on exit. Subscriptions track attached accounts or the
  global connection list; only updates for the selected account refresh its view.
  Delegate `mail:*` events and mail operation/invalidation messages. Render
  `MailComponents.panel mail={@mail}
  workspace={@selected}`. All state lives in `:mail`; it contains no credentials
  or provider content. `:data_ref` resolves through Mail.ViewData only at render.
  Workers publish payloads there before returning an opaque result to LiveView.
  Lists replace rather than accumulate (at most 20 threads per page).
  """
  import Phoenix.Component, only: [assign: 3, to_form: 2]
  import Phoenix.LiveView, only: [connected?: 1]

  alias Monolith.Mail
  alias Monolith.Mail.{ReaderReturn, ViewData}

  @owner %{role: :local_owner}

  def init(socket), do: assign(socket, :mail, initial())
  def close_connection(socket), do: put(socket, %{connecting: false})

  def open_workspace(socket, %{id: id}) do
    socket
    |> leave_workspace()
    |> put(%{workspace_id: id})
    |> load_accounts()
  end

  def open_home_account(socket, id) do
    socket
    |> leave_workspace()
    |> put(%{scope: :home})
    |> load_accounts()
    |> event_select(id)
  end

  defp event_select(socket, id), do: event("mail:select", %{"id" => id}, socket)

  def open_home(socket) do
    socket |> leave_workspace() |> put(%{scope: :home}) |> load_accounts()
  end

  # URL entry may address a thread not present in the bounded results page. The
  # account still must belong to this view; the domain repeats that authorization.
  def navigate(socket, destination) do
    previous = socket.assigns.mail.account_id
    socket = load_accounts(socket)
    mail = socket.assigns.mail
    id = destination.account_id

    cond do
      previous == id && is_nil(mail.account_id) ->
        socket

      not return_scope_matches?(mail, destination) ->
        retire_location(socket)

      member?(mail, id) ->
        navigate_account(socket, destination)

      true ->
        put(socket, %{notice: "This account is unavailable in this view. Check Connections."})
    end
  end

  # A return can race an account replacement or detach/re-attach. Check the
  # exact snapshot request/2 will use before installing its search or thread.
  defp return_scope_matches?(mail, %{return_scope: scope, account_id: id, workspace_id: workspace}) do
    mail.workspace_id == workspace and mail.membership_instances[id] == scope.membership_id and
      Enum.any?(mail.accounts, fn account ->
        account.id == id and account.status == :ready and account.generation == scope.generation and
          (scope.notice != :enabled or account.write_enabled)
      end)
  end

  defp return_scope_matches?(_, _), do: true

  defp navigate_account(socket, destination) do
    mail = socket.assigns.mail
    id = destination.account_id

    draft = Map.get(destination, :draft)
    membership = Map.get(destination, :draft_membership)
    matching_origin? = valid_origin?(draft, membership, mail.membership_instances[id])
    destination = keep_list_context(destination, mail, matching_origin?)

    context_changed =
      {mail.account_id, mail.query, mail.page_token} !=
        {id, destination.query, destination.page_token}

    if !context_changed && mail.thread_id == destination.thread_id do
      socket
      |> put_location(draft, membership, matching_origin?)
      |> reconcile_reader()
      |> authorize_location()
    else
      socket = if mail.account_id == id, do: reset_content(socket), else: clear_view(socket, id)

      socket
      |> put(%{
        query: destination.query,
        page_token: destination.page_token,
        thread_id: destination.thread_id,
        requested_draft: requested_draft(draft, membership, matching_origin?),
        notice: if(!matching_origin?, do: "This draft’s workspace access has changed."),
        list_key:
          if(context_changed,
            do: System.unique_integer([:positive, :monotonic]),
            else: mail.list_key
          ),
        search_form: to_form(%{"query" => destination.query || ""}, as: :mail_search)
      })
      |> request(false)
    end
  end

  # Only this tab's already-authorized reader knows the prior search and page.
  # The shareable draft locator, including a fresh deep link, never carries them.
  defp keep_list_context(
         %{draft: draft, account_id: id, workspace_id: workspace, thread_id: thread} = destination,
         %{account_id: id, workspace_id: workspace, thread_id: thread} = mail,
         true
       )
       when is_binary(draft) and is_binary(thread),
       do: %{destination | query: mail.query, page_token: mail.page_token}

  defp keep_list_context(destination, _, _), do: destination

  defp valid_origin?(nil, _, _), do: true
  defp valid_origin?(_, membership, actual), do: membership == actual
  defp requested_draft(draft, membership, true) when is_binary(draft), do: {draft, membership}
  defp requested_draft(_, _, _), do: nil

  def open_connections(socket) do
    socket
    |> leave_workspace()
    |> put(%{scope: :connections})
    |> load_accounts()
  end

  def leave_workspace(socket) do
    socket = socket |> cancel_view() |> cancel_credential_check()
    Enum.each(socket.assigns.mail.subscriptions, &unsubscribe/1)
    ViewData.clear()
    assign(socket, :mail, initial())
  end

  def handle_event(event, params, socket) do
    {:noreply, event(event, params, socket)}
  end

  def handle_info({:mail_changed, id}, socket) do
    if id in socket.assigns.mail.subscriptions do
      socket = load_accounts(socket)
      # Metadata updates from another account must never fetch the selected inbox.
      {:noreply,
       if(socket.assigns.mail.account_id == id, do: observe_reader(socket), else: socket)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:mail_operation, id}, socket), do: {:noreply, observe(socket, id, 0)}

  def handle_info({:mail_observe, id, attempt}, socket),
    do: {:noreply, observe(socket, id, attempt)}

  def handle_info(_, socket), do: {:noreply, socket}

  defp observe(%{assigns: %{mail: %{command: {account, id}}}} = socket, id, attempt) do
    case Mail.disconnect_status(account, actor: @owner) do
      {:ok, %{operation_id: ^id, state: :pending}} ->
        observe_later(socket, id, attempt)

      {:ok, %{operation_id: ^id} = result} ->
        socket
        |> put(%{command: nil, notice: disconnect_notice({:ok, {:ok, result}})})
        |> load_accounts()

      _ ->
        put(socket, %{command: nil, notice: disconnect_notice(nil)})
    end
  end

  defp observe(%{assigns: %{mail: %{task: id}}} = socket, id, attempt) do
    case Mail.read_status(id, actor: actor(socket)) do
      {:ok, %{state: :pending}} ->
        observe_later(socket, id, attempt)

      {:ok, %{state: :complete, result: result}} ->
        apply_current_read(socket, id, {:ok, result})

      _ ->
        apply_current_read(socket, id, {:exit, :expired})
    end
  end

  defp observe(%{assigns: %{mail: %{credential_check: {_, _, id}}}} = socket, id, attempt) do
    case Mail.read_status(id, actor: actor(socket)) do
      {:ok, %{state: :pending}} ->
        observe_later(socket, id, attempt)

      {:ok, %{state: :complete, result: result}} ->
        credential_checked(socket, {:ok, result})

      _ ->
        credential_checked(socket, nil)
    end
  end

  defp observe(socket, _, _), do: socket

  defp apply_current_read(socket, id, result) do
    socket = load_accounts(socket)

    cond do
      socket.assigns.mail.task != id ->
        socket

      socket.assigns.mail.read_stamp && socket.assigns.mail.read_stamp != reader_stamp(socket) ->
        reconcile_reader(socket)

      true ->
        apply_result(socket, result)
    end
  end

  defp observe_later(socket, id, attempt) when attempt < 120 do
    Process.send_after(self(), {:mail_observe, id, attempt + 1}, 500)
    socket
  end

  defp observe_later(socket, _id, _attempt) do
    put(socket, %{
      loading: false,
      task: nil,
      credential_check: nil,
      command: nil,
      notice:
        "Automatic status checks stopped. Reload Connections to observe cleanup; refresh mail to request an expired read."
    })
  end

  defp credential_checked(socket, result) do
    {id, generation, _} = socket.assigns.mail.credential_check
    socket = load_accounts(socket)
    current = Enum.find(socket.assigns.mail.accounts, &(&1.id == id))

    checks =
      if current && current.generation == generation && current.status != :disconnected do
        Map.put(socket.assigns.mail.credential_checks, id, %{
          generation: generation,
          status: credential_result(result),
          checked_at: DateTime.utc_now()
        })
      else
        Map.delete(socket.assigns.mail.credential_checks, id)
      end

    put(socket, %{credential_check: nil, credential_checks: checks})
  end

  defp initial do
    %{
      workspace_id: nil,
      scope: :workspace,
      subscriptions: [],
      adding: false,
      connecting: false,
      account_id: nil,
      accounts: [],
      memberships: [],
      directory_error: false,
      membership_instances: %{},
      read_stamp: nil,
      binding: nil,
      binding_ready: false,
      reader_return: nil,
      editor_dom_id: nil,
      editor_authority: nil,
      links: [],
      links_after: nil,
      links_error: false,
      more_links: false,
      recent: [],
      draft: nil,
      requested_draft: nil,
      draft_membership: nil,
      resume_link: nil,
      generation: System.unique_integer([:positive, :monotonic]),
      task: nil,
      command: nil,
      credential_check: nil,
      credential_checks: %{},
      loading: false,
      query: nil,
      page_token: nil,
      list_key: System.unique_integer([:positive, :monotonic]),
      next_page_token: nil,
      thread_id: nil,
      data_ref: nil,
      data_loaded: false,
      fetched_at: nil,
      refresh_seconds: nil,
      cached: false,
      stale: false,
      error: nil,
      notice: nil,
      search_form: to_form(%{"query" => ""}, as: :mail_search)
    }
  end

  defp event("mail:select", %{"id" => id}, socket) do
    socket = load_accounts(socket)

    if member?(socket.assigns.mail, id) && !socket.assigns.mail.command do
      socket |> clear_view(id) |> request(false)
    else
      socket
    end
  end

  defp event("mail:add", _, socket),
    do: socket |> put(%{adding: true}) |> load_accounts()

  defp event("mail:close_add", _, socket), do: put(socket, %{adding: false})

  defp event("mail:new_connection", _, socket) do
    mail = socket.assigns.mail

    if mail.scope == :connections && !mail.command && !mail.directory_error &&
         socket.assigns.google_status == :stored,
       do: put(socket, %{connecting: true}),
       else: socket
  end

  defp event("mail:close_connection", _, socket), do: close_connection(socket)

  defp event("mail:accounts", _, socket), do: socket |> clear_view(nil) |> load_accounts()

  defp event("mail:reload_accounts", _, socket), do: load_accounts(socket)

  defp event("mail:search", %{"mail_search" => %{"query" => query} = form}, socket)
       when is_binary(query) and byte_size(query) <= 4096 do
    socket = load_accounts(socket)

    if search_origin?(socket.assigns.mail, form) && String.length(query) <= 1024 do
      query =
        case String.trim(query) do
          "" -> nil
          value -> value
        end

      socket
      |> reset_content()
      |> put(%{
        query: query,
        list_key: System.unique_integer([:positive, :monotonic]),
        page_token: nil,
        thread_id: nil,
        search_form: to_form(%{"query" => query || ""}, as: :mail_search)
      })
      |> request(false)
    else
      socket
    end
  end

  defp event("mail:next", _, socket) do
    mail = socket.assigns.mail

    if active?(socket) && !mail.loading && is_binary(mail.next_page_token) do
      token = mail.next_page_token

      socket
      |> reset_content()
      |> put(%{
        page_token: token,
        thread_id: nil,
        list_key: System.unique_integer([:positive, :monotonic])
      })
      |> request(false)
    else
      socket
    end
  end

  defp event("mail:first", _, socket) do
    if active?(socket) do
      socket
      |> reset_content()
      |> put(%{
        page_token: nil,
        thread_id: nil,
        list_key: System.unique_integer([:positive, :monotonic])
      })
      |> request(false)
    else
      socket
    end
  end

  defp event("mail:thread", %{"id" => id}, socket) do
    data = ViewData.get(socket.assigns.mail.data_ref) || %{}
    threads = Enum.take(Map.get(data, "threads", []), 20)

    if active?(socket) && Enum.any?(threads, &(&1["id"] == id)) do
      socket |> reset_content() |> put(%{thread_id: id}) |> request(false)
    else
      socket
    end
  end

  defp event("mail:back", _, socket) do
    if active?(socket) do
      socket |> reset_content() |> put(%{thread_id: nil}) |> request(false)
    else
      socket
    end
  end

  defp event("mail:refresh", _, socket) do
    if active?(socket), do: request(socket, true), else: socket
  end

  defp event("mail:refocus", _, socket), do: refocus(socket)

  defp event("mail:more_drafts", _, socket) do
    mail = socket.assigns.mail

    if mail.more_links && mail.links != [] do
      load_links(socket, Map.fetch!(List.last(mail.links), :link_id))
    else
      socket
    end
  end

  defp event("mail:first_drafts", _, socket), do: load_links(socket, nil)

  defp event("mail:draft_location", %{"link_id" => nil}, socket),
    do: put_location(socket, nil, nil, true) |> load_links(nil)

  defp event("mail:draft_location", %{"link_id" => id}, socket)
       when is_binary(id) and byte_size(id) == 36 do
    mail = socket.assigns.mail

    if match?({:ok, _}, Ecto.UUID.cast(id)) && mail.binding do
      socket
      |> put(%{requested_draft: {id, mail.membership_instances[mail.account_id]}})
      |> authorize_location()
      |> load_links(nil)
    else
      unavailable_draft(socket)
    end
  end

  defp event("mail:attach", %{"id" => id, "workspace_id" => workspace_id}, socket)
       when is_binary(workspace_id) do
    socket = load_accounts(socket)
    mail = socket.assigns.mail

    if mail.scope == :workspace && mail.workspace_id == workspace_id && !mail.command &&
         Enum.any?(mail.accounts, &(&1.id == id && &1.status == :ready)) do
      case Mail.link(workspace_id, id, actor: actor(socket)) do
        {:ok, true} ->
          socket
          |> put(%{adding: false, notice: "Account attached to this workspace."})
          |> load_accounts()

        _ ->
          put(socket, %{notice: "The account could not be attached. Try again."})
      end
    else
      socket
    end
  end

  defp event(
         "mail:detach",
         %{"id" => id, "workspace_id" => workspace_id, "membership_id" => membership_id},
         socket
       )
       when is_binary(workspace_id) and is_binary(membership_id) do
    socket = load_accounts(socket)
    mail = socket.assigns.mail

    if mail.scope == :workspace && mail.workspace_id == workspace_id && !mail.command &&
         mail.membership_instances[id] == membership_id do
      case Mail.unlink(workspace_id, id, membership_id, actor: actor(socket)) do
        {:ok, true} ->
          socket
          |> load_accounts()
          |> put(%{notice: "Detached here. The account remains available in other workspaces."})

        _ ->
          socket
          |> put(%{notice: "The account could not be detached. Try again."})
          |> load_accounts()
      end
    else
      socket
    end
  end

  defp event("mail:check_credentials", %{"id" => id}, socket) do
    socket = load_accounts(socket)
    mail = socket.assigns.mail
    account = Enum.find(mail.accounts, &(&1.id == id && &1.status != :disconnected))

    if credential_check_allowed?(socket, account) do
      case Mail.request_read(
             %{account_id: id, generation: account.generation, kind: :credentials, owner: self()},
             actor: actor(socket)
           ) do
        {:ok, %{operation_id: operation}} ->
          socket
          |> put(%{credential_check: {id, account.generation, operation}})
          |> observe_later(operation, 0)

        _ ->
          put(socket, %{notice: "Credential check could not be queued."})
      end
    else
      socket
    end
  end

  defp event("mail:disconnect", %{"id" => id}, socket) do
    socket = load_accounts(socket)
    mail = socket.assigns.mail

    if mail.scope == :connections && !mail.command && !mail.credential_check &&
         Enum.any?(mail.accounts, &(&1.id == id)) && connected?(socket) do
      socket = clear_view(socket, nil)

      case Mail.disconnect(id, actor: @owner) do
        {:ok, %{operation_id: operation, state: :pending}} ->
          socket
          |> put(%{command: {id, operation}, notice: "Local account removed; cleanup queued…"})
          |> observe_later(operation, 0)
          |> load_accounts()

        {:ok, result} ->
          socket |> put(%{notice: disconnect_notice({:ok, {:ok, result}})}) |> load_accounts()

        _ ->
          put(socket, %{notice: disconnect_notice(nil)})
      end
    else
      socket
    end
  end

  defp event(_, _, socket), do: socket

  defp search_origin?(
         %{account_id: id, thread_id: nil} = mail,
         %{"account_id" => id, "generation" => generation} = form
       ) do
    member?(mail, id) && Enum.any?(mail.accounts, &(&1.id == id && &1.generation == generation)) &&
      search_membership?(mail, form)
  end

  defp search_origin?(_, _), do: false

  defp search_membership?(%{scope: :home}, %{
         "origin" => "home",
         "workspace_id" => "",
         "membership_id" => ""
       }),
       do: true

  defp search_membership?(%{scope: :workspace, workspace_id: workspace} = mail, %{
         "origin" => "workspace",
         "workspace_id" => workspace,
         "membership_id" => membership
       })
       when is_binary(membership),
       do: mail.membership_instances[mail.account_id] == membership

  defp search_membership?(_, _), do: false

  defp credential_check_allowed?(socket, account) do
    mail = socket.assigns.mail

    mail.scope == :connections && socket.assigns.connection_view == :gmail &&
      !mail.command && !mail.credential_check && account && connected?(socket)
  end

  defp request(socket, force) do
    socket =
      socket
      |> cancel_view()
      |> put(%{binding_ready: false, reader_return: nil})
      |> identify_editor_scope()

    mail = socket.assigns.mail

    if active?(socket) && connected?(socket) do
      account = Enum.find(mail.accounts, &(&1.id == mail.account_id))

      args = %{
        account_id: mail.account_id,
        generation: account.generation,
        membership_id: mail.membership_instances[account.id],
        owner: self(),
        workspace_id: if(mail.scope == :home, do: nil, else: mail.workspace_id),
        kind: if(mail.thread_id, do: :thread, else: :page),
        thread_id: mail.thread_id,
        query: mail.query,
        page_token: mail.page_token,
        force: force
      }

      case Mail.request_read(args, actor: actor(socket)) do
        {:ok, %{operation_id: operation}} ->
          socket
          |> put(%{task: operation, loading: true, error: nil, read_stamp: reader_stamp(socket)})
          |> observe_later(operation, 0)

        _ ->
          put(socket, %{
            task: nil,
            loading: false,
            error: :unavailable,
            read_stamp: reader_stamp(socket)
          })
      end
    else
      put(socket, %{loading: false})
    end
  end

  # Preserve the browser-owned editor through same-session reconnect/read patches.
  # This DOM key conveys no authority; the private endpoint requires a fresh binding.
  defp identify_editor_scope(socket) do
    mail = socket.assigns.mail

    with true <- is_binary(mail.thread_id),
         %{session_digest: digest} when is_binary(digest) <- actor(socket),
         account when not is_nil(account) <- Enum.find(mail.accounts, &(&1.id == mail.account_id)) do
      identity =
        {digest, account.id, account.generation, Map.get(account, :grant_version),
         Map.get(account, :client_epoch), mail.workspace_id,
         mail.membership_instances[account.id], mail.thread_id}

      id =
        :crypto.hash(:sha256, :erlang.term_to_binary(identity))
        |> Base.url_encode64(padding: false)

      put(socket, %{editor_dom_id: "mail-editor-" <> id})
    else
      _ -> put(socket, %{editor_dom_id: nil})
    end
  end

  defp apply_result(socket, {:ok, {:ok, %{data_ref: ref} = result}}) when not is_nil(ref) do
    case ViewData.get(ref) do
      data when is_map(data) ->
        put(socket, %{
          loading: false,
          task: nil,
          data_loaded: true,
          data_ref: ref,
          fetched_at: Map.get(result, :fetched_at),
          refresh_seconds: Map.get(result, :refresh_seconds),
          cached: Map.get(result, :cached, false),
          stale: Map.get(result, :stale, false),
          error: Map.get(result, :error),
          next_page_token: Map.get(data, "next_page_token")
        })
        |> seal_reader_return(data)
        |> bind_reader()

      _ ->
        apply_result(socket, {:exit, :expired})
    end
  end

  defp apply_result(socket, {:ok, {:ok, %{error: error}}}) do
    put(socket, %{
      loading: false,
      task: nil,
      error: error || :unavailable,
      stale: socket.assigns.mail.data_loaded
    })
  end

  defp apply_result(socket, _) do
    put(socket, %{
      loading: false,
      task: nil,
      error: :unavailable,
      stale: socket.assigns.mail.data_loaded
    })
  end

  # A consent return is a location, not an instruction to replay an action.
  # Seal only a thread actually returned to this owner by the scoped reader.
  defp seal_reader_return(socket, %{"id" => thread}) when is_binary(thread) do
    mail = socket.assigns.mail

    with ^thread <- mail.thread_id,
         true <- Application.get_env(:monolith, :gmail_writes_enabled, false),
         %{status: :ready, write_enabled: false} = account <-
           Enum.find(mail.accounts, &(&1.id == mail.account_id)),
         %{session_digest: digest} <- actor(socket),
         {:ok, raw} <- Base.decode16(digest, case: :lower) do
      scope = %{
        session_digest: raw,
        account_id: account.id,
        generation: account.generation,
        origin: mail.scope,
        workspace_id: mail.workspace_id,
        membership_id: mail.membership_instances[account.id],
        thread_id: thread
      }

      case ReaderReturn.remember(scope, mail.query, mail.page_token) do
        {:ok, ref} ->
          token =
            Phoenix.Token.encrypt(
              MonolithWeb.Endpoint,
              "gmail-reader-return-v1",
              Map.put(scope, :result_ref, ref)
            )

          put(socket, %{reader_return: token})

        _ ->
          put(socket, %{reader_return: nil})
      end
    else
      _ -> socket
    end
  end

  defp seal_reader_return(socket, _), do: socket

  defp load_accounts(%{assigns: %{mail: %{workspace_id: nil, scope: :workspace}}} = socket),
    do: socket

  defp load_accounts(socket) do
    mail = socket.assigns.mail

    with {:ok, accounts} <- Mail.list_accounts(actor: @owner),
         {:ok, memberships} <- workspace_memberships(mail) do
      accounts = Enum.flat_map(accounts, &visible_account/1)

      ids =
        if mail.scope == :home,
          do: accounts |> Enum.reject(&(&1.status == :disconnected)) |> Enum.map(& &1.id),
          else: Enum.map(memberships, & &1.account_id)

      ids = Enum.filter(ids, fn id -> Enum.any?(accounts, &(&1.id == id)) end)

      socket =
        socket
        |> put(%{
          accounts: accounts,
          memberships: ids,
          directory_error: false,
          membership_instances: Map.new(memberships, &{&1.account_id, &1.id}),
          credential_checks: current_credential_checks(mail.credential_checks, accounts)
        })
        |> subscribe_accounts(
          if(mail.scope == :connections, do: Enum.map(accounts, & &1.id), else: ids)
        )

      if mail.account_id && (mail.account_id not in ids || reader_authority_changed?(socket)) do
        retire_location(socket)
      else
        socket
      end
    else
      _ ->
        socket
        |> clear_view(nil)
        |> put(%{accounts: [], memberships: [], directory_error: true})
        |> subscribe_accounts([])
    end
  end

  defp reader_authority_changed?(socket) do
    case {reader_stamp(socket), socket.assigns.mail.read_stamp} do
      {{current, _}, {previous, _}} -> current != previous
      _ -> false
    end
  end

  defp retire_location(socket) do
    socket
    |> clear_view(nil)
    |> put(%{notice: "Access to this reader changed. Choose an account to continue."})
  end

  defp visible_account(%{status: :disconnected} = account) do
    case Mail.disconnect_status(account.id, actor: @owner) do
      {:ok, %{state: state, remote: remote, credentials_removed: removed} = cleanup}
      when state == :pending or remote != :revoked or not removed ->
        [Map.put(account, :cleanup, cleanup)]

      _ ->
        if account.last_error == :keychain, do: [account], else: []
    end
  end

  defp visible_account(account), do: [account]

  defp clear_view(socket, account_id) do
    socket = cancel_view(socket)
    old = socket.assigns.mail
    ViewData.clear()
    fresh = initial()

    put(
      socket,
      Map.merge(
        fresh,
        Map.take(old, [
          :workspace_id,
          :scope,
          :subscriptions,
          :accounts,
          :memberships,
          :membership_instances,
          :directory_error,
          :command
        ])
      )
      |> Map.put(:account_id, account_id)
    )
  end

  defp reset_content(socket) do
    socket = cancel_view(socket)
    ViewData.clear()

    put(socket, %{
      data_ref: nil,
      data_loaded: false,
      read_stamp: nil,
      binding: nil,
      binding_ready: false,
      reader_return: nil,
      editor_dom_id: nil,
      editor_authority: nil,
      links: [],
      links_after: nil,
      links_error: false,
      recent: [],
      more_links: false,
      draft: nil,
      requested_draft: nil,
      draft_membership: nil,
      resume_link: nil,
      fetched_at: nil,
      next_page_token: nil,
      cached: false,
      stale: false,
      error: nil
    })
  end

  defp cancel_view(socket) do
    case socket.assigns.mail.task do
      nil ->
        socket

      id ->
        Mail.cancel_read(id, actor: actor(socket))
        put(socket, %{task: nil, loading: false})
    end
  end

  defp cancel_credential_check(socket) do
    case socket.assigns.mail.credential_check do
      nil ->
        socket

      {_, _, id} ->
        Mail.cancel_read(id, actor: actor(socket))
        put(socket, %{credential_check: nil})
    end
  end

  defp current_credential_checks(checks, accounts) do
    Map.filter(checks, fn {id, check} ->
      Enum.any?(
        accounts,
        &(&1.id == id && &1.generation == check.generation && &1.status != :disconnected)
      )
    end)
  end

  defp credential_result({:ok, {:ok, %{status: status}}})
       when status in [
              :accessible,
              :not_found,
              :locked,
              :timeout,
              :unavailable,
              :invalid_account,
              :invalid_value,
              :changed
            ],
       do: status

  defp credential_result(_), do: :unavailable

  defp workspace_memberships(%{scope: scope}) when scope in [:connections, :home], do: {:ok, []}
  defp workspace_memberships(mail), do: Mail.workspace_accounts(mail.workspace_id, actor: @owner)

  defp subscribe_accounts(socket, ids) do
    old = socket.assigns.mail.subscriptions

    if connected?(socket) do
      Enum.each(old -- ids, &unsubscribe/1)
      Enum.each(ids -- old, &Phoenix.PubSub.subscribe(Monolith.PubSub, topic(&1)))
    end

    put(socket, %{subscriptions: ids})
  end

  # Signals carry no content or revision. Recheck durable scope even after missed
  # notifications, but do not queue another read for the same admitted stamp.
  def refocus(socket) do
    if socket.assigns.mail.account_id do
      socket |> load_accounts() |> observe_reader()
    else
      socket
    end
  end

  defp observe_reader(socket) do
    mail = socket.assigns.mail

    cond do
      mail.binding_ready && mail.read_stamp == reader_stamp(socket) ->
        socket |> load_links(mail.links_after) |> authorize_location()

      !mail.binding_ready && mail.editor_authority && !copy_authorized?(socket) ->
        revoke_editor(socket)

      true ->
        reconcile_reader(socket)
    end
  end

  defp reader_stamp(socket) do
    mail = socket.assigns.mail

    account = Enum.find(mail.accounts, &(&1.id == mail.account_id))

    if account do
      authority =
        {account.id, account.generation, mail.membership_instances[account.id], account.status,
         Map.get(account, :grant_version), Map.get(account, :client_epoch),
         Map.get(account, :write_enabled, false),
         Application.get_env(:monolith, :gmail_writes_enabled, false)}

      {authority, {Map.get(account, :mailbox_revision, 0), account.last_error}}
    end
  end

  defp reconcile_reader(socket) do
    mail = socket.assigns.mail
    stamp = reader_stamp(socket)

    case {stamp, mail.read_stamp} do
      {nil, _} ->
        socket

      {same, same} ->
        socket

      {{scope, _}, {scope, _}} ->
        socket
        |> put(%{
          data_ref: nil,
          data_loaded: false,
          cached: false,
          stale: false,
          fetched_at: nil,
          next_page_token: nil
        })
        |> request(false)

      {_, nil} ->
        request(socket, false)

      _ ->
        retire_location(socket)
    end
  end

  defp bind_reader(socket) do
    mail = socket.assigns.mail
    account = Enum.find(mail.accounts, &(&1.id == mail.account_id))

    with true <-
           is_binary(mail.thread_id) && account != nil && account.status == :ready &&
             Map.get(account, :write_enabled, false) === true && !mail.stale && !mail.error &&
             Application.get_env(:monolith, :gmail_writes_enabled, false) === true,
         {:ok, %{binding: binding, authority: stamp}} <-
           mailbox(socket, :bind, %{ref: mail.data_ref}) do
      socket
      |> put(%{
        binding: binding,
        binding_ready: true,
        editor_authority: {mail.editor_dom_id, actor(socket).session_digest, stamp}
      })
      |> load_links(nil)
      |> authorize_location()
    else
      {:ok, %{error: :reader_expired}} ->
        put(socket, %{binding_ready: false, links_error: true})

      {:ok, %{error: :revoked}} ->
        resolve_reader_loss(socket)

      {:ok, %{error: reason}} when reason in [:locked, :forbidden] ->
        revoke_editor(socket)

      _ when not is_nil(mail.binding) ->
        socket

      _ when not is_nil(mail.requested_draft) ->
        unavailable_draft(socket)

      _ ->
        socket
    end
  end

  defp load_links(socket, cursor) do
    binding = socket.assigns.mail.binding
    params = if cursor, do: %{binding: binding, after: cursor}, else: %{binding: binding}

    with true <- is_binary(binding),
         {:ok, %{links: links} = result} <- mailbox(socket, :links, params) do
      positions = source_positions(links, socket.assigns.mail.data_ref)

      safe_links =
        Enum.map(links, fn link ->
          link
          |> Map.take([:link_id, :kind, :disposition])
          |> Map.put(:source_index, positions[link.source_message_id])
        end)

      put(socket, %{
        links: safe_links,
        links_after: cursor,
        links_error: false,
        more_links: Map.get(result, :more?, false),
        recent: Enum.map(Map.get(result, :recent, []), &Map.take(&1, [:kind, :state, :reason]))
      })
    else
      {:ok, %{error: :reader_expired}} ->
        refresh_expired_reader(socket)

      {:ok, %{error: :revoked}} ->
        resolve_reader_loss(socket)

      {:ok, %{error: reason}} when reason in [:locked, :forbidden] ->
        revoke_editor(socket)

      _ ->
        put(socket, %{links: [], links_error: true, more_links: false})
    end
  end

  # A first edit may be copy-only after its handle was retired. The expired
  # binding cannot prove whether that browser may keep its private DOM.
  defp resolve_reader_loss(socket) do
    if is_nil(ViewData.get(socket.assigns.mail.data_ref)) && copy_authorized?(socket),
      do: refresh_expired_reader(socket),
      else: revoke_editor(socket)
  end

  defp copy_authorized?(socket) do
    mail = socket.assigns.mail

    with %{session_digest: digest} <- actor(socket),
         {id, ^digest, stamp} when is_binary(id) and id == mail.editor_dom_id <-
           mail.editor_authority,
         true <- mail.thread_id == stamp.original_thread_id,
         {:ok, %{authorized: true}} <- mailbox(socket, :reader_authority, stamp) do
      true
    else
      _ -> false
    end
  end

  defp refresh_expired_reader(socket) do
    socket
    |> put(%{data_ref: nil, data_loaded: false, binding_ready: false, links_error: true})
    |> request(false)
  end

  defp source_positions([], _), do: %{}

  defp source_positions(_, ref) do
    Map.get(ViewData.get(ref) || %{}, "messages", [])
    |> Enum.with_index()
    |> Map.new(fn {message, index} -> {message["id"], index} end)
  end

  defp revoke_editor(socket) do
    socket
    |> put_location(nil, nil, true)
    |> put(%{
      binding: nil,
      binding_ready: false,
      editor_dom_id: nil,
      editor_authority: nil,
      links: [],
      recent: [],
      more_links: false,
      notice: "Gmail actions are unavailable for this reader."
    })
  end

  defp put_location(socket, nil, _, true),
    do: put(socket, %{requested_draft: nil, draft: nil, draft_membership: nil, resume_link: nil})

  defp put_location(socket, draft, membership, true),
    do: put(socket, %{requested_draft: {draft, membership}})

  defp put_location(socket, _, _, false),
    do:
      put(socket, %{
        requested_draft: nil,
        draft: nil,
        draft_membership: nil,
        resume_link: nil,
        notice: "This draft’s workspace access has changed."
      })

  defp authorize_location(socket) do
    mail = socket.assigns.mail
    {id, membership} = mail.requested_draft || {mail.draft, mail.draft_membership}

    cond do
      is_nil(id) || !mail.binding_ready || mail.links_error ->
        socket

      authorized_link?(socket, id) ->
        put(socket, %{
          requested_draft: nil,
          draft: id,
          draft_membership: membership,
          resume_link: id
        })

      is_nil(mail.requested_draft) ->
        # A completed/uncertain send is no longer resumable. Remove its location
        # without closing the browser's independent receipt observer.
        put(socket, %{draft: nil, draft_membership: nil})

      true ->
        unavailable_draft(socket)
    end
  end

  defp unavailable_draft(socket),
    do:
      put(socket, %{
        requested_draft: nil,
        draft: nil,
        draft_membership: nil,
        resume_link: nil,
        notice: "This draft is unavailable in this reader."
      })

  defp authorized_link?(socket, id) do
    with binding when is_binary(binding) <- socket.assigns.mail.binding,
         {:ok, %{links: [%{link_id: ^id, disposition: state}]}} <-
           mailbox(socket, :links, %{binding: binding, link_id: id}) do
      state in [:linked, :save_unknown]
    else
      _ -> false
    end
  end

  defp mailbox(socket, command, params),
    do: Mail.mailbox_request(command, params, actor: actor(socket))

  defp actor(socket), do: Map.get(socket.assigns, :current_actor)

  defp member?(mail, id),
    do: (mail.workspace_id != nil || mail.scope == :home) && id in mail.memberships

  defp active?(socket), do: member?(socket.assigns.mail, socket.assigns.mail.account_id)
  defp put(socket, values), do: assign(socket, :mail, Map.merge(socket.assigns.mail, values))
  defp topic(id), do: "mail:#{id}"
  defp unsubscribe(nil), do: :ok
  defp unsubscribe(id), do: Phoenix.PubSub.unsubscribe(Monolith.PubSub, topic(id))

  defp disconnect_notice(
         {:ok, {:ok, %{local_removed: true, credentials_removed: true, revoked: true}}}
       ),
       do:
         "Disconnected everywhere. Local mail cache and credentials removed; Google access revoked."

  defp disconnect_notice(
         {:ok, {:ok, %{local_removed: true, credentials_removed: credentials, revoked: revoked}}}
       ) do
    "Local mail cache and workspace connections removed." <>
      if(credentials,
        do: " Local credentials removed.",
        else: " Local credentials could not be removed; review the system keychain."
      ) <>
      if(revoked,
        do: " Google access revoked.",
        else:
          " Google revocation could not be confirmed. Remove MONOLITH access in your Google account settings."
      )
  end

  defp disconnect_notice(_),
    do:
      "Disconnect could not be confirmed. Reload accounts to check local state; Google access may still need removal in your Google account settings."
end
