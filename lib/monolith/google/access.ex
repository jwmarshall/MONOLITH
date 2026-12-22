defmodule Monolith.Google.Access do
  @moduledoc "Google credential issuer. Native slots are selected only by committed SQL authority."
  alias Monolith.Google.{ClientState, Credentials, DispatchGate, GrantSwitch, Scopes}
  alias Monolith.Mail
  alias Monolith.Mail.{Account, OAuth, WorkspaceAccount}
  @owner %{role: :local_owner}
  @issuer %{role: :google_authority}

  @doc "Serializes shared connection work; nested calls by the same process are supported."
  def serial(id, fun), do: :global.trans({{__MODULE__, id}, self()}, fun, [node()])

  def writes_enabled?, do: Application.get_env(:monolith, :gmail_writes_enabled, false) === true

  def epoch_active?(epoch) when is_binary(epoch) do
    case Ash.get(ClientState, 1, actor: @issuer) do
      {:ok, %{epoch: ^epoch, phase: phase}} when phase in [:legacy, :active] -> true
      _ -> false
    end
  end

  def epoch_active?(_), do: false

  def authorized?(%{client_epoch: epoch} = scope, :oauth) do
    epoch_active?(epoch) and oauth_target?(scope) and oauth_origin?(scope) and
      (scope[:capability] != :write or writes_enabled?())
  end

  def authorized?(%{account_id: id, generation: gen, client_epoch: epoch} = scope, kind)
      when kind in [:read, :calendar, :write, :disconnect] do
    with true <- epoch_active?(epoch),
         {:ok, %{generation: ^gen, client_epoch: ^epoch} = account} <-
           Mail.get_account(id, actor: @owner),
         true <- membership?(id, scope[:workspace_id], scope[:membership_id]) do
      permits?(account, scope, kind)
    else
      _ -> false
    end
  end

  def authorized?(_, _), do: false

  defp permits?(%{status: :disconnected}, _, :disconnect), do: true

  defp permits?(
         %{status: :ready, mailbox_revision: revision},
         %{mailbox_revision: revision},
         :read
       ),
       do: true

  defp permits?(%{status: :ready, calendar_enabled: true}, _, :calendar), do: true

  defp permits?(
         %{status: :ready, write_enabled: true, grant_version: grant},
         %{grant_version: grant},
         :write
       )
       when is_binary(grant), do: writes_enabled?()

  defp permits?(_, _, _), do: false

  defp membership?(_, nil, nil), do: true

  defp membership?(id, workspace, membership)
       when is_binary(workspace) and is_binary(membership) do
    match?(
      {:ok, %{id: ^membership, account_id: ^id, workspace_id: ^workspace}},
      Mail.get_membership(membership, actor: @owner)
    )
  end

  defp membership?(_, _, _), do: false

  defp oauth_target?(%{account_id: nil, capability: :gmail}), do: true

  defp oauth_target?(%{account_id: id, generation: gen, client_epoch: epoch} = scope) do
    case Mail.get_account(id, actor: @owner) do
      {:ok, %{generation: ^gen} = account} ->
        scope[:capability] == :gmail or
          (account.status == :ready and account.client_epoch == epoch)

      _ ->
        false
    end
  end

  defp oauth_target?(_), do: false

  defp oauth_origin?(%{capability: :write, origin: :home, workspace_id: nil, membership_id: nil}),
    do: true

  defp oauth_origin?(%{capability: :write, origin: :workspace} = s),
    do: is_binary(s.membership_id) and membership?(s.account_id, s.workspace_id, s.membership_id)

  defp oauth_origin?(%{capability: c, origin: o, workspace_id: id})
       when c in [:gmail, :calendar] and o in [:onboarding, :connections],
       do: match?({:ok, %{id: ^id}}, Monolith.Workspaces.get_workspace(id, actor: @owner))

  defp oauth_origin?(_), do: false

  def oauth_scope(attempt) do
    Map.take(attempt, [:workspace_id, :membership_id, :capability, :origin, :client_epoch])
    |> Map.merge(%{
      account_id: attempt.expected_account_id,
      generation: attempt.expected_generation,
      session_digest: Base.encode16(attempt.session_digest, case: :lower)
    })
  end

  @doc "Perform one admitted consent exchange, staging proof before the one-use publication turn."
  def exchange(attempt, code, authorize) do
    scope = oauth_scope(attempt)
    DispatchGate.oauth(scope, fn -> admitted_exchange(scope, attempt, code, authorize) end)
  end

  defp admitted_exchange(scope, attempt, code, authorize) do
    if authorized?(scope, :oauth) and OAuth.exchanging?(attempt) do
      exchange_target(scope.account_id, attempt, code, authorize)
    else
      {:error, :wrong_account}
    end
  end

  defp exchange_target(nil, attempt, code, authorize),
    do: unbound_exchange(attempt, code, authorize)

  defp exchange_target(id, attempt, code, authorize) do
    serial(id, fn -> bound_exchange(id, attempt, code, authorize) end)
  end

  defp bound_exchange(id, attempt, code, authorize) do
    with :ok <- recover(id),
         {:ok, account} <- Mail.get_account(id, actor: @owner),
         true <- authorized?(oauth_scope(attempt), :oauth),
         {:ok, switch} <- reserve(id, account.subject, account, attempt),
         :ok <- DispatchGate.check_turn(:oauth),
         {:ok, switch} <- advance(switch, %{phase: :exchanging}) do
      prove_identity(code_identity(attempt, code), attempt, account, switch, authorize)
    else
      false -> {:error, :wrong_account}
      error -> error
    end
  end

  defp prove_identity(
         {:ok, tokens, %{subject: sub} = identity},
         attempt,
         %{subject: sub} = account,
         switch,
         authorize
       ),
       do: prove(attempt, account, switch, identity, tokens, authorize)

  defp prove_identity({:ok, _, _}, _, _, switch, _),
    do: reject_candidate(switch, :wrong_account)

  defp prove_identity({:error, reason}, _, _, switch, _)
       when reason in [:forbidden, :denied, :invalid_grant],
       do: reject_candidate(switch, reason)

  defp prove_identity(error, _, _, _, _), do: error

  defp reject_candidate(switch, reason) do
    with :ok <- discard(switch), do: {:error, reason}
  end

  # New connection codes precede knowledge of sub. They never consume a selected reusable source.
  defp unbound_exchange(attempt, code, authorize) do
    with {:ok, tokens, identity} <- code_identity(attempt, code) do
      serial({:subject, :crypto.hash(:sha256, identity.subject)}, fn ->
        exchange_subject(attempt, identity, tokens, authorize)
      end)
    end
  end

  defp exchange_subject(attempt, identity, tokens, authorize) do
    with {:ok, previous} <- Mail.find_account(identity.subject, actor: @owner) do
      id = if previous, do: previous.id, else: Ash.UUID.generate()
      serial(id, fn -> bind_subject(id, attempt, identity, tokens, authorize) end)
    end
  end

  defp bind_subject(id, attempt, identity, tokens, authorize) do
    with :ok <- DispatchGate.bind_oauth_account(id),
         :ok <- recover(id),
         {:ok, current} <- Mail.find_account(identity.subject, actor: @owner),
         true <- snapshot_matches?(attempt, current, identity.subject),
         {:ok, switch} <- reserve(id, identity.subject, current, attempt) do
      prove(attempt, current, switch, identity, tokens, authorize)
    else
      false -> {:error, :wrong_account}
      error -> error
    end
  end

  defp snapshot_matches?(attempt, account, subject) do
    Map.get(attempt.connection_snapshot.value, :crypto.hash(:sha256, subject)) ==
      if(account, do: Map.take(account, [:id, :generation]), else: nil)
  end

  defp code_identity(attempt, code) do
    with {:ok, tokens} <- provider().exchange_code(code, attempt.verifier, attempt.callback_url),
         :ok <- valid_tokens(tokens),
         true <- Scopes.covers?(tokens, attempt.requested),
         {:ok, identity} <- identify(tokens.access_token) do
      {:ok, tokens, identity}
    else
      false -> {:error, :forbidden}
      error -> error
    end
  end

  defp identify(token) do
    case provider().identity(token) do
      {:ok, %{subject: sub, email: email}} = verified
      when is_binary(sub) and sub != "" and is_binary(email) and email != "" ->
        verified

      {:error, reason} ->
        {:error, {:identity, reason}}

      _ ->
        {:error, {:identity, :invalid_response}}
    end
  end

  defp prove(attempt, account, switch, identity, %{refresh_token: token}, authorize)
       when is_binary(token) and byte_size(token) > 0 do
    # The verified distinct credential is not the selected refresh source.
    with {:ok, safe} <- advance(switch, %{phase: :reserved}),
         {:ok, staged} <-
           stage(safe, token, :staged_distinct, prior_rights(account), attempt.requested) do
      publish_consent(attempt, account, staged, identity, authorize)
    end
  end

  defp prove(
         attempt,
         %{client_epoch: epoch, status: :ready} = account,
         switch,
         identity,
         _,
         authorize
       )
       when epoch == attempt.client_epoch do
    with {:ok, safe} <- advance(switch, %{phase: :reserved}),
         {:ok, tokens, exposed} <- refresh_source(account, safe),
         {:ok, %{subject: sub}} when sub == account.subject <- identify(tokens.access_token),
         {:ok, staged} <-
           stage(
             exposed,
             Map.get(tokens, :refresh_token),
             :staged_active,
             Scopes.surviving(account, tokens),
             attempt.requested
           ) do
      if Scopes.covers?(tokens, attempt.requested) do
        publish_consent(attempt, account, staged, identity, authorize)
      else
        recover(account.id)
        {:error, :forbidden}
      end
    else
      {:ok, _} -> fail_exposure(account, :wrong_account)
      {:error, :not_found} -> fail_exposure(account, :reconnect)
      {:error, reason} -> fail_exposure(account, reason)
    end
  end

  defp prove(_, _, switch, _, _, _) do
    discard(switch)
    {:error, :reconnect}
  end

  defp fail_exposure(a, reason) do
    with :ok <- recover(a.id), do: {:error, reason}
  end

  defp publish_consent(attempt, account, switch, identity, authorize) do
    result =
      DispatchGate.barrier({:account, switch.account_id}, fn ->
        consent_commit(attempt, account, switch, identity, authorize)
      end)

    case result do
      {:ok, :declined} ->
        with :ok <- recover(switch.account_id), do: {:error, :wrong_account}

      {:ok, next} ->
        cleanup_published(next.id)
        Mail.enqueue_refresh(next)
        Mail.notify_change(next.id)
        {:ok, next}

      error ->
        error
    end
  end

  defp consent_commit(attempt, account, switch, identity, authorize) do
    with true <- authorized?(oauth_scope(attempt), :oauth),
         {:ok, epoch} when epoch == attempt.client_epoch <- Credentials.active_epoch(),
         :ok <- authorize.(),
         :ok <- OAuth.authorize_publication(attempt) do
      rights = %{read: true, calendar: switch.requested_calendar, write: switch.requested_write}
      publish(account, switch, rights, identity, attempt)
    else
      _ -> {:ok, :declined}
    end
  end

  @doc "Checks the immutable shared generation without accessing credentials."
  def current?(id, generation) do
    case Mail.get_account(id, actor: @owner) do
      {:ok, %{generation: ^generation, status: status}} when status != :disconnected -> true
      _ -> false
    end
  end

  defp prior_rights(nil), do: %{read: false, write: false, calendar: false}

  defp prior_rights(a),
    do: %{read: a.status == :ready, write: a.write_enabled, calendar: a.calendar_enabled}

  @doc false
  def wire_current?(binding, kind) do
    wire_available?(binding, kind) and journal_allows?(binding, kind) and
      Credentials.active_epoch() == {:ok, binding.client_epoch}
  end

  defp wire_available?(%{account_id: id}, kind) when kind in [:read, :calendar, :write] do
    case Mail.get_account(id, actor: @owner) do
      {:ok, a} -> not cooldown?(a)
      _ -> false
    end
  end

  defp wire_available?(_, _), do: true

  defp journal_allows?(_, :disconnect), do: true

  defp journal_allows?(%{account_id: nil}, :oauth) do
    case Process.get({__MODULE__, :reservation}) do
      {id, _} -> owns_journal?(id)
      nil -> true
    end
  end

  defp journal_allows?(%{account_id: id}, _) when is_binary(id), do: owns_journal?(id)
  defp journal_allows?(_, _), do: false

  defp owns_journal?(id) do
    case journal(id) do
      {:ok, nil} -> true
      {:ok, %{phase: p}} when p in [:reserved, :published] -> true
      {:ok, %{candidate_slot: slot}} -> Process.get({__MODULE__, :reservation}) == {id, slot}
      _ -> false
    end
  end

  defp reserve(id, subject, account, intent) do
    attrs = %{
      account_id: id,
      subject: subject,
      client_epoch: intent.client_epoch,
      generation: account && account.generation,
      old_slot: account && account.credential_slot,
      old_version: if(account, do: account.credential_version, else: 0),
      candidate_slot: Ash.UUID.generate(),
      intent: intent.capability,
      workspace_id: intent[:workspace_id],
      membership_id: intent[:membership_id]
    }

    with {:ok, switch} <-
           GrantSwitch
           |> Ash.Changeset.for_create(:reserve, attrs, actor: @issuer)
           |> Ash.create() do
      Process.put({__MODULE__, :reservation}, {id, switch.candidate_slot})
      {:ok, switch}
    end
  end

  defp advance(row, attrs),
    do:
      row
      |> Ash.Changeset.for_update(
        :advance,
        Map.merge(attrs, journal_fence(row)),
        actor: @issuer
      )
      |> Ash.update()

  defp journal_fence(row),
    do: %{expected_phase: row.phase, expected_candidate: row.candidate_slot}

  defp stage(row, token, phase, surviving, requested) do
    with :ok <- store_candidate(row.candidate_slot, token) do
      advance(row, %{
        phase: phase,
        rotated: not is_nil(token),
        surviving_read: surviving.read,
        surviving_write: surviving.write,
        surviving_calendar: surviving.calendar,
        requested_write: requested.write,
        requested_calendar: requested.calendar
      })
    end
  end

  defp store_candidate(_, nil), do: :ok

  defp store_candidate(slot, token) do
    case vault().put(slot, token) do
      :ok -> :ok
      {:error, r} when r in [:locked, :timeout, :unavailable] -> {:error, {:keychain, r}}
      _ -> {:error, {:keychain, :unavailable}}
    end
  rescue
    _ -> {:error, {:keychain, :unavailable}}
  catch
    _, _ -> {:error, {:keychain, :unavailable}}
  end

  defp refresh_source(account, switch) do
    with {:ok, token} <- credential(account.credential_slot),
         :ok <- DispatchGate.check_turn(),
         {:ok, exposed} <- advance(switch, %{phase: :exposed}) do
      refresh_reply(provider().refresh(token), exposed)
    else
      {:error, :not_found} ->
        with {:ok, exposed} <- advance(switch, %{phase: :exposed}),
             :ok <- recover_switch(exposed),
             do: {:error, :reconnect}

      error ->
        error
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp refresh_reply({:ok, reply}, exposed) do
    with :ok <- valid_tokens(reply), do: {:ok, reply, exposed}
  end

  defp refresh_reply({:error, reason}, exposed)
       when reason in [:offline, :cooldown, :rate_limited] do
    # Pre-connect/offline or definitive rate refusal; no new credential was issued.
    with {:ok, safe} <- advance(exposed, %{phase: :reserved}),
         :ok <- discard(safe),
         do: {:error, reason}
  end

  defp refresh_reply({:error, :invalid_grant}, _), do: {:error, :reconnect}
  defp refresh_reply({:error, _}, _), do: {:error, :unavailable}
  defp refresh_reply(_, _), do: {:error, :invalid_response}

  defp valid_tokens(%{access_token: access} = tokens)
       when is_binary(access) and byte_size(access) in 1..16_384 do
    case Map.get(tokens, :refresh_token) do
      nil -> :ok
      token when is_binary(token) and byte_size(token) in 1..16_384 -> :ok
      _ -> {:error, :invalid_response}
    end
  end

  defp valid_tokens(_), do: {:error, :invalid_response}

  defp settle_read_error(reason) do
    case reason do
      {:keychain, _} -> :keychain
      other -> other
    end
  end

  defp publish(account, switch, rights, identity, attempt) do
    Ash.transact([Account, GrantSwitch, WorkspaceAccount], fn ->
      commit_grant(account, switch, rights, identity, attempt)
    end)
  end

  defp commit_grant(account, s, rights, identity, attempt) do
    current = Ash.get!(Account, s.account_id, actor: @owner, not_found_error?: false)

    unless publishable?(account, current, s, attempt),
      do: Ash.DataLayer.rollback(Account, :wrong_account)

    rights = if attempt, do: rights, else: retain_rights(rights, current)
    changed = not is_nil(attempt) or prior_rights(current) != rights
    next = select_grant(current, s, rights, identity, changed)
    attach_consent(attempt, next)
    if changed, do: :ok = Monolith.Calendar.rebind(next.id, next.generation)
    {:ok, _} = advance(s, %{phase: :published, retired_slot: if(s.rotated, do: s.old_slot)})
    next
  end

  defp publishable?(previous, current, s, attempt) do
    epoch_active?(s.client_epoch) and matches_source?(previous, current, s) and
      may_publish?(current, attempt)
  end

  defp matches_source?(nil, nil, %{generation: nil, old_slot: nil, old_version: 0}), do: true

  defp matches_source?(%Account{} = previous, %Account{} = a, s) do
    previous.client_epoch == a.client_epoch and pointer?(a, s)
  end

  defp matches_source?(_, _, _), do: false

  defp pointer?(a, s),
    do:
      a.subject == s.subject and a.generation == s.generation and
        a.credential_slot == s.old_slot and a.credential_version == s.old_version

  defp may_publish?(%{status: status}, nil), do: status in [:ready, :reconnect]
  defp may_publish?(_, nil), do: false

  defp may_publish?(current, %{expected_account_id: nil} = attempt) do
    authorized?(oauth_scope(attempt), :oauth) and
      (is_nil(current) or snapshot_matches?(attempt, current, current.subject))
  end

  defp may_publish?(_, attempt), do: authorized?(oauth_scope(attempt), :oauth)

  defp retain_rights(rights, current) do
    read = rights.read and current.status == :ready

    %{
      read: read,
      write: read and rights.write and current.write_enabled,
      calendar: read and rights.calendar and current.calendar_enabled
    }
  end

  defp select_grant(account, %{rotated: false}, _, nil, false), do: account

  defp select_grant(account, s, rights, identity, changed) do
    pointer =
      if s.rotated,
        do: %{credential_slot: s.candidate_slot, credential_version: s.old_version + 1},
        else: %{credential_slot: s.old_slot, credential_version: s.old_version}

    attrs = if changed, do: Map.merge(pointer, grant_attrs(s, rights)), else: pointer
    persist(account, s, attrs, identity)
  end

  defp grant_attrs(s, rights) do
    status = if rights.read, do: :ready, else: :reconnect

    Map.merge(cleared(status), %{
      client_epoch: s.client_epoch,
      status: status,
      write_enabled: rights.write,
      calendar_enabled: rights.calendar,
      generation: Ash.UUID.generate(),
      grant_version: Ash.UUID.generate()
    })
  end

  defp persist(nil, s, attrs, identity) do
    values =
      attrs
      |> Map.take([
        :credential_slot,
        :credential_version,
        :client_epoch,
        :write_enabled,
        :calendar_enabled,
        :generation,
        :grant_version
      ])
      |> Map.merge(%{id: s.account_id, subject: identity.subject, email: identity.email})

    Account |> Ash.Changeset.for_create(:connect, values, actor: @issuer) |> Ash.create!()
  end

  defp persist(account, _, attrs, nil), do: change_grant!(account, attrs)

  defp persist(account, _, attrs, identity),
    do: change_grant!(account, Map.put(attrs, :email, identity.email))

  defp attach_consent(%{capability: cap, workspace_id: id}, account)
       when cap in [:calendar, :gmail],
       do: Mail.attach_account!(%{workspace_id: id, account_id: account.id}, actor: @owner)

  defp attach_consent(_, _), do: :ok

  defp cleared(status),
    do: %{
      inbox_unread_count: nil,
      inbox_unread_recent_count: nil,
      inbox_unread_at: nil,
      inbox_unread_error: nil,
      last_success_at: nil,
      last_error: if(status == :reconnect, do: :reconnect),
      next_poll_at: DateTime.utc_now()
    }

  defp change_grant!(account, attrs) do
    account
    |> Ash.Changeset.for_update(
      :publish_grant,
      Map.merge(attrs, %{
        expected_generation: account.generation,
        expected_epoch: account.client_epoch,
        expected_slot: account.credential_slot,
        expected_version: account.credential_version
      }),
      actor: @issuer
    )
    |> Ash.update!()
  end

  def disconnect!(account, gen) do
    attrs =
      Map.merge(cleared(:disconnected), %{
        generation: gen,
        grant_version: Ash.UUID.generate(),
        status: :disconnected,
        write_enabled: false,
        calendar_enabled: false,
        last_error: :keychain
      })

    next = change_grant!(account, attrs)
    :ok = Monolith.Calendar.clear(account.id)
    next
  end

  def revoke_disconnected(a) do
    scope = %{
      account_id: a.id,
      generation: a.generation,
      client_epoch: a.client_epoch,
      workspace_id: nil,
      membership_id: nil
    }

    case DispatchGate.disconnect(scope, fn -> revoke(a) end) do
      outcome when outcome in [:revoked, :unavailable, :uncertain] -> outcome
      _ -> :uncertain
    end
  rescue
    _ -> :uncertain
  catch
    _, _ -> :uncertain
  end

  defp revoke(a) do
    with true <- is_binary(a.credential_slot),
         {:ok, epoch} when epoch == a.client_epoch <- Credentials.active_epoch(),
         {:ok, token} <- credential(a.credential_slot) do
      if provider().revoke(token) == :ok, do: :revoked, else: :uncertain
    else
      _ -> :unavailable
    end
  end

  @doc "Only the named current disconnection can delete its selected, staged and retired slots."
  def remove_disconnected(id, generation) do
    with {:ok, %{generation: ^generation, status: :disconnected} = a} <-
           Mail.get_account(id, actor: @owner),
         {:ok, s} <- journal(id),
         :ok <- remove_slots(a, s),
         {:ok, _} <- Ash.transact([Account, GrantSwitch], fn -> forget_slots(a, s) end),
         do: :ok
  end

  defp remove_slots(a, s) do
    slots = if s, do: [s.old_slot, s.candidate_slot, s.retired_slot], else: []

    if Enum.all?(Enum.uniq([a.credential_slot | slots]), &(remove(&1) == :ok)),
      do: :ok,
      else: {:error, :keychain}
  end

  defp forget_slots(a, s) do
    if s, do: finish!(s)
    change_grant!(a, %{credential_slot: nil, credential_version: a.credential_version + 1})
  end

  defp journal(id), do: Ash.get(GrantSwitch, id, actor: @issuer, not_found_error?: false)

  defp finish!(s),
    do:
      s |> Ash.Changeset.for_destroy(:finish, journal_fence(s), actor: @issuer) |> Ash.destroy!()

  defp remove(nil), do: :ok

  defp remove(id) do
    case vault().delete(id) do
      :ok -> :ok
      {:error, :not_found} -> :ok
      _ -> {:error, :keychain}
    end
  rescue
    _ -> {:error, :keychain}
  catch
    _, _ -> {:error, :keychain}
  end

  defp discard(s) do
    with {:ok, current} <- Ash.get(Account, s.account_id, actor: @owner, not_found_error?: false),
         true <- is_nil(current) or current.credential_slot != s.candidate_slot,
         :ok <- remove(s.candidate_slot),
         do: finish!(s)
  end

  defp cleanup_published(id) do
    with {:ok, %{phase: :published} = s} <- journal(id),
         {:ok, a} <- Mail.get_account(id, actor: @owner),
         true <- is_nil(s.retired_slot) or s.retired_slot != a.credential_slot,
         :ok <- remove(s.retired_slot),
         do: finish!(s)
  end

  defp recover(id) do
    with {:ok, switch} <- journal(id), do: recover_switch(switch)
  end

  defp recover_switch(nil), do: :ok
  # Keep the durable recovery handle until the admission barrier is released.
  # Death after commit or native cleanup must not strand a sealed account.
  defp recover_switch(%{phase: :published, account_id: id}) do
    with :ok <- release_account(id), do: cleanup_published(id)
  end

  defp recover_switch(%{phase: :reserved} = s), do: discard(s)

  defp recover_switch(%{phase: :staged_distinct} = s) do
    with :ok <- release_account(s.account_id), do: discard(s)
  end

  defp recover_switch(s) do
    with {:ok, a} <- Mail.get_account(s.account_id, actor: @owner) do
      settle_or_discard(a, s)
    end
  end

  defp release_account(id) do
    # A live registered owner already passed this account's admission seal.
    # Cleaning an unselected slot must not retire its healthy transport permit.
    if DispatchGate.registered?(),
      do: :ok,
      else: DispatchGate.barrier({:account, id}, fn -> :ok end)
  end

  defp settle_or_discard(a, s) do
    if a.status != :disconnected and pointer?(a, s) and a.client_epoch == s.client_epoch and
         epoch_active?(s.client_epoch) do
      settle_source(a, s)
    else
      discard(s)
    end
  end

  defp settle_source(a, s) do
    with :ok <- DispatchGate.barrier({:account, a.id}, fn -> settle_interrupted(a, s) end),
         :ok <- cleanup_published(a.id) do
      Mail.notify_change(a.id)
      :ok
    end
  end

  defp settle_interrupted(a, %{phase: :staged_active} = s) do
    rights = %{read: s.surviving_read, write: s.surviving_write, calendar: s.surviving_calendar}
    with {:ok, _} <- publish(a, s, rights, nil, nil), do: :ok
  end

  defp settle_interrupted(a, s) do
    # After exposure no old bytes are evidence that the source remains usable.
    with {:ok, _} <-
           Ash.transact([Account, GrantSwitch], fn ->
             generation = Ash.UUID.generate()

             change_grant!(
               a,
               Map.merge(cleared(:reconnect), %{
                 generation: generation,
                 status: :reconnect,
                 grant_version: Ash.UUID.generate(),
                 write_enabled: false,
                 calendar_enabled: false
               })
             )

             :ok = Monolith.Calendar.rebind(a.id, generation)
             {:ok, _} = advance(s, %{phase: :published, retired_slot: s.candidate_slot})
           end),
         do: :ok
  end

  @doc "Reports only safe local credential status; does not refresh or probe Google."
  def check_credentials(id, generation, %{role: :local_owner} = actor) do
    # This is a read-only local observation, not an issuance/rotation. Never
    # hold the issuer exclusion over the native lookup. Revalidate both ends.
    with {:ok, stamp} <- diagnostic_stamp(id, generation, actor),
         result = credential_status(stamp.credential_slot),
         {:ok, ^stamp} <- diagnostic_stamp(id, generation, actor) do
      result
    else
      _ -> :changed
    end
  end

  def check_credentials(_, _, _), do: :changed

  defp diagnostic_stamp(id, generation, actor) do
    with {:ok, %{generation: ^generation} = a} when a.status != :disconnected <-
           Mail.get_account(id, actor: actor),
         true <- diagnostic_current?(a, actor),
         {:ok, nil} <- journal(id) do
      {:ok,
       Map.take(a, [
         :generation,
         :credential_slot,
         :credential_version,
         :client_epoch,
         :mailbox_revision
       ])}
    else
      _ -> :changed
    end
  end

  defp diagnostic_current?(a, %{mail_read_scope: scope, read_request_id: id}) do
    scope.account_id == a.id and scope.generation == a.generation and
      scope.mailbox_revision == a.mailbox_revision and Mail.read_dispatch_current?(id, scope)
  end

  defp diagnostic_current?(_, %{mail_read_scope: _}), do: false
  defp diagnostic_current?(_, _), do: true

  defp credential_status(nil), do: :not_found

  defp credential_status(id) do
    case vault().get(id) do
      {:ok, token} when is_binary(token) and byte_size(token) > 0 ->
        :accessible

      {:error, reason}
      when reason in [
             :not_found,
             :locked,
             :timeout,
             :unavailable,
             :invalid_account,
             :invalid_value
           ] ->
        reason

      _ ->
        :unavailable
    end
  rescue
    _ -> :unavailable
  catch
    _, _ -> :unavailable
  end

  @doc false
  def issue(account, kind) do
    if DispatchGate.issuer?(account, kind),
      do: serial(account.id, fn -> issue_current(account, kind) end),
      else: {:error, :unavailable}
  rescue
    _ -> {:error, :unavailable}
  end

  defp issue_current(account, kind) do
    with :ok <- recover(account.id),
         {:ok, a} <- Mail.get_account(account.id, actor: @owner),
         true <- issue_allowed?(a, account, kind),
         {:ok, epoch} when epoch == a.client_epoch <- Credentials.active_epoch(),
         false <- cooldown?(a),
         {:ok, s} <- reserve(a.id, a.subject, a, %{client_epoch: epoch, capability: :refresh}) do
      issue_reserved(a, s)
    else
      true -> {:error, :cooldown}
      {:error, _} = error -> error
      _ -> {:error, :reconnect}
    end
  end

  defp issue_allowed?(a, account, kind),
    do:
      a.status == :ready and a.generation == account.generation and
        a.client_epoch == account.client_epoch and permission?(a, kind)

  defp permission?(_, :read), do: true
  defp permission?(a, :calendar), do: a.calendar_enabled
  defp permission?(a, :write), do: a.write_enabled and writes_enabled?()
  defp permission?(_, _), do: false

  defp issue_reserved(a, s) do
    with {:ok, tokens, exposed} <- refresh_source(a, s),
         rights = Scopes.surviving(a, tokens),
         {:ok, staged} <-
           stage(exposed, Map.get(tokens, :refresh_token), :staged_active, rights, rights) do
      issue_published(a, staged, rights, tokens)
    else
      {:error, reason} ->
        recover(a.id)
        {:error, settle_read_error(reason)}
    end
  end

  defp issue_published(a, staged, rights, tokens) do
    if rights == prior_rights(a) do
      with {:ok, current} <- publish(a, staged, rights, nil, nil) do
        cleanup_published(current.id)
        usable_token(current, tokens.access_token)
      end
    else
      with :ok <- recover(a.id), do: {:error, :reconnect}
    end
  end

  defp usable_token(%{status: :ready} = account, token) do
    if cooldown?(account), do: {:error, :cooldown}, else: {:ok, token}
  end

  defp usable_token(_, _), do: {:error, :reconnect}

  @doc "Shared credential admission gate; Calendar retains its own provider cooldown separately."
  def cooldown?(%{last_error: :rate_limited, next_poll_at: %DateTime{} = deadline}),
    do: DateTime.compare(deadline, DateTime.utc_now()) == :gt

  def cooldown?(_), do: false

  defp credential(id) do
    case vault().get(id) do
      {:ok, token} when is_binary(token) and byte_size(token) in 1..16_384 -> {:ok, token}
      {:error, :not_found} -> {:error, :not_found}
      _ -> {:error, :keychain}
    end
  end

  def reconcile_all do
    with :ok <- Credentials.reconcile(), do: reconcile_switches()
  end

  defp reconcile_switches do
    require Ash.Query

    Stream.unfold(nil, fn
      :done ->
        nil

      cursor ->
        query =
          GrantSwitch
          |> Ash.Query.sort(account_id: :asc)
          |> Ash.Query.select([:account_id])
          |> Ash.Query.limit(100)

        query = if cursor, do: Ash.Query.filter(query, account_id > ^cursor), else: query
        rows = Ash.read!(query, actor: @issuer)
        {rows, if(length(rows) == 100, do: List.last(rows).account_id, else: :done)}
    end)
    |> Stream.flat_map(& &1)
    |> Enum.reduce(:ok, &recover_account/2)
  end

  defp recover_account(%{account_id: id}, result) do
    case serial(id, fn -> recover(id) end) do
      :ok -> result
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  @doc false
  def provider, do: Application.get_env(:monolith, :gmail_provider, Monolith.Integrations.Google)

  @doc false
  def vault,
    do: Application.get_env(:monolith, :gmail_vault, Monolith.Integrations.Google.Keychain)
end
