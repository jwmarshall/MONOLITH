defmodule MonolithWeb.MailEditorTest do
  use MonolithWeb.ConnCase, async: false
  import ExUnit.CaptureLog
  alias Monolith.Google.DispatchGate
  alias Monolith.{Mail, Owner}
  alias Monolith.Mail.ViewData
  alias Monolith.Mail.WriteExecution
  alias Monolith.{TestGoogleWire, TestMailWrite}

  @secret "synthetic-private-label-a9f2"
  setup %{conn: conn} do
    flag = Application.fetch_env(:monolith, :gmail_writes_enabled)
    Application.put_env(:monolith, :gmail_writes_enabled, true)

    on_exit(fn ->
      case flag do
        {:ok, prior} -> Application.put_env(:monolith, :gmail_writes_enabled, prior)
        :error -> Application.delete_env(:monolith, :gmail_writes_enabled)
      end
    end)

    csrf = Plug.CSRFProtection.get_csrf_token()

    conn =
      conn |> authenticate_owner() |> put_session("_csrf_token", Plug.CSRFProtection.dump_state())

    token = get_session(conn, :owner_session_token)
    {:ok, %{digest: digest}} = Owner.verify_session(token)

    conn =
      conn
      |> put_private(:plug_skip_csrf_protection, false)
      |> put_req_header("x-csrf-token", csrf)

    {:ok, conn: conn, digest: digest, token: token}
  end

  test "fixed private route admits only the current protected reader; neither success nor rejection passes Endpoint instrumentation",
       ctx do
    account =
      Monolith.TestGoogleGrant.create!(%{
        subject: "private-editor",
        email: "owner@example.invalid",
        write_enabled: true
      })

    scope = %{
      account_id: account.id,
      generation: account.generation,
      mailbox_revision: account.mailbox_revision,
      workspace_id: nil,
      membership_id: nil,
      session_digest: ctx.digest
    }

    ref =
      ViewData.put(
        %{
          "id" => "original",
          "messages" => [%{"id" => "older", "draft" => false, "starred" => false}]
        },
        self(),
        scope
      )

    assert {:ok, %{binding: binding}} =
             Mail.mailbox_request(:bind, %{ref: ref},
               actor: %{role: :local_owner, session_digest: ctx.digest}
             )

    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach_many(
        handler,
        [
          [:phoenix, :endpoint, :start],
          [:phoenix, :endpoint, :stop],
          [:phoenix, :router_dispatch, :start]
        ],
        &__MODULE__.record/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    logs =
      capture_log([level: :debug], fn ->
        success = request(ctx.conn, payload("create_apply", binding, %{"name" => @secret}))
        assert_private(success, 200)
        assert is_binary(Jason.decode!(success.resp_body)["attempt_id"])
        refute inspect(Monolith.Repo.all(Oban.Job) |> Enum.map(& &1.args)) =~ @secret
        assert_private(request(ctx.conn, payload("links", binding)), 200)
        ViewData.clear()
        reject = request(ctx.conn, payload("create_apply", binding, %{"name" => @secret}))
        assert_private(reject, 409)
        assert Jason.decode!(reject.resp_body) == %{"error" => "revoked"}

        apply = %{
          "label_id" => "Label_test",
          "label_source" => Ecto.UUID.generate(),
          "desired" => true
        }

        assert_private(request(ctx.conn, payload("apply_label", binding, apply)), 409)

        attachment = %{handle: Ecto.UUID.generate(), epoch: Ecto.UUID.generate()}
        attempt_id = Jason.decode!(success.resp_body)["attempt_id"]

        status =
          request(
            ctx.conn,
            payload("status", binding, Map.put(attachment, :attempt_id, attempt_id))
          )

        assert_private(status, 409)
        assert Jason.decode!(status.resp_body) == %{"error" => "revoked"}

        revision =
          Map.merge(attachment, %{revision: 1, sequence: 1, snapshot: Ecto.UUID.generate()})

        assert_private(request(ctx.conn, payload("retry_save", binding, revision)), 409)
      end)

    refute logs =~ @secret
    refute_received {:endpoint_event, _}
  end

  test "only a confirmed label selection from the bound account can be applied or removed", ctx do
    TestGoogleWire.install()
    TestGoogleWire.env(:mail_write_provider, __MODULE__)
    binding = linked_reader(ctx.digest)

    response = request(ctx.conn, payload("labels", binding))
    assert_private(response, 200)
    %{"attempt_id" => source} = Jason.decode!(response.resp_body)
    row = TestMailWrite.attempt(source)
    assert :ok = WriteExecution.perform(source, row.lane, row.job_id)

    status = request(ctx.conn, payload("status", binding, %{"attempt_id" => source}))
    assert_private(status, 200)

    assert %{"state" => "confirmed", "labels" => [%{"id" => label}]} =
             Jason.decode!(status.resp_body)

    apply = %{"label_id" => label, "label_source" => source, "desired" => true}

    for desired <- [true, false] do
      allowed =
        request(ctx.conn, payload("apply_label", binding, %{apply | "desired" => desired}))

      assert_private(allowed, 200)
      %{"attempt_id" => id} = Jason.decode!(allowed.resp_body)

      assert %{kind: :apply_label, label_id: ^label, desired: ^desired} =
               TestMailWrite.attempt(id)
    end

    foreign_binding = linked_reader(ctx.digest)
    denied = request(ctx.conn, payload("apply_label", foreign_binding, apply))
    assert_private(denied, 409)
    assert Jason.decode!(denied.resp_body) == %{"error" => "invalid_request"}
  end

  test "a label entered as JSON escapes reaches Gmail with its original spelling", ctx do
    TestGoogleWire.install()
    TestGoogleWire.env(:mail_write_provider, __MODULE__)
    TestGoogleWire.env(:synthetic_label_observer, self())
    binding = linked_reader(ctx.digest)

    body =
      ~S({ "command" : "create_apply", "params" : { "binding" : "BIND", "name" : "R\u0065sum\u00e9 \u6771\ud83c\udf19 \"Q1\"" } })
      |> String.replace("BIND", binding)

    response = request(ctx.conn, body)
    assert_private(response, 200)
    %{"attempt_id" => child} = Jason.decode!(response.resp_body)
    parent = TestMailWrite.attempt(TestMailWrite.attempt(child).prerequisite_id)
    assert :ok = WriteExecution.perform(parent.id, parent.lane, parent.job_id)
    assert_receive {:created_label, "Resumé 東🌙 \"Q1\""}
  end

  test "malformed label input does not queue a mailbox change for a valid reader", ctx do
    TestGoogleWire.install()
    binding = linked_reader(ctx.digest)

    for body <- [
          ~S({"command":"create_apply","params":{"binding":"BIND","name":"\uZZZZ"}}),
          ~S({"command":"create_apply","params":{"binding":"BIND","name":"\x23"}}),
          ~S({"command":"trash","params" {"binding":"BIND"}}),
          ~S({"command":"star","params":{"binding":"BIND","desired":false "message_id":"fixture"}})
        ] do
      assert_private(request(ctx.conn, String.replace(body, "BIND", binding)), 400)
    end

    assert Monolith.Repo.aggregate(Monolith.Mail.WriteAttempt, :count) == 0
  end

  # Synthetic provider; no HTTP or credential service is reachable from it.
  def observe("fixture-access", :labels, _), do: {:ok, [%{id: "Label_1", name: "Test label"}]}

  def effect("fixture-access", :create_label, %{name: name}) do
    with :ok <- DispatchGate.before_mutation() do
      send(Application.fetch_env!(:monolith, :synthetic_label_observer), {:created_label, name})
      {:ok, %{label_id: "Label_es"}}
    end
  end

  defp linked_reader(digest) do
    {account, scope} = TestGoogleWire.linked(digest)

    thread = %{
      "id" => scope.original_thread_id,
      "messages" => [%{"id" => "fixture", "draft" => false, "starred" => false}]
    }

    ref =
      ViewData.put(thread, self(), Map.put(scope, :mailbox_revision, account.mailbox_revision))

    actor = %{role: :local_owner, session_digest: digest}
    %{binding: binding} = Mail.mailbox_request!(:bind, %{ref: ref}, actor: actor)
    binding
  end

  test "private shape, size and type rejection occurs before dispatch, including internal bind commands",
       %{conn: conn} do
    for body <- [
          "{",
          ~s({"command":"labels","params":{"binding":"a","binding":"#{@secret}"}}),
          payload("bind", @secret),
          payload("resolve", @secret),
          payload("made_up", @secret),
          payload("links", @secret, %{"nested" => [[[[[[[[@secret]]]]]]]]}),
          payload("edit_page", @secret, %{"items" => List.duplicate(["end"], 4097)}),
          payload("create_apply", "reader", %{"name" => String.duplicate("a", 65_537)}),
          ~s({"command":"links","params":{"binding":"a"},"extra":"#{@secret}"}),
          ~s({"command":"links","params":{"binding":"a","n":999999999999999999999}})
        ] do
      assert_private(request(conn, body), 400)
    end

    assert_private(request(conn |> put_req_header("content-length", "1048577"), @secret), 413)
    assert_private(request(conn |> put_req_header("content-encoding", "gzip"), @secret), 415)

    assert_private(
      conn
      |> headers()
      |> put_req_header("content-type", "text/plain")
      |> post("/mail/editor", @secret),
      415
    )

    for path <- [
          "/mail/editor?label=#{@secret}",
          "/mail/editor/",
          "/mail/%65ditor",
          "/mail/editor/#{@secret}"
        ] do
      assert_private(conn |> headers() |> post(path, @secret), 400)
    end

    assert_private(conn |> headers() |> get("/mail/editor"), 405)
  end

  test "feature flag, exact Origin, CSRF and current session all fail closed", %{
    conn: conn,
    token: token
  } do
    body = payload("create_apply", "reader", %{"name" => @secret})

    for bad <- [
          delete_req_header(conn, "x-csrf-token"),
          put_req_header(conn, "x-csrf-token", "invalid")
        ] do
      assert_private(request(bad, body), 403)
    end

    for invalid <- [
          delete_req_header(headers(conn), "origin"),
          put_req_header(headers(conn), "origin", "https://elsewhere.invalid"),
          put_req_header(headers(conn), "sec-fetch-site", "cross-site")
        ] do
      assert_private(post(invalid, "/mail/editor", body), 403)
    end

    Application.put_env(:monolith, :gmail_writes_enabled, false)
    assert Jason.decode!(request(conn, body).resp_body) == %{"error" => "disabled"}
    Application.put_env(:monolith, :gmail_writes_enabled, true)
    Owner.logout(token)
    assert_private(request(conn, body), 403)
  end

  def record(event, _measurements, _metadata, recipient),
    do: send(recipient, {:endpoint_event, event})

  defp payload(command, binding, extra \\ %{}),
    do: Jason.encode!(%{command: command, params: Map.put(extra, "binding", binding)})

  defp headers(conn),
    do:
      conn
      |> put_req_header("origin", "http://localhost")
      |> put_req_header("content-type", "application/json")

  defp request(conn, body), do: post(headers(conn), "/mail/editor", body)

  defp assert_private(conn, status) do
    assert conn.halted
    assert conn.status == status
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]
    assert conn.request_path == "/mail/editor" and conn.path_info == ["mail", "editor"]

    assert conn.params == %{} and conn.body_params == %{} and conn.query_params == %{} and
             conn.query_string == ""

    refute conn.resp_body =~ @secret
  end
end
