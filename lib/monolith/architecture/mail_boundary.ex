defmodule Monolith.Architecture.MailBoundary do
  @moduledoc false

  # Strings describe source identities without introducing application dependencies in tooling.
  @mail "Monolith.Mail"
  @google "Monolith.Google"
  @access "Monolith.Google.Access"
  @credentials "Monolith.Google.Credentials"
  @gate "Monolith.Google.DispatchGate"
  @dispatch "Monolith.Google.Dispatch"
  @buffer "Monolith.Mail.DraftBuffer"
  @return_store "Monolith.Mail.ReaderReturn"
  @writes "Monolith.Mail.Writes"
  @execution "Monolith.Mail.WriteExecution"
  @worker "Monolith.Mail.WriteWorker"
  @supervisor "Monolith.Security.ProtectedSupervisor"
  @wire "Monolith.Integrations.Google.Transport"
  @writer "Monolith.Integrations.Google.MailWriter"
  @upload "Monolith.Integrations.Google.MailUpload"
  @native "Monolith.Integrations.Google.ClientCredentials"
  @mail_resources [
    "Monolith.Mail.MailboxRevision",
    "Monolith.Mail.DraftLink",
    "Monolith.Mail.SendIntent",
    "Monolith.Mail.WriteAttempt"
  ]
  @mail_private @mail_resources ++
                  [
                    @buffer,
                    @writes,
                    @execution,
                    @worker,
                    "Monolith.Mail.MediaWorker",
                    "Monolith.Mail.WriteStore",
                    "Monolith.Mail.WriteOutcomes",
                    "Monolith.Mail.WriteRecovery",
                    "Monolith.Mail.EditorPages"
                  ]
  @grant_private ["Monolith.Google.ClientState", "Monolith.Google.GrantSwitch"]
  @grant_actions [:connect, :publish_grant, :suspend_client]
  @grant_fields [:calendar_enabled, :write_enabled, :credential_slot, :credential_version]
  @account_fields @grant_fields ++ [:grant_version, :client_epoch, :generation]
  @private_schemas @mail_resources ++
                     @grant_private ++
                     [
                       "Monolith.Mail.Account",
                       "Monolith.Mail.WorkspaceAccount",
                       "Monolith.Mail.CacheEntry",
                       "Monolith.Mail.ReadRequest",
                       "Monolith.Mail.Disconnection"
                     ]
  @private_tables ~r/\b(?:gmail_accounts|workspace_gmail_accounts|gmail_cache_entries|mail_read_requests|google_disconnections|mail_draft_links|mail_send_intents|mail_write_attempts|google_client_states|google_grant_switches)\b/i
  @http ["Mint.HTTP", "Mint.HTTP1", "Mint.HTTP2", "Finch", "Req", "httpc", "hackney"]

  # Every exception is a particular caller and operation, never a security/worker/adapter namespace.
  @gate_calls %{
    @dispatch => [read: 3, mailbox: 5, check_turn: 1],
    @access => [issuer?: 2, barrier: 2, oauth: 2, disconnect: 2, bind_oauth_account: 1],
    @credentials => [barrier: 2, client_recovery_pending?: 0],
    @google => [barrier: 2, authorized?: 2, receipt_idle?: 1, caller: 0],
    "Monolith.Security.Vault" => [open: 1, seal_vault: 0],
    "Monolith.Security.SessionLifecycle" => [barrier: 2, session_open?: 1],
    "Monolith.Integrations.Google" => [check_turn: 0, owned?: 0],
    @wire => [check_turn: 1, check_turn: 0]
  }

  @access_edges %{
    issue: {@dispatch, 2},
    exchange: {"Monolith.Mail.OAuthExchange", 3},
    disconnect!: {"Monolith.Mail.Disconnects", 2},
    remove_disconnected: {"Monolith.Mail.Disconnects", 2},
    revoke_disconnected: {"Monolith.Mail.Disconnects", 1},
    reconcile_all: {@google, 0},
    wire_current?: {@gate, 2}
  }

  @return_edges %{
    "MonolithWeb.HomeMail" => {:seal_reader_return, 2, :remember, 3},
    "MonolithWeb.GoogleOAuthController" => {:reader_context, 5, :claim, 2},
    "MonolithWeb.Plugs.GoogleOAuthCallback" => {:reader, 2, :land, 3},
    "MonolithWeb.HomeLive" => {:restore_reader, 2, :redeem, 2}
  }

  def check(index) do
    Enum.flat_map(index.references, &reference(&1, index.workers)) ++
      Enum.flat_map(index.declarations, &declaration/1) ++
      Enum.flat_map(index.calls, &call(&1, index.workers)) ++
      reader_return_timers(index) ++ worker_network_paths(index)
  end

  @restricted_references %{
    @return_store => {:mail_private, [@return_store | Map.keys(@return_edges)]},
    @gate => {:google_dispatch, [@gate | Map.keys(@gate_calls)]},
    @dispatch => {:google_dispatch, [@dispatch, @google, @gate]},
    @writer => {:google_provider, [@writer, @dispatch, @buffer]},
    @upload => {:google_provider, [@upload, @writer, @wire]}
  }

  defp reference(site, workers) do
    from = name(site.module)
    target = name(site.target)

    cond do
      child_spec?(site, target) ->
        []

      forbidden_mail_reference?(site, from, target, workers) ->
        finding(site, :mail_private, target)

      target in @grant_private and not grant_resource_owner?(from, target) ->
        finding(site, :grant_private, target)

      restriction = Map.get(@restricted_references, target) ->
        {rule, owners} = restriction
        if from in owners, do: [], else: finding(site, rule, target)

      true ->
        []
    end
  end

  defp forbidden_mail_reference?(site, from, target, workers) when target in @mail_private do
    not domain?(from, @mail) or
      (MapSet.member?(workers, site.module) and from != target and
         {from, target} not in [
           {"Monolith.Mail.MediaWorker", @worker},
           {"Monolith.Mail.SweepWorker", "Monolith.Mail.WriteRecovery"}
         ])
  end

  defp forbidden_mail_reference?(_, _, _, _), do: false

  defp child_spec?(%{child?: true, function: {module, :runtime_children, 0}}, target),
    do: name(module) == @supervisor and target in [@gate, @buffer, @return_store]

  defp child_spec?(_, _), do: false

  defp grant_resource_owner?(from, target) do
    from in [target, @google, @access] or
      (from == @credentials and target == "Monolith.Google.ClientState")
  end

  defp declaration(site) do
    if retired_api?(name(site.module), site.name),
      do: finding(site, :retired_google_api, site.name),
      else: []
  end

  defp retired_api?(module, function) do
    (module in [@google, @access] and function in [:access_token, :access_token!]) or
      (module == @access and function == :accept) or
      (module == @mail and function in [:save_connection, :save_connection!])
  end

  defp call(site, workers) do
    from = name(site.module)
    target = name(site.target)
    mfa = {site.name, site.arity}

    cond do
      retired_api?(target, site.name) -> finding(site, :retired_google_api, target)
      forged_authority?(site, from) -> finding(site, :private_authority, site.name)
      mail_private_call?(site, from, target, workers) -> finding(site, :mail_private, target)
      grant_bypass?(site, from, target) -> finding(site, :grant_publication, target)
      database_bypass?(site, from, target, workers) -> finding(site, :private_database, target)
      dispatch_bypass?(site, from, target, mfa) -> finding(site, :google_dispatch, target)
      provider_bypass?(site, from, target, workers) -> finding(site, :google_provider, target)
      true -> []
    end
  end

  defp forged_authority?(%{name: :%{}, arguments: pairs}, from) do
    ({:role, :google_authority} in pairs and from not in [@access, @credentials]) or
      ({:role, :mail_writer} in pairs and
         from not in [@worker, @writes, "Monolith.Mail.WriteStore"])
  end

  defp forged_authority?(_, _), do: false

  defp mail_private_call?(_, @return_store, @return_store, _), do: false

  defp mail_private_call?(%{function: {_, caller, n}} = site, from, @return_store, _),
    do: Map.get(@return_edges, from) != {caller, n, site.name, site.arity}

  defp mail_private_call?(_, _, @return_store, _), do: true

  defp mail_private_call?(site, from, target, workers) do
    MapSet.member?(workers, site.module) and from != target and target in @mail_private and
      {from, target, site.name, site.arity} not in [
        {"Monolith.Mail.MediaWorker", @worker, :run, 3},
        {"Monolith.Mail.SweepWorker", "Monolith.Mail.WriteRecovery", :sweep, 0}
      ]
  end

  defp grant_bypass?(%{name: :define, arguments: args, resource: resource}, from, _) do
    "Monolith.Mail.Account" in [from, name(resource)] and grant_interface?(args)
  end

  defp grant_bypass?(
         %{name: action, arguments: args, action: context},
         "Monolith.Mail.Account",
         _
       )
       when action in [:accept, :default_accept, :set_attribute, :atomic_update] do
    context not in @grant_actions and
      contains?(List.first(args), &(&1 in @account_fields or &1 == :*))
  end

  defp grant_bypass?(%{name: fun}, from, @native) when fun in [:install, :delete, :load],
    do: from not in [@native, @credentials]

  defp grant_bypass?(%{name: fun}, from, "Monolith.Integrations.Google.Keychain" = keychain)
       when fun in [:get, :put, :delete], do: from not in [keychain, @access]

  defp grant_bypass?(%{name: :vault}, from, @access), do: from != @access

  defp grant_bypass?(%{name: fun, arguments: args, first_module: first}, from, target)
       when target in ["Ash", "Ash.Changeset"] and
              fun in [
                :for_create,
                :for_update,
                :create,
                :create!,
                :update,
                :update!,
                :bulk_create,
                :bulk_create!,
                :bulk_update,
                :bulk_update!
              ] do
    publishes?(args, from, name(first)) or changes_grant_fields?(args, from)
  end

  defp grant_bypass?(%{name: fun, arguments: args}, from, "Ash.Changeset")
       when fun in [
              :change_attribute,
              :force_change_attribute,
              :change_attributes,
              :force_change_attributes
            ],
       do: changes_grant_fields?(args, from)

  defp grant_bypass?(%{name: fun, arguments: args}, from, target)
       when target in ["Ash", "Ash.ActionInput"] and
              fun in [:for_action, :run_action, :run_action!],
       do: from != @worker and contains?(args, &(&1 == :perform_write))

  defp grant_bypass?(_, _, _), do: false

  defp grant_interface?([interface, opts]) when is_list(opts),
    do: Keyword.get(opts, :action, interface) in @grant_actions

  defp grant_interface?([interface]), do: interface in @grant_actions
  defp grant_interface?(_), do: false

  defp publishes?(args, from, first) do
    (from != @access and contains?(args, &(&1 == :publish_grant))) or
      (from != @credentials and contains?(args, &(&1 == :suspend_client))) or
      (from != @access and first == "Monolith.Mail.Account" and contains?(args, &(&1 == :connect)))
  end

  defp changes_grant_fields?(args, from),
    do: from not in [@access, @credentials] and contains?(args, &(&1 in @grant_fields))

  # Unlike the gate and dispatcher (entirely private), these facades also have
  # public admission/projection functions. Restrict only the internal operations.
  @internal_edges %{
    {@mail, :dispatch_scope} => {3, [@dispatch, @gate]},
    {@mail, :claim_dispatch} => {2, []},
    {@mail, :read_dispatch_current?} => {2, []},
    {@mail, :perform_write} => {4, [@worker]},
    {@mail, :perform_write!} => {4, []},
    {@mail, :retire_editor_session} => {1, ["Monolith.Security.SessionLifecycle"]},
    {@google, :read} => {3, ["Monolith.Mail.Operations", "Monolith.Calendar.Operations"]},
    {@google, :barrier} => {2, ["Monolith.Mail.Disconnects", "Monolith.Mail.WorkspaceAccount"]},
    {@google, :mailbox} => {4, [@execution]},
    {@google, :dispatch_caller} => {0, [@execution]},
    {@google, :receipt_idle?} => {1, ["Monolith.Mail.WriteRecovery"]},
    {@google, :reconcile_grants} => {0, ["Monolith.Mail.SweepWorker"]},
    {@google, :authorized?} => {2, [@writes]}
  }

  defp dispatch_bypass?(_, same, same, _), do: false

  defp dispatch_bypass?(%{function: {_, :claim_mutation, 1}}, @gate, @mail, {:claim_dispatch, 2}),
    do: false

  defp dispatch_bypass?(
         %{function: {_, :read_claim, 2}},
         @gate,
         @mail,
         {:read_dispatch_current?, 2}
       ),
       do: false

  defp dispatch_bypass?(
         %{function: {_, :diagnostic_current?, 2}},
         @access,
         @mail,
         {:read_dispatch_current?, 2}
       ),
       do: false

  defp dispatch_bypass?(
         %{function: {_, caller, arity}} = site,
         @wire,
         @gate,
         {:before_mutation, 0}
       ) do
    {caller, arity} not in [writer_request: 2, writer_on_loopback: 4] or
      Map.has_key?(site, :arguments)
  end

  # The grant journal checks its existing transport owner immediately before
  # exposing a refresh token or consuming an OAuth code. Neither check admits work.
  defp dispatch_bypass?(
         %{function: {_, :bound_exchange, 4}, arguments: [:oauth]},
         @access,
         @gate,
         {:check_turn, 1}
       ),
       do: false

  defp dispatch_bypass?(
         %{function: {_, :refresh_source, 2}, arguments: []},
         @access,
         @gate,
         {:check_turn, 0}
       ),
       do: false

  defp dispatch_bypass?(
         %{function: {_, :release_account, 1}, arguments: []},
         @access,
         @gate,
         {:registered?, 0}
       ),
       do: false

  defp dispatch_bypass?(_, from, @gate, mfa), do: mfa not in Map.get(@gate_calls, from, [])
  defp dispatch_bypass?(_, @google, @dispatch, mfa), do: mfa not in [read: 3, mailbox: 4]

  defp dispatch_bypass?(_, @gate, @dispatch, mfa),
    do: mfa not in [observed: 3, mailbox_callback: 4]

  defp dispatch_bypass?(_, _, @dispatch, _), do: true

  defp dispatch_bypass?(site, from, @access, _) when is_map_key(@access_edges, site.name),
    do: Map.fetch!(@access_edges, site.name) != {from, site.arity}

  defp dispatch_bypass?(site, from, target, _)
       when target in ["GenServer", "Agent", "ets", "gen_server", "Process", "sys"] do
    owner = name(Map.get(site, :first_module))
    owner in [@buffer, @gate, @return_store] and from != owner
  end

  defp dispatch_bypass?(_, from, @buffer, _), do: not domain?(from, @mail)

  defp dispatch_bypass?(site, from, target, _) do
    case Map.get(@internal_edges, {target, site.name}) do
      {arity, allowed} -> arity != site.arity or from not in allowed
      nil -> false
    end
  end

  @observation_callbacks [
    effect: 3,
    observe: 3,
    inbox: 2,
    inbox_unread: 1,
    thread: 2,
    attachment: 3,
    search: 3,
    calendars: 1,
    events: 4
  ]
  @provider_selectors %{
    mail_write_provider: [@dispatch, @buffer],
    gmail_provider: [@access],
    gmail_vault: [@access],
    calendar_provider: [@dispatch]
  }

  defp provider_bypass?(_, same, same, _), do: false

  defp provider_bypass?(%{name: fun}, from, @writer, _) when fun in [:observe, :effect],
    do: from != @dispatch

  defp provider_bypass?(%{name: :upload}, from, @upload, _), do: from != @writer

  defp provider_bypass?(%{name: :request}, from, @wire, _),
    do: from not in ["Monolith.Integrations.Google", "Monolith.Integrations.Google.Calendar"]

  defp provider_bypass?(%{name: :writer_request}, from, target, _) when target in [@wire, "nil"],
    do: from != @writer

  defp provider_bypass?(%{name: fun}, from, "Monolith.Integrations.Google", _)
       when fun in [:exchange_code, :refresh, :identity, :revoke], do: from != @access

  defp provider_bypass?(%{name: fun}, from, "Monolith.Integrations.Google", _)
       when fun in [:inbox, :inbox_unread, :thread, :search, :attachment], do: from != @dispatch

  defp provider_bypass?(%{name: fun}, from, "Monolith.Integrations.Google.Calendar", _)
       when fun in [:calendars, :events], do: from != @dispatch

  defp provider_bypass?(%{name: :provider}, from, @access, _),
    do: from not in [@dispatch, "Monolith.Mail.OAuth"]

  defp provider_bypass?(%{target: nil, name: fun, arity: arity}, from, _, _)
       when {fun, arity} in @observation_callbacks, do: from != @dispatch

  defp provider_bypass?(
         %{name: fun, arguments: [:monolith, selector | _]},
         from,
         "Application",
         _
       )
       when fun in [:get_env, :fetch_env, :fetch_env!] and
              is_map_key(@provider_selectors, selector),
       do: from not in Map.fetch!(@provider_selectors, selector)

  defp provider_bypass?(site, from, target, workers) when target in @http,
    do:
      MapSet.member?(workers, site.module) or domain?(from, @mail) or
        domain?(from, "Monolith.Calendar")

  defp provider_bypass?(_, _, _, _), do: false

  # The return store has no background workflow. Its sole asynchronous operation
  # is a self-addressed one-shot deletion; callback reachability rejects rearming.
  defp reader_return_timers(index) do
    sites = Enum.filter(index.async, &(name(&1.module) == @return_store))
    check_return_timers(sites, index.calls)
  end

  defp check_return_timers([], _), do: []

  defp check_return_timers([%{module: owner} | _] = sites, all_calls) do
    calls = Enum.filter(all_calls, &(&1.module == owner))
    bad = Enum.reject(sites, &return_expiry?(&1, calls))

    Enum.flat_map(
      bad ++ rearmed_expiries(owner, sites, calls),
      &finding(&1, :reader_return_timer, &1.name)
    )
  end

  defp return_expiry?(
         %{
           function: {_, :store, 4},
           target: Process,
           name: :send_after,
           arguments: [{:self, _, []}, {:expire, {var, _, nil}}, {_, _, nil}, [abs: true]]
         } = site,
         calls
       ) do
    assignments =
      for %{name: :=, function: fun, arguments: [{^var, _, nil}, rhs]} = call <- calls,
          fun == site.function,
          do: {call.line, rhs}

    case assignments do
      [{line, {{:., _, [_, :generate]}, _, []}}] when line < site.line ->
        generator? =
          &match?(
            %{function: fun, line: ^line, target: Ash.UUID, name: :generate}
            when fun == site.function,
            &1
          )

        Enum.any?(calls, generator?)

      _ ->
        false
    end
  end

  defp return_expiry?(_, _), do: false

  defp rearmed_expiries(owner, sites, calls) do
    local = Enum.filter(calls, &(&1.target == owner))
    callers = Enum.group_by(local, &{&1.target, &1.name, &1.arity}, & &1.function)

    for site <- sites,
        MapSet.member?(
          upstream([site.function], callers, MapSet.new()),
          {owner, :handle_info, 2}
        ),
        do: site
  end

  # Follow raw network calls backwards to Gmail/Calendar jobs, including shared
  # helpers. Visit each function once; recursion and branching do not expand paths.
  defp worker_network_paths(index) do
    entries =
      for site <- index.async,
          site.name == :perform,
          site.arity == 1,
          domain?(name(site.module), @mail) or domain?(name(site.module), "Monolith.Calendar"),
          into: %{},
          do: {site.function, site}

    if map_size(entries) == 0 do
      []
    else
      callers = Enum.group_by(index.calls, &{&1.target, &1.name, &1.arity}, & &1.function)

      seeds =
        for site <- index.calls,
            name(site.target) in @http,
            name(site.module) != @wire,
            do: site.function

      reached = upstream(seeds, callers, MapSet.new())

      for {entry, site} <- entries,
          MapSet.member?(reached, entry),
          finding <- finding(site, :worker_network_path, "raw HTTP"),
          do: finding
    end
  end

  defp upstream([], _, visited), do: visited
  defp upstream([nil | rest], callers, visited), do: upstream(rest, callers, visited)

  defp upstream([entry | rest], callers, visited) do
    if MapSet.member?(visited, entry) do
      upstream(rest, callers, visited)
    else
      upstream(Map.get(callers, entry, []) ++ rest, callers, MapSet.put(visited, entry))
    end
  end

  defp database_bypass?(site, from, target, workers) do
    db? =
      target in [
        "Monolith.Repo",
        "Ecto.Query",
        "Ecto.Adapters.SQL",
        "Exqlite.Sqlite3",
        "Monolith.Security.Database"
      ]

    db? and not infrastructure_call?(site, from, target) and
      (String.starts_with?(from, "MonolithWeb.") or MapSet.member?(workers, site.module) or
         domain?(from, @mail) or domain?(from, @google) or domain?(from, "Monolith.Calendar") or
         private_database_target?(site, from))
  end

  defp infrastructure_call?(
         %{function: {_, :orphan?, 1}, name: :get, arguments: [_, _], first_module: schema},
         "Monolith.Mail.WriteRecovery",
         "Monolith.Repo"
       ),
       do: name(schema) == "Oban.Job"

  @legacy_reads %{
    {:export, 4} => "SELECT id FROM plaintext.gmail_accounts ORDER BY id",
    {:legacy_client_schema?, 1} =>
      "SELECT type FROM sqlite_schema WHERE name = 'google_client_states' COLLATE NOCASE",
    {:legacy_client_marker?, 1} => "SELECT id, phase, epoch FROM google_client_states LIMIT 2"
  }

  defp infrastructure_call?(
         %{function: {_, fun, arity}, name: :rows, arguments: [_, sql]},
         "Monolith.Security.DatabaseMigration",
         "Monolith.Security.Database"
       )
       when is_binary(sql),
       do: Map.get(@legacy_reads, {fun, arity}) == sql

  defp infrastructure_call?(_, _, _), do: false

  defp private_database_target?(site, _from) do
    args = Map.get(site, :arguments, [])
    first = name(Map.get(site, :first_module))
    schemas = Map.get(site, :query_modules, [])

    first in @private_schemas or Enum.any?(schemas, &(name(&1) in @private_schemas)) or
      contains?(args, &(is_binary(&1) and Regex.match?(@private_tables, &1)))
  end

  defp contains?(node, predicate) when is_list(node),
    do: Enum.any?(node, &contains?(&1, predicate))

  defp contains?(node, predicate) when is_tuple(node),
    do: contains?(Tuple.to_list(node), predicate)

  defp contains?(node, predicate), do: predicate.(node)

  defp domain?(name, root), do: name == root or String.starts_with?(name, root <> ".")
  defp name(module), do: module |> Atom.to_string() |> String.trim_leading("Elixir.")

  defp finding(site, rule, target) do
    [
      %{
        file: site.file,
        line: site.line,
        rule: rule,
        message: "#{name(site.module)} violates #{rule} boundary: #{target}"
      }
    ]
  end
end
