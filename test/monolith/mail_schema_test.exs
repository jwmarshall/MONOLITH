defmodule Monolith.MailSchemaTest do
  use Monolith.DataCase, async: false

  alias Monolith.Mail.{DraftLink, WriteAttempt}
  alias Monolith.TestGoogleGrant

  @writer %{role: :mail_writer}

  setup do
    account = TestGoogleGrant.create!(%{subject: "schema-owner", email: "schema@example.test"})
    {:ok, account: account}
  end

  test "separate compositions from one source remain independent; an accepted Gmail ID cannot move",
       %{account: account} do
    first = link(account)
    second = link(account)

    first =
      record!(first, %{
        gmail_draft_id: "d-1",
        gmail_message_id: "m-1",
        disposition: :linked,
        head_revision: 2
      })

    assert {:error, _} =
             record(second, %{
               gmail_draft_id: "d-1",
               gmail_message_id: "m-1",
               disposition: :linked
             })

    assert {:error, _} = record(first, %{gmail_draft_id: "d-2"})
    assert {:error, _} = record(first, %{head_revision: 1})

    assert %{gmail_draft_id: "d-1", head_revision: 2} =
             Ash.get!(DraftLink, first.id, actor: @writer)

    assert %{gmail_draft_id: nil} = Ash.get!(DraftLink, second.id, actor: @writer)
  end

  test "each draft admits only one waiting successor even when another editor opens the same message",
       %{account: a} do
    first = link(a)
    second = link(a)

    attrs = %{
      account_id: a.id,
      original_thread_id: "thread",
      source_message_id: "source",
      link_id: first.id,
      generation: a.generation,
      grant_version: a.grant_version,
      client_epoch: a.client_epoch,
      session_digest: String.duplicate("a", 64),
      lane: :gmail_media,
      kind: :create,
      compose_kind: :reply,
      revision: 1,
      state: :queued,
      incarnation: Ash.UUID.generate(),
      editor_handle_id: Ash.UUID.generate(),
      attachment_epoch: Ash.UUID.generate()
    }

    assert {:ok, _} = admit(attrs)
    pending = %{attrs | state: :blocked, revision: 2}
    assert {:ok, _} = admit(pending)
    assert {:error, _} = admit(%{pending | revision: 3, editor_handle_id: Ash.UUID.generate()})
    assert {:ok, _} = admit(%{pending | link_id: second.id})
  end

  defp link(account) do
    DraftLink
    |> Ash.Changeset.for_create(
      :open,
      %{
        account_id: account.id,
        original_thread_id: "thread",
        source_message_id: "source",
        kind: :reply
      },
      actor: @writer
    )
    |> Ash.create!()
  end

  defp record(row, attrs),
    do: row |> Ash.Changeset.for_update(:record, attrs, actor: @writer) |> Ash.update()

  defp record!(row, attrs) do
    {:ok, changed} = record(row, attrs)
    changed
  end

  defp admit(attrs),
    do: WriteAttempt |> Ash.Changeset.for_create(:admit, attrs, actor: @writer) |> Ash.create()
end
