defmodule Monolith.MailMediaTest do
  use ExUnit.Case, async: false

  alias Monolith.Integrations.Google.MailWriter
  alias Monolith.Mail.{DraftBuffer, EditorPages, WriteStore}

  @mib 1_048_576
  @raw "From: Desk <desk@example.test>\r\nTo: owner@example.test\r\nSubject: Synthetic review\r\nDate: Wed, 27 May 2026 10:00:00 +0000\r\nMessage-ID: <choice@example.test>\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nSelected older message."
  @draft_headers "From: owner@example.test\r\nTo: desk@example.test\r\nSubject: Synthetic review\r\nIn-Reply-To: <parent@example.test>\r\nReferences: <parent@example.test>\r\nMessage-ID: <draft@example.test>\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n"
  @ids [%{email: "owner@example.test", primary: true, default: true, accepted: true}]

  setup do
    unless Process.whereis(DraftBuffer), do: start_supervised!(DraftBuffer)
    prior = Application.fetch_env(:monolith, :mail_write_provider)
    Application.put_env(:monolith, :mail_write_provider, MailWriter)

    scope = %{
      binding: Ash.UUID.generate(),
      account_id: Ash.UUID.generate(),
      grant_version: 1,
      generation: 1,
      client_epoch: 1,
      session_digest: :crypto.strong_rand_bytes(32),
      original_thread_id: "T",
      membership_id: nil,
      workspace_id: nil
    }

    on_exit(fn ->
      DraftBuffer.retire_session(scope.session_digest)

      case prior do
        {:ok, adapter} -> Application.put_env(:monolith, :mail_write_provider, adapter)
        :error -> Application.delete_env(:monolith, :mail_write_provider)
      end
    end)

    %{scope: scope}
  end

  defp commit(overrides \\ %{}) do
    parent = self()

    fn event, data ->
      send(parent, {:event, event, data})

      case overrides[event] do
        nil -> committed(event, data)
        callback -> callback.(data)
      end
    end
  end

  defp committed(:open, d),
    do:
      {:ok,
       %{
         link_id: d.link_id,
         revision: 0,
         source_message_id: "selected",
         source_descriptor: %{
           message_id: "selected",
           position: 2,
           sender: "Desk <desk@example.test>"
         },
         kind: :reply,
         read_only: false
       }}

  defp committed(:seal, d), do: {:ok, %{revision: d.revision, attempt_id: d.attempt_id}}
  defp committed(:retry_save, d), do: {:ok, %{attempt_id: d.attempt_id, revision: d.revision}}

  defp committed(:prepare_send, _),
    do: {:ok, %{intent: "opaque", intent_id: Ash.UUID.generate(), reserve_count: 2}}

  defp committed(:accept_send, d),
    do: {:ok, %{attempt_id: d.send_id, prerequisite_id: d.save_id, state: :blocked}}

  defp committed(_, _), do: {:ok, %{}}

  defp open(scope, tx, params \\ %{"kind" => "reply", "source" => "selected"}) do
    assert {:ok, %{status: :preparing} = editor} =
             DraftBuffer.request(:open_editor, params, scope, tx)

    assert_receive {:event, :open, d}

    {editor,
     %{
       id: d.attempt_id,
       incarnation: d.incarnation,
       compose_kind: :reply,
       kind: if(d.resume?, do: :observe_draft, else: :inspect_source),
       expected_draft_id: "D",
       source_message_id: "selected",
       original_thread_id: "T"
     }}
  end

  defp request(cmd, e, scope, tx, params \\ %{}) do
    DraftBuffer.request(
      cmd,
      Map.merge(%{"handle" => e.handle, "epoch" => e.epoch}, params),
      scope,
      tx
    )
  end

  defp inspect_source(attempt, segments \\ [@raw], contained \\ "current") do
    DraftBuffer.inspect_source(attempt, fn
      :send_as, %{} ->
        {:ok, @ids}

      cmd, p when cmd in [:raw_message, :raw_draft] ->
        Enum.each(segments, fn s -> :ok = p.reserve.(:binary.referenced_byte_size(s)) end)

        proof =
          if cmd == :raw_draft,
            do: %{draft_id: p.draft_id, thread_id: "T", message_id: contained},
            else: %{message_id: p.message_id, thread_id: p.thread_id}

        {:ok, Map.put(proof, :segments, segments)}
    end)
  end

  defp ready(e, a, s, tx, raw \\ [@raw]) do
    assert {:ok, proof} = inspect_source(a, raw)
    assert {:error, :unavailable} = request(:editor_presentation, e, s, tx)
    assert :ok = DraftBuffer.complete(a.id, {:ok, proof})
    assert {:ok, manifest} = request(:editor_presentation, e, s, tx)
    {manifest, collect(manifest.cursor, manifest.presentation, e, s, tx, EditorPages.empty(), 0)}
  end

  defp collect(nil, _, _, _, _, data, _) do
    assert {:ok, model} = EditorPages.model(data)
    model
  end

  defp collect(cursor, presentation, e, s, tx, data, n) do
    assert {:ok, %{presentation: ^presentation, page: ^n, items: items, cursor: next}} =
             request(:editor_presentation, e, s, tx, %{
               "cursor" => cursor,
               "presentation" => presentation
             })

    assert :erlang.iolist_size(Jason.encode_to_iodata!(items)) <= 768 * 1024
    assert {:ok, data} = EditorPages.append(data, items, 40 * @mib, 16 * @mib)
    collect(next, presentation, e, s, tx, data, n + 1)
  end

  defp stage(e, s, tx, model, seq, gmail \\ nil) do
    assert {:ok, info} = EditorPages.describe(model)

    assert {:ok, %{status: :staging} = staging} =
             request(:begin_edit, e, s, tx, %{
               "sequence" => seq,
               "base_revision" => e.revision,
               "observed_message_id" => gmail,
               "pages" => info.pages,
               "bytes" => info.bytes
             })

    send_pages(EditorPages.start(model), 0, staging.snapshot, e, s, tx)
    %{"snapshot" => staging.snapshot, "sequence" => seq}
  end

  defp send_pages([], _, _, _, _, _), do: :ok

  defp send_pages(cursor, n, snapshot, e, s, tx) do
    {items, next, _} = EditorPages.page(cursor)

    assert {:ok, %{page: ^n}} =
             request(:edit_page, e, s, tx, %{
               "snapshot" => snapshot,
               "page" => n,
               "items" => items
             })

    send_pages(next, n + 1, snapshot, e, s, tx)
  end

  defp click(e),
    do: %{
      "snapshot" => e.snapshot,
      "sequence" => e.sequence,
      "revision" => e.revision,
      "click_id" => Ash.UUID.generate()
    }

  test "status is content-free, raw inspection isn't publication, and only the original attachment can hydrate",
       %{scope: s} do
    tx = commit()
    {e, a} = open(s, tx)

    assert {:ok, ^s} =
             DraftBuffer.attachment_scope(e.handle, e.epoch, s.binding, s.session_digest)

    assert {:error, :expired} =
             DraftBuffer.attachment_scope(e.handle, e.epoch, "other", s.session_digest)

    assert {:error, :expired} =
             DraftBuffer.attachment_scope(e.handle, e.epoch, s.binding, "other")

    assert {:ok, %{status: :preparing} = before_read} = request(:editor_status, e, s, tx)
    refute Map.has_key?(before_read, :model)
    assert {:ok, proof} = inspect_source(a)
    assert {:error, :unavailable} = request(:editor_presentation, e, s, tx)
    assert :ok = DraftBuffer.complete(a.id, {:ok, proof})
    assert {:ok, first} = request(:editor_presentation, e, s, tx)
    assert {:error, :conflict} = request(:prepare_send, e, s, tx, click(first))
    params = %{"presentation" => first.presentation, "cursor" => first.cursor}

    for {key, value} <- [
          binding: "other",
          generation: 9,
          session_digest: "other",
          membership_id: "other",
          original_thread_id: "other"
        ] do
      assert {:error, :expired} =
               request(:editor_presentation, e, Map.put(s, key, value), tx, params)
    end

    assert {:error, :expired} =
             request(:editor_presentation, %{e | epoch: "other"}, s, tx, params)

    assert {:ok, second} = request(:editor_presentation, e, s, tx)
    assert {:error, :stale_page} = request(:editor_presentation, e, s, tx, params)
    m = collect(second.cursor, second.presentation, e, s, tx, EditorPages.empty(), 0)
    assert m["source"] == "Message 2 · Desk <desk@example.test>"
    assert m["to"] == ["desk@example.test"]
    refute_received {:event, :seal, _}
    refute_received {:event, :accept_send, _}
  end

  test "only sealed fields advance head, acknowledgments cannot cross content or tabs, and close retains an admitted ordinary save",
       %{scope: s} do
    tx = commit()
    {e, a} = open(s, tx)
    {manifest, model} = ready(e, a, s, tx)
    unchanged = stage(e, s, tx, model, 1)
    assert {:ok, %{revision: 0}} = request(:seal_edit, e, s, tx, unchanged)
    refute_received {:event, :seal, _}
    changed = %{model | "bcc" => ["reviewed@example.test"]}
    staged = stage(e, s, tx, changed, 2)

    assert {:error, :stale_page} =
             request(:edit_page, e, s, tx, %{
               "snapshot" => staged["snapshot"],
               "page" => 0,
               "items" => [["array"]]
             })

    assert {:error, :conflict} = request(:prepare_send, e, s, tx, click(manifest))
    refute_received {:event, :seal, _}
    assert {:ok, %{revision: 1, sequence: 2} = ack} = request(:seal_edit, e, s, tx, staged)
    assert_receive {:event, :seal, %{attempt_id: save, encoded_size: encoded_size}}
    assert {:ok, ^ack} = request(:seal_edit, e, s, tx, staged)
    refute_received {:event, :seal, _}
    assert {:error, :stale_edit} = request(:seal_edit, e, s, tx, unchanged)
    assert {:error, :conflict} = request(:prepare_send, e, s, tx, click(manifest))
    assert {:ok, _} = request(:retire_editor, e, s, tx)
    assert DraftBuffer.live?(save) and DraftBuffer.link_live?(e.link_id)
    assert {:ok, seal} = DraftBuffer.media(save)
    assert encoded_size > 0
    assert IO.iodata_to_binary(seal.segments) =~ "Bcc: reviewed@example.test"
    assert :ok = DraftBuffer.complete(save, {:ok, %{draft_id: "D", message_id: "new"}})
    assert seal.byte_length == encoded_size
    refute DraftBuffer.live?(save)
    refute DraftBuffer.link_live?(e.link_id)
  end

  test "retry is explicit, uses the reviewed revision, and cannot revive a failed Send", %{
    scope: s
  } do
    tx = commit()
    {e, a} = open(s, tx)
    {manifest, _} = ready(e, a, s, tx)
    gesture = click(manifest)
    assert {:ok, %{intent: token}} = request(:prepare_send, e, s, tx, gesture)
    accept = %{"click_id" => gesture["click_id"], "intent" => token}

    assert {:ok, %{attempt_id: send_id, prerequisite_id: save_id}} =
             request(:accept_send, e, s, tx, accept)

    assert :ok = DraftBuffer.complete(save_id, {:error, :not_attempted})
    assert :ok = DraftBuffer.complete(send_id, {:error, :prerequisite_failed})
    assert {:ok, %{status: :save_refused}} = request(:editor_status, e, s, tx)
    assert {:error, :expired} = request(:accept_send, e, s, tx, accept)
    assert {:error, :conflict} = request(:prepare_send, e, s, tx, click(manifest))
    refute_received {:event, :retry_save, _}
    assert {:error, :conflict} = request(:retry_save, e, s, tx, %{gesture | "revision" => 2})
    assert {:ok, %{status: :acknowledged, revision: 0}} = request(:retry_save, e, s, tx, gesture)

    assert_receive {:event, :retry_save,
                    %{failed_attempt_id: ^save_id, attempt_id: retry, revision: 0}}

    assert retry != save_id and DraftBuffer.live?(retry)
    assert :ok = DraftBuffer.complete(retry, :unknown)
    assert {:ok, %{status: :save_unknown}} = request(:editor_status, e, s, tx)
    assert {:error, :conflict} = request(:retry_save, e, s, tx, gesture)
    refute_received {:event, :retry_save, _}
  end

  for {outcome, expected, order} <- [
        {{:error, :too_large}, :save_refused, :root_first},
        {{:error, :invalid_response}, :save_refused, :child_first},
        {:unknown, :save_unknown, :root_first},
        {{:error, :conflict}, :conflict, :child_first}
      ] do
    @outcome outcome
    @expected expected
    @order order
    test "a newer stopped revision preserves #{inspect(outcome)} in #{order} completion order", %{
      scope: s
    } do
      tx = commit()
      {e, a} = open(s, tx)
      {initial, model} = ready(e, a, s, tx)
      first = stage(initial, s, tx, %{model | "bcc" => ["first@example.test"]}, 1)
      assert {:ok, one} = request(:seal_edit, e, s, tx, first)
      assert_receive {:event, :seal, %{attempt_id: root, revision: 1}}
      final = stage(one, s, tx, %{model | "bcc" => ["final@example.test"]}, 2)
      assert {:ok, ack} = request(:seal_edit, e, s, tx, final)
      assert_receive {:event, :seal, %{attempt_id: child, revision: 2}}
      gesture = click(ack)
      assert {:ok, %{intent: token}} = request(:prepare_send, e, s, tx, gesture)

      accept =
        commit(%{
          accept_send: fn d ->
            {:ok, %{attempt_id: d.send_id, state: :blocked, prerequisite_id: child}}
          end
        })

      assert {:ok, %{attempt_id: dependent}} =
               request(:accept_send, e, s, accept, %{
                 "click_id" => gesture["click_id"],
                 "intent" => token
               })

      rows = [
        {root, @outcome},
        {child, {:error, :prerequisite_failed}},
        {dependent, {:error, :prerequisite_failed}}
      ]

      settle = if @order == :root_first, do: rows, else: Enum.reverse(rows)

      for {pin, result} <- settle do
        assert :ok = DraftBuffer.complete(pin, result)
        refute DraftBuffer.live?(pin)
      end

      assert {:ok, %{status: @expected}} = request(:editor_status, e, s, tx)
      assert {:error, :conflict} = request(:prepare_send, e, s, tx, click(ack))
      refute_received {:event, :retry_save, _}
      assert_final_retry(@expected, ack, child, e, s, tx)
    end
  end

  defp assert_final_retry(:save_refused, ack, child, e, s, tx) do
    assert {:ok, %{revision: 2}} = request(:retry_save, e, s, tx, click(ack))

    assert_receive {:event, :retry_save,
                    %{failed_attempt_id: ^child, revision: 2, attempt_id: retry}}

    assert retry != child
    assert {:ok, seal} = DraftBuffer.media(retry)
    assert IO.iodata_to_binary(seal.segments) =~ "Bcc: final@example.test"
  end

  defp assert_final_retry(_, ack, _, e, s, tx) do
    assert {:error, :conflict} = request(:retry_save, e, s, tx, click(ack))
    refute_received {:event, :retry_save, _}
  end

  test "a definitive refusal keeps a correction editable without treating an unchanged resubmit as a save",
       %{scope: s} do
    tx = commit()
    {e, a} = open(s, tx)
    {_, model} = ready(e, a, s, tx)
    first = %{model | "bcc" => ["first@example.test"]}
    staged = stage(e, s, tx, first, 1)
    assert {:ok, %{revision: 1}} = request(:seal_edit, e, s, tx, staged)
    assert_receive {:event, :seal, %{attempt_id: refused}}
    assert :ok = DraftBuffer.complete(refused, {:error, :rate_limited})

    e = %{e | revision: 1}
    unchanged = stage(e, s, tx, first, 2)
    assert {:error, :save_refused} = request(:seal_edit, e, s, tx, unchanged)
    refute_received {:event, :seal, _}
    refute_received {:event, :retry_save, _}

    corrected = stage(e, s, tx, %{first | "bcc" => ["corrected@example.test"]}, 3)
    assert {:ok, %{revision: 2}} = request(:seal_edit, e, s, tx, corrected)
    assert_receive {:event, :seal, %{attempt_id: save, base_revision: 1, revision: 2}}
    assert {:ok, seal} = DraftBuffer.media(save)
    assert IO.iodata_to_binary(seal.segments) =~ "Bcc: corrected@example.test"
    refute_received {:event, :accept_send, _}
  end

  test "label picker cache only reuses the exact authorized origin, revision and session", %{
    scope: s
  } do
    s = Map.put(s, :mailbox_revision, 1)

    for n <- 1..8 do
      id = "source-#{n}"
      assert :ok = DraftBuffer.store_labels(id, [%{name: "Synthetic", id: "Label_1"}], s)
      assert {:ok, ^id} = DraftBuffer.label_source(s)
    end

    assert :none = DraftBuffer.label_source(%{s | mailbox_revision: 2})
    assert :none = DraftBuffer.label_source(%{s | session_digest: <<0::256>>})
    assert :none = DraftBuffer.label_source(%{s | membership_id: "other"})
    assert :none = DraftBuffer.label_source(%{s | original_thread_id: "other"})

    for rev <- 2..9 do
      id = "new-inventory-#{rev}"
      next = %{s | mailbox_revision: rev}
      assert :ok = DraftBuffer.store_labels(id, [], next)
      assert {:ok, ^id} = DraftBuffer.label_source(next)
    end

    assert :none = DraftBuffer.label_source(s)
    assert {:error, :expired} = DraftBuffer.store_labels("stale", [], s)
    assert {:ok, "new-inventory-9"} = DraftBuffer.label_source(%{s | mailbox_revision: 9})
    assert :ok = DraftBuffer.retire_session(s.session_digest)
    assert :none = DraftBuffer.label_source(s)
  end

  test "a missing or mismatched selected original never produces an editable source", %{scope: s} do
    for descriptor <- [nil, %{message_id: "other", position: 1, sender: nil}] do
      tx =
        commit(%{
          open: fn d ->
            {:ok, out} = committed(:open, d)
            {:ok, %{out | source_descriptor: descriptor}}
          end
        })

      {e, a} = open(s, tx)
      assert {:error, :edit_in_gmail} = inspect_source(a)
      assert :ok = DraftBuffer.complete(a.id, {:error, :edit_in_gmail})
      assert {:error, :unavailable} = request(:editor_presentation, e, s, tx)
    end
  end

  test "accepted send owns the identical bytes after rollback, tab retirement and release of the save pin",
       %{scope: s} do
    tx = commit()
    {e, a} = open(s, tx)
    {manifest, _} = ready(e, a, s, tx)
    gesture = click(manifest)
    assert {:ok, %{intent: token}} = request(:prepare_send, e, s, tx, gesture)
    assert {:error, :conflict} = request(:prepare_send, e, s, tx, click(manifest))
    consume = %{"click_id" => gesture["click_id"], "intent" => token}
    failed = commit(%{accept_send: fn _ -> {:error, :editor_busy} end})
    assert {:error, :editor_busy} = request(:accept_send, e, s, failed, consume)
    assert_receive {:event, :accept_send, %{send_id: first, save_id: second}}
    refute DraftBuffer.live?(first) or DraftBuffer.live?(second)

    assert {:ok, %{attempt_id: send, prerequisite_id: save}} =
             request(:accept_send, e, s, tx, consume)

    assert {:ok, _} = request(:retire_editor, e, s, tx)
    assert DraftBuffer.live?(send) and DraftBuffer.live?(save)
    assert {:ok, media} = DraftBuffer.media(save)
    assert :ok = DraftBuffer.complete(save, {:ok, %{draft_id: "D", message_id: "changed"}})
    assert {:ok, ^media} = DraftBuffer.media(send)
    assert :ok = DraftBuffer.release(send)
    assert :ok = DraftBuffer.release(send)
    assert {:error, :expired} = DraftBuffer.media(send)
  end

  test "an indeterminate consume retains both owners until exact receipt lookup, even after retirement",
       %{scope: s} do
    tx = commit()
    {e, a} = open(s, tx)
    {manifest, _} = ready(e, a, s, tx)
    gesture = click(manifest)
    assert {:ok, %{intent: token}} = request(:prepare_send, e, s, tx, gesture)
    state = :atomics.new(1, [])

    uncertain =
      commit(%{
        accept_send: fn _ -> {:error, :unavailable} end,
        resolve_admission: fn %{data: d} ->
          if :atomics.get(state, 1) == 0,
            do: {:error, :unavailable},
            else:
              {:ok, %{attempt_id: d.send_id, prerequisite_id: "existing-proof", state: :queued}}
        end
      })

    consume = %{"click_id" => gesture["click_id"], "intent" => token}
    assert {:error, :unavailable} = request(:accept_send, e, s, uncertain, consume)
    assert_receive {:event, :accept_send, %{send_id: send_id, save_id: save_id}}
    assert DraftBuffer.live?(send_id) and DraftBuffer.live?(save_id)
    assert {:error, :editor_busy} = request(:accept_send, e, s, uncertain, consume)
    assert {:ok, _} = request(:retire_editor, e, s, tx)
    :atomics.put(state, 1, 1)
    send(Process.whereis(DraftBuffer), :reap)
    refute DraftBuffer.live?(save_id)
    assert DraftBuffer.live?(send_id)
    refute_received {:event, :accept_send, _}
    assert {:ok, %{byte_length: n}} = DraftBuffer.media(send_id)
    assert n > 0
  end

  test "resume reads stable draft afresh and only its committed observation proves unchanged bytes",
       %{scope: s} do
    draft = @draft_headers <> "Reviewed draft."

    tx = commit()
    {e, a} = open(s, tx, %{"kind" => "resume", "link" => Ash.UUID.generate()})
    {manifest, model} = ready(e, a, s, tx, [draft])

    assert manifest.observed_message_id == "current" and
             manifest.confirmed_revision == manifest.revision

    assert model["to"] == ["desk@example.test"]
    gesture = click(manifest)
    assert {:ok, %{intent: token}} = request(:prepare_send, e, s, tx, gesture)
    expected = a.id
    assert_receive {:event, :prepare_send, %{unchanged_proof_id: ^expected}}

    only_send =
      commit(%{
        accept_send: fn d ->
          {:ok, %{attempt_id: d.send_id, prerequisite_id: expected, state: :queued}}
        end
      })

    assert {:ok, %{attempt_id: send}} =
             request(:accept_send, e, s, only_send, %{
               "click_id" => gesture["click_id"],
               "intent" => token
             })

    assert {:ok, seal} = DraftBuffer.media(send)
    assert seal.sha256 == :crypto.hash(:sha256, draft)
    assert seal.byte_length == byte_size(draft)
    refute_received {:event, :seal, _}
  end

  test "an older observed Gmail version cannot confirm or send a pending newer head",
       %{scope: s} do
    tx = commit()
    link = Ash.UUID.generate()
    args = %{"kind" => "resume", "link" => link}
    raw = [@draft_headers <> "Reviewed draft."]
    {e, a} = open(s, tx, args)
    {initial, model} = ready(e, a, s, tx, raw)
    changed = %{model | "bcc" => ["reviewed@example.test"]}
    edit = stage(initial, s, tx, changed, 1, "current")
    assert {:ok, %{revision: 1}} = request(:seal_edit, e, s, tx, edit)
    assert_receive {:event, :seal, %{attempt_id: save_id}}

    another = %{s | binding: Ash.UUID.generate()}

    tx =
      commit(%{
        open: fn d ->
          {:ok, out} = committed(:open, d)
          {:ok, %{out | revision: 1}}
        end
      })

    {other, inspect} = open(another, tx, args)
    {observed, fresh} = ready(other, inspect, another, tx, raw)
    assert observed.status == :read_only and observed.confirmed_revision == nil
    assert fresh["bcc"] == []
    assert {:error, :conflict} = request(:prepare_send, other, another, tx, click(observed))
    assert DraftBuffer.live?(save_id)
    refute_received {:event, :prepare_send, _}
  end

  test "polling does not extend editor lifetime or discard an admitted worker pin", %{scope: s} do
    time = :atomics.new(1, [])
    {:ok, holder} = GenServer.start_link(DraftBuffer, clock: fn -> :atomics.get(time, 1) end)
    tx = commit()
    args = %{"kind" => "reply", "source" => "selected"}
    assert {:ok, e} = GenServer.call(holder, {:request, "open_editor", args, s, tx})
    assert_receive {:event, :open, %{attempt_id: pin}}
    args = %{"handle" => e.handle, "epoch" => e.epoch}
    :atomics.put(time, 1, 30 * 60_000 - 1)

    assert {:ok, %{status: :preparing}} =
             GenServer.call(holder, {:request, "editor_status", args, s, tx})

    :atomics.put(time, 1, 30 * 60_000)
    assert {:error, :expired} = GenServer.call(holder, {:request, "editor_status", args, s, tx})
    assert GenServer.call(holder, {:lookup, {:live, pin}})
    assert :ok = GenServer.call(holder, {:release, pin})
    refute GenServer.call(holder, {:lookup, {:live, pin}})
    GenServer.stop(holder)
  end

  test "an unresolved open counts toward the editor cap; a proven absence frees the slot",
       %{scope: s} do
    flag = :atomics.new(1, [])

    uncertain =
      commit(%{
        open: fn _ -> {:error, :unavailable} end,
        resolve_admission: fn _ ->
          if :atomics.get(flag, 1) == 0, do: {:error, :unavailable}, else: {:error, :not_admitted}
        end
      })

    args = %{"kind" => "reply", "source" => "selected"}
    assert {:error, :unavailable} = DraftBuffer.request(:open_editor, args, s, uncertain)
    assert_receive {:event, :open, %{attempt_id: provisional}}
    tx = commit()
    for _ <- 1..3, do: open(s, tx)
    assert {:error, :editor_busy} = DraftBuffer.request(:open_editor, args, s, tx)
    refute_received {:event, :open, _}
    assert DraftBuffer.live?(provisional)
    :atomics.put(flag, 1, 1)
    send(Process.whereis(DraftBuffer), :reap)
    refute DraftBuffer.live?(provisional)
    open(s, tx)
  end

  test "refuses capacity before private ingress and never evicts an existing owner", %{scope: s} do
    tx = commit()
    for _ <- 1..4, do: open(s, tx)

    assert {:error, :editor_busy} =
             DraftBuffer.request(
               :open_editor,
               %{"kind" => "reply", "source" => "selected"},
               s,
               tx
             )

    refute_received {:event, :open, _}

    assert {:error, :editor_busy} =
             DraftBuffer.with_ingress(@mib, fn ->
               DraftBuffer.with_ingress(@mib, fn ->
                 DraftBuffer.with_ingress(@mib, fn -> flunk("unreserved JSON read") end)
               end)
             end)

    assert :admitted = DraftBuffer.with_ingress(@mib, fn -> :admitted end)
    assert :ok = DraftBuffer.retire_session(s.session_digest)

    assert {:ok, _} =
             DraftBuffer.request(
               :open_editor,
               %{"kind" => "reply", "source" => "selected"},
               s,
               tx
             )
  end

  test "structural pages cross a megabyte without a giant string or deep-copy manifest" do
    text = :binary.copy("x", 65_536)

    body = [
      %{
        "type" => "p",
        "gap" => 0,
        "children" => List.duplicate(%{"type" => "text", "text" => text}, 20)
      }
    ]

    model = %{
      "from" => "owner@example.test",
      "source" => "selected",
      "body" => body,
      "files" => [],
      "to" => [],
      "cc" => [],
      "bcc" => [],
      "subject" => ""
    }

    assert {:ok, %{pages: count, bytes: bytes}} = EditorPages.describe(model)
    assert count > 1 and bytes > @mib
    {page, _, _} = EditorPages.page(EditorPages.start(model))
    assert {:error, :editor_busy} = EditorPages.append(EditorPages.empty(), page, 100, @mib)

    assert {:error, :invalid_model} =
             EditorPages.append(
               EditorPages.empty(),
               [["object"], ["key", "body"], ["value", false], ["key", "body"]],
               @mib,
               @mib
             )

    assert {:error, :invalid_model} =
             EditorPages.append(EditorPages.empty(), [["value", text <> "x"]], @mib, @mib)
  end

  @tag timeout: 180_000
  test "near-limit source, old seal, replacement, send and private ingress stay inside the shared physical budget",
       %{scope: s} do
    tx = commit()
    {e, a} = open(s, tx, %{"kind" => "resume", "link" => Ash.UUID.generate()})
    holder = Process.whereis(DraftBuffer)
    parent = self()
    sampler = Task.async(fn -> sample([holder, parent], 0) end)
    {manifest, model} = ready(e, a, s, tx, large_message())
    changed = Map.put(model, "bcc", ["first@example.test"])
    edit = stage(manifest, s, tx, changed, 1, "current")
    assert {:ok, ack} = request(:seal_edit, e, s, tx, edit)
    assert_receive {:event, :seal, %{attempt_id: first, encoded_size: old_size}}
    assert old_size > 33 * @mib
    old = use_transfer(first, parent, sampler.pid)
    assert_receive {:transferring, ^first, old_sha}, 30_000

    ingress =
      Task.async(fn ->
        send(sampler.pid, {:include, self()})

        DraftBuffer.with_ingress(512 * 1024, fn ->
          page = :binary.copy("p", 512 * 1024)
          send(parent, :ingress)

          receive do
            :release -> byte_size(page)
          end
        end)
      end)

    assert_receive :ingress
    edit = stage(ack, s, tx, Map.put(changed, "bcc", ["final@example.test"]), 2, "current")
    assert {:ok, final} = request(:seal_edit, e, s, tx, edit)
    assert_receive {:event, :seal, %{attempt_id: next, encoded_size: new_size}}
    assert new_size > 33 * @mib
    gesture = click(final)
    assert {:ok, %{intent: token}} = request(:prepare_send, e, s, tx, gesture)

    current =
      commit(%{
        accept_send: fn d ->
          {:ok, %{attempt_id: d.send_id, prerequisite_id: next, state: :blocked}}
        end
      })

    assert {:ok, %{attempt_id: send_id}} =
             request(:accept_send, e, s, current, %{
               "click_id" => gesture["click_id"],
               "intent" => token
             })

    newest = use_transfer(next, parent, sampler.pid)
    assert_receive {:transferring, ^next, new_sha}, 30_000
    refute old_sha == new_sha
    send(sampler.pid, :finish)
    peak = Task.await(sampler)
    assert peak >= 34 * @mib
    assert peak <= 256 * @mib
    send(old.pid, :release)
    send(newest.pid, :release)
    send(ingress.pid, :release)
    assert Task.await(ingress) == 512 * 1024
    assert Task.await(old) == old_size
    assert Task.await(newest) == new_size
    :ok = DraftBuffer.complete(next, {:ok, %{draft_id: "D", message_id: "newest"}})
    assert {:ok, %{sha256: ^new_sha}} = DraftBuffer.media(send_id)
  end

  # Each chunk has distinct backing. No giant joined binary in the generator,
  # renderer, socket stand-in or observer. The probe collects only numeric
  # process memory and opaque backing IDs, not models or message data.
  defp large_message do
    chunks =
      for n <- 1..544 do
        prefix = String.pad_leading(Integer.to_string(n, 16), 4, "0")
        prefix <> :binary.copy(<<65 + rem(n, 26)>>, 65_532)
      end

    [@draft_headers | chunks]
  end

  defp use_transfer(id, parent, sampler) do
    Task.async(fn ->
      send(sampler, {:include, self()})
      assert {:ok, seal} = DraftBuffer.media(id)
      send(parent, {:transferring, id, :crypto.hash(:sha256, seal.segments)})

      receive do
        :release -> :erlang.iolist_size(seal.segments)
      end
    end)
  end

  defp sample(pids, peak) do
    peak = max(peak, footprint(pids))

    receive do
      {:include, pid} -> sample([pid | pids], peak)
      :finish -> peak
    after
      10 -> sample(pids, peak)
    end
  end

  defp footprint(pids) do
    {private, backings} = Enum.reduce(pids, {0, %{}}, &process_bytes/2)
    private + Enum.sum(Map.values(backings))
  end

  defp process_bytes(pid, {private, backings}) do
    case Process.info(pid, [:memory, :binary]) do
      nil ->
        {private, backings}

      info ->
        unique =
          Enum.reduce(info[:binary], backings, fn {id, n, _refcount}, acc ->
            Map.put_new(acc, id, n)
          end)

        {private + info[:memory], unique}
    end
  end

  test "pacing follows complete encoded size, not body size or last edit alone" do
    first = ~U[2026-05-01 00:00:00Z]
    latest = DateTime.add(first, 14)

    for size <- [@mib - 1, @mib, @mib + 1] do
      assert WriteStore.due_time(first, first, nil, size) == DateTime.add(first, 2)
      assert WriteStore.due_time(first, latest, nil, size) == DateTime.add(first, 15)
    end

    assert WriteStore.due_time(first, latest, first, @mib + 1) == DateTime.add(first, 30)
    assert WriteStore.due_time(first, latest, first, @mib) == DateTime.add(first, 15)
    assert WriteStore.due_time(first, latest, first, @mib - 1) == DateTime.add(first, 15)
  end
end
