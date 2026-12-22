defmodule Monolith.MailCompositionFailuresTest do
  use Monolith.DataCase, async: false

  import Monolith.MailCompositionFixture

  alias Monolith.Mail.MediaWorker
  alias Monolith.MailCompositionFixture.Gmail

  setup do: setup_reader()

  test "an HTTP 413 before media keeps the attached draft editable; saving the removal never revives Send",
       c do
    {reader, editor, model} = resumed(c, &Gmail.replace_with_file/1)
    assert [%{"name" => "review.txt", "size" => 8, "removed" => false} = file] = model["files"]
    original = Gmail.draft(c.peer)
    reviewed = authored(model)
    ack = edit(reader, editor, reviewed)
    %{state: :blocked, attempt_id: sent, prerequisite_id: update} = click(reader, ack)
    Gmail.hold_initiation(c.peer)
    saving = Task.async(fn -> perform(update) end)
    assert_receive {:initiation, peer, :update, original_size}, 8_000
    send(peer, {:refuse, 413})
    rejected = Task.await(saving)

    assert %{state: :rejected, reason: :too_large} = status(reader, update)
    assert_dependency_stopped(reader, sent)
    assert {%{status: :save_refused, read_only: false}, ^reviewed} = presentation(reader, ack)
    assert Gmail.draft(c.peer) == original
    assert :ok = MediaWorker.perform(rejected)
    assert %{error: :conflict} = prepare(reader, ack)

    # The Retry Save gesture for changed input seals its new visible snapshot;
    # retry_save is only for a byte-identical resubmission of the refused edit.
    corrected = %{reviewed | "files" => [%{file | "removed" => true}]}
    next = edit(reader, ack, corrected)
    %{attempt_id: replacement} = recent(reader, :update, :queued)
    assert replacement != update
    perform(replacement)
    assert %{state: :confirmed} = status(reader, replacement)
    assert %{confirmed_revision: revision} = command(reader, :editor_status, next)
    assert revision == next.revision
    assert_dependency_stopped(reader, sent)

    assert [
             {:open, :create},
             {:media, "create", _},
             {:observe, "external-version"},
             {:compare, "external-version"},
             {:open, :update},
             {:compare, "external-version"},
             {:open, :update},
             {:compare, "external-version"},
             {:media, "update", bytes}
           ] = Gmail.events(c.peer)

    assert byte_size(bytes) < original_size
    refute bytes =~ "review.txt"
    assert_message(bytes, ["copy@example.test"], "Autosaved review", "strong")
  end

  test "a refused first create stops its newer update and Send; explicit retry creates only the latest edit",
       c do
    branch = blocked_revisions(c, :refused)
    %{reader: r, peer: peer} = c
    %{first: first, newer: newer, sent: sent, ack: ack, latest: latest} = branch
    assert %{state: :rejected, reason: :rate_limited} = status(r, first)
    assert_dependency_stopped(r, newer)
    assert_dependency_stopped(r, sent)

    assert {%{status: :save_refused, read_only: false, revision: 2}, ^latest} =
             presentation(r, ack)

    assert %{error: :conflict} = prepare(r, ack)
    assert is_nil(Gmail.draft(peer))
    assert [{:open, :create}] = Gmail.events(peer)

    assert %{status: :acknowledged, revision: 2} = retry(r, ack)
    %{attempt_id: create} = recent(r, :create, :queued)
    refute create in [first, newer]
    perform(create)
    assert %{state: :confirmed} = status(r, create)
    assert %{confirmed_revision: 2} = command(r, :editor_status, ack)
    assert_dependency_stopped(r, sent)
    assert [{:open, :create}, {:open, :create}, {:media, "create", bytes}] = Gmail.events(peer)
    assert_message(bytes, [], "Latest reviewed edit", "em")
  end

  test "an applied first create without a verifiable receipt leaves the latest edit copyable and cannot be replayed",
       c do
    branch = blocked_revisions(c, :unknown)
    %{reader: r, peer: peer} = c
    %{first: first, newer: newer, sent: sent, ack: ack, latest: latest} = branch
    assert %{state: :unknown} = status(r, first)
    assert_dependency_stopped(r, newer)
    assert_dependency_stopped(r, sent)

    assert {%{status: :save_unknown, read_only: true, revision: 2}, ^latest} =
             presentation(r, ack)

    assert %{links: [%{link_id: link, disposition: :create_unknown}]} = command(r, :links)
    assert link == ack.link_id
    assert %{error: :conflict} = retry(r, ack)
    assert %{error: :conflict} = prepare(r, ack)
    assert %{id: "contained-1", raw: bytes} = Gmail.draft(peer)
    assert [{:open, :create}, {:media, "create", ^bytes}] = Gmail.events(peer)
    assert_message(bytes, ["copy@example.test"], "Autosaved review", "strong")
  end

  defp blocked_revisions(%{reader: r, peer: peer}, failure) do
    {editor, model} = open(r)
    first_model = authored(model)
    first_ack = edit(r, editor, first_model)
    %{attempt_id: first} = recent(r, :create, :queued)
    if failure == :refused, do: Gmail.hold_initiation(peer), else: Gmail.hold_create(peer)
    saving = Task.async(fn -> perform(first) end)

    {wire, reply} =
      case failure do
        :refused ->
          assert_receive {:initiation, wire, :create, _}, 8_000
          {wire, {:refuse, 429}}

        :unknown ->
          assert_receive {:create_transmitted, wire}, 8_000
          {wire, :omit_resource}
      end

    latest = %{first_model | "body" => body("Latest reviewed edit", "italic"), "cc" => []}
    ack = edit(r, first_ack, latest)
    assert %{revision: 2} = ack
    %{attempt_id: newer} = recent(r, :update, :blocked)
    assert %{state: :claimed} = status(r, first)
    assert %{state: :blocked, prerequisite_id: ^newer, attempt_id: sent} = click(r, ack)
    assert is_nil(job(newer)) and is_nil(job(sent))
    send(wire, reply)
    finished = Task.await(saving)
    assert :ok = MediaWorker.perform(finished)
    %{first: first, newer: newer, sent: sent, ack: ack, latest: latest}
  end

  defp retry(reader, ack),
    do:
      command(reader, :retry_save, ack, %{
        "sequence" => ack.sequence,
        "revision" => ack.revision,
        "snapshot" => ack.snapshot
      })
end
