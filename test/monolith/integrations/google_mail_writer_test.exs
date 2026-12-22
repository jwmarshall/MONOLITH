defmodule Monolith.Integrations.Google.MailWriterTest do
  use ExUnit.Case, async: false
  alias Monolith.Integrations.Google.{MailUpload, MailWriter}

  defmodule Wire do
    alias Monolith.Google.DispatchGate

    def writer_request(%{method: "GET"} = request, _), do: Process.get(:wire).(request)

    def writer_request(request, _) do
      mutation = Process.get(:transcript_mutation, &DispatchGate.before_mutation/0)

      if mutation.() == :ok, do: Process.get(:wire).(request), else: {:error, :not_emitted}
    end
  end

  setup do
    old = Application.fetch_env(:monolith, :gmail)
    Application.put_env(:monolith, :gmail, transport: Wire)
    Process.put(:transcript_mutation, fn -> :ok end)

    on_exit(fn ->
      case old do
        {:ok, value} -> Application.put_env(:monolith, :gmail, value)
        :error -> Application.delete_env(:monolith, :gmail)
      end
    end)
  end

  @root "/resumable/upload/gmail/v1/users/me/drafts"
  @host "https://gmail.googleapis.com"
  @part 4_194_304
  defp seal(n) do
    slice = :binary.copy("z", 65_536)
    tail = rem(n, 65_536)

    segments =
      List.duplicate(slice, div(n, 65_536)) ++
        if(tail > 0, do: [binary_part(slice, 0, tail)], else: [])

    %{segments: segments, byte_length: n, sha256: :crypto.hash(:sha256, segments)}
  end

  defp ok(code, body \\ "", headers \\ []),
    do: {:ok, %{status: code, body: body, headers: headers}}

  defp initiated(base), do: ok(200, "", [{"location", @host <> base <> "?upload_id=U"}])
  defp h(req, name), do: MailUpload.values(req.headers, name) |> List.first()
  defp final(:send_draft), do: Jason.encode!(%{id: "sent", threadId: "T"})
  defp final(_), do: Jason.encode!(%{id: "D", message: %{id: "new", threadId: "T"}})
  defp revision, do: ok(200, Jason.encode!(%{id: "D", message: %{id: "old", threadId: "T"}}))

  test "discovery method, scoped metadata, authority headers, exact single media PUT and revision reads" do
    for {op, method, path, thread} <- [
          {:create_draft, "POST", @root, "T"},
          {:update_draft, "PUT", @root <> "/D", "T"},
          {:send_draft, "POST", @root <> "/send", nil}
        ] do
      Process.put(:events, [])

      Process.put(:wire, fn req ->
        event =
          cond do
            req.method == "GET" -> :read
            req.path == path <> "?uploadType=resumable" -> :open
            req.path == path <> "?upload_id=U" -> :media
          end

        Process.put(:events, [event | Process.get(:events)])
        assert h(req, "authorization") == "Bearer synthetic"

        case event do
          :read ->
            assert req.path ==
                     "/gmail/v1/users/me/drafts/D?format=minimal&fields=id,message(id,threadId)"

            revision()

          :open ->
            assert req.method == method
            assert h(req, "x-upload-content-length") == "125"
            assert h(req, "content-length") == to_string(byte_size(req.body))
            assert h(req, "x-upload-content-type") == "message/rfc822"
            assert h(req, "content-type") == "application/json; charset=UTF-8"
            meta = if thread, do: %{"threadId" => thread}, else: %{}

            doc =
              if op == :create_draft,
                do: %{"message" => meta},
                else: %{"id" => "D", "message" => meta}

            assert Jason.decode!(req.body) == doc
            initiated(path)

          :media ->
            assert req.method == "PUT"
            assert h(req, "content-range") == "bytes 0-124/125"
            assert h(req, "content-length") == "125"
            assert h(req, "content-type") == "message/rfc822"
            assert IO.iodata_to_binary(req.body) == :binary.copy("z", 125)
            ok(201, final(op))
        end
      end)

      p = %{thread_id: thread, seal: seal(125)}
      p = if op == :create_draft, do: p, else: Map.merge(p, %{draft_id: "D", message_id: "old"})
      assert {:ok, result} = MailWriter.effect("synthetic", op, p)
      assert result.thread_id == "T"

      assert Enum.reverse(Process.get(:events)) ==
               if(op == :create_draft, do: [:open, :media], else: [:read, :open, :read, :media])
    end
  end

  test "only one exact method Location is accepted" do
    init = @root <> "/D"
    valid = @host <> init <> "?upload_id=X-Y_0"
    assert {:ok, _} = MailUpload.session_path(valid, init)

    assert {:ok, _} =
             MailUpload.session_path(
               String.replace(valid, "/resumable/upload", "/upload") <> "&uploadType=resumable",
               init
             )

    for invalid <- [
          String.replace(valid, "https:", "http:"),
          String.replace(valid, ".com", ".com.evil"),
          String.replace(valid, ".com", ".com:444"),
          String.replace(valid, "gmail.", "user@gmail."),
          String.replace(valid, "/D?", "/D%2f..?"),
          String.replace(valid, "/D?", "/X?"),
          String.replace(valid, "/D?", "/../D?"),
          valid <> "#frag",
          valid <> "&upload_id=Y",
          valid <> "&extra=Y",
          valid <> "&uploadType=media",
          valid <> "\n",
          valid <> :binary.copy("x", 4096),
          @host <> init <> "?upload_id=",
          @host <> init <> "?upload_id=%41"
        ] do
      assert {:error, :invalid_session} = MailUpload.session_path(invalid, init)
    end
  end

  test "35 MiB is nine bounded media PUTs; one octet over never opens a session" do
    n = 36_700_160
    Process.put(:puts, 0)

    Process.put(:wire, fn req ->
      case h(req, "content-range") do
        nil ->
          initiated(@root)

        range ->
          i = Process.get(:puts)
          Process.put(:puts, i + 1)
          size = min(@part, n - i * @part)
          assert range == "bytes #{i * @part}-#{i * @part + size - 1}/#{n}"
          assert IO.iodata_length(req.body) == size
          assert Enum.all?(req.body, &(byte_size(&1) <= 65_536))

          if i == 8,
            do: ok(200, final(:create_draft)),
            else: ok(308, "", [{"range", "bytes=0-#{(i + 1) * @part - 1}"}])
      end
    end)

    assert {:ok, _} = MailWriter.effect("synthetic", :create_draft, %{seal: seal(n)})
    assert Process.get(:puts) == 9
    Process.put(:wire, fn _ -> flunk("must not initiate") end)

    assert {:error, :too_large} =
             MailWriter.effect("synthetic", :create_draft, %{seal: %{byte_length: n + 1}})
  end

  defp transcript(results, opts \\ []) do
    Process.put(:script, results)
    Process.put(:ranges, [])
    n = opts[:n] || 10
    op = opts[:op] || :create_draft

    p =
      if op == :create_draft,
        do: %{seal: seal(n)},
        else: %{seal: seal(n), draft_id: "D", message_id: "old", thread_id: "T"}

    wire = fn _, _, headers, body, _, _ ->
      range = MailUpload.values(headers, "content-range") |> List.first()
      if range, do: Process.put(:ranges, [{range, IO.iodata_length(body)} | Process.get(:ranges)])
      [response | rest] = Process.get(:script)
      Process.put(:script, rest)
      response
    end

    revision =
      opts[:revision] || fn _, _ -> {:ok, %{draft_id: "D", message_id: "old", thread_id: "T"}} end

    result = MailUpload.upload(op, p, wire, revision, fn _ -> :ok end)
    assert Process.get(:script) == []
    {result, Enum.reverse(Process.get(:ranges))}
  end

  test "nonaligned intermediate status acknowledgement resumes from confirmed prefix only" do
    n = @part + 17

    {result, ranges} =
      transcript(
        [
          initiated(@root),
          ok(503),
          ok(308, "", [{"range", "0-100"}]),
          ok(200, final(:create_draft))
        ],
        n: n
      )

    assert {:ok, _} = result

    assert ranges == [
             {"bytes 0-#{@part - 1}/#{n}", @part},
             {"bytes */#{n}", 0},
             {"bytes 101-#{n - 1}/#{n}", n - 101}
           ]
  end

  test "terminal loss may be observed, never replayed" do
    init = initiated(@root <> "/send")
    loss = {:error, :timeout}

    for last <- [
          ok(308),
          ok(404),
          ok(410),
          ok(200, "{}"),
          ok(200, ~s({"id":"m","id":"n","threadId":"T"})),
          ok(200, final(:create_draft))
        ] do
      assert {:unknown, [{"bytes 0-9/10", 10}, {"bytes */10", 0}]} =
               transcript([init, loss, last], op: :send_draft)
    end

    assert {{:ok, %{message_id: "sent"}}, [_, {"bytes */10", 0}]} =
             transcript([init, loss, ok(201, final(:send_draft))], op: :send_draft)

    assert {:unknown, [_, {"bytes */10", 0}, {"bytes */10", 0}]} =
             transcript([init, loss, ok(503), loss], op: :send_draft)

    assert {:unknown, [{_, 10}]} =
             transcript([init, ok(308, "", [{"range", "bytes=0-5"}])], op: :send_draft)

    assert {:unknown, [{_, 10}]} =
             transcript([init, {:error, :emission_stopped}], op: :send_draft)

    assert {{:error, :not_emitted}, [{_, 10}]} =
             transcript([init, {:error, :not_emitted}], op: :send_draft)
  end

  test "stale, missing or failed final draft revision prevents even a single effective byte" do
    for op <- [:send_draft, :update_draft],
        n <- [10, @part + 1],
        bad <- [
          {:ok, %{draft_id: "D", message_id: "other", thread_id: "T"}},
          {:error, :not_found},
          {:error, :timeout}
        ] do
      Process.put(:checks, 0)

      revisions = fn _, _ ->
        Process.put(:checks, Process.get(:checks) + 1)

        if Process.get(:checks) == 1,
          do: {:ok, %{draft_id: "D", message_id: "old", thread_id: "T"}},
          else: bad
      end

      init = initiated(@root <> if(op == :send_draft, do: "/send", else: "/D"))

      script =
        [init] ++ if(n == 10, do: [], else: [ok(308, "", [{"range", "bytes=0-#{@part - 1}"}])])

      assert {{:error, _}, ranges} = transcript(script, op: op, n: n, revision: revisions)
      assert length(ranges) == if(n == 10, do: 0, else: 1)
      assert Process.get(:checks) == 2
    end
  end

  test "reject invalid progress without rounding or unbounded continuation" do
    for hs <- [
          [{"range", "bytes=1-30"}],
          [{"range", "bytes=0-#{@part}"}],
          [{"range", "bytes=0-10,20-30"}],
          [{"range", "bytes=0-1"}, {"range", "bytes=0-1"}],
          [{"range", "0-4"}]
        ] do
      assert {{:error, :invalid_progress}, [_]} =
               transcript([initiated(@root), ok(308, "", hs)], n: @part + 1)
    end

    assert {{:error, :invalid_progress}, [_, _, _]} =
             transcript([initiated(@root), ok(308), ok(308), ok(308)], n: @part + 1)
  end

  test "slow progress cannot keep an upload alive indefinitely or confirm an incomplete draft" do
    n = @part + 12
    acks = for i <- 0..11, do: ok(308, "", [{"range", "bytes=0-#{i}"}])

    assert {{:error, :upload_interrupted}, ranges} = transcript([initiated(@root) | acks], n: n)
    assert ranges == for(i <- 0..11, do: {"bytes #{i}-#{i + @part - 1}/#{n}", @part})

    assert {{:error, :upload_interrupted}, [{_, @part}]} =
             transcript([initiated(@root), ok(200, final(:create_draft))], n: n)
  end

  test "missing revision identity or incomplete seal cannot start a draft send" do
    wire = fn _, _, _, _, _, _ -> flunk("unexpected upload") end
    revision = fn _, _ -> flunk("unexpected revision read") end
    params = %{seal: seal(10), draft_id: "D"}

    assert {:error, :invalid_target} = MailUpload.upload(:send_draft, params, wire, revision)

    assert {:error, :invalid_seal} =
             MailUpload.upload(:send_draft, %{params | seal: seal(0)}, wire, revision)
  end

  test "provider JSON budgets distinguish quoted delimiters from structure and reject duplicate IDs" do
    name = String.duplicate("[", 16_384)
    json = Jason.encode!(%{labels: [%{name: name}]})
    assert {:ok, %{"labels" => [%{"name" => ^name}]}} = MailUpload.json(" \n" <> json)

    for body <- [
          ~S({"labels":[{"id":"safe","\u0069d":"other"}]}),
          Jason.encode!(%{name: name <> "]"}),
          ~s({"n":#{String.duplicate("9", 33)}}),
          ~s({"a":#{String.duplicate("[", 16)}0#{String.duplicate("]", 16)}}),
          json <> :binary.copy(" ", 1_048_577 - byte_size(json))
        ] do
      assert {:error, :invalid_response} = MailUpload.json(body)
    end
  end

  test "raw JSON framing budget includes whitespace across feeds but not encoded media" do
    state = MailUpload.raw_start(:raw_message, %{}, fn _ -> :ok end)
    raw = :binary.copy("a", 16_384)
    json = Jason.encode!(%{id: "M", threadId: "T", raw: Base.url_encode64(raw)})
    padding = :binary.copy(" ", 8192)

    assert {:ok, padded} = MailUpload.raw_feed(state, padding)
    assert {:ok, complete} = MailUpload.raw_feed(padded, json)
    assert {:ok, %{segments: [^raw]}} = MailUpload.raw_finish(complete)
    assert {:error, :invalid_response} = MailUpload.raw_feed(padded, padding <> json)
  end

  test "raw envelopes accept arbitrary split points and never expose wrong or partial IDs" do
    raw = "Subject: UTF-8 é\r\n\r\nQP=\r\nline\r\n--boundary--\r\n"

    for kind <- [:raw_message, :raw_draft], pad? <- [false, true] do
      msg = %{id: "M", threadId: "T", raw: Base.url_encode64(raw, padding: pad?)}
      json = Jason.encode!(if(kind == :raw_message, do: msg, else: %{id: "D", message: msg}))

      for split <- 0..byte_size(json) do
        <<a::binary-size(^split), b::binary>> = json
        state = MailUpload.raw_start(kind, %{message_id: "M", thread_id: "T"}, fn _ -> :ok end)
        assert {:ok, s} = MailUpload.raw_feed(state, a)
        assert {:ok, s} = MailUpload.raw_feed(s, b)
        assert {:ok, %{segments: parts}} = MailUpload.raw_finish(s)
        assert IO.iodata_to_binary(parts) == raw
      end
    end

    state =
      MailUpload.raw_start(:raw_message, %{message_id: "M", thread_id: "T"}, fn _ -> :ok end)

    for json <- [
          ~s({"raw":"Zg","raw":"Zw","id":"M","threadId":"T"}),
          ~s({"raw":"_+","id":"M","threadId":"T"}),
          ~s({"raw":"Zg===","id":"M","threadId":"T"}),
          ~s({"raw":"Zg","id":"Wrong","threadId":"T"}),
          ~s({"raw":"Zg","id":"M"}),
          ~s({"raw":"Zg","id":"M","threadId":"T"}AB)
        ] do
      result = with {:ok, s} <- MailUpload.raw_feed(state, json), do: MailUpload.raw_finish(s)
      assert {:error, _} = result
    end
  end

  test "raw reservation refusal stops decoding; large raw source is not the reader body projection" do
    bytes = :binary.copy("q", 6 * 1024 * 1024 + 7)
    src = Base.url_encode64(bytes, padding: false)

    state =
      MailUpload.raw_start(:raw_message, %{}, fn n ->
        send(self(), {:charged, n})
        :ok
      end)

    assert {:ok, s} = MailUpload.raw_feed(state, ~s({"raw":"))
    assert {:ok, s} = MailUpload.raw_feed(s, src)
    assert {:ok, s} = MailUpload.raw_feed(s, ~s(","threadId":"T","id":"M"}))
    assert {:ok, %{segments: segments}} = MailUpload.raw_finish(s)
    assert :crypto.hash(:sha256, segments) == :crypto.hash(:sha256, bytes)

    for part <- segments do
      assert_receive {:charged, n}
      assert n == byte_size(part) and n <= 65_536
    end

    state = MailUpload.raw_start(:raw_message, %{}, fn _ -> {:error, :editor_busy} end)
    assert {:error, :editor_busy} = MailUpload.raw_feed(state, ~s({"raw":"YQ"}))
  end

  test "filing uses exact target, explicit desired state and never deletes permanently" do
    for {op, params, path, doc} <- [
          {:star, %{message_id: "older", desired: false}, "messages/older/modify",
           %{"removeLabelIds" => ["STARRED"]}},
          {:important, %{thread_id: "t", desired: true}, "threads/t/modify",
           %{"addLabelIds" => ["IMPORTANT"]}},
          {:spam, %{thread_id: "t", desired: true}, "threads/t/modify",
           %{"addLabelIds" => ["SPAM"]}},
          {:trash, %{thread_id: "t"}, "threads/t/trash", %{}}
        ] do
      Process.put(:wire, fn req ->
        assert req.method == "POST"
        assert req.path == "/gmail/v1/users/me/" <> path <> "?fields=id"
        assert Jason.decode!(req.body) == doc
        ok(200, Jason.encode!(%{id: params[:thread_id] || params[:message_id]}))
      end)

      assert {:ok, %{}} = MailWriter.effect("fake", op, params)
    end

    Process.put(:wire, fn _ -> {:error, :timeout} end)
    assert :unknown = MailWriter.effect("fake", :trash, %{thread_id: "T"})
  end

  test "user-label observation, create and target application are distinct" do
    list = [
      %{type: "system", id: "INBOX"},
      %{type: "user", id: "L1", name: "Work"},
      %{type: "user", id: "L2", name: "work"}
    ]

    Process.put(:wire, fn req ->
      cond do
        req.method == "GET" ->
          ok(200, Jason.encode!(%{labels: list}))

        req.path == "/gmail/v1/users/me/labels?fields=id,name,type" ->
          ok(200, Jason.encode!(Enum.at(list, 1)))

        true ->
          assert Jason.decode!(req.body) == %{"addLabelIds" => ["L1"]}
          ok(403)
      end
    end)

    assert {:ok, [%{id: "L1", name: "Work"}, %{id: "L2", name: "work"}]} =
             MailWriter.observe("fake", :labels, %{})

    assert {:ok, %{label_id: "L1"}} = MailWriter.effect("fake", :create_label, %{name: "Work"})

    assert {:error, :forbidden} =
             MailWriter.effect("fake", :apply_label, %{
               label_id: "L1",
               thread_id: "T",
               desired: true
             })

    assert {:error, :invalid_request} =
             MailWriter.effect("fake", :apply_label, %{
               label_id: "INBOX",
               thread_id: "T",
               desired: true
             })
  end

  test "an initiation response never confirms a mailbox effect" do
    location = {"location", @host <> @root <> "?upload_id=x"}

    for start <- [
          ok(201, final(:create_draft), [location]),
          ok(200),
          ok(200, "", [location, location]),
          ok(308, "", [location]),
          ok(302, "", [location]),
          {:error, :timeout}
        ] do
      assert {{:error, _}, []} = transcript([start])
    end
  end

  test "only stable expected draft and contained ids confirm replacement" do
    for doc <- [
          %{id: "wrong", message: %{id: "new", threadId: "T"}},
          %{id: "D", message: %{id: "old", threadId: "T"}},
          %{id: "D", message: %{id: "new", threadId: "wrong"}},
          %{id: "D", message: %{id: [], threadId: "T"}},
          %{id: "D", message: %{id: "new", threadId: "T"}, error: "problem"}
        ] do
      init = initiated(@root <> "/D")
      assert {:unknown, [_]} = transcript([init, ok(200, Jason.encode!(doc))], op: :update_draft)
    end
  end

  test "send-as observation distinguishes pending aliases and rejects corrupt identity metadata" do
    valid = [
      %{sendAsEmail: "Primary@example.invalid", isPrimary: true},
      %{sendAsEmail: "alias@example.invalid", verificationStatus: "accepted", isDefault: true},
      %{sendAsEmail: "later@example.invalid", verificationStatus: "pending"}
    ]

    Process.put(:wire, fn req ->
      assert req.method == "GET" and
               String.starts_with?(req.path, "/gmail/v1/users/me/settings/sendAs?")

      ok(200, Jason.encode!(%{sendAs: valid}))
    end)

    assert {:ok,
            [
              %{primary: true, accepted: true},
              %{default: true, accepted: true},
              %{accepted: false}
            ]} =
             MailWriter.observe("fake", :send_as, %{})

    for malformed <- [
          valid ++ [hd(valid)],
          [%{sendAsEmail: "a@example.invalid", isPrimary: "true"}],
          [%{sendAsEmail: "a@example.invalid\nBcc: hidden", isPrimary: true}]
        ] do
      Process.put(:wire, fn _ -> ok(200, Jason.encode!(%{sendAs: malformed})) end)
      assert {:error, :invalid_response} = MailWriter.observe("fake", :send_as, %{})
    end
  end

  test "invalid credentials, targets, or a changed seal cannot reach the wire" do
    Process.put(:wire, fn req -> send(self(), {:unexpected_wire, req.method}) end)
    assert {:error, :unauthorized} = MailWriter.observe("", :send_as, %{})
    assert {:error, :unauthorized} = MailWriter.effect(nil, :trash, %{thread_id: "T"})

    assert {:error, :invalid_request} =
             MailWriter.observe("fake", :draft_revision, %{draft_id: "../D"})

    assert {:error, :invalid_request} =
             MailWriter.effect("fake", :create_label, %{name: "a\r\nb"})

    assert {:error, :invalid_request} =
             MailWriter.effect("fake", :create_draft, %{seal: seal(1), draft_id: "D"})

    original = seal(10)

    for changed <- [
          %{original | sha256: <<0::256>>},
          %{original | byte_length: 9},
          %{original | byte_length: 11},
          %{original | segments: [""]},
          %{original | segments: [:binary.copy("s", 65_537)]}
        ] do
      assert {:error, :preparation_failed} =
               MailWriter.effect("fake", :send_draft, %{seal: changed})
    end

    refute_received {:unexpected_wire, _}
  end

  test "malformed or ambiguous user labels prevent target modification" do
    label = %{"id" => "L1", "type" => "user", "name" => "Quarterly"}

    for data <- [
          ~s({"labels":[],"labels":[]}),
          Jason.encode!(%{labels: [label, Map.put(label, "name", "Duplicate")]}),
          Jason.encode!(%{labels: [Map.put(label, "id", "L/1")]}),
          Jason.encode!(%{labels: [Map.put(label, "name", "a\nb")]}),
          Jason.encode!(%{labels: [Map.delete(label, "type")]}),
          Jason.encode!(%{labels: "wrong"}),
          :binary.copy(" ", 1_048_577)
        ] do
      Process.put(:wire, fn req ->
        send(self(), {:label_lookup, req.method})
        ok(200, data)
      end)

      assert {:error, :invalid_response} =
               MailWriter.effect("fake", :apply_label, %{
                 thread_id: "T",
                 label_id: "L1",
                 desired: true
               })

      assert_received {:label_lookup, "GET"}
      refute_received {:label_lookup, _}
    end
  end

  test "final draft comparison is authoritative and its result contains no provider content" do
    marker = "private-synthetic-body-marker"
    p = %{draft_id: "D", message_id: "old", thread_id: "T", seal: seal(12)}

    for {last, expected} <- [
          {ok(200, Jason.encode!(%{id: "D", message: %{id: "replaced", threadId: "T"}})),
           :conflict},
          {ok(403, marker), :forbidden},
          {ok(429, marker), :rate_limited},
          {ok(200, Jason.encode!(%{id: "different", message: %{id: "old", threadId: "T"}})),
           :invalid_response}
        ] do
      Process.put(:script, [revision(), initiated(@root <> "/send"), last])

      Process.put(:wire, fn req ->
        send(self(), {:request_method, req.method})
        [reply | rest] = Process.get(:script)
        Process.put(:script, rest)
        reply
      end)

      {result, log} =
        ExUnit.CaptureLog.with_log(fn ->
          MailWriter.effect("synthetic-secret", :send_draft, p)
        end)

      assert {:error, ^expected} = result
      refute log =~ marker
      refute log =~ "synthetic-secret"
      refute log =~ "upload_id="
      assert_received {:request_method, "GET"}
      assert_received {:request_method, "POST"}
      assert_received {:request_method, "GET"}
      refute_received {:request_method, _}
    end
  end

  test "filing distinguishes local claim refusal, provider refusal and lost acknowledgement" do
    p = %{name: "Private synthetic label"}
    Process.put(:transcript_mutation, fn -> {:error, :revoked} end)
    Process.put(:wire, fn _ -> send(self(), :attempt) end)
    assert {:error, :not_attempted} = MailWriter.effect("fake", :create_label, p)
    refute_received :attempt

    Process.put(:transcript_mutation, fn -> :ok end)

    for {reply, expected} <- [
          {ok(401, "private provider body"), {:error, :unauthorized}},
          {ok(403, "insufficientPermissions"), {:error, :forbidden}},
          {ok(429, "private reason"), {:error, :rate_limited}},
          {ok(502, "private reason"), :unknown},
          {ok(201, Jason.encode!(%{id: "L", type: "system", name: p.name})), :unknown},
          {ok(201, Jason.encode!(%{id: "L", type: "user", name: "Different"})), :unknown},
          {ok(201, Jason.encode!(%{id: "../L", type: "user", name: p.name})), :unknown},
          {{:error, :emission_stopped}, :unknown},
          {{:error, {:private_error, "synthetic-secret"}}, :unknown}
        ] do
      Process.put(:wire, fn _ ->
        send(self(), :attempt)
        reply
      end)

      assert ^expected = MailWriter.effect("synthetic-secret", :create_label, p)
      assert_received :attempt
      refute_received :attempt
    end
  end

  test "terminal transfer reports only a provable refusal and never resends ambiguous final media" do
    for {last, expected} <- [
          {ok(400), {:error, :provider_error}},
          {ok(401), {:error, :unauthorized}},
          {ok(403), {:error, :forbidden}},
          {ok(413), {:error, :too_large}},
          {ok(429), {:error, :rate_limited}},
          {{:error, :not_emitted}, {:error, :not_attempted}},
          {{:error, :emission_stopped}, :unknown},
          {ok(308, "", [{"range", "bytes=0-4"}]), :unknown},
          {ok(200, ~s({"id":"D","message":{"id":"bad/id","threadId":"T"}})), :unknown}
        ] do
      Process.put(:wire, fn req ->
        range = h(req, "content-range")
        send(self(), {:transfer, req.method, range})
        if is_nil(range), do: initiated(@root), else: last
      end)

      assert ^expected = MailWriter.effect("fake", :create_draft, %{seal: seal(10)})
      assert_received {:transfer, "POST", nil}
      assert_received {:transfer, "PUT", "bytes 0-9/10"}
      refute_received {:transfer, _, _}
    end
  end

  test "decoded-source limit refuses the last fragment before its reservation" do
    limit = 64 * 1024 * 1024
    Process.put(:reserved, 0)

    reserve = fn n ->
      Process.put(:reserved, Process.get(:reserved) + n)
      :ok
    end

    scanner = MailUpload.raw_start(:raw_message, %{}, reserve)
    assert {:ok, scanner} = MailUpload.raw_feed(scanner, ~s({"id":"M","threadId":"T","raw":"))
    frame = :binary.copy("A", 65_536)
    decoded_frame = 49_152
    count = div(limit, decoded_frame)
    tail_size = rem(limit, decoded_frame)

    scanner =
      Enum.reduce(1..count, scanner, fn _, state ->
        {:ok, next} = MailUpload.raw_feed(state, frame)
        next
      end)

    tail = Base.url_encode64(:binary.copy(<<0>>, tail_size + 1), padding: false)
    assert {:error, :source_too_large} = MailUpload.raw_feed(scanner, tail <> ~s("}))
    assert Process.get(:reserved) == count * decoded_frame
  end
end
