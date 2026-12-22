defmodule Monolith.MailEditorPagesTest do
  use Monolith.DataCase, async: false

  alias Monolith.Integrations.Google.{MailBytes, MailEntity}
  alias Monolith.Mail.EditorPages
  alias Monolith.MailCompositionFixture, as: F

  setup do: F.setup_reader()

  test "a lost or reordered page cannot save a partial edit; completing the same upload preserves all formatting and recipients",
       c do
    {editor, initial} = F.open(c.reader)
    lines = Enum.map(1..230, &"Review finding #{&1}: café")
    model = %{F.authored(initial) | "body" => Enum.flat_map(lines, &F.body(&1, "bold"))}
    {first, cursor, _} = EditorPages.page(EditorPages.start(model))
    {last, [], _} = EditorPages.page(cursor)
    assert length(first) == 4096 and last != []
    upload = begin_upload(c.reader, editor, [first, last])
    assert %{error: :stale_page} = append(c.reader, editor, upload, 1, last)
    assert %{page: 0, status: :staged} = append(c.reader, editor, upload, 0, first)
    assert %{error: :stale_page} = append(c.reader, editor, upload, 0, first)
    assert %{error: :incomplete} = seal(c.reader, editor, upload)
    assert %{error: :conflict} = F.prepare(c.reader, editor)
    assert_no_save(c.reader, editor)
    assert %{page: 1, status: :staged} = append(c.reader, editor, upload, 1, last)
    assert %{revision: 1, status: :acknowledged} = ack = seal(c.reader, editor, upload)
    assert ^ack = seal(c.reader, editor, upload)

    # Restart hydration after a dropped continuation. Pages from the old
    # presentation cannot be spliced in or make an incomplete review sendable.
    old = manifest(c.reader, ack)
    %{cursor: lost_cursor} = part(c.reader, ack, old.presentation, old.cursor)
    assert %{pages: 2} = fresh = manifest(c.reader, ack)
    assert %{error: :stale_page} = part(c.reader, ack, old.presentation, lost_cursor)

    assert %{page: 0, items: ^first, cursor: next} =
             part(c.reader, ack, fresh.presentation, fresh.cursor)

    assert %{error: :conflict} = F.prepare(c.reader, ack)
    assert %{page: 1, items: ^last, cursor: nil} = part(c.reader, ack, fresh.presentation, next)

    %{attempt_id: save} = F.recent(c.reader, :create, :queued)
    F.perform(save)
    assert %{state: :confirmed} = F.status(c.reader, save)
    assert [{:open, :create}, {:media, "create", raw}] = F.Gmail.events(c.peer)
    assert raw =~ "Bcc: blind@example.test\r\n"
    [plain, html] = MailEntity.parse(MailBytes.new([raw]), :resume).children
    assert decoded(plain) == Enum.join(lines, "\r\n\r\n")
    assert decoded(html) == Enum.map_join(lines, &"<p><strong>#{&1}</strong></p>")
  end

  test "malformed structural pages do not replace the acknowledged body or open a new autosave slot",
       c do
    {editor, initial} = F.open(c.reader)
    confirmed = F.authored(initial)
    ack = F.edit(c.reader, editor, confirmed)
    %{attempt_id: save} = F.recent(c.reader, :create, :queued)
    F.perform(save)
    assert %{state: :confirmed} = F.status(c.reader, save)
    {saved_editor, ^confirmed} = F.presentation(c.reader, ack)
    preexisting = F.Gmail.events(c.peer)

    corrected = %{confirmed | "bcc" => []}
    {records, [], _} = EditorPages.page(EditorPages.start(corrected))
    # Invalid records must not consume the expected page number. A well-formed
    # stream ending halfway through an object still cannot be sealed.
    truncated = Enum.drop(records, -1)
    upload = begin_upload(c.reader, saved_editor, [truncated])

    for broken <- [
          [],
          [["object"], ["array"]],
          [["object"], ["key", "bcc"], ["end"]],
          [["object"], ["value", "oops"]],
          [["key", "bcc"]],
          records ++ [["array"]]
        ] do
      assert %{error: reason} = append(c.reader, saved_editor, upload, 0, broken)
      assert reason in [:invalid_model, :stale_page]
    end

    assert %{status: :staged} = append(c.reader, saved_editor, upload, 0, truncated)
    assert %{error: :invalid_model} = seal(c.reader, saved_editor, upload)
    assert {%{revision: 1, sequence: 1}, ^confirmed} = F.presentation(c.reader, saved_editor)
    assert %{recent: recent} = F.command(c.reader, :links)

    assert Enum.map(recent, &{&1.kind, &1.state}) |> Enum.sort() == [
             {:create, :confirmed},
             {:inspect_source, :confirmed}
           ]

    assert F.Gmail.events(c.peer) == preexisting
    assert %{revision: 2} = F.edit(c.reader, saved_editor, corrected)
    assert %{state: :queued} = F.recent(c.reader, :update, :queued)
  end

  defp decoded(part), do: part |> MailEntity.decoded() |> IO.iodata_to_binary()

  defp begin_upload(reader, editor, pages) do
    bytes = Enum.sum_by(pages, fn page -> :erlang.iolist_size(Jason.encode_to_iodata!(page)) end)

    assert %{snapshot: snapshot, sequence: sequence} =
             F.command(reader, :begin_edit, editor, %{
               "base_revision" => editor.revision,
               "observed_message_id" => editor.observed_message_id,
               "sequence" => editor.sequence + 1,
               "pages" => length(pages),
               "bytes" => bytes
             })

    %{"snapshot" => snapshot, "sequence" => sequence}
  end

  defp append(reader, editor, upload, index, records),
    do:
      F.command(
        reader,
        :edit_page,
        editor,
        Map.merge(upload, %{"page" => index, "items" => records})
      )

  defp seal(reader, editor, upload), do: F.command(reader, :seal_edit, editor, upload)
  defp manifest(reader, editor), do: F.command(reader, :editor_presentation, editor)

  defp part(reader, editor, presentation, cursor),
    do:
      F.command(reader, :editor_presentation, editor, %{
        "presentation" => presentation,
        "cursor" => cursor
      })

  defp assert_no_save(reader, editor) do
    assert %{revision: 0, sequence: 0} = F.command(reader, :editor_status, editor)
    assert %{recent: [%{kind: :inspect_source, state: :confirmed}]} = F.command(reader, :links)
  end
end
