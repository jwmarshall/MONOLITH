defmodule MonolithWeb.GoogleCalendarOAuthTest do
  use MonolithWeb.ConnCase
  alias Monolith.Mail.{DisconnectWorker, OAuth}
  alias Monolith.TestGoogleGrant
  alias Monolith.TestSupport.OAuthJobs
  @owner %{role: :local_owner}
  @scopes [
    "openid",
    "https://www.googleapis.com/auth/userinfo.email",
    "https://www.googleapis.com/auth/gmail.readonly",
    "https://www.googleapis.com/auth/calendar.calendarlist.readonly",
    "https://www.googleapis.com/auth/calendar.events.readonly"
  ]

  defmodule Provider do
    def authorization_url(params) do
      Monolith.TestMail.record({:authorization, params})

      default =
        {:ok,
         "https://accounts.google.com/o/oauth2/v2/auth?" <>
           URI.encode_query(%{state: params.state})}

      Agent.get(Monolith.TestMail, &Map.get(&1, :authorization_result, default))
    end

    def exchange_code(_, _, _) do
      Monolith.TestMail.record(:exchange)

      case Monolith.TestMail.result() do
        {:pause, owner, tokens} ->
          send(owner, {:exchange_waiting, self()})

          receive do
            :continue -> {:ok, tokens}
          end

        result ->
          result
      end
    end

    def revoke(_), do: :ok

    def identity("synthetic-access" = token) do
      Monolith.TestMail.record({:identity, token})
      {:ok, identity_for(:exchange_identity)}
    end

    def identity("proof-access" = token) do
      Monolith.TestMail.record({:identity, token})
      {:ok, identity_for(:proof_identity)}
    end

    defp identity_for(key) do
      Agent.get(Monolith.TestMail, fn state ->
        Map.get(state, key, %{subject: "calendar-sub", email: "calendar@example.invalid"})
      end)
    end

    def refresh(token) when token in ["prior-refresh", "rotated-refresh"] do
      Monolith.TestMail.record({:refresh, token})

      case Agent.get(Monolith.TestMail, &Map.fetch!(&1, :proof_response)) do
        {:pause, owner, tokens} ->
          send(owner, {:proof_waiting, self()})

          receive do
            :continue -> {:ok, tokens}
          end

        tokens ->
          {:ok, tokens}
      end
    end
  end

  setup %{conn: conn} do
    {:ok, _} = Monolith.TestMail.start()

    previous =
      for key <- [:gmail_provider, :gmail_vault],
          into: %{},
          do: {key, Application.get_env(:monolith, key)}

    Application.put_env(:monolith, :gmail_provider, Provider)
    Application.put_env(:monolith, :gmail_vault, Monolith.TestMailVault)

    on_exit(fn ->
      Enum.each(previous, fn {key, value} ->
        if value,
          do: Application.put_env(:monolith, key, value),
          else: Application.delete_env(:monolith, key)
      end)
    end)

    conn = authenticate_owner(conn)

    {:ok, %{workspace_id: workspace_id}} =
      Monolith.Onboarding.save_workspace("Calendar OAuth", actor: @owner)

    workspace = Monolith.Workspaces.get_workspace!(workspace_id, actor: @owner)

    {:ok, account} =
      TestGoogleGrant.accept(
        workspace.id,
        %{subject: "calendar-sub", email: "calendar@example.invalid"},
        "prior-refresh"
      )

    Monolith.TestMail.response({:ok, tokens()})
    Agent.update(Monolith.TestMail, &Map.put(&1, :proof_response, proof_tokens()))
    %{conn: conn, workspace: workspace, account: account}
  end

  test "Calendar start requires an existing account and valid receiving workspace", %{
    conn: conn,
    workspace: w,
    account: account
  } do
    for params <- [
          %{workspace_id: w.id, capability: "calendar"},
          %{workspace_id: w.id, capability: "calendar", expected_account_id: ""},
          %{workspace_id: w.id, capability: "calendar", expected_account_id: Ash.UUID.generate()},
          %{
            workspace_id: Ash.UUID.generate(),
            capability: "calendar",
            expected_account_id: account.id
          },
          %{workspace_id: w.id, capability: "unknown", expected_account_id: account.id}
        ] do
      response = post(conn, "/oauth/google/start", params)
      assert response.status == 302, "invalid intent was accepted: #{inspect(params)}"
      expected = if params.capability == "calendar", do: "calendar", else: "gmail"
      assert redirected_to(response) == "/connections/#{expected}"
    end

    refute Enum.any?(Monolith.TestMail.calls(), &match?({:authorization, _}, &1))

    response =
      post(conn, "/oauth/google/start", %{
        workspace_id: w.id,
        capability: "calendar",
        expected_account_id: account.id
      })

    assert [%{capability: :calendar} = params] =
             for({:authorization, p} <- Monolith.TestMail.calls(), do: p)

    assert {:ok, attempt} = OAuth.cancel(params.state, get_session(conn, :owner_session_token))
    assert attempt.capability == :calendar
    assert attempt.expected_account_id == account.id
    assert attempt.workspace_id == w.id
    assert attempt.expected_generation == account.generation
    assert URI.parse(redirected_to(response, 303)).host == "accounts.google.com"
  end

  test "default Gmail attempts remain Gmail; Calendar cannot start without expected account", %{
    conn: conn,
    workspace: w
  } do
    response = post(conn, "/oauth/google/start", %{workspace_id: w.id})
    assert redirected_to(response, 303) =~ "https://accounts.google.com/"
    assert [{:authorization, params} | _] = Monolith.TestMail.calls()
    assert params.capability == :gmail
    assert {:ok, attempt} = OAuth.cancel(params.state, get_session(conn, :owner_session_token))
    assert attempt.capability == :gmail
    assert {:error, :invalid_request} = OAuth.begin(w.id, "session", nil, :calendar)
  end

  test "Calendar callback requires scope evidence, binds subject, and enables only existing connection",
       %{conn: conn, workspace: w, account: account} do
    response = callback(conn, w.id, account.id)
    assert redirected_to(response, 303) == "/connections/calendar?calendar=connected"
    assert {:ok, saved} = Monolith.Mail.get_account(account.id, actor: @owner)
    assert saved.calendar_enabled
    assert saved.credential_slot != account.credential_slot
    assert {:ok, "new-refresh"} = Monolith.TestMailVault.get(saved.credential_slot)
    assert {:error, :not_found} = Monolith.TestMailVault.get(account.credential_slot)
    assert [only] = Monolith.Mail.list_accounts!(actor: @owner)
    assert only.id == account.id
  end

  test "setup Calendar consent returns to the picker without advancing the guide", %{
    conn: conn,
    workspace: w,
    account: account
  } do
    assert {:ok, %{step: :calendar}} = Monolith.Onboarding.continue(:connect, actor: @owner)

    response =
      post(conn, "/oauth/google/start", %{
        workspace_id: w.id,
        expected_account_id: account.id,
        capability: "calendar",
        origin: "onboarding"
      })

    assert URI.parse(redirected_to(response, 303)).host == "accounts.google.com"
    assert [{:authorization, params} | _] = Monolith.TestMail.calls()
    assert params.capability == :calendar

    response = OAuthJobs.get(conn, callback_url(params.state))
    assert redirected_to(response, 303) == "/onboarding/calendar"

    assert {:ok, %{step: :calendar, finished: false}} =
             Monolith.Onboarding.progress(actor: @owner)

    assert {:ok, saved} = Monolith.Mail.get_account(account.id, actor: @owner)
    assert saved.calendar_enabled
    assert saved.subject == account.subject
    assert saved.status == account.status
    assert {:ok, "new-refresh"} = Monolith.TestMailVault.get(saved.credential_slot)
    assert [only] = Monolith.Mail.list_accounts!(actor: @owner)
    assert only.id == account.id

    assert {:error, :invalid_state} =
             OAuth.cancel(params.state, get_session(conn, :owner_session_token))
  end

  test "setup Calendar callback cannot update a replacement guide workspace", %{
    conn: conn,
    workspace: workspace,
    account: account
  } do
    assert {:ok, %{step: :calendar}} = Monolith.Onboarding.continue(:connect, actor: @owner)

    {:ok, state, _} =
      OAuth.begin(
        workspace.id,
        get_session(conn, :owner_session_token),
        account.id,
        :calendar,
        account.generation,
        :onboarding
      )

    replacement = Monolith.Workspaces.create_workspace!("Replacement guide", actor: @owner)
    {:ok, progress} = Monolith.Onboarding.progress(actor: @owner)

    Ash.update!(progress, %{workspace_id: replacement.id},
      action: :save_workspace,
      actor: @owner
    )

    response = OAuthJobs.get(conn, callback_url(state))
    assert redirected_to(response, 303) == "/onboarding/calendar?notice=calendar_failed"

    assert {:ok, %{step: :project, workspace_id: saved_workspace}} =
             Monolith.Onboarding.progress(actor: @owner)

    assert saved_workspace == replacement.id
    refute :exchange in Monolith.TestMail.calls()
    assert {:ok, saved} = Monolith.Mail.get_account(account.id, actor: @owner)
    assert saved.generation == account.generation
    refute saved.calendar_enabled
    assert {:ok, "prior-refresh"} = Monolith.TestMailVault.get(account.credential_slot)
  end

  test "setup Calendar denial and missing scopes keep Gmail intact and return to the guide", %{
    conn: conn,
    workspace: w,
    account: account
  } do
    assert {:ok, %{step: :calendar}} = Monolith.Onboarding.continue(:connect, actor: @owner)
    session = get_session(conn, :owner_session_token)

    for result <- [:denied, :missing_scopes] do
      {:ok, state, _} =
        OAuth.begin(w.id, session, account.id, :calendar, account.generation, :onboarding)

      response =
        case result do
          :denied ->
            OAuthJobs.get(
              conn,
              "/oauth/google/callback?" <>
                URI.encode_query(%{
                  state: state,
                  error: "access_denied",
                  error_description: "private-provider-detail"
                })
            )

          :missing_scopes ->
            Monolith.TestMail.response({:ok, Map.delete(tokens(), :scopes)})
            OAuthJobs.get(conn, callback_url(state))
        end

      assert redirected_to(response, 303) == "/onboarding/calendar?notice=calendar_failed"

      assert {:ok, %{step: :calendar, finished: false}} =
               Monolith.Onboarding.progress(actor: @owner)

      assert {:ok, saved} = Monolith.Mail.get_account(account.id, actor: @owner)
      assert saved.status == account.status
      assert saved.generation == account.generation
      refute saved.calendar_enabled
      assert {:ok, "prior-refresh"} = Monolith.TestMailVault.get(account.credential_slot)
      assert {:error, :invalid_state} = OAuth.cancel(state, session)

      if result == :denied, do: refute(:exchange in Monolith.TestMail.calls())
    end

    refute Enum.any?(Monolith.TestMail.calls(), &match?({:identity, _}, &1))
    assert [only] = Monolith.Mail.list_accounts!(actor: @owner)
    assert only.id == account.id
  end

  test "setup Calendar start failures use a fixed guide destination", %{
    conn: conn,
    workspace: w,
    account: account
  } do
    params = %{
      workspace_id: w.id,
      expected_account_id: account.id,
      capability: "calendar",
      origin: "onboarding",
      return_to: "https://untrusted.invalid/"
    }

    response = post(conn, "/oauth/google/start", Map.delete(params, :expected_account_id))
    assert redirected_to(response) == "/onboarding/calendar?notice=calendar_failed"
    refute Enum.any?(Monolith.TestMail.calls(), &match?({:authorization, _}, &1))

    Agent.update(
      Monolith.TestMail,
      &Map.put(&1, :authorization_result, {:error, "private-provider-detail"})
    )

    response = post(conn, "/oauth/google/start", params)
    assert redirected_to(response) == "/onboarding/calendar?notice=calendar_failed"
    assert {:ok, saved} = Monolith.Mail.get_account(account.id, actor: @owner)
    refute saved.calendar_enabled
    assert {:ok, "prior-refresh"} = Monolith.TestMailVault.get(account.credential_slot)
  end

  test "Calendar origin belongs to each attempt, never callback params or another attempt", %{
    conn: conn,
    workspace: w,
    account: account
  } do
    session = get_session(conn, :owner_session_token)
    assert {:ok, %{step: :calendar}} = Monolith.Onboarding.continue(:connect, actor: @owner)

    {:ok, setup_state, _} =
      OAuth.begin(w.id, session, account.id, :calendar, account.generation, :onboarding)

    {:ok, normal_state, _} =
      OAuth.begin(w.id, session, account.id, :calendar, account.generation)

    response =
      OAuthJobs.get(
        conn,
        callback_url(normal_state) <> "&origin=onboarding&return_to=/onboarding/complete"
      )

    assert redirected_to(response, 303) == "/connections/calendar?calendar=connected"
    assert {:ok, %{step: :calendar}} = Monolith.Onboarding.progress(actor: @owner)

    response =
      OAuthJobs.get(
        conn,
        "/oauth/google/callback?" <>
          URI.encode_query(%{state: setup_state, error: "access_denied", origin: "connections"})
      )

    assert redirected_to(response, 303) == "/onboarding/calendar?notice=calendar_failed"
    assert {:ok, %{step: :calendar}} = Monolith.Onboarding.progress(actor: @owner)
  end

  test "invalid or mismatched setup Calendar state cannot trust callback origin", %{
    conn: conn,
    workspace: w,
    account: account
  } do
    {:ok, state, _} =
      OAuth.begin(w.id, "another-session", account.id, :calendar, account.generation, :onboarding)

    for attempt_state <- [state, "unknown-state"] do
      response =
        OAuthJobs.get(
          conn,
          callback_url(attempt_state) <>
            "&origin=onboarding&capability=calendar&return_to=/onboarding/complete"
        )

      assert_failure(response, "state", "invalid_state")
    end

    assert {:error, :invalid_state} = OAuth.cancel(state, get_session(conn, :owner_session_token))
    refute :exchange in Monolith.TestMail.calls()
    assert {:ok, saved} = Monolith.Mail.get_account(account.id, actor: @owner)
    refute saved.calendar_enabled
  end

  test "setup Calendar consent cannot survive a Gmail reconnect", %{
    conn: conn,
    workspace: w,
    account: account
  } do
    assert {:ok, %{step: :calendar}} = Monolith.Onboarding.continue(:connect, actor: @owner)

    {:ok, state, _} =
      OAuth.begin(
        w.id,
        get_session(conn, :owner_session_token),
        account.id,
        :calendar,
        account.generation,
        :onboarding
      )

    current = gmail_reconnect(conn, w, account)

    response = OAuthJobs.get(conn, callback_url(state))
    assert redirected_to(response, 303) == "/onboarding/calendar?notice=calendar_failed"
    assert {:ok, %{step: :calendar}} = Monolith.Onboarding.progress(actor: @owner)
    assert {:ok, saved} = Monolith.Mail.get_account(account.id, actor: @owner)
    assert saved.generation == current.generation
    refute saved.calendar_enabled
    assert {:ok, "reconnected-refresh"} = Monolith.TestMailVault.get(current.credential_slot)
  end

  test "setup Calendar rechecks the owner session before consent is saved", %{
    conn: conn,
    workspace: w,
    account: account
  } do
    assert {:ok, %{step: :calendar}} = Monolith.Onboarding.continue(:connect, actor: @owner)
    session = get_session(conn, :owner_session_token)

    {:ok, state, _} =
      OAuth.begin(w.id, session, account.id, :calendar, account.generation, :onboarding)

    response = logout_during_exchange(conn, state)
    # A revoked session must not receive even the origin-specific return context.
    assert_failure(response, "session", "unavailable")
    assert {:ok, %{step: :calendar}} = Monolith.Onboarding.progress(actor: @owner)
    assert_interrupted_grant(account)
  end

  test "missing or partial returned scopes fail before identity, vault writes or persistence", %{
    conn: conn,
    workspace: w,
    account: account
  } do
    for scopes <- [nil, []] ++ Enum.map(@scopes, &List.delete(@scopes, &1)) do
      token =
        if is_nil(scopes), do: Map.delete(tokens(), :scopes), else: %{tokens() | scopes: scopes}

      Monolith.TestMail.response({:ok, token})
      response = callback(conn, w.id, account.id)
      assert_failure(response, "consent", "forbidden")
      assert {:ok, "prior-refresh"} = Monolith.TestMailVault.get(account.credential_slot)
      assert {:ok, unchanged} = Monolith.Mail.get_account(account.id, actor: @owner)
      assert unchanged.generation == account.generation
      refute unchanged.calendar_enabled
    end

    refute Enum.any?(Monolith.TestMail.calls(), &match?({:identity, _}, &1))
  end

  test "Calendar callback cannot select a different Google identity", %{conn: conn, workspace: w} do
    {:ok, other} =
      TestGoogleGrant.accept(
        w.id,
        %{subject: "other-sub", email: "other@example.invalid"},
        "other-refresh"
      )

    response = callback(conn, w.id, other.id)
    assert_failure(response, "account_binding", "wrong_account")
    assert {:ok, "other-refresh"} = Monolith.TestMailVault.get(other.credential_slot)
  end

  test "Calendar callback rechecks owner session after exchange before persisting", %{
    conn: conn,
    workspace: w,
    account: account
  } do
    session = get_session(conn, :owner_session_token)
    {:ok, state, _} = OAuth.begin(w.id, session, account.id, :calendar, account.generation)
    response = logout_during_exchange(conn, state)
    assert_failure(response, "session", "unavailable")
    assert_interrupted_grant(account)
  end

  test "Calendar attempt is session bound and one use", %{
    conn: conn,
    workspace: w,
    account: account
  } do
    session = get_session(conn, :owner_session_token)

    {:ok, state, _} =
      OAuth.begin(w.id, "different-session", account.id, :calendar, account.generation)

    response = OAuthJobs.get(conn, callback_url(state))
    assert_failure(response, "state", "invalid_state")
    assert {:error, :invalid_state} = OAuth.cancel(state, session)
    refute :exchange in Monolith.TestMail.calls()
  end

  test "Gmail reconnect disables Calendar locally even if returned token still includes Calendar scopes",
       %{conn: conn, workspace: w, account: account} do
    response = callback(conn, w.id, account.id)
    assert redirected_to(response, 303) == "/connections/calendar?calendar=connected"
    current = Monolith.Mail.get_account!(account.id, actor: @owner)
    assert current.calendar_enabled

    {:ok, state, _} =
      OAuth.begin(
        w.id,
        get_session(conn, :owner_session_token),
        current.id,
        :gmail,
        current.generation
      )

    Monolith.TestMail.response({:ok, %{tokens() | refresh_token: "gmail-only-refresh"}})
    response = OAuthJobs.get(conn, callback_url(state))
    assert redirected_to(response, 303) == "/workspaces/#{w.id}?gmail=connected"
    assert {:ok, saved} = Monolith.Mail.get_account(account.id, actor: @owner)
    refute saved.calendar_enabled
    refute saved.write_enabled
    assert {:ok, "gmail-only-refresh"} = Monolith.TestMailVault.get(saved.credential_slot)
  end

  test "delayed Calendar consent cannot survive Gmail reconnect", %{
    conn: conn,
    workspace: w,
    account: account
  } do
    {:ok, state, _} =
      OAuth.begin(
        w.id,
        get_session(conn, :owner_session_token),
        account.id,
        :calendar,
        account.generation
      )

    current = gmail_reconnect(conn, w, account)

    response = OAuthJobs.get(conn, callback_url(state))
    assert_failure(response, "account_binding", "wrong_account")
    assert {:ok, "reconnected-refresh"} = Monolith.TestMailVault.get(current.credential_slot)
    assert Monolith.Mail.get_account!(account.id, actor: @owner).generation == current.generation
  end

  test "delayed Calendar consent cannot resurrect a disconnected connection", %{
    conn: conn,
    workspace: w,
    account: account
  } do
    {:ok, state, _} =
      OAuth.begin(
        w.id,
        get_session(conn, :owner_session_token),
        account.id,
        :calendar,
        account.generation
      )

    assert {:ok, operation} = Monolith.Mail.disconnect(account.id, actor: @owner)
    response = OAuthJobs.get(conn, callback_url(state))
    assert_failure(response, "account_binding", "wrong_account")

    assert :ok =
             DisconnectWorker.perform(%Oban.Job{
               args: %{"operation_id" => operation.operation_id}
             })

    assert {:error, :not_found} = Monolith.TestMailVault.get(account.credential_slot)
    assert Monolith.Mail.get_account!(account.id, actor: @owner).status == :disconnected

    response =
      post(conn, "/oauth/google/start", %{
        workspace_id: w.id,
        expected_account_id: account.id,
        capability: "calendar"
      })

    assert redirected_to(response) == "/connections/calendar"
    refute Enum.any?(Monolith.TestMail.calls(), &match?({:authorization, _}, &1))
  end

  test "access-only consent refreshes the selected slot once and verifies both UserInfo subjects",
       %{conn: conn, workspace: w, account: account} do
    Monolith.TestMail.response({:ok, Map.delete(tokens(), :refresh_token)})
    session = get_session(conn, :owner_session_token)
    {:ok, state, _} = OAuth.begin(w.id, session, account.id, :calendar, account.generation)
    response = OAuthJobs.get(conn, callback_url(state))
    assert redirected_to(response, 303) == "/connections/calendar?calendar=connected"

    saved = Monolith.Mail.get_account!(account.id, actor: @owner)
    assert saved.calendar_enabled
    assert saved.credential_version == account.credential_version + 1
    refute saved.credential_slot == account.credential_slot
    assert {:ok, "rotated-refresh"} = Monolith.TestMailVault.get(saved.credential_slot)
    assert {:error, :not_found} = Monolith.TestMailVault.get(account.credential_slot)
    calls = Enum.reverse(Monolith.TestMail.calls())

    assert calls == [
             :exchange,
             {:identity, "synthetic-access"},
             {:refresh, "prior-refresh"},
             {:identity, "proof-access"}
           ]

    assert_failure(OAuthJobs.get(conn, callback_url(state)), "state", "invalid_state")
    assert Enum.reverse(Monolith.TestMail.calls()) == calls
  end

  test "access-only consent proves the latest rotated source, not the slot from admission",
       %{conn: conn, workspace: w, account: account} do
    session = get_session(conn, :owner_session_token)
    {:ok, state, _} = OAuth.begin(w.id, session, account.id, :calendar, account.generation)
    assert {:ok, :accessible} = Monolith.Google.read(account, :grant_health, @owner)
    rotated = Monolith.Mail.get_account!(account.id, actor: @owner)
    assert rotated.generation == account.generation
    assert rotated.credential_version == account.credential_version + 1
    refute rotated.credential_slot == account.credential_slot
    assert {:error, :not_found} = Monolith.TestMailVault.get(account.credential_slot)

    Monolith.TestMail.response({:ok, Map.delete(tokens(), :refresh_token)})
    no_rotation = Map.delete(proof_tokens(), :refresh_token)
    Agent.update(Monolith.TestMail, &Map.put(&1, :proof_response, no_rotation))

    response = OAuthJobs.get(conn, callback_url(state))
    assert redirected_to(response, 303) == "/connections/calendar?calendar=connected"
    saved = Monolith.Mail.get_account!(account.id, actor: @owner)
    assert saved.calendar_enabled
    assert saved.credential_slot == rotated.credential_slot
    assert saved.credential_version == rotated.credential_version
    assert {:ok, "rotated-refresh"} = Monolith.TestMailVault.get(saved.credential_slot)

    assert Enum.reverse(Monolith.TestMail.calls()) == [
             {:refresh, "prior-refresh"},
             :exchange,
             {:identity, "synthetic-access"},
             {:refresh, "rotated-refresh"},
             {:identity, "proof-access"}
           ]
  end

  test "access-only consent cannot use exchange scopes in place of proof scopes",
       %{conn: conn, workspace: w, account: account} do
    Monolith.TestMail.response({:ok, Map.delete(tokens(), :refresh_token)})
    no_scopes = Map.delete(proof_tokens(), :scopes)
    Agent.update(Monolith.TestMail, &Map.put(&1, :proof_response, no_scopes))

    assert_failure(callback(conn, w.id, account.id), "consent", "forbidden")
    refute Monolith.Mail.get_account!(account.id, actor: @owner).calendar_enabled

    assert [{:refresh, "prior-refresh"}] =
             Enum.filter(Monolith.TestMail.calls(), &match?({:refresh, _}, &1))
  end

  test "matching email cannot substitute for the immutable subject on proof UserInfo",
       %{conn: conn, workspace: w, account: account} do
    Monolith.TestMail.response({:ok, Map.delete(tokens(), :refresh_token)})
    other_subject = %{subject: "different-sub", email: account.email}
    Agent.update(Monolith.TestMail, &Map.put(&1, :proof_identity, other_subject))
    assert_failure(callback(conn, w.id, account.id), "account_binding", "wrong_account")
    refute Monolith.Mail.get_account!(account.id, actor: @owner).calendar_enabled
    assert {:identity, "proof-access"} in Monolith.TestMail.calls()
  end

  test "access-only consent cannot publish without a selected reusable credential",
       %{conn: conn, workspace: w, account: account} do
    Monolith.TestMail.response({:ok, Map.delete(tokens(), :refresh_token)})
    :ok = Monolith.TestMailVault.delete(account.credential_slot)
    assert_failure(callback(conn, w.id, account.id), "refresh_token", "reconnect")
    refute Monolith.Mail.get_account!(account.id, actor: @owner).calendar_enabled
    refute Enum.any?(Monolith.TestMail.calls(), &match?({:refresh, _}, &1))
  end

  test "disconnect joins a blocked refresh proof and leaves no selectable credential",
       %{conn: conn, workspace: w, account: account} do
    Monolith.TestMail.response({:ok, Map.delete(tokens(), :refresh_token)})
    pause = {:pause, self(), proof_tokens()}
    Agent.update(Monolith.TestMail, &Map.put(&1, :proof_response, pause))
    session = get_session(conn, :owner_session_token)
    {:ok, state, _} = OAuth.begin(w.id, session, account.id, :calendar, account.generation)
    task = Task.async(fn -> OAuthJobs.get(conn, callback_url(state)) end)
    assert_receive {:proof_waiting, issuer}, 2_000
    monitor = Process.monitor(issuer)

    assert {:ok, operation} = Monolith.Mail.disconnect(account.id, actor: @owner)
    assert_receive {:DOWN, ^monitor, :process, ^issuer, _}
    assert_failure(Task.await(task), "account_binding", "wrong_account")

    assert :ok =
             DisconnectWorker.perform(%Oban.Job{
               args: %{"operation_id" => operation.operation_id}
             })

    assert {:error, :not_found} = Monolith.TestMailVault.get(account.credential_slot)
    disconnected = Monolith.Mail.get_account!(account.id, actor: @owner)
    assert disconnected.status == :disconnected
    refute disconnected.calendar_enabled
    refute {:identity, "proof-access"} in Monolith.TestMail.calls()
    assert_failure(OAuthJobs.get(conn, callback_url(state)), "state", "invalid_state")
  end

  test "overlapping unbound attempts cannot replace a subject attached after admission",
       %{conn: conn, workspace: w} do
    identity = %{subject: "new-unbound-subject", email: "new-unbound@example.invalid"}
    Agent.update(Monolith.TestMail, &Map.put(&1, :exchange_identity, identity))
    session = get_session(conn, :owner_session_token)
    {:ok, stale, _} = OAuth.begin(w.id, session)
    {:ok, fresh, _} = OAuth.begin(w.id, session)

    assert redirected_to(OAuthJobs.get(conn, callback_url(fresh)), 303) ==
             "/workspaces/#{w.id}?gmail=connected"

    {:ok, added} = Monolith.Mail.find_account(identity.subject, actor: @owner)
    Monolith.TestMail.response({:ok, %{tokens() | refresh_token: "obsolete-refresh"}})
    assert_failure(OAuthJobs.get(conn, callback_url(stale)), "account_binding", "wrong_account")
    current = Monolith.Mail.get_account!(added.id, actor: @owner)
    assert current.generation == added.generation
    assert current.credential_slot == added.credential_slot
    assert {:ok, "new-refresh"} = Monolith.TestMailVault.get(current.credential_slot)
  end

  test "unbound consent admitted before disconnect cannot replace fresh reconnect",
       %{conn: conn, workspace: w, account: account} do
    session = get_session(conn, :owner_session_token)
    {:ok, stale, _} = OAuth.begin(w.id, session)
    assert {:ok, operation} = Monolith.Mail.disconnect(account.id, actor: @owner)

    assert :ok =
             DisconnectWorker.perform(%Oban.Job{
               args: %{"operation_id" => operation.operation_id}
             })

    disconnected = Monolith.Mail.get_account!(account.id, actor: @owner)
    current = gmail_reconnect(conn, w, disconnected)
    assert_failure(OAuthJobs.get(conn, callback_url(stale)), "account_binding", "wrong_account")
    assert Monolith.Mail.get_account!(account.id, actor: @owner).generation == current.generation
    assert {:ok, "reconnected-refresh"} = Monolith.TestMailVault.get(current.credential_slot)
  end

  defp proof_tokens,
    do: %{access_token: "proof-access", refresh_token: "rotated-refresh", scopes: @scopes}

  defp gmail_reconnect(conn, workspace, account) do
    session = get_session(conn, :owner_session_token)
    {:ok, state, _} = OAuth.begin(workspace.id, session, account.id, :gmail, account.generation)
    Monolith.TestMail.response({:ok, %{tokens() | refresh_token: "reconnected-refresh"}})
    response = OAuthJobs.get(conn, callback_url(state))
    assert redirected_to(response, 303) == "/workspaces/#{workspace.id}?gmail=connected"
    Monolith.Mail.get_account!(account.id, actor: @owner)
  end

  defp assert_interrupted_grant(account) do
    assert :ok = Monolith.Google.reconcile_grants()
    saved = Monolith.Mail.get_account!(account.id, actor: @owner)
    assert saved.status == :reconnect
    refute saved.generation == account.generation
    refute saved.calendar_enabled
    refute saved.write_enabled
  end

  defp logout_during_exchange(conn, state) do
    Monolith.TestMail.response({:pause, self(), tokens()})
    task = Task.async(fn -> OAuthJobs.get(conn, callback_url(state)) end)
    assert_receive {:exchange_waiting, issuer}, 2_000
    monitor = Process.monitor(issuer)
    Monolith.Owner.logout!(get_session(conn, :owner_session_token))
    assert_receive {:DOWN, ^monitor, :process, ^issuer, _}
    Task.await(task)
  end

  defp tokens,
    do: %{access_token: "synthetic-access", refresh_token: "new-refresh", scopes: @scopes}

  defp callback(conn, workspace, account) do
    current = Monolith.Mail.get_account!(account, actor: @owner)

    {:ok, state, _} =
      OAuth.begin(
        workspace,
        get_session(conn, :owner_session_token),
        account,
        :calendar,
        current.generation
      )

    OAuthJobs.get(conn, callback_url(state))
  end

  defp callback_url(state),
    do: "/oauth/google/callback?" <> URI.encode_query(%{code: "synthetic-code", state: state})

  defp assert_failure(conn, stage, reason) do
    uri = URI.parse(redirected_to(conn, 303))
    assert uri.path == "/connections/gmail"

    assert URI.decode_query(uri.query) == %{
             "gmail" => "failed",
             "stage" => stage,
             "reason" => reason
           }
  end
end
