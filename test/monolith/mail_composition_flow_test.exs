defmodule Monolith.MailCompositionFlowTest do
  use Monolith.DataCase, async: false

  import Monolith.MailCompositionFixture

  alias Monolith.Mail.{MediaWorker, WriteRecovery}
  alias Monolith.MailCompositionFixture.Gmail

  setup do: setup_reader()

  test "a click behind the prior autosave sends only the final reviewed bytes", c do
    {editor, model} = open(c.reader)
    assert model["to"] == ["desk@example.test"] and model["cc"] == []
    assert model["source"] == "Message 1 · Alice"
    first = authored(model)
    ack = edit(c.reader, editor, first)
    create = recent(c.reader, :create, :queued)
    Gmail.hold_create(c.peer)
    saving = Task.async(fn -> perform(create.attempt_id) end)
    assert_receive {:create_transmitted, wire}, 8_000

    final = %{first | "cc" => [], "body" => body("Final review", "italic")}
    ack = edit(c.reader, ack, final)
    %{attempt_id: sent, prerequisite_id: update, state: :blocked} = click(c.reader, ack)
    assert status(c.reader, update).state == :blocked
    assert job(sent) == nil and job(update) == nil
    send(wire, :return_response)
    Task.await(saving)
    assert status(c.reader, create.attempt_id).state == :confirmed
    assert status(c.reader, update).state == :queued and job(sent) == nil
    perform(update)
    assert status(c.reader, update).state == :confirmed
    assert status(c.reader, sent).state == :queued
    %{id: "contained-2", raw: rendition} = Gmail.draft(c.peer)
    send_job = perform(sent)
    assert status(c.reader, sent).state == :confirmed
    assert :ok = MediaWorker.perform(send_job)

    assert [
             {:open, :create},
             {:media, "create", initial},
             {:compare, "contained-1"},
             {:open, :update},
             {:compare, "contained-1"},
             {:media, "update", saved},
             {:compare, "contained-2"},
             {:open, :send},
             {:compare, "contained-2"},
             {:media, "send", transmitted}
           ] = Gmail.events(c.peer)

    assert saved == transmitted and saved != initial and saved != rendition
    assert_message(initial, ["copy@example.test"], "Autosaved review", "strong")
    assert_message(transmitted, [], "Final review", "em")
  end

  test "a confirmed prerequisite survives failure to enqueue its Send without replay", c do
    {editor, model} = open(c.reader)
    ack = edit(c.reader, editor, authored(model))
    %{attempt_id: sent, prerequisite_id: create, state: :blocked} = click(c.reader, ack)

    Gmail.hold_create(c.peer)
    saving = Task.async(fn -> perform(create) end)
    assert_receive {:create_transmitted, wire}, 8_000
    assert %{id: "contained-1"} = Gmail.draft(c.peer)

    # Gmail has applied the actual uploaded bytes, but has not returned its
    # response yet. Only the dependent job's queued receipt write can fail.
    Repo.query!("""
    CREATE TEMP TRIGGER stop_send BEFORE UPDATE OF state ON mail_write_attempts
    WHEN NEW.kind = 'send' AND NEW.state = 'queued'
    BEGIN SELECT RAISE(ABORT,'synthetic send enqueue rollback'); END
    """)

    send(wire, :return_response)
    create_job = Task.await(saving)
    assert %{state: :confirmed} = status(c.reader, create)
    assert %{state: :stopped, reason: :not_attempted} = status(c.reader, sent)
    assert job(sent) == nil
    Repo.query!("DROP TRIGGER stop_send")
    WriteRecovery.sweep()
    assert :ok = MediaWorker.perform(create_job)
    assert job(sent) == nil
    assert [{:open, :create}, {:media, "create", _}] = Gmail.events(c.peer)
  end

  test "a fresh owner session resumes the current Gmail rendition and sends it without another save",
       c do
    {reader, editor, model} = resumed(c)
    assert model["to"] == ["outside@example.test"] and model["subject"] == "External review"
    assert model["source"] == "Message 1 · Alice"

    assert model["body"] == [
             %{
               "type" => "p",
               "gap" => 0,
               "children" => [%{"type" => "text", "text" => "Outside copy."}]
             }
           ]

    assert editor.observed_message_id == "external-version"
    %{raw: observed} = Gmail.draft(c.peer)
    %{attempt_id: proof} = recent(reader, :observe_draft, :confirmed)
    assert %{state: :queued, attempt_id: sent, prerequisite_id: ^proof} = click(reader, editor)
    perform(sent)
    assert status(reader, sent).state == :confirmed

    assert [
             {:open, :create},
             {:media, "create", _},
             {:observe, "external-version"},
             {:compare, "external-version"},
             {:open, :send},
             {:compare, "external-version"},
             {:media, "send", ^observed}
           ] = Gmail.events(c.peer)
  end

  for path <- [:ordinary_save, :dependent_send, :observed_send] do
    @path path
    test "#{path}: a version changed between initiation and the final request is never overwritten or sent",
         c do
      {reader, editor, model} = resumed(c)
      {attempt, dependent, ack, expected} = admit_conflict(@path, reader, editor, model)

      # The first minimal check succeeds. Only the check immediately before
      # the effective terminal PUT can catch this other Gmail client's edit.
      Gmail.change_at_open(c.peer)
      perform(attempt)
      assert %{reason: :conflict, state: state} = status(reader, attempt)
      assert state in [:stopped, :rejected]
      assert %{status: :conflict} = command(reader, :editor_status, ack)
      assert {%{read_only: true}, ^expected} = presentation(reader, ack)
      assert %{error: :conflict} = prepare(reader, ack)
      assert_dependency_stopped(reader, dependent)
      assert %{id: "external-newer", raw: current} = Gmail.draft(c.peer)
      assert String.ends_with?(current, "Newer outside copy.")

      op = if @path == :observed_send, do: :send, else: :update

      assert [
               {:open, :create},
               {:media, "create", _},
               {:observe, "external-version"},
               {:compare, "external-version"},
               {:open, ^op},
               {:compare, "external-newer"}
             ] = Gmail.events(c.peer)
    end
  end

  defp admit_conflict(:observed_send, reader, editor, model) do
    %{attempt_id: id, state: :queued} = click(reader, editor)
    {id, nil, editor, model}
  end

  defp admit_conflict(:ordinary_save, reader, editor, model) do
    changed = authored(model)
    ack = edit(reader, editor, changed)
    {recent(reader, :update, :queued).attempt_id, nil, ack, changed}
  end

  defp admit_conflict(:dependent_send, reader, editor, model) do
    changed = authored(model)
    ack = edit(reader, editor, changed)
    %{prerequisite_id: save, attempt_id: send, state: :blocked} = click(reader, ack)
    {save, send, ack, changed}
  end
end
