defmodule Monolith.Integrations.Google.TransportTest do
  use ExUnit.Case, async: false
  alias Monolith.Integrations.Google.{MailWriter, Transport}

  defmodule ObserverLoopback do
    def writer_request(%{method: "GET"} = req, _opts),
      do: Transport.writer_on_loopback(req, Process.get(:raw_port), fn -> :ok end)
  end

  defp request(overrides \\ %{}) do
    Map.merge(
      %{
        method: "GET",
        host: "openidconnect.googleapis.com",
        path: "/v1/userinfo",
        headers: [{"authorization", "Bearer fake-only"}],
        body: "",
        timeout_ms: 2_000
      },
      overrides
    )
  end

  test "test build categorically rejects ordinary Google connection" do
    assert {:error, :transport_error} = Transport.request(request())
  end

  test "fixed host/path/method allowlist and request byte limits" do
    for overrides <- [
          %{host: "evil.invalid"},
          %{path: "/unexpected"},
          %{method: "DELETE"},
          %{host: "gmail.googleapis.com", path: "/gmail/v1/users/me/threads/../../messages"},
          %{host: "gmail.googleapis.com", path: "/gmail/v1/users/me/labels/UNREAD"},
          %{host: "gmail.googleapis.com", path: "/gmail/v1/users/me/labels/INBOX?x=1"},
          %{
            host: "gmail.googleapis.com",
            method: "POST",
            path: "/gmail/v1/users/me/labels/INBOX"
          },
          %{host: "oauth2.googleapis.com", method: "POST", path: "/token?secret=x"},
          %{timeout_ms: 0},
          %{body: String.duplicate("x", 64 * 1024 + 1)},
          %{headers: [{"authorization", "fake\r\nInjected: bad"}]},
          %{headers: [{"huge", String.duplicate("x", 16 * 1024)}]}
        ] do
      assert {:error, :invalid_request} = Transport.validate(request(overrides))
    end

    assert :ok =
             Transport.validate(
               request(%{
                 host: "gmail.googleapis.com",
                 path: "/gmail/v1/users/me/threads/abc?format=metadata"
               })
             )

    assert :ok =
             Transport.validate(
               request(%{
                 host: "gmail.googleapis.com",
                 path: "/gmail/v1/users/me/messages/msg_1/attachments/att.part+=_~"
               })
             )

    assert {:error, :invalid_request} =
             Transport.validate(
               request(%{
                 host: "gmail.googleapis.com",
                 path: "/gmail/v1/users/me/messages/msg_1/attachments/att.part+=_~?alt=media"
               })
             )
  end

  test "only the fixed INBOX label read is additionally allowed" do
    assert :ok =
             Transport.validate(
               request(%{host: "gmail.googleapis.com", path: "/gmail/v1/users/me/labels/INBOX"})
             )
  end

  test "Calendar allows only bounded GETs to the fixed host and list/events paths" do
    for path <- [
          "/calendar/v3/users/me/calendarList?maxResults=100",
          "/calendar/v3/calendars/primary/events?singleEvents=true",
          "/calendar/v3/calendars/fake%40example.invalid/events?maxResults=100",
          "/calendar/v3/calendars/team%2Bspecial%2F%40group/events"
        ] do
      assert :ok = Transport.validate(request(%{host: "www.googleapis.com", path: path}))
    end

    for overrides <- [
          %{host: "calendar.google.com", path: "/calendar/v3/users/me/calendarList"},
          %{host: "www.googleapis.com.evil.invalid", path: "/calendar/v3/users/me/calendarList"},
          %{
            host: "www.googleapis.com",
            path: "/calendar/v3/users/me/calendarList",
            method: "POST"
          },
          %{host: "www.googleapis.com", path: "/calendar/v3/calendars/primary/events/evt1"},
          %{host: "www.googleapis.com", path: "/calendar/v3/calendars/../events"},
          %{host: "www.googleapis.com", path: "/calendar/v3/calendars/./events"},
          %{host: "www.googleapis.com", path: "/calendar/v3/calendars/primary/acl"},
          %{host: "www.googleapis.com", path: "/calendar/v3/calendars/a/b/events"},
          %{host: "www.googleapis.com", path: "/calendar/v3/calendars/bad%ZZ/events"},
          %{host: "www.googleapis.com", path: "/calendar/v3/users/me/calendarList#fragment"},
          %{
            host: "www.googleapis.com",
            path: "/calendar/v3/users/me/calendarList?" <> String.duplicate("x", 24 * 1024)
          }
        ] do
      assert {:error, :invalid_request} = Transport.validate(request(overrides))
    end
  end

  test "passive private loopback seam exercises Mint without real provider access" do
    port =
      server(fn socket ->
        :gen_tcp.send(
          socket,
          "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}"
        )
      end)

    assert {:ok, %{status: 200, body: "{}", headers: headers}} =
             Transport.request_on_loopback(request(), port)

    assert {"content-type", "application/json"} in headers
  end

  test "redirect returned as data, not followed" do
    port =
      server(fn socket ->
        :gen_tcp.send(
          socket,
          "HTTP/1.1 302 Found\r\nLocation: https://evil.invalid/\r\nContent-Length: 0\r\n\r\n"
        )
      end)

    assert {:ok, %{status: 302, body: ""}} = Transport.request_on_loopback(request(), port)
  end

  test "streamed response body capped independently of Content-Length" do
    port =
      server(fn socket ->
        :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")
        chunk = String.duplicate("x", 64 * 1024)

        Enum.reduce_while(1..161, :ok, fn _, _ ->
          case :gen_tcp.send(socket, ["10000\r\n", chunk, "\r\n"]) do
            :ok -> {:cont, :ok}
            _ -> {:halt, :closed}
          end
        end)

        :gen_tcp.send(socket, "0\r\n\r\n")
      end)

    assert {:error, :response_too_large} =
             Transport.request_on_loopback(request(%{timeout_ms: 5_000}), port)
  end

  test "headers capped including multiple header lines" do
    port =
      server(fn socket ->
        headers =
          Enum.map(1..70, fn n ->
            ["X-", to_string(n), ": ", String.duplicate("x", 1024), "\r\n"]
          end)

        :gen_tcp.send(socket, ["HTTP/1.1 200 OK\r\n", headers, "Content-Length: 0\r\n\r\n"])
      end)

    assert {:error, _safe_atom} = Transport.request_on_loopback(request(), port)
  end

  test "deadline bounds server that never responds" do
    port = server(fn _ -> Process.sleep(100) end)
    assert {:error, reason} = Transport.request_on_loopback(request(%{timeout_ms: 10}), port)
    assert reason in [:timeout, :transport_error]
  end

  defp labels_request do
    %{
      method: "GET",
      host: "gmail.googleapis.com",
      path: "/gmail/v1/users/me/labels?fields=labels(id,name,type)",
      headers: [],
      body: "",
      response: :json,
      deadline: System.monotonic_time(:millisecond) + 5_000
    }
  end

  test "writer rejects ambiguous lengths, missing upload sessions and destructive verbs" do
    req = labels_request()
    assert :ok = Transport.writer_validate(req)

    for change <- [
          %{body: "unexpected"},
          %{headers: [{"content-length", "0"}, {"content-length", "1"}]},
          %{method: "PUT", path: "/upload/gmail/v1/users/me/drafts/D"},
          %{method: "DELETE", path: "/gmail/v1/users/me/drafts/D"},
          %{headers: [{"authorization", "fake\r\nInjected: value"}]}
        ] do
      assert {:error, :invalid_request} = Transport.writer_validate(Map.merge(req, change))
    end
  end

  test "writer reassembles tiny HTTP chunks in order and rejects truncated JSON responses" do
    body = Jason.encode!(%{labels: [%{id: "L", name: String.duplicate("ab", 2500)}]})

    assert {:ok, %{status: 200, body: ^body}} =
             Transport.writer_on_loopback(labels_request(), one_byte_chunks(body), fn -> :ok end)

    port =
      server(fn socket ->
        :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n{}")
      end)

    assert {:error, :transport_error} =
             Transport.writer_on_loopback(labels_request(), port, fn -> :ok end)
  end

  test "writer enforces its own one MiB limit even for chunked error responses" do
    chunk = :binary.copy("x", 65_536)

    for tail <- ["", "!"] do
      port =
        server(fn socket ->
          :gen_tcp.send(socket, [
            "HTTP/1.1 403 Forbidden\r\nTransfer-Encoding: chunked\r\n\r\n",
            List.duplicate(["10000\r\n", chunk, "\r\n"], 16),
            if(tail == "", do: [], else: ["1\r\n", tail, "\r\n"]),
            "0\r\n\r\n"
          ])
        end)

      result = Transport.writer_on_loopback(labels_request(), port, fn -> :ok end)

      if tail == "" do
        assert {:ok, %{status: 403, body: body}} = result
        assert body == :binary.copy(chunk, 16)
      else
        assert {:error, :response_too_large} = result
      end
    end
  end

  test "writer receives raw media incrementally and does not inherit read allowlist" do
    alias Monolith.Integrations.Google.MailUpload
    scan = MailUpload.raw_start(:raw_message, %{message_id: "M", thread_id: "T"}, fn _ -> :ok end)
    path = "/gmail/v1/users/me/messages/M?format=raw&fields=id,threadId,raw"

    req = %{
      method: "GET",
      path: path,
      host: "gmail.googleapis.com",
      headers: [],
      response: {:raw, scan},
      body: "",
      deadline: System.monotonic_time(:millisecond) + 2_000
    }

    refute Transport.validate(Map.put(req, :timeout_ms, 1_000)) == :ok
    assert {:error, :not_emitted} = Transport.writer_request(req)

    port =
      server(fn socket ->
        :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")

        for chunk <- [~s({"id":"M","r), ~s(aw":"), "YW", "Jj", ~s(","threadId":"T"})] do
          :gen_tcp.send(socket, [Integer.to_string(byte_size(chunk), 16), "\r\n", chunk, "\r\n"])
        end

        :gen_tcp.send(socket, "0\r\n\r\n")
      end)

    assert {:ok, %{body: %{segments: ["abc"], message_id: "M"}}} =
             Transport.writer_on_loopback(req, port, fn -> :ok end)

    compressed =
      server(fn socket ->
        :gen_tcp.send(
          socket,
          "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 0\r\n\r\n"
        )
      end)

    assert {:error, :invalid_response} =
             Transport.writer_on_loopback(req, compressed, fn -> :ok end)
  end

  test "writer gates each bounded media slice and closes before a disallowed emission" do
    parent = self()

    req = %{
      method: "PUT",
      host: "gmail.googleapis.com",
      path: "/upload/gmail/v1/users/me/drafts/send?upload_id=one",
      headers: [
        {"content-length", "65539"},
        {"content-range", "bytes 0-65538/65539"},
        {"content-type", "message/rfc822"}
      ],
      body: [:binary.copy("x", 65_536), "END"],
      response: :json,
      deadline: System.monotonic_time(:millisecond) + 2_000
    }

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, {_, port}} = :inet.sockname(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)

    spawn_link(fn ->
      for _ <- 1..2 do
        {:ok, socket} = :gen_tcp.accept(listener, 2_000)
        bytes = read_to_close(socket, [])
        send(parent, {:emitted, bytes})
      end
    end)

    assert {:error, :not_emitted} =
             Transport.writer_on_loopback(req, port, fn -> :ok end)

    assert_receive {:emitted, ""}, 2_000

    Process.put(:turns, 0)

    turn = fn ->
      i = Process.get(:turns) + 1
      Process.put(:turns, i)
      if i <= 3, do: :ok, else: {:error, :revoked}
    end

    assert {:error, :emission_stopped} =
             Transport.writer_on_loopback(req, port, turn, fn -> :ok end)

    assert_receive {:emitted, wire}, 2_000
    assert [headers, body] = :binary.split(wire, "\r\n\r\n")

    assert String.starts_with?(
             headers,
             "PUT /upload/gmail/v1/users/me/drafts/send?upload_id=one HTTP/1.1"
           )

    assert body == :binary.copy("x", 65_536)
  end

  test "typed raw-draft observation withholds bytes until the entire scoped document is valid" do
    old = Application.fetch_env!(:monolith, :gmail)
    Application.put_env(:monolith, :gmail, transport: ObserverLoopback)
    on_exit(fn -> Application.put_env(:monolith, :gmail, old) end)

    raw = ~s({"id":"D","message":{"id":"M","threadId":"T","raw":"YQ=="}})
    p = %{draft_id: "D", message_id: "M", thread_id: "T", reserve: fn _ -> :ok end}

    for {body, expected} <- [
          {raw, {:ok, %{draft_id: "D", message_id: "M", thread_id: "T", segments: ["a"]}}},
          {String.replace(raw, ~s("D"), ~s("other")), {:error, :conflict}},
          {String.replace(raw, ~s("T"), ~s("other")), {:error, :conflict}},
          {String.replace(raw, ~s("M"), ~s("other")), {:error, :conflict}},
          {String.trim_trailing(raw, "}"), {:error, :invalid_response}},
          {String.replace(raw, "YQ==", "YR=="), {:error, :invalid_response}},
          {String.replace(raw, "YQ==", "Y=Q="), {:error, :invalid_response}},
          {String.replace(raw, "YQ==", "Y"), {:error, :invalid_response}},
          {String.replace(raw, "YQ==", ""), {:error, :invalid_response}},
          {raw <> "{}", {:error, :invalid_response}},
          {String.replace(raw, ~s("id":"M"), ~s("id":"M","id":"M")), {:error, :invalid_response}},
          {String.replace(raw, ~s("id":"D"), ~s("id":"D","bad":"hidden")),
           {:error, :invalid_response}}
        ] do
      Process.put(:raw_port, one_byte_chunks(body))
      assert ^expected = MailWriter.observe("fake", :raw_draft, p)
    end
  end

  defp one_byte_chunks(body) do
    server(fn socket ->
      chunks = for <<byte <- body>>, do: ["1\r\n", <<byte>>, "\r\n"]

      :gen_tcp.send(socket, [
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
        chunks,
        "0\r\n\r\n"
      ])
    end)
  end

  defp read_to_close(socket, chunks) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, data} -> read_to_close(socket, [data | chunks])
      {:error, :closed} -> chunks |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp server(responder) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, {_, port}} = :inet.sockname(listener)

    pid =
      spawn(fn ->
        with {:ok, socket} <- :gen_tcp.accept(listener, 2_000) do
          try do
            :gen_tcp.recv(socket, 0, 2_000)
            responder.(socket)
          after
            :gen_tcp.close(socket)
            :gen_tcp.close(listener)
          end
        end
      end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      :gen_tcp.close(listener)
    end)

    port
  end
end
