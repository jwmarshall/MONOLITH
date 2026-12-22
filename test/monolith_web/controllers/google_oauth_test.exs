defmodule MonolithWeb.GoogleOAuthTest do
  use MonolithWeb.ConnCase
  alias Monolith.Mail.{OAuth, ReaderReturn}
  alias Monolith.Owner
  alias Monolith.Owner.Actions
  alias Monolith.Security.Vault
  alias Monolith.TestGoogleGrant
  alias Monolith.TestSupport.OAuthJobs
  @owner %{role: :local_owner}

  defmodule LockedStagingVault do
    def put(_slot, _token), do: {:error, :locked}
    defdelegate delete(slot), to: Monolith.TestMailVault
  end

  setup %{conn: conn} do
    {:ok, _} = Monolith.TestMail.start()

    previous =
      for key <- [:gmail_provider, :gmail_vault],
          into: %{},
          do: {key, Application.get_env(:monolith, key)}

    Application.put_env(:monolith, :gmail_provider, Monolith.TestGoogle)
    Application.put_env(:monolith, :gmail_vault, Monolith.TestMailVault)

    on_exit(fn ->
      Enum.each(previous, fn {k, v} ->
        if v, do: Application.put_env(:monolith, k, v), else: Application.delete_env(:monolith, k)
      end)
    end)

    conn = authenticate_owner(conn)
    workspace = Monolith.Workspaces.create_workspace!("OAuth fixture", actor: @owner)
    %{conn: conn, workspace: workspace}
  end

  defmodule WriteProvider do
    alias Monolith.Google.Scopes
    defdelegate authorization_url(params), to: Monolith.TestGoogle
    defdelegate identity(token), to: Monolith.TestGoogle

    def exchange_code("fake-code", _, _), do: {:ok, tokens()}
    def refresh("new-refresh"), do: {:ok, tokens()}

    defp tokens do
      %{
        access_token: "new-access",
        refresh_token: "new-refresh",
        expires_in: 3600,
        scopes: Scopes.list(%{write: true, calendar: false})
      }
    end
  end

  describe "reader-bound write consent" do
    setup %{conn: conn, workspace: w} do
      Monolith.TestGoogleWire.env(:gmail_writes_enabled, true)
      Monolith.TestGoogleWire.env(:gmail_provider, WriteProvider)

      {:ok, account} =
        TestGoogleGrant.accept(
          w.id,
          %{subject: "new-subject", email: "new@example.invalid"},
          "original-refresh"
        )

      [membership] = Monolith.Mail.workspace_accounts!(w.id, actor: @owner)

      binding = %{
        session_digest: :crypto.hash(:sha256, get_session(conn, :owner_session_token)),
        account_id: account.id,
        generation: account.generation,
        origin: :workspace,
        workspace_id: w.id,
        membership_id: membership.id,
        thread_id: "fixture-thread"
      }

      %{binding: binding, membership: membership}
    end

    test "successful publication returns to the original Home thread", %{
      conn: conn,
      binding: workspace
    } do
      binding = %{workspace | origin: :home, workspace_id: nil, membership_id: nil}
      stale = start_write(conn, binding)
      declined_ref = conn |> decline(start_write(conn, binding)) |> landing_ref()
      state = start_write(conn, binding, "subject:fixture & one", "fixture/page")

      serialized = :erlang.term_to_binary(:sys.get_state(OAuth))
      refute serialized =~ "subject:fixture"
      refute serialized =~ "fixture/page"

      response =
        OAuthJobs.get(
          conn,
          "/oauth/google/callback?" <>
            URI.encode_query(%{code: "fake-code", state: state, thread_id: "other"})
        )

      ref = landing_ref(response)

      assert %{write_enabled: true, generation: next} =
               Monolith.Mail.get_account!(binding.account_id, actor: @owner)

      refute next == binding.generation

      assert {:ok,
              %{
                origin: :home,
                generation: ^next,
                notice: :enabled,
                thread_id: "fixture-thread",
                query: "subject:fixture & one",
                page_token: "fixture/page"
              }} = redeem(conn, ref)

      assert {:error, :stale} = redeem(conn, ref)
      assert {:error, :stale} = redeem(conn, declined_ref)
      assert redirected_to(decline(conn, stale), 303) == "/connections/gmail"
    end

    test "a later read-only reconnect invalidates an unvisited success landing", %{
      conn: conn,
      binding: binding
    } do
      state = start_write(conn, binding, "label:fixture", "fixture/page")

      ref =
        conn
        |> OAuthJobs.get(
          "/oauth/google/callback?" <> URI.encode_query(%{code: "fake-code", state: state})
        )
        |> landing_ref()

      published = Monolith.Mail.get_account!(binding.account_id, actor: @owner)
      assert published.write_enabled

      assert {:ok, %{write_enabled: false, generation: replacement}} =
               TestGoogleGrant.consent(binding.workspace_id, published, "replacement-refresh")

      refute replacement == published.generation
      assert {:error, :stale} = redeem(conn, ref)
    end

    test "decline retains the exact reader but not a replaced membership", %{
      conn: conn,
      binding: binding,
      membership: membership
    } do
      state = start_write(conn, binding, "label:fixture", "fixture/next")

      ref = decline(conn, state) |> landing_ref()
      token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      Owner.issue_session!(Actions.digest(token), DateTime.add(DateTime.utc_now(), 300),
        actor: %{role: :owner_auth_service}
      )

      other = Plug.Test.init_test_session(build_conn(), %{owner_session_token: token})
      assert {:error, :stale} = redeem(other, ref)

      assert {:ok,
              %{
                notice: :declined,
                thread_id: "fixture-thread",
                query: "label:fixture",
                page_token: "fixture/next",
                membership_id: mem,
                generation: original
              }} =
               redeem(conn, ref)

      assert mem == membership.id
      assert original == binding.generation

      unvisited =
        conn |> decline(start_write(conn, binding, "private", "private/page")) |> landing_ref()

      stale = start_write(conn, binding)
      Monolith.Mail.detach_account!(membership, actor: @owner)

      Monolith.Mail.attach_account!(
        %{account_id: binding.account_id, workspace_id: binding.workspace_id},
        actor: @owner
      )

      assert redirected_to(decline(conn, stale), 303) == "/connections/gmail"
      assert {:error, :stale} = redeem(conn, unvisited)
    end

    test "rejects tampering, stale signatures and cross-context tokens before consent", %{
      conn: conn,
      binding: binding
    } do
      {:ok, other_ref} =
        ReaderReturn.remember(%{binding | account_id: Ash.UUID.generate()}, "fixture", nil)

      for token <- [
            "bad-signature",
            reader_signature(Map.put(binding, :result_ref, other_ref)),
            String.duplicate("x", 2049),
            reader_signature(binding, signed_at: System.system_time(:second) - 601),
            reader_signature(%{binding | generation: Ash.UUID.generate()}),
            reader_signature(%{binding | origin: :home}),
            reader_signature(%{binding | session_digest: <<0::256>>}),
            reader_signature(%{binding | thread_id: "../other"})
          ] do
        assert redirected_to(write_request(conn, binding, token)) == "/connections/gmail"
      end
    end
  end

  defp landing_ref(response) do
    assert "/connections/gmail?reader_return=" <> ref = redirected_to(response, 303)
    assert {:ok, ^ref} = Ecto.UUID.cast(ref)
    ref
  end

  defp redeem(conn, ref) do
    digest = Actions.digest(get_session(conn, :owner_session_token))

    Vault.with_access(fn ->
      ReaderReturn.redeem(ref, %{role: :local_owner, session_digest: digest})
    end)
  end

  defp reader_signature(binding, opts \\ []),
    do:
      Phoenix.Token.encrypt(
        MonolithWeb.Endpoint,
        "gmail-reader-return-v1",
        Map.put_new(binding, :result_ref, nil),
        opts
      )

  defp decline(conn, state),
    do:
      OAuthJobs.get(
        conn,
        "/oauth/google/callback?" <> URI.encode_query(%{state: state, error: "access_denied"})
      )

  defp start_write(conn, binding, query \\ nil, page_token \\ nil) do
    {:ok, ref} = ReaderReturn.remember(binding, query, page_token)
    response = write_request(conn, binding, reader_signature(Map.put(binding, :result_ref, ref)))
    assert response.status == 303
    [location] = get_resp_header(response, "location")
    location |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("state")
  end

  defp write_request(conn, binding, signature) do
    params = %{
      expected_account_id: binding.account_id,
      capability: "write",
      generation: binding.generation,
      origin: Atom.to_string(binding.origin),
      workspace_id: binding.workspace_id,
      membership_id: binding.membership_id,
      reader_return: signature,
      return_to: "https://untrusted.invalid/"
    }

    post(conn, "/oauth/google/start", Map.reject(params, fn {_, v} -> is_nil(v) end))
  end

  test "state is one-use, owner-session bound and expires", %{workspace: w} do
    assert {:ok, state, verifier} = OAuth.begin(w.id, "first")
    assert byte_size(verifier) == 43
    assert {:error, :invalid_state} = OAuth.cancel(state, "second")
    assert {:error, :invalid_state} = OAuth.cancel(state, "first")
    {:ok, state, _} = OAuth.begin(w.id, "first")

    :sys.replace_state(OAuth, fn attempts ->
      Map.new(attempts, fn {k, a} ->
        {k, %{a | expires: System.monotonic_time(:millisecond) - 1}}
      end)
    end)

    assert {:error, :invalid_state} = OAuth.cancel(state, "first")
  end

  test "connection start requires an unlocked session", %{workspace: w} do
    conn =
      post(build_conn(:get, "http://localhost/"), "/oauth/google/start", %{workspace_id: w.id})

    assert redirected_to(conn) == "/unlock"
  end

  test "setup Gmail start failures return to the fixed connection step", %{conn: conn} do
    response =
      post(conn, "/oauth/google/start", %{
        workspace_id: Ash.UUID.generate(),
        origin: "onboarding",
        return_to: "https://untrusted.invalid/"
      })

    assert redirected_to(response) == "/onboarding/connect?notice=connection_failed"
    assert Monolith.Mail.list_accounts!(actor: @owner) == []
  end

  test "setup Gmail cancellation trusts only the validated one-use attempt", %{
    conn: conn,
    workspace: w
  } do
    session = get_session(conn, :owner_session_token)
    {:ok, setup_state, _} = OAuth.begin(w.id, session, nil, :gmail, nil, :onboarding)
    {:ok, normal_state, _} = OAuth.begin(w.id, session)

    response =
      OAuthJobs.get(
        conn,
        "/oauth/google/callback?" <>
          URI.encode_query(%{
            state: setup_state,
            error: "access_denied",
            error_description: "private-provider-detail",
            origin: "connections",
            return_to: "https://untrusted.invalid/"
          })
      )

    assert redirected_to(response, 303) == "/onboarding/connect?notice=connection_failed"
    assert {:error, :invalid_state} = OAuth.cancel(setup_state, session)

    response =
      OAuthJobs.get(
        conn,
        "/oauth/google/callback?" <>
          URI.encode_query(%{state: normal_state, error: "access_denied", origin: "onboarding"})
      )

    assert_failure(response, "consent", "denied")

    response =
      OAuthJobs.get(
        conn,
        "/oauth/google/callback?" <>
          URI.encode_query(%{
            state: setup_state,
            code: "fake-code",
            origin: "onboarding",
            return_to: "/onboarding/complete"
          })
      )

    assert_failure(response, "state", "invalid_state")
    assert Monolith.Mail.list_accounts!(actor: @owner) == []
    assert {:ok, nil} = Monolith.Onboarding.progress(actor: @owner)
  end

  test "setup Gmail consent returns to Calendar in the saved workspace", %{conn: conn} do
    assert {:ok, %{workspace_id: workspace_id}} =
             Monolith.Onboarding.save_workspace("My first workspace", actor: @owner)

    {:ok, state, _} =
      OAuth.begin(
        workspace_id,
        get_session(conn, :owner_session_token),
        nil,
        :gmail,
        nil,
        :onboarding
      )

    response =
      OAuthJobs.get(
        conn,
        "/oauth/google/callback?" <> URI.encode_query(%{code: "fake-code", state: state})
      )

    assert redirected_to(response, 303) == "/onboarding/calendar"

    assert {:ok, %{step: :calendar, workspace_id: ^workspace_id, finished: false}} =
             Monolith.Onboarding.progress(actor: @owner)

    assert [%{subject: "new-subject"} = account] = Monolith.Mail.list_accounts!(actor: @owner)
    assert [%{account_id: id}] = Monolith.Mail.workspace_accounts!(workspace_id, actor: @owner)
    assert id == account.id
    refute account.calendar_enabled
  end

  test "callback binds Google subject and leaks no code into Phoenix telemetry", %{
    conn: conn,
    workspace: w
  } do
    session = get_session(conn, :owner_session_token)
    {:ok, state, _} = OAuth.begin(w.id, session)
    pid = self()
    handler = "oauth-privacy-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler,
      [
        [:phoenix, :endpoint, :start],
        [:phoenix, :endpoint, :stop],
        [:phoenix, :router_dispatch, :start],
        [:phoenix, :router_dispatch, :stop]
      ],
      fn event, _, metadata, _ -> send(pid, {:observed, event, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    conn =
      OAuthJobs.get(
        conn,
        "/oauth/google/callback?" <> URI.encode_query(%{code: "fake-code", state: state})
      )

    assert redirected_to(conn, 303) == "/workspaces/#{w.id}?gmail=connected"
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert [%{subject: "new-subject"}] = Monolith.Mail.list_accounts!(actor: @owner)
    refute_receive {:observed, _, _}
    assert {:error, :invalid_state} = OAuth.cancel(state, session)
  end

  test "reconnect cannot silently replace an account with another Google subject", %{
    conn: conn,
    workspace: w
  } do
    {:ok, original} =
      TestGoogleGrant.accept(
        w.id,
        %{subject: "original", email: "original@example.invalid"},
        "original-refresh"
      )

    {:ok, state, _} =
      OAuth.begin(
        w.id,
        get_session(conn, :owner_session_token),
        original.id,
        :gmail,
        original.generation
      )

    conn =
      OAuthJobs.get(
        conn,
        "/oauth/google/callback?" <> URI.encode_query(%{code: "fake-code", state: state})
      )

    assert_failure(conn, "account_binding", "wrong_account")
    assert [%{subject: "original"}] = Monolith.Mail.list_accounts!(actor: @owner)
    assert {:ok, "original-refresh"} = Monolith.TestMailVault.get(original.credential_slot)
  end

  test "final storage failure exposes only a safe Keychain category", %{conn: conn, workspace: w} do
    Application.put_env(:monolith, :gmail_vault, LockedStagingVault)
    {:ok, state, _} = OAuth.begin(w.id, get_session(conn, :owner_session_token))

    conn =
      OAuthJobs.get(
        conn,
        "/oauth/google/callback?" <> URI.encode_query(%{code: "fake-code", state: state})
      )

    assert_failure(conn, "keychain", "locked")
    refute redirected_to(conn, 303) =~ "fake-code"
    refute redirected_to(conn, 303) =~ "new-refresh"
    assert Monolith.Mail.list_accounts!(actor: @owner) == []
  end

  test "callback after logout cannot exchange authorization", %{conn: conn, workspace: w} do
    session = get_session(conn, :owner_session_token)
    {:ok, state, _} = OAuth.begin(w.id, session)
    Monolith.Owner.logout!(session)

    conn =
      OAuthJobs.get(
        conn,
        "/oauth/google/callback?" <> URI.encode_query(%{code: "fake-code", state: state})
      )

    assert_failure(conn, "session", "unavailable")
    assert Monolith.Mail.list_accounts!(actor: @owner) == []
  end

  test "password path aliases cannot fall through into Phoenix request telemetry", %{conn: conn} do
    pid = self()
    handler = "unlock-alias-privacy-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler,
      [[:phoenix, :endpoint, :start], [:phoenix, :router_dispatch, :start]],
      fn event, _, _, _ -> send(pid, {:instrumented, event}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    for path <- ["/unlock/", "/%75nlock", "/unlock//"] do
      response =
        conn
        |> put_req_header("content-type", "application/x-www-form-urlencoded")
        |> post(path, URI.encode_query(%{password: "wrong-synthetic-password"}))

      assert response.status == 401
    end

    refute_receive {:instrumented, _}
  end

  test "callback path aliases stay in the early boundary", %{conn: conn, workspace: w} do
    for path <- ["/oauth/google/callback/", "/oauth//google/callback", "/oauth/%67oogle/callback"] do
      {:ok, state, _} = OAuth.begin(w.id, get_session(conn, :owner_session_token))

      response =
        OAuthJobs.get(
          conn,
          path <> "?" <> URI.encode_query(%{code: "fake-code", state: state})
        )

      assert redirected_to(response, 303) == "/workspaces/#{w.id}?gmail=connected"
    end
  end

  test "loopback IP browser aliases redirect to the canonical localhost origin", %{conn: conn} do
    conn = get(%{conn | host: "127.0.0.1"}, "/unlock")
    port = MonolithWeb.Endpoint.config(:http) |> Keyword.fetch!(:port)
    assert redirected_to(conn, 303) == "http://localhost:#{port}/"
  end

  defp assert_failure(conn, stage, reason) do
    uri = URI.parse(redirected_to(conn, 303))
    assert uri.path == "/connections/gmail"

    assert URI.decode_query(uri.query) == %{
             "gmail" => "failed",
             "stage" => stage,
             "reason" => reason
           }
  end

  test "DNS rebinding host is rejected", %{conn: conn} do
    conn = get(%{conn | host: "attacker.invalid"}, "/")
    assert response(conn, 400) == "Invalid local host"
  end
end
