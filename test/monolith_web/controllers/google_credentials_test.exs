defmodule MonolithWeb.GoogleCredentialsTest do
  use MonolithWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias Monolith.{Google, Onboarding, Owner}
  alias Monolith.Google.{Credentials, DispatchGate}
  alias Monolith.TestSupport.{OnboardingGoogleTransport, OnboardingKeychain}
  alias MonolithWeb.Plugs.GoogleSetupCredentials

  @owner [actor: %{role: :local_owner}]
  @id "synthetic-global-google-client"
  @secret "synthetic-global-google-secret"

  setup %{conn: conn} do
    start_supervised!(OnboardingKeychain)
    {:ok, _} = Monolith.TestMail.start()

    settings = [
      google_client_keychain: OnboardingKeychain,
      google_client_credentials: Credentials,
      gmail_provider: Monolith.Integrations.Google,
      calendar_provider: Monolith.Integrations.Google.Calendar,
      gmail_vault: Monolith.TestMailVault,
      gmail: [
        redirect_uri: "http://localhost:4000/oauth/google/callback",
        transport: OnboardingGoogleTransport
      ]
    ]

    previous = Enum.map(settings, fn {key, _} -> {key, Application.fetch_env(:monolith, key)} end)
    Enum.each(settings, fn {key, value} -> Application.put_env(:monolith, key, value) end)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:monolith, key, value)
        {key, :error} -> Application.delete_env(:monolith, key)
      end)
    end)

    %{conn: authenticate_owner(conn)}
  end

  test "global save needs no onboarding workspace, never advances the guide or calls Google", %{
    conn: conn
  } do
    assert {:ok, nil} = Onboarding.progress(@owner)
    assert Monolith.Workspaces.list_workspaces!(@owner) == []
    observe_requests()

    assert capture_log(fn ->
             saved = submit(conn, %{client_id: @id, client_secret: @secret})
             assert redirected_to(saved, 303) == "/connections/google?google=saved"
             assert_private(saved)
             assert {:ok, :stored} = Google.client_status(@owner)
             assert {:ok, %{client_id: @id, client_secret: @secret}} = Credentials.read()
             assert {:ok, nil} = Onboarding.progress(@owner)
             assert Monolith.Workspaces.list_workspaces!(@owner) == []
           end) == ""

    refute_receive {:instrumented, _, _}
    assert OnboardingKeychain.writes() == 1
    assert OnboardingKeychain.calls() == []
  end

  test "global saves leave existing onboarding progress unchanged", %{conn: conn} do
    assert {:ok, _} = Onboarding.start(@owner)
    assert {:ok, before} = Onboarding.progress(@owner)
    saved = submit(conn, %{client_id: @id, client_secret: @secret})
    assert redirected_to(saved, 303) == "/connections/google?google=saved"
    assert {:ok, after_save} = Onboarding.progress(@owner)
    assert after_save.step == before.step
    assert after_save.credentials_saved == before.credentials_saved
    assert after_save.workspace_id == nil
  end

  test "anonymous and revoked owners are refused before parsing credentials", %{conn: conn} do
    anonymous = build_conn(:get, "http://localhost/")

    refused =
      anonymous
      |> put_req_header("content-type", "application/json")
      |> post("/connections/google", String.duplicate(@secret, 4000))

    assert redirected_to(refused, 303) == "/unlock"
    assert_private(refused)
    Owner.logout(get_session(conn, :owner_session_token))
    revoked = submit(conn, %{client_id: @id, client_secret: @secret})
    assert redirected_to(revoked, 303) == "/unlock"
    assert_private(revoked)
    assert OnboardingKeychain.writes() == 0
  end

  test "CSRF is required even for an active owner", %{conn: conn} do
    page = conn |> put_private(:plug_skip_csrf_protection, false) |> get("/")

    [csrf] =
      page
      |> html_response(200)
      |> LazyHTML.from_document()
      |> LazyHTML.query("#owner-lock-form input[name=_csrf_token]")
      |> LazyHTML.attribute("value")

    for token <- [nil, "invalid"] do
      refused =
        page
        |> recycle()
        |> put_private(:plug_skip_csrf_protection, false)
        |> submit(%{client_id: @id, client_secret: @secret, _csrf_token: token})

      assert refused.status == 403
      assert_private(refused)
      assert OnboardingKeychain.writes() == 0
    end

    saved =
      page
      |> recycle()
      |> put_private(:plug_skip_csrf_protection, false)
      |> submit(%{client_id: @id, client_secret: @secret, _csrf_token: csrf})

    assert redirected_to(saved, 303) == "/connections/google?google=saved"
    assert OnboardingKeychain.writes() == 1
  end

  test "aliases cannot bypass the pre-instrumentation boundary", %{conn: conn} do
    observe_requests()

    for path <- ["/connections/google/", "/connections/%67oogle", "/connections//google"] do
      saved = submit(conn, %{client_id: @id, client_secret: @secret}, path)
      assert redirected_to(saved, 303) == "/connections/google?google=saved"
      assert_private(saved)
    end

    assert OnboardingKeychain.writes() == 3
    refute_receive {:instrumented, _, _}
  end

  test "query credentials, methods, content types and oversized or malformed bodies are private",
       %{conn: conn} do
    observe_requests()

    for {method, path, type, body, status} <- [
          {:post, "/connections/google?client_secret=" <> @secret,
           "application/x-www-form-urlencoded", "", 400},
          {:put, "/connections/google", "application/x-www-form-urlencoded", "", 400},
          {:delete, "/connections/google", "application/x-www-form-urlencoded", "", 400},
          {:post, "/connections/google", "application/json", "{}", 400},
          {:post, "/connections/google", "application/x-www-form-urlencoded",
           String.duplicate("x", 66_000), 400},
          {:post, "/connections/google", "application/x-www-form-urlencoded",
           "client_id[nested]=synthetic&client_secret=" <> @secret, 303},
          {:post, "/connections/google", "application/x-www-form-urlencoded", "client_id=" <> @id,
           303}
        ] do
      refused =
        conn |> put_req_header("content-type", type) |> dispatch(@endpoint, method, path, body)

      assert refused.status == status
      assert_private(refused)

      if status == 303 do
        assert redirected_to(refused, 303) == "/connections/google?google=failed"
      end
    end

    assert OnboardingKeychain.writes() == 0
    refute_receive {:instrumented, _, _}
  end

  for {reason, status} <- [
        {:locked, :locked},
        {"synthetic-private-native-diagnostic", :unavailable}
      ] do
    @tag reason: reason, status: status
    test "native #{status} never discloses submitted or adapter values", %{
      conn: conn,
      reason: reason,
      status: status
    } do
      observe_requests()

      on_exit(fn ->
        if DispatchGate.client_recovery_pending?(),
          do: DispatchGate.barrier(:client, fn -> :ok end)
      end)

      assert capture_log(fn ->
               OnboardingKeychain.fail(reason)
               assert {:ok, ^status} = Google.client_status(@owner)
               failed = submit(conn, %{client_id: @id, client_secret: @secret})
               assert redirected_to(failed, 303) == "/connections/google?google=failed"
               assert_private(failed)
               refute inspect(failed.resp_headers) =~ "synthetic-private-native-diagnostic"
               refute failed.resp_body =~ "synthetic-private-native-diagnostic"
               assert {:ok, :invalid} = Google.client_status(@owner)
               assert DispatchGate.client_recovery_pending?()
             end) == ""

      assert OnboardingKeychain.writes() == 0
      assert OnboardingKeychain.calls() == []
      refute_receive {:instrumented, _, _}
    end
  end

  test "ordinary GET and HEAD pass through to the owner-protected LiveView route unchanged" do
    for method <- [:get, :head],
        path <- ["/connections/google", "/connections/google?google=saved"] do
      conn = Plug.Test.conn(method, path)
      assert GoogleSetupCredentials.call(conn, []) == conn
      refute conn.halted
    end
  end

  defp observe_requests do
    observer = self()
    handler = "google-client-private-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler,
      [[:phoenix, :endpoint, :start], [:phoenix, :router_dispatch, :start]],
      fn event, _, metadata, _ -> send(observer, {:instrumented, event, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp assert_private(conn) do
    assert conn.halted
    assert conn.params == %{}
    assert conn.body_params == %{}
    assert conn.query_params == %{}
    assert conn.query_string == ""
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]
    refute inspect(get_session(conn)) =~ @id
    refute inspect(get_session(conn)) =~ @secret
    refute inspect(conn.resp_headers) =~ @id
    refute inspect(conn.resp_headers) =~ @secret
    refute conn.resp_body =~ @id
    refute conn.resp_body =~ @secret
  end

  defp submit(conn, params, path \\ "/connections/google") do
    conn
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> post(path, URI.encode_query(params))
  end
end
