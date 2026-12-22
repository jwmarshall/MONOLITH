defmodule Monolith.MailRestartRecoveryTest do
  use Monolith.DataCase, async: false

  alias Monolith.{Mail, Owner, TestGoogleWire, TestMail}
  alias Monolith.Mail.{DraftBuffer, DraftLink, MediaWorker, SendIntent, ViewData, WriteAttempt}
  alias Monolith.Mail.{WriteRecovery, WriteWorker}
  alias Monolith.Mail.WriteStore, as: Store

  # The only writer substitute is the HTTP peer. The worker must acquire the real
  # grant and dispatch claim before this peer accepts even an upload initiation.
  defmodule Peer do
    alias Monolith.Google.DispatchGate
    alias Monolith.Integrations.Google.MailUpload
    alias Monolith.TestMail

    @base "/resumable/upload/gmail/v1/users/me/drafts"
    @root "/gmail/v1/users/me"
    @raw "From: Sender <sender@example.test>\r\nTo: owner@example.test\r\nSubject: Appointment\r\nMessage-ID: <selected@example.test>\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nSynthetic source."

    def writer_request(%{method: "GET"} = request, _) do
      with :ok <- DispatchGate.check_turn(:write), do: observe(request)
    end

    def writer_request(request, options) do
      with :ok <- DispatchGate.before_mutation(), do: mutate(request, options)
    end

    defp observe(%{path: @root <> "/settings/sendAs?" <> _}) do
      json(%{sendAs: [%{sendAsEmail: "owner@example.test", isPrimary: true}]})
    end

    defp observe(%{path: @root <> "/messages/selected?format=raw&" <> _, response: {:raw, scan}}) do
      data = %{id: "selected", threadId: "thread-1", raw: Base.url_encode64(@raw, padding: false)}

      with {:ok, scan} <- MailUpload.raw_feed(scan, Jason.encode!(data)),
           {:ok, result} <- MailUpload.raw_finish(scan),
           do: response(200, result)
    end

    defp observe(%{path: @root <> "/drafts/D?format=minimal&" <> _}), do: draft()

    for {op, path} <- [create: @base, send: @base <> "/send"] do
      defp mutate(%{method: "POST", path: unquote(path <> "?uploadType=resumable")}, _) do
        TestMail.record({:wire, unquote(op), :initiate})

        {:ok,
         %{
           status: 200,
           body: "",
           headers: [
             {"location", unquote("https://gmail.googleapis.com" <> path <> "?upload_id=R")}
           ]
         }}
      end

      defp mutate(%{method: "PUT", path: unquote(path <> "?upload_id=R"), body: body}, opts) do
        true = IO.iodata_length(body) > 0
        TestMail.record({:wire, unquote(op), :media})
        terminal(unquote(op), Keyword.get(opts, unquote(op), :accepted))
      end
    end

    defp terminal(_, :refused), do: response(422, "")
    # Bytes reached the peer, but no valid final Gmail resource came back.
    defp terminal(_, :unknown), do: json(%{})
    defp terminal(:create, :accepted), do: draft()
    defp terminal(:send, :accepted), do: json(%{id: "sent-message", threadId: "thread-1"})
    defp draft, do: json(%{id: "D", message: %{id: "saved-message", threadId: "thread-1"}})
    defp json(doc), do: response(200, Jason.encode!(doc))
    defp response(status, body), do: {:ok, %{status: status, headers: [], body: body}}
  end

  setup tags do
    TestGoogleWire.install()
    TestGoogleWire.env(:gmail, transport: Peer, transport_options: tags[:outcomes] || [])

    assert {:ok, _} =
             Owner.Actions.configure_or_authenticate("synthetic restart recovery password")

    digest = Owner.Actions.digest(Store.new_id())

    session =
      Owner.issue_session!(digest, DateTime.add(Store.now(), 600),
        actor: %{role: :owner_auth_service}
      )

    {account, scope} = TestGoogleWire.linked(digest)
    actor = %{role: :local_owner, session_digest: digest}
    ctx = %{scope: scope, account: account, actor: actor, session: session}
    on_exit(fn -> Mail.retire_editor_session(digest) end)
    Map.put(ctx, :binding, bind_reader(ctx))
  end

  test "loss of all protected bytes after Gmail saves stops the released Send, not the saved draft",
       ctx do
    {e, _gesture, save, send_row} = accepted(ctx)
    save_job = run_media(save)
    assert %{state: :confirmed, draft_id: "D", message_id: "saved-message"} = attempt(save.id)

    assert %{state: :queued, expected_draft_id: "D", expected_message_id: "saved-message"} =
             released = attempt(send_row.id)

    assert DraftBuffer.live?(released.id)
    refute DraftBuffer.live?(save.id)
    send_job = media_job(released)
    restart_buffer()
    refute DraftBuffer.live?(released.id)
    assert :ok = WriteRecovery.sweep()
    assert %{state: :stopped, reason: :not_attempted, claimed_at: nil} = attempt(released.id)
    assert %{disposition: :linked, gmail_draft_id: "D", frozen_intent_id: nil} = link(e)
    assert %{state: :confirmed} = attempt(save.id)

    # A rescued Oban delivery from the previous incarnation has no sendable bytes.
    redeliver([save_job, send_job])
    assert wire() == [{:create, :initiate}, {:create, :media}]
  end

  for {effect, outcome, disposition} <- [
        {:create, :refused, :provisional},
        {:create, :unknown, :create_unknown},
        {:send, :refused, :linked},
        {:send, :unknown, :send_unknown},
        {:send, :accepted, :sent}
      ] do
    @tag outcomes: [{effect, outcome}]
    @effect effect
    @outcome outcome
    @disposition disposition
    test "#{effect} #{outcome}: receipt comes from the final wire result, never redelivery",
         ctx do
      {editor, _gesture, save, send_row} = accepted(ctx)
      create_job = run_media(save)

      {result, jobs, expected_wire} =
        case @effect do
          :create ->
            assert %{state: :stopped, reason: :prerequisite_failed, job_id: nil} =
                     attempt(send_row.id)

            {attempt(save.id), [create_job], [{:create, :initiate}, {:create, :media}]}

          :send ->
            assert %{state: :confirmed, draft_id: "D", message_id: "saved-message"} =
                     attempt(save.id)

            send_job = run_media(attempt(send_row.id))

            {attempt(send_row.id), [create_job, send_job],
             [{:create, :initiate}, {:create, :media}, {:send, :initiate}, {:send, :media}]}
        end

      assert result.claimed_at != nil

      assert {result.state, result.reason} ==
               %{
                 refused: {:rejected, :provider_error},
                 unknown: {:unknown, :unknown},
                 accepted: {:confirmed, nil}
               }[@outcome]

      assert %{disposition: @disposition, frozen_intent_id: nil} = link(editor)
      assert link(editor).gmail_draft_id == if(@effect == :send, do: "D", else: nil)
      redeliver(jobs)
      assert wire() == expected_wire

      if @outcome == :unknown do
        id = editor.link_id
        restart_buffer()
        Repo.update_all(WriteAttempt, set: [terminal_at: DateTime.add(Store.now(), -86_401)])
        # The referenced prerequisite may be scrubbed before its expired dependent
        # is deleted. Repeated ticks must converge without deleting the ambiguity fence.
        for _ <- 1..3, do: WriteRecovery.sweep()
        fresh = %{ctx | binding: bind_reader(ctx)}
        assert %{state: :expired} = request(fresh, :status, %{"attempt_id" => result.id})
        assert %{links: [%{link_id: ^id, disposition: @disposition}]} = request(fresh, :links)
        assert %{error: _} = request(fresh, :open_editor, %{"kind" => "resume", "link" => id})
        assert is_nil(attempt(result.id))
        redeliver(jobs)
        assert wire() == expected_wire
      end
    end
  end

  test "revoking the authorizing owner session stops both admitted dependency chains before dispatch",
       ctx do
    {editor, _, save, send_row} = accepted(ctx)

    assert %{attempt_id: apply_id, state: :blocked} =
             request(ctx, :create_apply, %{"name" => "Synthetic label"})

    create = attempt(attempt(apply_id).prerequisite_id)
    create_job = Repo.get!(Oban.Job, create.job_id)
    save_job = media_job(save)
    assert :ok = Owner.delete_session(ctx.session, actor: %{role: :owner_auth_service})

    assert {:error, _} =
             Owner.verify_digest(ctx.actor.session_digest, actor: %{role: :owner_auth_service})

    WriteRecovery.sweep()

    for id <- [apply_id, send_row.id] do
      assert %{state: :stopped, job_id: nil, claimed_at: nil} = attempt(id)
    end

    for id <- [create.id, save.id], do: assert(%{state: :stopped, claimed_at: nil} = attempt(id))
    assert %{disposition: :provisional, frozen_intent_id: nil} = link(editor)
    assert :ok = WriteWorker.perform(create_job)
    redeliver([save_job])
    assert wire() == []
  end

  test "bounded recovery expires a frozen click and collects abandoned slots without stealing a blocked Send",
       ctx do
    {held, _, save, send_row} = accepted(ctx)
    {expiring, late} = issued(ctx)
    intent_id = link(expiring).frozen_intent_id
    assert %{state: :issued, reserved_slots: 2} = Store.get(SendIntent, intent_id)

    assert {1, _} =
             Repo.update_all(from(i in SendIntent, where: i.id == ^intent_id),
               set: [expires_at: DateTime.add(Store.now(), -1)]
             )

    # Metadata-only remnants after their editors and inspection receipts are gone.
    {:ok, ids} =
      Store.transaction(fn ->
        for _ <- 1..103 do
          Store.create(DraftLink, :open, %{
            id: Store.new_id(),
            account_id: ctx.account.id,
            original_thread_id: "thread-1",
            source_message_id: "selected",
            kind: :reply
          }).id
        end
      end)

    abandoned = from(l in DraftLink, where: l.id in ^ids)
    assert :ok = WriteRecovery.sweep()
    assert Repo.aggregate(abandoned, :count) in 3..102

    assert %{state: :expired, send_attempt_id: nil, reserved_slots: 0} =
             Store.get(SendIntent, intent_id)

    assert %{frozen_intent_id: nil} = link(expiring)
    assert %{error: :expired} = editor_request(ctx, expiring, :accept_send, late)

    for _ <- 1..7, do: WriteRecovery.sweep()
    assert Repo.aggregate(abandoned, :count) == 0
    assert %{state: :blocked, job_id: nil} = attempt(send_row.id)
    assert DraftBuffer.live?(send_row.id) and DraftBuffer.live?(save.id)
    assert link(held).frozen_intent_id != nil
    assert Repo.aggregate(from(a in WriteAttempt, where: a.kind == :send), :count) == 1
    assert wire() == []
    run_media(save)
    run_media(attempt(send_row.id))
    assert %{state: :confirmed, message_id: "sent-message"} = attempt(send_row.id)

    assert wire() == [
             {:create, :initiate},
             {:create, :media},
             {:send, :initiate},
             {:send, :media}
           ]
  end

  defp bind_reader(ctx) do
    a = Mail.get_account!(ctx.account.id, actor: ctx.actor)

    payload = %{
      "id" => "thread-1",
      "messages" => [%{"id" => "selected", "from" => "sender@example.test", "draft" => false}]
    }

    ref = ViewData.put(payload, self(), Map.put(ctx.scope, :mailbox_revision, a.mailbox_revision))
    %{binding: key} = Mail.mailbox_request!(:bind, %{ref: ref}, actor: ctx.actor)
    key
  end

  defp request(ctx, cmd, args \\ %{}),
    do: Mail.mailbox_request!(cmd, Map.put(args, "binding", ctx.binding), actor: ctx.actor)

  defp editor_request(ctx, e, cmd, args),
    do: request(ctx, cmd, Map.merge(args, %{"handle" => e.handle, "epoch" => e.epoch}))

  defp issued(ctx) do
    assert %{status: :preparing} =
             e = request(ctx, :open_editor, %{"kind" => "reply", "source" => "selected"})

    read =
      Repo.one!(
        from a in WriteAttempt, where: a.link_id == ^e.link_id and a.kind == :inspect_source
      )

    run_media(read)
    assert %{state: :confirmed} = attempt(read.id)
    assert %{pages: 1} = manifest = editor_request(ctx, e, :editor_presentation, %{})

    assert %{cursor: nil, page: 0} =
             editor_request(ctx, e, :editor_presentation, %{
               "presentation" => manifest.presentation,
               "cursor" => manifest.cursor
             })

    click = Store.new_id()

    assert %{status: :issued, intent: secret} =
             editor_request(ctx, e, :prepare_send, %{
               "click_id" => click,
               "snapshot" => manifest.snapshot,
               "revision" => manifest.revision,
               "sequence" => manifest.sequence
             })

    {e, %{"click_id" => click, "intent" => secret}}
  end

  defp accepted(ctx) do
    {e, gesture} = issued(ctx)

    assert %{state: :blocked, attempt_id: send_id, prerequisite_id: save_id} =
             editor_request(ctx, e, :accept_send, gesture)

    assert %{kind: :create, state: :queued} = save = attempt(save_id)
    assert %{kind: :send, state: :blocked, job_id: nil} = send_row = attempt(send_id)
    {e, gesture, save, send_row}
  end

  defp media_job(row) do
    id = row.id
    job = Repo.get!(Oban.Job, row.job_id)
    assert job.queue == "gmail_media" and job.args == %{"attempt_id" => id}
    job
  end

  defp run_media(row) do
    job = media_job(row)
    assert :ok = MediaWorker.perform(job)
    job
  end

  defp redeliver(jobs) do
    assert :ok = WriteRecovery.sweep()
    for job <- jobs, do: assert(:ok = MediaWorker.perform(job))
    assert :ok = WriteRecovery.sweep()
  end

  defp restart_buffer do
    prior = DraftBuffer.incarnation()
    old = Process.whereis(DraftBuffer)
    monitor = Process.monitor(old)
    :ok = Supervisor.terminate_child(Monolith.Supervisor, DraftBuffer)
    {:ok, _} = Supervisor.restart_child(Monolith.Supervisor, DraftBuffer)
    assert_receive {:DOWN, ^monitor, :process, ^old, _}
    refute DraftBuffer.incarnation() == prior
  end

  defp attempt(id), do: Store.get(WriteAttempt, id)
  defp link(e), do: Store.get(DraftLink, e.link_id)
  defp wire, do: for({:wire, op, stage} <- Enum.reverse(TestMail.calls()), do: {op, stage})
end
