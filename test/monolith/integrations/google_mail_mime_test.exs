defmodule Monolith.Integrations.GoogleMailMimeTest do
  use ExUnit.Case, async: true
  alias Monolith.Integrations.Google.{MailBytes, MailEntity, MailHtml, MailMime}

  @owner "owner@example.test"
  @alias "alias@example.test"
  @alice "Alice@example.test"
  @ids [
    %{email: @owner, primary: true, default: true, accepted: true},
    %{email: @alias, primary: false, default: false, accepted: true},
    %{email: "pending@example.test", primary: false, default: false, accepted: false}
  ]
  defp options(kind),
    do: %{
      editor: "synthetic-editor",
      source_id: "selected-older",
      source_descriptor: %{message_id: "selected-older", position: 1, sender: @alice},
      thread_id: "thread-7",
      kind: kind,
      identities: @ids
    }

  defp text(s), do: %{"type" => "text", "text" => s}
  defp p(s, gap \\ 0), do: %{"type" => "p", "gap" => gap, "children" => [text(s)]}

  defp part(type, data, headers \\ []),
    do:
      "Content-Type: " <>
        type <> "\r\n" <> Enum.map_join(headers, &(&1 <> "\r\n")) <> "\r\n" <> data

  defp msg(part, extra \\ [], from \\ @owner) do
    Enum.map_join(
      [
        "From: " <> from,
        "Subject: =?UTF-8?Q?Chosen_=C3=A9?=",
        "Date: Tue, 10 Nov 2026 10:00:00 +0000",
        "Message-ID: <selected@source.test>" | extra
      ],
      &(&1 <> "\r\n")
    ) <> part
  end

  defp multipart(type, b, kids),
    do:
      part(
        "multipart/" <> type <> "; boundary=\"" <> b <> "\"",
        "PREAMBLE\r\n" <>
          Enum.map_join(kids, &("--" <> b <> "\r\n" <> &1 <> "\r\n")) <>
          "--" <> b <> "--\r\nEPILOGUE"
      )

  defp prepare(raw, k \\ :resume), do: MailMime.prepare([raw], options(k))

  defp bytes(base, m) do
    assert {:ok, seal} = MailMime.seal(base, m)
    assert MailMime.encoded_size(base, m) == {:ok, seal.byte_length}
    assert Enum.all?(seal.segments, &(byte_size(&1) <= 65_536))
    assert Enum.all?(seal.segments, &(:binary.referenced_byte_size(&1) <= 65_536))
    raw = IO.iodata_to_binary(seal.segments)
    assert byte_size(raw) == seal.byte_length
    assert :crypto.hash(:sha256, raw) == seal.sha256
    raw
  end

  defp parsed(raw), do: MailEntity.parse(MailBytes.new([raw]), :resume)
  defp decoded(n), do: IO.iodata_to_binary(MailEntity.decoded(n))

  defp remove_file(m, i),
    do: Map.update!(m, "files", &List.update_at(&1, i, fn f -> Map.put(f, "removed", true) end))

  test "reply and reply-all use selected message, accepted aliases and visible order only" do
    raw =
      msg(
        part("text/plain", "old"),
        [
          "Reply-To: \"Desk, Team\" <team@example.test>",
          "To: Friends: ALIAS@example.test, Bo@EXAMPLE.test;",
          "Cc: Cy@example.test, Bo@example.TEST",
          "Bcc: never@example.test",
          "References: <prior@source.test>"
        ],
        @alice
      )

    assert {:ok, reply} = prepare(raw, :reply)
    assert reply.model["from"] == @alias
    assert reply.model["to"] == ["team@example.test"]
    assert reply.model["cc"] == []
    assert {:ok, all} = prepare(raw, :reply_all)
    assert all.model["to"] == ["team@example.test", "Bo@EXAMPLE.test"]
    assert all.model["cc"] == ["Cy@example.test"]
    assert all.model["bcc"] == []
    sent = bytes(all, %{all.model | "bcc" => ["reviewed@example.test"]})
    assert sent =~ "In-Reply-To: <selected@source.test>"
    assert sent =~ "References: <prior@source.test>\r\n <selected@source.test>"
    assert sent =~ "Bcc: reviewed@example.test\r\n"
    refute sent =~ "never@example.test"
    assert all.thread_id == "thread-7"

    assert {:error, :invalid_address} =
             MailMime.validate(all, %{all.model | "to" => ["x@y.test\r\nBcc: z@evil.test"]})
  end

  test "reply to my sent message prefers visible To and decodes folded subject words" do
    raw =
      msg(part("text/plain", "sent"), ["To: #{@alias}, #{@alice}", "Cc: copy@example.test"])
      |> String.replace("=?UTF-8?Q?Chosen_=C3=A9?=", "=?UTF-8?B?Q2Fm?=\r\n =?UTF-8?B?w6k=?=")

    assert {:ok, base} = prepare(raw, :reply)
    assert base.model["to"] == [@alice]
    assert base.model["cc"] == []
    assert base.model["subject"] == "Café"

    for word <- ["=?UTF-8?B?!!!!?=", "=?US-ASCII?B?w6k=?=", "=?unknown?Q?name?="] do
      assert {:error, :edit_in_gmail} =
               prepare(String.replace(raw, "=?UTF-8?B?w6k=?=", word), :reply)
    end
  end

  test "ambiguous sender and recipient headers never select a draft identity" do
    body = part("text/plain", "draft")

    for to <- ["<unclosed@example.test", "a@b.test <c@d.test>", String.duplicate("a", 16_385)] do
      assert {:error, :invalid_address} = prepare(msg(body, ["To: " <> to]))
    end

    assert {:error, :edit_in_gmail} = prepare(msg(body, ["Sender: #{@owner}, #{@alias}"]))
    assert {:error, :edit_in_gmail} = prepare(msg(body, ["Sender: #{@owner}"], ""))

    opts = %{options(:resume) | identities: List.duplicate(hd(@ids), 257)}
    assert {:error, :identity_review} = MailMime.prepare([msg(body)], opts)
  end

  test "reply to my Cc-only group promotes only its visible non-self mailboxes in wire order" do
    raw =
      msg(
        part("text/plain", "sent earlier"),
        [
          ~S(Cc: "Field \"North\", team": "Bo \"B\", west" <Bo@Example.test>, ALIAS@example.test, "Cy; desk" <Cy@example.test>, Bo@EXAMPLE.TEST;),
          "Reply-To: audit@example.test",
          "Bcc: hidden@example.test"
        ],
        @alias
      )

    for kind <- [:reply, :reply_all] do
      assert {:ok, base} = prepare(raw, kind)
      assert base.model["to"] == ["Bo@Example.test", "Cy@example.test"]
      assert base.model["cc"] == [] and base.model["bcc"] == []
      sent = bytes(base, base.model)
      assert sent =~ "From: #{@alias}\r\nTo: Bo@Example.test,\r\n Cy@example.test\r\n"
      assert parsed(sent).headers["in-reply-to"] == "<selected@source.test>"
      refute sent =~ ~r/^(Cc|Bcc|Reply-To):/mi
      refute sent =~ "hidden@example.test"
      refute sent =~ "audit@example.test"
    end

    cyclic =
      msg(part("text/plain", "broken thread"), [
        "References: <selected@source.test> <other@source.test>"
      ])

    assert {:error, :missing_reply_headers} = prepare(cyclic, :reply)
  end

  test "an absent source sender is not inferred from the outgoing identity or a hidden recipient" do
    source =
      msg(part("text/plain", "Original words"), ["Bcc: hidden@example.test"])
      |> String.replace_prefix("From: #{@owner}\r\n", "")

    opts = options(:forward)
    opts = %{opts | source_descriptor: %{opts.source_descriptor | sender: nil}}
    assert {:error, :missing_reply_headers} = MailMime.prepare([source], %{opts | kind: :reply})
    assert {:ok, forward} = MailMime.prepare([source], opts)
    assert forward.model["source"] == "Message 1 · (unknown sender)"
    assert forward.model["from"] == @owner
    assert forward.model["to"] == [] and forward.model["bcc"] == []
    outgoing = parsed(bytes(forward, %{forward.model | "to" => ["new@example.test"]}))
    assert outgoing.headers["to"] == "new@example.test"
    assert outgoing.headers["from"] == @owner
    [plain, _] = outgoing.children
    quote = decoded(plain)
    assert quote =~ "Original words"
    refute quote =~ "From:"
    refute quote =~ "hidden@example.test"
  end

  test "resuming an externally edited linked reply preserves its verified sender, reviewed envelope and coherent parent chain" do
    parent = "<selected@source.test>"
    chain = "References: <ancestor@source.test>\r\n #{parent}"
    sender = ~S(Sender: "Ops \"desk\"" <ALIAS@example.TEST>)

    raw =
      msg(
        part("text/plain", "current text"),
        [
          sender,
          "To: new@example.test",
          "Bcc: current-copy@example.test",
          "In-Reply-To: #{parent}",
          chain
        ],
        @alias
      )
      |> String.replace("Message-ID: #{parent}", "Message-ID: <edited-draft@source.test>")

    opts = Map.put(options(:resume), :compose_kind, :reply_all)
    assert {:ok, base} = MailMime.prepare([raw], opts)
    assert base.model["from"] == @alias
    assert base.model["bcc"] == ["current-copy@example.test"]
    assert bytes(base, base.model) == raw

    updated = bytes(base, %{base.model | "bcc" => []})
    assert updated =~ sender <> "\r\n"
    assert updated =~ chain <> "\r\n"
    assert updated =~ "In-Reply-To: #{parent}\r\n"
    assert parsed(updated).headers["to"] == "new@example.test"
    refute updated =~ "current-copy@example.test"

    for {key, invalid, reason} <- [
          {sender, "Sender: other@example.test", :edit_in_gmail},
          {sender, "Resent-Bcc: hidden@example.test", :edit_in_gmail},
          {chain, "References: <different-parent@source.test>", :missing_reply_headers},
          {chain, "References: malformed #{parent}", :missing_reply_headers},
          {chain, "X-Removed: no references", :missing_reply_headers},
          {"Message-ID: <edited-draft@source.test>", "Message-ID: #{parent}",
           :missing_reply_headers},
          {"In-Reply-To: #{parent}", "X-Removed: no parent", :missing_reply_headers}
        ] do
      assert {:error, ^reason} = MailMime.prepare([String.replace(raw, key, invalid)], opts)
    end
  end

  test "a saved forward stays unthreaded and refuses added threading or resent authority" do
    opts = Map.put(options(:resume), :compose_kind, :forward)
    raw = msg(part("text/plain", "forward edited in Gmail"), ["To: reviewed@example.test"])
    assert {:ok, base} = MailMime.prepare([raw], opts)
    assert base.thread_id == nil
    assert bytes(base, base.model) == raw

    for header <- [
          "In-Reply-To: <foreign@source.test>",
          "References: <prior@source.test>",
          "Sender: new@example.test",
          "Resent-To: unreviewed@example.test"
        ] do
      altered =
        String.replace(
          raw,
          "To: reviewed@example.test",
          "To: reviewed@example.test\r\n" <> header
        )

      assert {:error, :edit_in_gmail} = MailMime.prepare([altered], opts)
    end
  end

  test "same-subject messages remain distinct and resume describes the original, not the draft" do
    raw = msg(part("text/plain", "source text"), [], @alice)
    opts = options(:reply)
    assert {:ok, older} = MailMime.prepare([raw], opts)
    assert older.model["source"] == "Message 1 · #{@alice}"

    other = %{message_id: "selected-later", position: 2, sender: @owner}
    later_opts = %{opts | source_id: other.message_id, source_descriptor: other}
    assert {:ok, later} = MailMime.prepare([msg(part("text/plain", "later"))], later_opts)
    assert later.model["subject"] == older.model["subject"]
    assert later.model["source"] == "Message 2 · #{@owner}"

    draft =
      msg(part("text/plain", "edited in Gmail"))
      |> String.replace("=?UTF-8?Q?Chosen_=C3=A9?=", "Changed elsewhere")

    resume_opts = Map.merge(opts, %{kind: :resume, observed_source_id: "current-draft-message"})
    assert {:ok, resumed} = MailMime.prepare([draft], resume_opts)
    assert resumed.model["subject"] == "Changed elsewhere"
    assert resumed.model["from"] == @owner
    assert resumed.model["source"] == older.model["source"]

    assert {:error, :invalid_envelope} =
             MailMime.validate(resumed, %{resumed.model | "source" => later.model["source"]})

    assert {:error, :edit_in_gmail} =
             MailMime.prepare([draft], Map.delete(resume_opts, :source_descriptor))

    assert {:error, :edit_in_gmail} =
             MailMime.prepare([draft], %{resume_opts | source_descriptor: other})
  end

  test "source context stays bounded, single-line and free of directional controls" do
    opts = options(:forward)
    sender = String.duplicate("é", 126) <> "\r\n\u202E" <> String.duplicate("é", 126)
    desc = %{opts.source_descriptor | sender: sender}

    assert {:ok, base} =
             MailMime.prepare([msg(part("text/plain", "source"))], %{
               opts
               | source_descriptor: desc
             })

    assert byte_size(base.model["source"]) <= 320
    assert String.valid?(base.model["source"])
    assert String.ends_with?(base.model["source"], "…")
    refute String.contains?(base.model["source"], ["\r", "\n", "\u202E"])
  end

  test "self-authored, pending aliases, missing headers and empty recipient" do
    raw =
      msg(
        part("text/plain", "body"),
        [
          "To: owner@example.test",
          "Cc: Alias@EXAMPLE.TEST, Bo@example.test",
          "Bcc: secret@example.test"
        ],
        @alias
      )

    assert {:ok, b} = prepare(raw, :reply_all)

    assert {b.model["from"], b.model["to"], b.model["cc"], b.model["bcc"]} ==
             {@alias, ["Bo@example.test"], [], []}

    assert {:ok, b} = prepare(msg(part("text/plain", "")), :reply)
    assert b.model["to"] == []

    assert {:error, :identity_review} =
             prepare(msg(part("text/plain", ""), [], "pending@example.test"))

    assert {:error, :missing_reply_headers} =
             prepare(String.replace(raw, "Message-ID:", "X-Ignored:"), :reply)
  end

  test "folds and quoted parameters, QP escapes, encoded words and split boundaries" do
    plain =
      part("text/plain; charset=utf-8", "H=C3=A9=\r\nllo", [
        "Content-Transfer-Encoding: quoted-printable"
      ])

    raw =
      msg(
        multipart("mixed", "a;b", [
          plain,
          part("application/octet-stream", "aA==", [
            "Content-Disposition: attachment;\r\n filename=\"two;parts.txt\"",
            "Content-Transfer-Encoding: base64"
          ])
        ])
      )
      |> String.replace("a;b", "a:b")

    segs = for <<b <- raw>>, do: <<b>>
    assert {:ok, b} = MailMime.prepare(segs, options(:resume))
    assert b.model["subject"] == "Chosen é"
    assert b.model["body"] == [p("Héllo")]
    assert [%{"name" => "two;parts.txt", "size" => 1}] = b.model["files"]
    assert bytes(b, b.model) == raw
  end

  test "editable neighboring blocks preserve inert HTML and matched plain spans exactly" do
    html = "<html><body><p>Hi</p><ul><li>A <code>x</code></li></ul><p>Bye</p></body></html>"

    raw =
      msg(
        multipart("alternative", "altern", [
          part("text/plain", "Hi\r\n\r\n- A x\r\n\r\nBye"),
          part("text/html", html)
        ])
      )

    assert {:ok, b} = prepare(raw)
    assert [first, %{"type" => "protected"} = anchor, last] = b.model["body"]
    assert {first, last} == {p("Hi"), p("Bye", 1)}
    edited = %{last | "children" => [%{"type" => "italic", "children" => [text("Later")]}]}
    result = bytes(b, %{b.model | "body" => [first, anchor, edited]}) |> parsed()
    assert [pl, ht] = result.children
    assert decoded(pl) == "Hi\r\n\r\n- A x\r\n\r\nLater"
    assert decoded(ht) == String.replace(html, "Bye", "<em>Later</em>")

    for body <- [
          [first, last],
          [first, anchor, anchor, last],
          [last, anchor, first],
          [first, %{anchor | "handle" => MailHtml.handle()}, last],
          [Map.put(last, "gap", 0), anchor, Map.put(first, "gap", 1)]
        ] do
      assert {:error, :invalid_anchor} = MailMime.validate(b, %{b.model | "body" => body})
    end
  end

  test "a formatted paste between two protected siblings round-trips through mixed alternatives" do
    # Odd entity spellings, capitalization and whitespace belong to the source, not our serializer.
    one = "<P>Keep <span><i>A&#X26;B</i></span></P>"
    two = "<blockquote><B>Quoted</B><BR />line</blockquote>"
    href = "https://docs.example.test/review"

    original =
      "<html>\r\n<body>#{one}<p>replace</p> \t#{two}<p><a href='#{href}'>#{href}</a></p></body>\r\n</html>"

    plain = "Keep A&B\n\nreplace\r\n\r\nQuoted\nline\r\n\r\n#{href}"

    file =
      part("application/octet-stream", "c2lnbmVk\r\nLWZpbGU=", [
        "Content-Disposition: attachment; filename=\"notes.bin\"",
        "Content-Transfer-Encoding: base64"
      ])

    raw =
      msg(
        multipart("mixed", "all", [
          multipart("alternative", "versions", [
            part("text/plain", Base.encode64(plain), ["Content-Transfer-Encoding: base64"]),
            part("text/html", original)
          ]),
          file
        ])
      )

    assert {:ok, base} = prepare(raw)
    assert [anchor1, middle, anchor2, last] = base.model["body"]
    assert Map.keys(anchor1) |> Enum.sort() == ["handle", "type"]
    assert Map.keys(anchor2) |> Enum.sort() == ["handle", "type"]
    assert anchor1["type"] == "protected" and anchor2["type"] == "protected"
    pasted = ~s(<img src="https://never.test/track">&)

    edited = %{
      middle
      | "children" => [
          %{
            "type" => "bold",
            "children" => [%{"type" => "italic", "children" => [text("Notes")]}]
          },
          %{"type" => "br"},
          text(pasted)
        ]
    }

    output = bytes(base, %{base.model | "body" => [anchor1, edited, anchor2, last]})
    assert output =~ file
    assert [alt, retained] = parsed(output).children
    assert decoded(retained) == "signed-file"
    assert [pl, html] = alt.children

    expected =
      "<p><strong><em>Notes</em></strong><br>&lt;img src=&quot;https://never.test/track&quot;&gt;&amp;</p>"

    assert decoded(html) == String.replace(original, "<p>replace</p>", expected)
    assert decoded(pl) == String.replace(plain, "replace", "Notes\r\n" <> pasted)

    assert {:ok, fresh} = prepare(output)
    assert [new1, ^edited, new2, ^last] = fresh.model["body"]
    refute new1 == anchor1 or new2 == anchor2

    assert {:error, :invalid_anchor} =
             MailMime.seal(fresh, %{fresh.model | "body" => [anchor1, edited, new2, last]})
  end

  test "independently authored alternatives preserve the complete wire body in recipient-only replacement" do
    raw =
      msg(
        multipart("alternative", "alt", [
          part("text/plain", "Don't regenerate this"),
          part("text/html", "<p>Different</p>")
        ])
      )

    assert {:ok, b} = prepare(raw)
    assert [%{"type" => "protected"}] = b.model["body"]
    output = bytes(b, %{b.model | "bcc" => ["copy@example.test"]})

    assert List.last(:binary.split(output, "\r\n\r\n")) ==
             List.last(:binary.split(raw, "\r\n\r\n"))

    assert {:error, :protected_body} =
             MailMime.validate(b, %{b.model | "body" => [p("replacement")]})
  end

  test "plain edits retain blank lines, boundary lookalikes and fixed formatting parameters" do
    body = "one\r\n\n--parts-extra\r\nlast"
    raw = msg(multipart("mixed", "parts", [part("text/plain; format=fixed", body)]))
    assert {:ok, base} = prepare(raw)
    br = %{"type" => "br"}
    children = [text("one"), br, br, text("--parts-extra"), br, text("last")]
    assert [%{"children" => ^children} = block] = base.model["body"]

    edited = %{block | "children" => children ++ [text("!")]}

    assert [plain] = parsed(bytes(base, %{base.model | "body" => [edited]})).children
    assert plain.params["format"] == "fixed"
    assert decoded(plain) == "one\r\n\r\n--parts-extra\r\nlast!"
  end

  test "HTML text split inside an entity retains the decoded character and original source bytes" do
    run = :binary.copy("x", 8192)
    first = msg(part("text/html", "<p>#{run}&am"))
    segments = [first, "p;#{run}", "#{run}</p>"]
    assert {:ok, base} = MailMime.prepare(segments, options(:resume))
    assert [%{"children" => leaves}] = base.model["body"]
    assert Enum.map_join(leaves, & &1["text"]) == run <> "&" <> run <> run
    assert bytes(base, base.model) == IO.iodata_to_binary(segments)
  end

  test "HTML-only forwards add a plain projection without exposing markup or hidden recipients" do
    html = "<ul>\n<li>A &amp; B</li>\n<li>two</li>\n</ul>"
    raw = msg(part("text/html", html), ["Bcc: hidden@example.test"], @alice)
    assert {:ok, base} = prepare(raw, :forward)
    [_, anchor] = base.model["body"]
    body = [p("before"), anchor, p("after", 1)]
    assert [plain, rich] = parsed(bytes(base, %{base.model | "body" => body})).children
    assert decoded(plain) =~ "- A & B\r\n- two\r\n\r\nafter"
    assert decoded(rich) =~ html <> "<p>after</p>"

    for node <- [plain, rich] do
      assert decoded(node) =~ "before"
      refute decoded(node) =~ "hidden@example.test"
    end
  end

  test "decoded draft bytes require a reservation before opening an editable body" do
    encoded = part("text/plain", "YWJj", ["Content-Transfer-Encoding: base64"])
    source = [msg(encoded)]
    opts = options(:resume)
    reserve = fn n -> if n <= 3, do: :ok, else: :full end
    assert {:ok, base} = MailMime.prepare(source, Map.put(opts, :reserve_source, reserve))
    assert base.model["body"] == [p("abc")]

    assert {:error, :editor_busy} =
             MailMime.prepare(source, Map.put(opts, :reserve_source, fn _ -> :full end))
  end

  test "no browser recovery of malformed or active content; links and entities are closed" do
    for h <- [
          "<ul><li>A</ul>",
          "<html><p>missing body</p></html>",
          "<p><!--comment--></p>",
          "<p>unescaped & text</p>",
          "<p><img src='cid:bad id'></p>",
          "<p><img src='cid:missing'></p>",
          "<p onclick=\"go()\">Hi</p>",
          "<script>evil</script>",
          "<p>&undefined;</p>",
          "<p><img src=\"https://bad.test/img\"></p>",
          "<p><a href=\"javascript:example\">A</a></p>",
          "<p><a href=\"https://x.test\"><a href=\"https://y.test\">nested</a></a></p>"
        ] do
      assert {:error, :edit_in_gmail} = prepare(msg(part("text/html", h)))
    end

    html = "<p>Hi &amp; <a href=\"https://local.test/path?a=1&amp;b=2\">link</a><br><b>OK</b></p>"
    assert {:ok, b} = prepare(msg(part("text/html", html)))

    assert [
             %{
               "children" => [
                 _,
                 %{"type" => "link", "href" => "https://local.test/path?a=1&b=2"},
                 %{"type" => "br"},
                 %{"type" => "bold"}
               ]
             }
           ] = b.model["body"]

    assert {:error, :invalid_body} =
             MailMime.validate(b, %{
               b.model
               | "body" => [
                   %{p("x") | "children" => [%{"type" => "raw_html", "text" => "<iframe>"}]}
                 ]
             })
  end

  test "unsafe siblings, malformed entities and truncation fail the whole draft and forward" do
    for tail <- [
          "<p><span style='color:red'>signature</span></p>",
          "<p><a href='https://example.test' HREF='data:text/plain,hidden'>open</a></p>",
          "<p><a href='&#x6a;avascript:alert(1)'>quoted</a></p>",
          "<p><a href='https://account@example.test/path'>opaque</a></p>",
          "<p><a href='//example.test'>relative</a></p>",
          "<p><a href=https://example.test>unquoted</a></p>",
          "<ul>stray list text<li>looks fine</li></ul>",
          "<p>&#xD800;</p>",
          "<p>&#+65;</p>",
          "<p>&#x+41;</p>",
          "<p><strong>unterminated",
          "<p title='unterminated",
          "</body></html><p>outside wrapper</p>"
        ] do
      html = "<html><body><p>Valid prefix</p>" <> tail <> "</body></html>"

      raw =
        msg(
          multipart("alternative", "both", [
            part("text/plain", "intact alternative"),
            part("text/html", html)
          ])
        )

      for kind <- [:resume, :forward],
          do:
            assert(
              {:error, :edit_in_gmail} == prepare(raw, kind),
              "accepted #{inspect(tail)} for #{kind}"
            )
    end
  end

  test "untrusted typed input cannot turn pasted markup, link attributes or illegal list items into active content" do
    assert {:ok, b} = prepare(msg(part("text/html", "<p>Editable</p>")))

    link = %{
      "type" => "link",
      "href" => "https://docs.example.test/",
      "children" => [text("docs")]
    }

    invalid_nodes = [
      {Map.put(link, "onclick", "private()"), :invalid_body},
      {%{link | "href" => "data:text/html,active"}, :unsafe_link},
      {%{link | "href" => "/relative"}, :unsafe_link},
      {%{link | "children" => [link]}, :invalid_body},
      {%{"type" => "li", "children" => [text("orphan")]}, :invalid_body},
      {Map.put(text("paste"), "html", "<b>trusted?</b>"), :invalid_body},
      {text(<<"broken", 255>>), :invalid_body}
    ]

    for {node, reason} <- invalid_nodes do
      model = %{b.model | "body" => [%{p("x") | "children" => [node]}]}
      assert {:error, ^reason} = MailMime.encoded_size(b, model)
      assert {:error, ^reason} = MailMime.seal(b, model)
    end
  end

  test "new formatting emits matching safe alternatives, not arbitrary client HTML" do
    assert {:ok, b} = prepare(msg(part("text/plain", "source"), [], @alice), :reply)

    link = %{
      "type" => "link",
      "href" => "https://example.test/?a=1&b=2",
      "children" => [text("docs")]
    }

    body = [
      %{
        "type" => "ol",
        "gap" => 0,
        "children" => [
          %{
            "type" => "li",
            "children" => [
              %{"type" => "bold", "children" => [text("A < B")]},
              %{"type" => "br"},
              link
            ]
          },
          %{"type" => "li", "children" => [text("second")]}
        ]
      }
    ]

    root = bytes(b, %{b.model | "body" => body}) |> parsed()
    assert [pl, html] = root.children

    assert String.replace(decoded(pl), "\r\n", "\n") ==
             "1. A < B\ndocs <https://example.test/?a=1&b=2>\n2. second"

    assert decoded(html) ==
             "<ol><li><strong>A &lt; B</strong><br><a href=\"https://example.test/?a=1&amp;b=2\">docs</a></li><li>second</li></ol>"
  end

  test "malformed transfers, duplicate header framing and truncated multiparts never open an editable model" do
    for data <- [
          part("text/plain", "a==b", ["Content-Transfer-Encoding: base64"]),
          part("text/plain", "x=Q", ["Content-Transfer-Encoding: quoted-printable"]),
          part("text/plain", "abc", ["From: another@example.test"]),
          part(
            "multipart/mixed; boundary=\"x\"",
            "--x\r\nContent-Type: text/plain\r\n\r\ntruncated"
          ),
          part("text/html", "<p><br///></p>"),
          part("text/plain; charset=unknown", "A"),
          part("text/plain; charset=utf-8", <<255>>, ["Content-Transfer-Encoding: 8bit"])
        ] do
      assert {:error, :edit_in_gmail} = prepare(msg(data))
    end
  end

  test "ambiguous MIME metadata, unsupported body structure and incomplete transfers fail closed" do
    plain = part("text/plain", "body")

    for data <- [
          part("text/plain", "body", ["Content-Disposition: unknown"]),
          part("text/plain; name*=utf-8''file", "body"),
          part("text/plain; name=one", "body", ["Content-Disposition: attachment; filename=two"]),
          part("text/plain", "body", ["Content-ID: missing-brackets"]),
          part("text/plain", "body", ["X-Broken: one\ntwo"]),
          part("text/plain", "body", ["header without colon"]),
          part("text/plain; charset=\"unterminated", "body"),
          part("text/plain; format=flowed", "body"),
          part("text/plain", "body\0"),
          part("text/plain", "YQ", ["Content-Transfer-Encoding: base64"]),
          part("text/plain", "tail=F", ["Content-Transfer-Encoding: quoted-printable"]),
          part("text/plain", "body", ["Content-Transfer-Encoding: binary"]),
          part("message/partial", "fragment"),
          part("application/pkcs7-mime", "signed"),
          part("application/octet-stream", "no text body"),
          multipart("digest", "unsupported", [plain]),
          multipart("mixed", "trailing ", [plain]),
          multipart("alternative", "dup", [plain, plain]),
          String.replace(
            multipart("related", "rel", [plain]),
            "related;",
            "related; start=\"<other>\";"
          )
        ] do
      assert {:error, :edit_in_gmail} = prepare(msg(data))
    end
  end

  test "invalid editor shapes cannot replace recipients, markup or the attachment inventory" do
    file = part("application/octet-stream", "data", ["Content-Disposition: attachment"])
    assert {:ok, base} = prepare(msg(multipart("mixed", "m", [part("text/plain", "body"), file])))
    [file] = base.model["files"]
    link = %{"type" => "link", "href" => nil, "children" => [text("link")]}

    for {key, value, reason} <- [
          {"to", List.duplicate(@alice, 257), :invalid_address},
          {"cc", [nil], :invalid_address},
          {"files", [], :invalid_part},
          {"files", [%{file | "removed" => "true"}], :invalid_part},
          {"body", "html", :invalid_body},
          {"body", [%{p("x") | "children" => [nil]}], :invalid_body},
          {"body", [%{p("x") | "children" => [link]}], :unsafe_link}
        ] do
      assert {:error, ^reason} = MailMime.seal(base, Map.put(base.model, key, value))
    end
  end

  test "unsafe forward attachments must be explicitly removed before sealing" do
    for file <- [
          part("application/pgp-signature", "signature"),
          part("application/octet-stream", "truncated", [
            "Content-Disposition: attachment",
            "Content-Transfer-Encoding: base64"
          ]),
          part("message/rfc822", msg(part("text/html", "<script>unsafe</script>")))
        ] do
      raw = msg(multipart("mixed", "outer", [part("text/plain", "original"), file]))
      assert {:error, :edit_in_gmail} = prepare(raw)
      assert {:ok, base} = prepare(raw, :forward)
      assert [%{"blocked" => true}] = base.model["files"]
      assert {:error, :remove_required} = MailMime.seal(base, base.model)
      assert [body] = parsed(bytes(base, remove_file(base.model, 0))).children
      assert [plain, _] = body.children
      assert decoded(plain) =~ "original"
    end
  end

  test "wrapped HTML and MIME count every level including the text leaf" do
    html = fn depth ->
      part(
        "text/html",
        "<html><body><p>" <>
          String.duplicate("<b>", depth) <>
          "x" <>
          String.duplicate("</b>", depth) <> "</p></body></html>"
      )
    end

    assert {:ok, base} = prepare(msg(html.(28)))
    [p] = base.model["body"]
    deeper = %{p | "children" => [%{"type" => "bold", "children" => p["children"]}]}
    assert {:error, :invalid_body} = MailMime.seal(base, %{base.model | "body" => [deeper]})
    assert {:error, :edit_in_gmail} = prepare(msg(html.(29)))

    nest = fn n ->
      Enum.reduce(1..n, part("text/plain", "x"), fn i, body ->
        multipart("mixed", "layer#{i}", [body])
      end)
    end

    assert {:ok, _} = prepare(msg(nest.(15)))
    assert {:error, :edit_in_gmail} = prepare(msg(nest.(16)))
  end

  test "an edit cannot exceed the node budget by hiding descendants in anchors and attached mail" do
    # Two wrappers, a paragraph + span around 32,757 breaks, another paragraph
    # and text leaf, plus the paragraph and text leaf of a separate attached message.
    intro =
      "<html><body><p><span>" <>
        String.duplicate("<br>", 32_757) <> "</span></p><p>hi</p></body></html>"

    letter =
      part("message/rfc822", msg(part("text/html", "<p>letter</p>")), [
        "Content-Disposition: attachment; filename=\"kept.eml\""
      ])

    raw = msg(multipart("mixed", "budget", [part("text/html", intro), letter]))
    assert {:ok, base} = prepare(raw)
    [anchor, editable] = base.model["body"]

    edit = fn n ->
      children = editable["children"] ++ List.duplicate(%{"type" => "br"}, n)
      %{base.model | "body" => [anchor, %{editable | "children" => children}]}
    end

    assert match?({:ok, _}, prepare(bytes(base, edit.(3))))
    assert {:error, :invalid_body} = MailMime.seal(base, edit.(4))
    without_attachment = bytes(base, remove_file(edit.(4), 0))
    assert {:ok, reopened} = prepare(without_attachment)
    assert reopened.model["files"] == []

    assert {:ok, forward} = prepare(raw, :forward)
    assert {:error, :invalid_body} = MailMime.seal(forward, forward.model)
  end

  test "saving the forward includes retained bytes larger than the independent reader download limit" do
    large = :binary.copy("synthetic-blob-", 400_000)
    assert byte_size(large) > 5 * 1024 * 1024

    source =
      msg(
        multipart("mixed", "big", [
          part("text/plain", "intro"),
          part("application/octet-stream", large, [
            "Content-Disposition: attachment; filename=\"big.bin\""
          ])
        ])
      )

    assert {:ok, b} = prepare(source, :forward)
    assert {:ok, seal} = MailMime.seal(b, b.model)
    assert seal.byte_length > byte_size(large)
    assert [%{size: n, sha256: digest}] = seal.manifest
    assert n == byte_size(large) and digest == :crypto.hash(:sha256, large)
    root = MailEntity.parse(MailBytes.new(seal.segments), :resume)
    assert :crypto.hash(:sha256, MailEntity.decoded(List.last(root.children))) == digest
  end

  test "CID dependencies block removal and duplicate IDs close the whole editor" do
    html = part("text/html", "<p>Look <img src=\"cid:unique@img\" alt=\"cat\"></p>")

    img =
      part("image/png", "picture", [
        "Content-ID: <unique@img>",
        "Content-Disposition: inline; filename=\"photo.png\""
      ])

    assert {:ok, b} = prepare(msg(multipart("related", "rel", [html, img])))
    assert {:error, :part_dependency} = MailMime.seal(b, remove_file(b.model, 0))
    assert {:error, :edit_in_gmail} = prepare(msg(multipart("related", "rel", [html, img, img])))
  end

  test "a logical attachment copied into both alternative branches cannot be half removed" do
    file =
      part("application/octet-stream", "shared", [
        "Content-Disposition: attachment; filename=a.bin"
      ])

    raw =
      msg(
        multipart("alternative", "outer", [
          multipart("mixed", "one", [part("text/plain", "Body"), file]),
          multipart("mixed", "two", [part("text/html", "<p>Body</p>"), file])
        ])
      )

    assert {:ok, base} = prepare(raw)
    assert {:error, :part_dependency} = MailMime.seal(base, remove_file(base.model, 0))
    refute bytes(base, base.model |> remove_file(0) |> remove_file(1)) =~ "shared"
  end

  test "forward scrubs recursively enclosed envelopes and prunes only a selected same-name file" do
    file = fn body ->
      part("text/plain", body, ["Content-Disposition: attachment; filename=\"same.txt\""])
    end

    inner =
      msg(
        multipart("mixed", "inner", [
          part("text/plain", "User prose: hidden@example.test"),
          file.("REMOVE-NESTED")
        ]),
        [
          "Bcc: hidden@example.test",
          "Delivered-To: trace@example.test",
          "Received: private-trace"
        ],
        @alice
      )

    attached =
      part("message/rfc822", Base.encode64(inner), [
        "Content-Disposition: attachment; filename=\"letter.eml\"",
        "Content-Transfer-Encoding: base64"
      ])

    raw =
      msg(
        multipart("mixed", "outer", [part("text/plain", "body"), file.("KEEP-SIBLING"), attached]),
        ["Bcc: other-private@example.test"],
        @alice
      )

    assert {:ok, b} = prepare(raw, :forward)
    assert b.thread_id == nil and b.model["to"] == [] and b.model["bcc"] == []
    assert Enum.map(b.model["files"], & &1["name"]) == ["same.txt", "letter.eml", "same.txt"]
    assert Enum.uniq_by(b.model["files"], & &1["handle"]) == b.model["files"]
    out = bytes(b, remove_file(b.model, 2))
    root = parsed(out)
    assert [_, kept, nested] = root.children
    assert decoded(kept) == "KEEP-SIBLING"
    clean = decoded(nested)
    assert clean =~ "User prose: hidden@example.test"

    for marker <- ["Bcc:", "Delivered-To:", "Received:", "REMOVE-NESTED"],
        do: refute(clean =~ marker)

    refute out =~ "other-private"
  end

  test "signed or malformed enclosed messages require removal, not silent partial forwards" do
    raw =
      msg(
        multipart("mixed", "x", [
          part("text/plain", "original"),
          part("message/rfc822", "not a message", [
            "Content-Disposition: attachment; filename=\"broken.eml\""
          ])
        ])
      )

    assert {:ok, b} = prepare(raw, :forward)
    assert [%{"blocked" => true, "name" => "broken.eml"}] = b.model["files"]
    assert {:error, :remove_required} = MailMime.seal(b, b.model)
    refute bytes(b, remove_file(b.model, 0)) =~ "broken.eml"
  end

  test "the RFC ceiling is exact, including headers; large UTF-8 text uses adjacent bounded leaves" do
    limit = 36_700_160
    prefix = msg(part("text/plain; charset=UTF-8", "", ["Content-Transfer-Encoding: 8bit"]))
    length = limit - byte_size(prefix)
    text = String.duplicate("x", 65_535) <> "é"
    count = div(length, byte_size(text))

    segments =
      [prefix | List.duplicate(text, count)] ++ [:binary.copy("y", rem(length, byte_size(text)))]

    assert {:ok, b} = MailMime.prepare(segments, options(:resume))
    assert [%{"children" => leaves}] = b.model["body"]
    assert length(leaves) > 500

    assert Enum.all?(
             leaves,
             &(&1["type"] == "text" and byte_size(&1["text"]) <= 65_536 and
                 String.valid?(&1["text"]))
           )

    assert {:ok, %{byte_length: ^limit, sha256: digest}} = MailMime.seal(b, b.model)
    assert digest == :crypto.hash(:sha256, segments)
    assert {:ok, oversize} = MailMime.prepare(segments ++ ["!"], options(:resume))

    assert {:error, {:too_large, 36_700_161, ^limit}} =
             MailMime.encoded_size(oversize, oversize.model)

    assert {:error, {:too_large, 36_700_161, ^limit}} = MailMime.seal(oversize, oversize.model)
  end
end
