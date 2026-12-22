defmodule Monolith.MailEditorLeaseTest do
  use Monolith.DataCase, async: false

  alias Monolith.{Mail, Owner, TestGoogleGrant, TestGoogleWire}

  alias Monolith.Integrations.Google.MailWriter
  alias Monolith.MailCompositionFixture, as: F

  alias Monolith.Mail.{
    DraftBuffer,
    DraftLink,
    EditorPages,
    ViewData,
    WriteAttempt,
    WriteExecution,
    WriteOutcomes
  }

  alias Monolith.Mail.WriteStore, as: S

  @from "Desk <desk@example.test>"
  @raw "From: #{@from}\r\nTo: owner@example.test\r\nSubject: Synthetic\r\nMessage-ID: <selected@example.test>\r\nContent-Type: text/plain\r\n\r\nOriginal synthetic message."

  setup context do
    if context[:receipt], do: F.setup_reader(), else: setup_private_reader()
  end

  defp setup_private_reader do
    TestGoogleWire.env(:gmail_writes_enabled, true)
    TestGoogleWire.env(:mail_write_provider, MailWriter)

    assert {:ok, _} = Owner.Actions.configure_or_authenticate("synthetic private editor fixture")
    digest = Owner.Actions.digest(S.new_id())
    Owner.issue_session!(digest, DateTime.add(S.now(), 600), actor: %{role: :owner_auth_service})
    on_exit(fn -> Mail.retire_editor_session(digest) end)

    account =
      TestGoogleGrant.create!(%{
        subject: S.new_id(),
        email: "owner@example.test",
        write_enabled: true
      })

    scope = %{
      account_id: account.id,
      generation: account.generation,
      mailbox_revision: account.mailbox_revision,
      workspace_id: nil,
      membership_id: nil,
      session_digest: digest
    }

    %{scope: scope, actor: %{role: :local_owner, session_digest: digest}}
  end

  test "reader eviction drops content but the exact authorized editor can review and acknowledge; navigation revokes it",
       %{scope: scope, actor: actor} do
    ref =
      ViewData.put(
        %{"id" => "T", "messages" => [row("first", "Other"), row("selected", @from)]},
        self(),
        scope
      )

    assert %{binding: key} = Mail.mailbox_request!(:bind, %{ref: ref}, actor: actor)
    open = %{"kind" => "reply", "source" => "selected", "binding" => key}
    assert %{status: :preparing} = e = Mail.mailbox_request!(:open_editor, open, actor: actor)
    publish_inspection()
    params = %{"handle" => e.handle, "epoch" => e.epoch, "binding" => key}
    call = fn cmd, more -> Mail.mailbox_request!(cmd, Map.merge(params, more), actor: actor) end

    # Drive the actual eviction message rather than modifying state or sleeping ten minutes.
    send(Process.whereis(ViewData), {:expire, ref})
    assert ViewData.get(ref) == nil
    assert {:error, :unavailable} = ViewData.resolve(key, scope.session_digest, :observe)
    assert {:ok, lease} = ViewData.resolve(key, scope.session_digest, :editor)
    assert lease == Map.put(scope, :original_thread_id, "T")
    assert %{error: :reader_expired} = Mail.mailbox_request!(:bind, %{ref: ref}, actor: actor)
    assert %{error: :reader_expired} = Mail.mailbox_request!(:open_editor, open, actor: actor)
    assert %{error: _} = call.(:editor_presentation, %{"epoch" => S.new_id()})
    assert %{error: _} = call.(:trash, %{})
    assert %{status: :ready} = call.(:editor_status, %{})

    model = hydrate(call)
    assert model["source"] == "Message 2 · #{@from}"
    assert %{revision: 1, sequence: 1} = edit(call, %{model | "bcc" => ["reviewed@example.test"]})
    assert S.get(DraftLink, e.link_id).head_revision == 1
    assert Enum.sort(Enum.map(S.read(WriteAttempt), & &1.kind)) == [:create, :inspect_source]

    assert :ok = ViewData.clear(self())
    assert {:error, :unavailable} = ViewData.resolve(key, scope.session_digest, :editor)
    assert %{error: :revoked} = call.(:editor_presentation, %{})
    assert %{error: :revoked} = call.(:prepare_send, %{})
    assert S.count(WriteAttempt) == 2
  end

  @tag :receipt
  test "after eviction only the exact live attachment recovers its lost Send response and polls through confirmation",
       c do
    reader = c.reader
    data = %{"id" => c.scope.original_thread_id, "messages" => [row("older", "Alice")]}
    scope = Map.put(c.scope, :mailbox_revision, c.account.mailbox_revision)
    ref = ViewData.put(data, self(), scope)
    binding = reader.binding
    assert %{binding: ^binding} = Mail.mailbox_request!(:bind, %{ref: ref}, actor: reader.actor)
    {editor, model} = F.open(reader)

    assert %{status: :preparing} =
             other =
             F.command(reader, :open_editor, %{}, %{"kind" => "reply", "source" => "older"})

    assert %{attempt_id: filing} = F.command(reader, :trash)
    send(Process.whereis(ViewData), {:expire, ref})
    assert ViewData.get(ref) == nil
    ack = F.edit(reader, editor, F.authored(model))
    %{intent: intent, click_id: click} = F.prepare(reader, ack)
    recover = %{"recover_receipt" => true, "click_id" => click}

    assert %{attempt_id: sent, prerequisite_id: save, state: :blocked} =
             F.command(reader, :accept_send, ack, %{"intent" => intent, "click_id" => click})

    id = %{"attempt_id" => sent}
    assert %{attempt_id: ^sent, state: :blocked} = F.command(reader, :editor_status, ack, recover)
    assert %{attempt_id: ^sent, state: :blocked} = F.command(reader, :status, ack, id)

    assert %{pending_attempt_id: ^save} =
             F.command(reader, :editor_status, ack, %{"recover_receipt" => true})

    assert %{state: :not_sent} = F.command(reader, :editor_status, other, recover)
    assert %{error: _} = F.command(reader, :status, other, id)
    assert %{error: _} = F.command(reader, :status, %{ack | epoch: other.epoch}, id)
    assert %{error: _} = F.command(reader, :status, ack, %{"attempt_id" => filing})
    assert %{error: _} = F.command(reader, :links, ack, id)

    digest = Owner.Actions.digest(S.new_id())
    Owner.issue_session!(digest, DateTime.add(S.now(), 600), actor: %{role: :owner_auth_service})
    other_reader = %{reader | actor: %{reader.actor | session_digest: digest}}

    assert %{error: :revoked} = F.command(other_reader, :editor_status, ack, recover)
    assert %{error: :revoked} = F.command(other_reader, :status, ack, id)
    F.perform(save)
    assert %{attempt_id: ^sent, state: :queued} = F.command(reader, :status, ack, id)
    F.perform(sent)
    assert %{attempt_id: ^sent, state: :confirmed} = F.command(reader, :status, ack, id)

    assert %{attempt_id: ^sent, state: :confirmed} =
             F.command(reader, :editor_status, ack, recover)

    assert [{:media, "send", _}] =
             Enum.filter(F.Gmail.events(c.peer), &match?({:media, "send", _}, &1))

    assert %{status: :retired} = F.command(reader, :retire_editor, other)
    assert %{error: _} = F.command(reader, :editor_status, other, recover)
    assert :ok = ViewData.clear()
    assert %{error: :revoked} = F.command(reader, :editor_status, ack, recover)
    assert %{error: :revoked} = F.command(reader, :status, ack, id)
    assert S.count(WriteAttempt) == 5
  end

  @tag :receipt
  test "an expired reader does not override a real workspace membership revocation", c do
    data = %{"id" => c.scope.original_thread_id, "messages" => [row("older", "Alice")]}

    ref =
      ViewData.put(data, self(), Map.put(c.scope, :mailbox_revision, c.account.mailbox_revision))

    {editor, _} = F.open(c.reader)
    %{attempt_id: inspected} = F.recent(c.reader, :inspect_source, :confirmed)
    send(Process.whereis(ViewData), {:expire, ref})
    id = %{"attempt_id" => inspected}
    assert %{state: :confirmed} = F.command(c.reader, :status, editor, id)
    membership = Mail.get_membership!(c.scope.membership_id, actor: c.reader.actor)
    Mail.detach_account!(membership, actor: c.reader.actor)
    assert %{error: :revoked} = F.command(c.reader, :status, editor, id)
    assert %{error: :revoked} = F.command(c.reader, :editor_presentation, editor)

    assert %{error: :revoked} =
             F.command(c.reader, :editor_status, editor, %{"recover_receipt" => true})
  end

  defp row(id, from), do: %{"id" => id, "from" => from, "draft" => false, "starred" => false}

  defp publish_inspection do
    [row] = S.read(WriteAttempt)

    assert {:ok, proof} =
             DraftBuffer.inspect_source(row, fn
               :send_as, %{} ->
                 {:ok,
                  [%{email: "owner@example.test", primary: true, default: true, accepted: true}]}

               :raw_message, %{reserve: reserve, thread_id: "T", message_id: "selected"} ->
                 :ok = reserve.(byte_size(@raw))
                 {:ok, %{segments: [@raw], message_id: "selected", thread_id: "T"}}
             end)

    {:ok, [confirmed] = rows} =
      DraftBuffer.with_ownership(fn ->
        S.transaction(fn -> WriteOutcomes.settle(row, :confirmed, nil, proof) end)
      end)

    assert confirmed.state == :confirmed
    WriteExecution.after_commit(rows)
  end

  defp hydrate(call) do
    assert %{presentation: id, cursor: cursor} = call.(:editor_presentation, %{})

    assert %{items: items, cursor: nil} =
             call.(:editor_presentation, %{"presentation" => id, "cursor" => cursor})

    {:ok, data} = EditorPages.append(EditorPages.empty(), items, 40 * 1_048_576, 16 * 1_048_576)
    {:ok, model} = EditorPages.model(data)
    model
  end

  defp edit(call, model) do
    {:ok, info} = EditorPages.describe(model)
    assert info.pages == 1

    assert %{status: :staging, snapshot: snapshot} =
             call.(:begin_edit, %{
               "sequence" => 1,
               "base_revision" => 0,
               "observed_message_id" => nil,
               "pages" => info.pages,
               "bytes" => info.bytes
             })

    {items, [], _} = model |> EditorPages.start() |> EditorPages.page()

    assert %{page: 0} =
             call.(:edit_page, %{"snapshot" => snapshot, "page" => 0, "items" => items})

    call.(:seal_edit, %{"snapshot" => snapshot, "sequence" => 1})
  end
end
