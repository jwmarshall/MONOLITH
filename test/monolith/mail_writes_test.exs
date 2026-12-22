defmodule Monolith.MailWritesTest do
  use Monolith.DataCase, async: false
  require Ash.Query
  alias Monolith.Google.DispatchGate
  alias Monolith.Integrations.Google.MailWriter
  alias Monolith.{Mail, Owner, TestGoogleGrant, TestGoogleWire, TestMailWrite}

  alias Monolith.Mail.{
    DraftBuffer,
    DraftLink,
    SendIntent,
    ViewData,
    WriteAttempt,
    WriteExecution,
    WriteOutcomes,
    WriteRecovery
  }

  alias Monolith.Mail.WriteStore, as: S

  setup do
    old = Application.fetch_env(:monolith, :gmail_writes_enabled)
    Application.put_env(:monolith, :gmail_writes_enabled, true)

    assert {:ok, _} =
             Owner.Actions.configure_or_authenticate("synthetic receipt fixture password")

    digest = Owner.Actions.digest(S.new_id())
    Owner.issue_session!(digest, DateTime.add(S.now(), 600), actor: %{role: :owner_auth_service})

    on_exit(fn ->
      Mail.retire_editor_session(digest)

      case old do
        {:ok, v} -> Application.put_env(:monolith, :gmail_writes_enabled, v)
        :error -> Application.delete_env(:monolith, :gmail_writes_enabled)
      end
    end)

    account = account()

    %{
      account: account,
      scope: scope(account, digest),
      actor: %{role: :local_owner, session_digest: digest}
    }
  end

  test "filing enforces the shared and per-account caps; no half-admitted pair or content in jobs",
       %{account: a, actor: actor} do
    binding = reader(a, actor)

    for _ <- 1..3 do
      assert %{state: :queued} = request(:important, binding, %{desired: true}, actor)
    end

    assert %{error: :filing_busy} =
             request(:create_apply, binding, %{name: "synthetic private name"}, actor)

    assert S.count(WriteAttempt) == 3
    assert %{state: :queued} = request(:trash, binding, %{}, actor)
    b = account()
    other = reader(b, actor)

    assert %{kind: :apply_label, state: :blocked, attempt_id: id} =
             request(:create_apply, other, %{name: "synthetic private name"}, actor)

    child = S.get(WriteAttempt, id)
    parent = S.get(WriteAttempt, child.prerequisite_id)
    assert child.job_id == nil and parent.kind == :create_label

    assert %{queue: "gmail", args: %{"attempt_id" => parent_id} = args} =
             Repo.get!(Oban.Job, parent.job_id)

    assert parent_id == parent.id and map_size(args) == 1
    for _ <- 1..2, do: assert(%{state: :queued} = request(:trash, other, %{}, actor))
    assert %{error: :filing_busy} = request(:spam, other, %{desired: false}, actor)
    assert S.count(WriteAttempt) == 8
  end

  test "only observed eligible targets and genuine selected user-label IDs may enter filing", %{
    account: a,
    actor: actor
  } do
    binding = reader(a, actor)

    for message <- ["unknown", "draft", "unknown-star"] do
      assert %{error: :invalid_request} =
               request(:star, binding, %{message_id: message, desired: true}, actor)
    end

    assert %{error: :invalid_request} =
             request(:apply_label, binding, %{label_id: "TRASH", desired: true}, actor)

    assert %{error: :invalid_request} = request(:important, binding, %{desired: "true"}, actor)

    assert %{attempt_id: id} =
             request(:star, binding, %{message_id: "older", desired: false}, actor)

    assert %{source_message_id: "older", desired: false} = S.get(WriteAttempt, id)

    assert %{error: :revoked} =
             request(:status, binding, %{attempt_id: id}, %{
               actor
               | session_digest: Owner.Actions.digest("wrong")
             })

    Application.put_env(:monolith, :gmail_writes_enabled, false)
    assert %{error: :revoked} = request(:trash, binding, %{}, actor)
    assert S.count(WriteAttempt) == 1
  end

  test "a confirmed label creation wakes only its own application once; later filing is independent",
       %{account: a, actor: actor} do
    key = reader(a, actor)
    assert %{attempt_id: id} = request(:create_apply, key, %{name: "private fixture"}, actor)
    child = S.get(WriteAttempt, id)
    parent = S.get(WriteAttempt, child.prerequisite_id)

    {:ok, rows} =
      S.transaction(fn ->
        claimed = synthetic_claim(parent)
        WriteOutcomes.settle(claimed, :confirmed, nil, %{label_id: "Label_12"})
      end)

    assert %{job_id: job, state: :queued, label_id: "Label_12"} = S.get(WriteAttempt, id)
    WriteExecution.after_commit(rows)
    assert is_integer(job)
    assert :ok = WriteExecution.perform(parent.id, parent.lane, parent.job_id)
    assert %{job_id: ^job} = S.get(WriteAttempt, id)
    assert %{state: :queued} = request(:status, key, %{attempt_id: id}, actor)
    assert %{error: :revoked} = request(:trash, key, %{}, actor)

    assert {:ok, _} =
             S.transaction(fn ->
               WriteOutcomes.settle(
                 synthetic_claim(S.get(WriteAttempt, id)),
                 :rejected,
                 :forbidden,
                 %{}
               )
             end)

    refreshed = reader(Mail.get_account!(a.id, actor: %{role: :local_owner}), actor)

    assert %{attempt_id: retry_id} =
             request(
               :apply_label,
               refreshed,
               %{label_source: id, label_id: "Label_12", desired: true},
               actor
             )

    assert %{label_id: "Label_12", kind: :apply_label, prerequisite_id: nil} =
             S.get(WriteAttempt, retry_id)

    assert %{error: :invalid_request} =
             request(
               :apply_label,
               refreshed,
               %{label_source: id, label_id: "TRASH", desired: true},
               actor
             )
  end

  test "failure inserting a child job does not erase the known effect or replay it", %{
    account: a,
    actor: actor
  } do
    install_writer(a)
    key = reader(a, actor)
    %{attempt_id: child_id} = request(:create_apply, key, %{name: "synthetic"}, actor)
    child = S.get(WriteAttempt, child_id)
    parent = S.get(WriteAttempt, child.prerequisite_id)

    Repo.query!(
      "CREATE TEMP TRIGGER stop_child BEFORE UPDATE OF state ON mail_write_attempts WHEN NEW.kind = 'apply_label' AND NEW.state = 'queued' BEGIN SELECT RAISE(ABORT,'synthetic enqueue rollback'); END"
    )

    assert :ok = WriteExecution.perform(parent.id, :gmail, parent.job_id)
    assert_receive :synthetic_label_created
    assert %{state: :confirmed, label_id: "Label_12"} = S.get(WriteAttempt, parent.id)

    assert %{state: :stopped, reason: :not_attempted, label_id: "Label_12", job_id: nil} =
             S.get(WriteAttempt, child_id)

    refute Enum.any?(Repo.all(Oban.Job), &(&1.args == %{"attempt_id" => child_id}))
    Repo.query!("DROP TRIGGER stop_child")
    WriteRecovery.sweep()
    assert :ok = WriteExecution.perform(parent.id, :gmail, parent.job_id)
    refute_receive :synthetic_label_created
  end

  test "a stalled media dispatch leaves a short receipt free to complete", %{
    account: a,
    scope: scope,
    actor: actor
  } do
    install_writer(a)
    wire = TestGoogleWire.pending_send(scope, :before)

    try do
      key = reader(a, actor)
      %{attempt_id: id} = request(:important, key, %{desired: true}, actor)
      row = S.get(WriteAttempt, id)
      assert :ok = WriteExecution.perform(id, :gmail, row.job_id)
      assert %{state: :confirmed} = S.get(WriteAttempt, id)
      assert Process.alive?(wire.owner)
    after
      Process.exit(wire.owner, :kill)
      TestGoogleWire.assert_joined(wire)
    end
  end

  test "label inventory reuse is scoped to the current reader revision", %{
    account: a,
    actor: actor
  } do
    install_writer(a)
    key = reader(a, actor)
    %{attempt_id: id} = request(:labels, key, %{}, actor)
    row = S.get(WriteAttempt, id)
    assert row.mailbox_revision == a.mailbox_revision
    assert :ok = WriteExecution.perform(id, :gmail, row.job_id)

    for _ <- 1..6,
        do: assert(%{attempt_id: ^id, state: :confirmed} = request(:labels, key, %{}, actor))

    assert %{labels: [%{id: "Label_12"}]} = request(:status, key, %{attempt_id: id}, actor)
    %{attempt_id: write_id} = request(:important, key, %{desired: true}, actor)
    assert :ok = WriteExecution.perform(write_id, :gmail, S.get(WriteAttempt, write_id).job_id)
    assert %{state: :expired} = request(:status, key, %{attempt_id: id}, actor)
    new_key = reader(Mail.get_account!(a.id, actor: actor), actor)

    assert %{error: :invalid_request} =
             request(
               :apply_label,
               new_key,
               %{label_source: id, label_id: "Label_12", desired: true},
               actor
             )

    assert %{attempt_id: other} = request(:labels, new_key, %{}, actor)
    assert other != id
  end

  test "a reader authority probe classifies the original grant without restoring a binding",
       %{account: account, actor: actor} do
    {ref, key} = staged_reader(account, actor)
    %{authority: stamp} = Mail.mailbox_request!(:bind, %{ref: ref}, actor: actor)
    ViewData.clear(self())
    probe = fn p, caller -> Mail.mailbox_request!(:reader_authority, p, actor: caller) end
    assert %{authorized: true} == probe.(stamp, actor)
    assert %{authorized: false} == probe.(%{stamp | grant_version: S.new_id()}, actor)
    refute Map.has_key?(stamp, :session_digest)

    assert %{authorized: false} ==
             probe.(
               Map.put(stamp, :session_digest, actor.session_digest),
               %{actor | session_digest: Owner.Actions.digest(S.new_id())}
             )

    assert %{error: :revoked} = request(:links, key, %{}, actor)
  end

  test "receipt polling after lost reader returns only a copy-safe error for the exact attachment",
       %{scope: scope, account: account, actor: actor} do
    row = TestMailWrite.with_claim(scope, :send, &Function.identity/1)
    params = %{attempt_id: row.id, handle: row.editor_handle_id, epoch: row.attachment_epoch}
    {ref, key} = staged_reader(account, actor)
    assert :ok = ViewData.retain_editor(key, actor.session_digest, row.editor_handle_id)
    send(ViewData, {:expire, ref})
    assert %{error: :reader_expired} = request(:status, key, params, actor)
    assert %{error: :revoked} = request(:status, S.new_id(), params, actor)
    assert %{error: :revoked} = request(:status, key, %{params | handle: S.new_id()}, actor)
    Application.put_env(:monolith, :gmail_writes_enabled, false)
    assert %{error: :revoked} = request(:status, key, params, actor)
    Application.put_env(:monolith, :gmail_writes_enabled, true)
    ViewData.clear(self())
    assert %{error: :revoked} = request(:status, key, params, actor)
  end

  test "only the most recent refused save at this exact revision can be explicitly retried", %{
    scope: scope
  } do
    d =
      Map.merge(provisional(scope), %{
        base_revision: 0,
        revision: 1,
        attempt_id: S.new_id(),
        encoded_size: 10
      })

    {:ok, %{attempt_id: id}} = S.transaction(fn -> S.edit(scope, d) end)

    {:ok, _} =
      S.transaction(fn ->
        WriteOutcomes.settle(S.get(WriteAttempt, id), :stopped, :rate_limited, %{})
      end)

    retry = Map.merge(d, %{attempt_id: S.new_id(), failed_attempt_id: id})

    assert {:ok, %{revision: 1, attempt_id: second}} =
             S.transaction(fn -> S.retry_save(scope, retry) end)

    assert {:ok, %{attempt_id: ^second}} =
             S.transaction(fn -> S.resolve_admission(:retry_save, scope, retry) end)

    refute second == id
    assert {:error, :conflict} = S.transaction(fn -> S.retry_save(scope, retry) end)

    {:ok, _} =
      S.transaction(fn ->
        WriteOutcomes.settle(S.get(WriteAttempt, second), :stopped, :forbidden, %{})
      end)

    assert {:error, :conflict} = S.transaction(fn -> S.retry_save(scope, retry) end)

    assert {:error, :conflict} =
             S.transaction(fn -> S.retry_save(scope, %{retry | failed_attempt_id: second}) end)

    assert S.count(WriteAttempt) == 2
  end

  test "explicit retry of a stopped newer save needs exact proof its predecessor had no effect",
       %{scope: s} do
    for {state, why, retry?} <- [
          {:rejected, :too_large, true},
          {:stopped, :invalid_response, true},
          {:rejected, :forbidden, false},
          {:unknown, :unknown, false}
        ] do
      {first, newer} = ordered_saves(s)

      assert {:ok, [_, %{state: :stopped, reason: :prerequisite_failed, job_id: nil}]} =
               S.transaction(fn -> WriteOutcomes.settle(first, state, why, %{}) end)

      retry = %{newer | attempt_id: S.new_id()} |> Map.put(:failed_attempt_id, newer.attempt_id)

      assert {:error, :conflict} =
               S.transaction(fn -> S.retry_save(s, %{retry | failed_attempt_id: first.id}) end)

      result = S.transaction(fn -> S.retry_save(s, retry) end)

      if retry? do
        assert {:ok, %{revision: 2, attempt_id: id}} = result
        assert %{kind: :create, prerequisite_id: nil, state: :queued} = S.get(WriteAttempt, id)
        assert {:error, :conflict} = S.transaction(fn -> S.retry_save(s, retry) end)

        {:ok, _} =
          S.transaction(fn ->
            WriteOutcomes.settle(S.get(WriteAttempt, id), :stopped, :not_attempted, %{})
          end)
      else
        assert {:error, :conflict} = result
      end
    end
  end

  defp ordered_saves(s) do
    first = Map.merge(provisional(s), %{attempt_id: S.new_id(), base_revision: 0, revision: 1})
    {:ok, %{attempt_id: id}} = S.transaction(fn -> S.edit(s, first) end)

    {:ok, claimed} =
      S.transaction(fn ->
        S.update(S.get(DraftLink, first.link_id), %{
          active_save_id: id,
          pending_save_id: nil,
          pending_revision: nil,
          first_unsaved_at: nil,
          last_edited_at: nil,
          due_at: nil
        })

        synthetic_claim(S.get(WriteAttempt, id))
      end)

    newer = %{first | attempt_id: S.new_id(), base_revision: 1, revision: 2}
    {:ok, _} = S.transaction(fn -> S.edit(s, newer) end)
    {claimed, newer}
  end

  test "two consumes of one gesture bind one send and one frozen prerequisite, never two jobs", %{
    scope: s
  } do
    d = provisional(s)
    {:ok, issued} = S.transaction(fn -> S.issue(s, d) end)
    refute S.get(SendIntent, issued.intent_id).verifier == issued.intent
    d = Map.merge(d, %{intent: issued.intent, save_id: S.new_id(), send_id: S.new_id()})
    # The same exclusion used by two private requests racing the commit boundary.
    tasks =
      for _ <- 1..2,
          do:
            Task.async(fn ->
              DraftBuffer.with_ownership(fn -> S.transaction(fn -> S.consume(s, d) end) end)
            end)

    [{:ok, result}, {:ok, duplicate}] = Task.await_many(tasks)
    assert result == duplicate and result.state == :blocked
    assert S.count(WriteAttempt) == 2

    assert %{state: :blocked, job_id: nil, prerequisite_id: proof} =
             S.get(WriteAttempt, result.attempt_id)

    assert %{kind: :create, job_id: job} = S.get(WriteAttempt, proof)
    assert %{queue: "gmail_media", args: %{"attempt_id" => ^proof}} = Repo.get!(Oban.Job, job)
    assert {:error, :expired} = S.transaction(fn -> S.consume(s, %{d | epoch: S.new_id()}) end)

    assert {:error, :expired} =
             S.transaction(fn -> S.consume(s, %{d | intent: String.duplicate("x", 43)}) end)

    assert {:ok, %{attempt_id: same}} = S.transaction(fn -> S.retire(s, d) end)
    assert same == result.attempt_id
  end

  test "retirement winning the commit race prevents every later consume", %{scope: s} do
    d = provisional(s)
    {:ok, %{intent: secret, intent_id: id}} = S.transaction(fn -> S.issue(s, d) end)
    assert {:ok, %{state: :not_sent}} = S.transaction(fn -> S.retire(s, d) end)
    assert %{state: :retired, reserved_slots: 0, send_attempt_id: nil} = S.get(SendIntent, id)
    d = Map.merge(d, %{intent: secret, save_id: S.new_id(), send_id: S.new_id()})
    assert {:error, :expired} = S.transaction(fn -> S.consume(s, d) end)
    assert S.count(WriteAttempt) == 0
  end

  test "unconfirmed ordered create stops both a newer frozen revision and its dependent send", %{
    scope: s
  } do
    d = provisional(s)

    first =
      Map.merge(d, %{attempt_id: S.new_id(), base_revision: 0, revision: 1, encoded_size: 100})

    {:ok, %{attempt_id: id}} = S.transaction(fn -> S.edit(s, first) end)

    {:ok, claimed} =
      S.transaction(fn ->
        link = S.get(DraftLink, d.link_id)

        S.update(link, %{
          active_save_id: id,
          pending_save_id: nil,
          pending_revision: nil,
          first_unsaved_at: nil,
          last_edited_at: nil,
          due_at: nil
        })

        synthetic_claim(S.get(WriteAttempt, id))
      end)

    second = %{first | attempt_id: S.new_id(), base_revision: 1, revision: 2}
    {:ok, %{attempt_id: newer}} = S.transaction(fn -> S.edit(s, second) end)
    {:ok, issued} = S.transaction(fn -> S.issue(s, second) end)

    consume =
      Map.merge(second, %{intent: issued.intent, send_id: S.new_id(), save_id: S.new_id()})

    {:ok, %{attempt_id: send_id, prerequisite_id: ^newer}} =
      S.transaction(fn -> S.consume(s, consume) end)

    assert {:ok, rows} =
             S.transaction(fn -> WriteOutcomes.settle(claimed, :unknown, :unknown, %{}) end)

    assert length(rows) == 3

    assert %{
             disposition: :create_unknown,
             gmail_draft_id: nil,
             active_save_id: nil,
             pending_save_id: nil,
             frozen_intent_id: nil
           } = S.get(DraftLink, d.link_id)

    for child <- [newer, send_id] do
      assert %{state: :stopped, job_id: nil, reason: :prerequisite_failed} =
               S.get(WriteAttempt, child)
    end

    assert {:error, :conflict} =
             S.transaction(fn -> S.edit(s, %{second | base_revision: 2, revision: 3}) end)

    assert :ok = WriteExecution.perform(id, :gmail_media, claimed.job_id)
    assert %{state: :unknown} = S.get(WriteAttempt, id)
  end

  test "killing a claimed executor yields unknown, never a replacement delivery or an early stolen pin",
       %{scope: scope} do
    caller = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        TestMailWrite.with_claim(scope, :send, fn row ->
          send(caller, {:claimed, row})

          receive do
            :stop -> :ok
          end
        end)
      end)

    assert_receive {:claimed, row}, 2_000
    WriteRecovery.recover(row)
    assert %{state: :claimed} = S.get(WriteAttempt, row.id)
    assert {:error, :revoked} = Mail.dispatch_scope(row.id, :effect, :send_draft)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    WriteRecovery.recover(row)
    WriteRecovery.recover(row)
    assert %{state: :unknown, job_id: job} = S.get(WriteAttempt, row.id)
    assert %{disposition: :send_unknown} = S.get(DraftLink, row.link_id)
    assert :ok = WriteExecution.perform(row.id, :gmail_media, job)
    assert S.count(Ash.Query.filter(WriteAttempt, kind == :send)) == 1
  end

  test "one sweep advances past retained provisional fences without draining the backlog", %{
    scope: s
  } do
    assert {:ok, closed} =
             S.transaction(fn ->
               for _ <- 1..103, do: provisional(s)
               d = provisional(s)
               S.update(S.get(DraftLink, d.link_id), %{disposition: :create_unknown})
             end)

    WriteRecovery.sweep()
    assert S.count(DraftLink) == 84
    for _ <- 1..5, do: WriteRecovery.sweep()
    assert S.count(DraftLink) == 1
    assert %{disposition: :create_unknown} = S.get(DraftLink, closed.id)
  end

  test "2, 15, and 30 second boundaries use the newest complete encoded size" do
    start = ~U[2025-01-01 00:00:00Z]
    at = fn n -> DateTime.add(start, n) end
    assert S.due_time(start, at.(1), nil, 1_048_577) == at.(3)
    assert S.due_time(start, at.(14), at.(2), 1_048_576) == at.(15)
    assert S.due_time(start, at.(14), at.(2), 1_048_577) == at.(32)
    assert S.due_time(start, at.(14), at.(2), 1_048_575) == at.(15)
  end

  test "while cooling, newer small edits and explicit Send replace the ordinary delayed upload",
       %{scope: s} do
    d = provisional(s)
    link = S.get(DraftLink, d.link_id)

    first =
      Map.merge(d, %{
        attempt_id: S.new_id(),
        base_revision: 0,
        revision: 1,
        encoded_size: 1_048_577
      })

    {:ok, %{attempt_id: id}} = S.transaction(fn -> S.edit(s, first) end)
    # The previous upload start has advanced since this revision's due was first
    # computed. Simulate an obsolete Oban delivery after debounce but before cooldown.
    link = S.get(DraftLink, link.id)
    S.update(link, %{last_upload_started_at: S.now()})
    row = S.update(S.get(WriteAttempt, id), %{due_at: DateTime.add(S.now(), -1)})
    assert :ok = WriteExecution.perform(row.id, row.lane, row.job_id)
    assert %{active_save_id: nil, pending_save_id: ^id} = S.get(DraftLink, d.link_id)
    assert %{state: :queued, job_id: job, large_media: true} = S.get(WriteAttempt, id)

    second = %{
      first
      | base_revision: 1,
        revision: 2,
        encoded_size: 1_048_575,
        attempt_id: S.new_id()
    }

    assert {:ok, %{attempt_id: ^id}} = S.transaction(fn -> S.edit(s, second) end)
    assert %{large_media: false, revision: 2, job_id: ^job} = S.get(WriteAttempt, id)
    {:ok, issued} = S.transaction(fn -> S.issue(s, second) end)

    consume =
      Map.merge(second, %{intent: issued.intent, send_id: S.new_id(), save_id: S.new_id()})

    assert {:ok, %{state: :blocked, prerequisite_id: ^id}} =
             S.transaction(fn -> S.consume(s, consume) end)

    assert %{due_at: nil, revision: 2, job_id: ^job} = S.get(WriteAttempt, id)
    assert S.count(WriteAttempt) == 2
  end

  test "post-read detach and competing observations cannot change another reader's canonical draft",
       %{scope: home} do
    owner = %{role: :local_owner}
    workspace = Monolith.Workspaces.create_workspace!("Synthetic draft reader", actor: owner)

    membership =
      Mail.attach_account!(%{workspace_id: workspace.id, account_id: home.account_id},
        actor: owner
      )

    tenant = %{home | workspace_id: workspace.id, membership_id: membership.id}
    d = provisional(tenant)

    S.update(S.get(DraftLink, d.link_id), %{
      gmail_draft_id: "draft",
      gmail_message_id: "before",
      disposition: :linked
    })

    before_detach = observation(tenant, d)
    stale_missing = observation(tenant, d)
    assert {:ok, true} = Mail.unlink(workspace.id, home.account_id, membership.id, actor: owner)

    for {receipt, state, reason, ids} <- [
          {before_detach, :confirmed, nil,
           %{draft_id: "draft", message_id: "untrusted", thread_id: home.original_thread_id}},
          {stale_missing, :stopped, :not_found, %{}}
        ] do
      assert {:ok, [%{state: :stopped, reason: :revoked}]} =
               DraftBuffer.with_ownership(fn ->
                 S.transaction(fn -> WriteOutcomes.settle(receipt, state, reason, ids) end)
               end)
    end

    assert %{disposition: :linked, gmail_message_id: "before"} = S.get(DraftLink, d.link_id)
    older = observation(home, d)
    newer = observation(home, d)
    assert {:ok, [%{state: :confirmed}]} = publish_observation(newer, "fresh")
    assert {:ok, [%{state: :stopped, reason: :conflict}]} = publish_observation(older, "older")
    assert %{disposition: :linked, gmail_message_id: "fresh"} = S.get(DraftLink, d.link_id)
  end

  test "recent outcome limit is applied only to the exact origin and grant", %{
    account: a,
    scope: s,
    actor: actor
  } do
    key = reader(a, actor)
    assert %{attempt_id: home_id} = request(:trash, key, %{}, actor)
    peer = %{s | workspace_id: S.new_id(), membership_id: S.new_id()}
    inc = DraftBuffer.incarnation()

    for _ <- 1..21 do
      S.admit(peer, %{
        kind: :trash,
        state: :queued,
        incarnation: inc,
        lane: :gmail,
        id: S.new_id()
      })
    end

    assert %{recent: [%{attempt_id: ^home_id}]} = request(:links, key, %{}, actor)
  end

  test "unchanged observation is an exact send prerequisite; unclaimed owner loss is not an uncertain send",
       %{scope: scope} do
    row = TestMailWrite.with_preparing(scope, :send, &Function.identity/1)

    assert %{kind: :observe_draft, state: :confirmed} =
             proof = S.get(WriteAttempt, row.prerequisite_id)

    assert row.expected_draft_id == proof.draft_id and row.expected_message_id == proof.message_id
    assert S.count(Ash.Query.filter(WriteAttempt, kind in [:create, :update])) == 0
    WriteRecovery.recover(row)
    assert %{state: :stopped, reason: :not_attempted} = S.get(WriteAttempt, row.id)
    assert %{disposition: :linked, frozen_intent_id: nil} = S.get(DraftLink, row.link_id)
  end

  test "expired click and terminal receipt never authorize fresh admission", %{scope: s} do
    d = provisional(s)
    {:ok, issued} = S.transaction(fn -> S.issue(s, d) end)
    d = Map.merge(d, %{intent: issued.intent, save_id: S.new_id(), send_id: S.new_id()})

    Repo.update_all(from(i in SendIntent, where: i.id == ^issued.intent_id),
      set: [expires_at: DateTime.add(S.now(), -1)]
    )

    assert {:error, :expired} = S.transaction(fn -> S.consume(s, d) end)
    assert S.count(WriteAttempt) == 0
    WriteRecovery.sweep()
    row = TestMailWrite.with_claim(s, :send, &Function.identity/1)

    assert {:ok, [_]} =
             S.transaction(fn -> WriteOutcomes.settle(row, :unknown, :unknown, %{}) end)

    old = S.update(S.get(WriteAttempt, row.id), %{terminal_at: DateTime.add(S.now(), -86_401)})
    refute S.visible?(old)
    assert :ok = WriteExecution.perform(row.id, row.lane, row.job_id)
    WriteRecovery.sweep()
    assert %{disposition: :send_unknown} = S.get(DraftLink, row.link_id)
    assert is_nil(S.get(WriteAttempt, row.id))
  end

  defp install_writer(account) do
    TestGoogleWire.install()
    TestGoogleWire.env(:mail_write_provider, __MODULE__)
    TestGoogleWire.env(:synthetic_receipt_observer, self())
    :ok = Monolith.TestMailVault.put(account.credential_slot, "synthetic grant")
  end

  def observe("fixture-access", :labels, %{}), do: {:ok, [%{id: "Label_12", name: "synthetic"}]}

  def effect("fixture-access", :create_label, %{name: "synthetic"}) do
    with :ok <- DispatchGate.before_mutation() do
      send(
        Application.fetch_env!(:monolith, :synthetic_receipt_observer),
        :synthetic_label_created
      )

      {:ok, %{label_id: "Label_12"}}
    end
  end

  def effect("fixture-access", :important, %{desired: true}) do
    with :ok <- DispatchGate.before_mutation(), do: {:ok, %{}}
  end

  def effect(token, :send_draft, params),
    do: MailWriter.effect(token, :send_draft, params)

  defp observation(scope, d) do
    data = Map.merge(d, %{resume?: true, attempt_id: S.new_id()})
    {:ok, %{attempt_id: id}} = S.transaction(fn -> S.open(scope, data) end)

    S.update(S.get(WriteAttempt, id), %{
      state: :preparing,
      executor_token: S.new_id(),
      executor_incarnation: d.incarnation
    })
  end

  defp publish_observation(row, message) do
    ids = %{
      message_id: message,
      draft_id: row.expected_draft_id,
      thread_id: row.original_thread_id
    }

    DraftBuffer.with_ownership(fn ->
      S.transaction(fn -> WriteOutcomes.settle(row, :confirmed, nil, ids) end)
    end)
  end

  defp account do
    TestGoogleGrant.create!(%{
      subject: S.new_id(),
      email: S.new_id() <> "@example.invalid",
      write_enabled: true
    })
  end

  defp scope(a, digest),
    do: %{
      account_id: a.id,
      generation: a.generation,
      client_epoch: a.client_epoch,
      grant_version: a.grant_version,
      workspace_id: nil,
      membership_id: nil,
      session_digest: digest,
      original_thread_id: "thread-1",
      messages: [%{id: "older", eligible?: true, position: 1, sender: nil}],
      mailbox_revision: a.mailbox_revision
    }

  defp reader(account, actor), do: elem(staged_reader(account, actor), 1)

  defp staged_reader(account, actor) do
    data = %{
      "id" => "thread-1",
      "importance" => "mixed",
      "messages" => [
        %{"id" => "older", "draft" => false, "starred" => true},
        %{"id" => "draft", "draft" => true, "starred" => true},
        %{"id" => "unknown-star", "draft" => false, "starred" => nil}
      ]
    }

    ref = ViewData.put(data, self(), scope(account, actor.session_digest))
    %{binding: key} = Mail.mailbox_request!(:bind, %{ref: ref}, actor: actor)
    {ref, key}
  end

  defp request(cmd, key, params, actor),
    do: Mail.mailbox_request!(cmd, Map.put(params, :binding, key), actor: actor)

  defp provisional(s) do
    link =
      S.create(DraftLink, :open, %{
        id: S.new_id(),
        account_id: s.account_id,
        original_thread_id: s.original_thread_id,
        source_message_id: "older",
        kind: :reply
      })

    %{
      link_id: link.id,
      handle: S.new_id(),
      epoch: S.new_id(),
      incarnation: DraftBuffer.incarnation(),
      revision: 0,
      observed_message_id: nil,
      click_id: S.new_id()
    }
  end

  defp synthetic_claim(row),
    do:
      S.update(row, %{
        state: :claimed,
        executor_token: S.new_id(),
        executor_incarnation: row.incarnation,
        claimed_at: S.now()
      })
end
