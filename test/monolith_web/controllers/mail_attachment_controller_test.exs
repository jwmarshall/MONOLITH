defmodule MonolithWeb.MailAttachmentControllerTest do
  use MonolithWeb.ConnCase, async: false

  alias Monolith.Mail
  alias Monolith.TestGoogleGrant

  @owner %{role: :local_owner}

  setup %{conn: conn} do
    {:ok, _pid} = Monolith.TestMail.start()
    previous_provider = Application.get_env(:monolith, :gmail_provider)
    previous_vault = Application.get_env(:monolith, :gmail_vault)
    Application.put_env(:monolith, :gmail_provider, Monolith.TestGoogle)
    Application.put_env(:monolith, :gmail_vault, Monolith.TestMailVault)

    on_exit(fn ->
      if previous_provider,
        do: Application.put_env(:monolith, :gmail_provider, previous_provider),
        else: Application.delete_env(:monolith, :gmail_provider)

      if previous_vault,
        do: Application.put_env(:monolith, :gmail_vault, previous_vault),
        else: Application.delete_env(:monolith, :gmail_vault)
    end)

    workspace = Monolith.Workspaces.create_workspace!("Attachment controller", actor: @owner)

    {:ok, account} =
      TestGoogleGrant.accept(
        workspace.id,
        %{subject: "attachment-subject", email: "attachment@example.invalid"},
        "attachment-token"
      )

    assert %{error: nil} = Mail.account_thread!(account.id, "same-id", actor: @owner)

    %{conn: conn, account: account, workspace: workspace}
  end

  test "attachment route requires owner unlock and returns safe explicit downloads", context do
    path = attachment_path(context.account.id) <> "?download=1"
    assert get(context.conn, path).status == 302

    conn = context.conn |> authenticate_owner() |> get(path)
    assert conn.status == 200
    assert conn.resp_body == "synthetic file"
    assert get_resp_header(conn, "content-type") == ["application/octet-stream"]
    assert get_resp_header(conn, "content-disposition") == [~s(attachment; filename="note.txt")]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]

    assert {:attachment, "access:attachment-token", "message", "part-a"} in Monolith.TestMail.calls()
  end

  test "an old workspace download cannot use a replacement membership", context do
    %{account: a, workspace: ws} = context
    member = Mail.find_membership!(ws.id, a.id, actor: @owner)

    path =
      attachment_path(a.id) <> "?" <> URI.encode_query(%{workspace: ws.id, membership: member.id})

    assert Mail.unlink!(ws.id, a.id, member.id, actor: @owner)
    assert Mail.link!(ws.id, a.id, actor: @owner)
    refute Mail.unlink!(ws.id, a.id, member.id, actor: @owner)
    refute Mail.find_membership!(ws.id, a.id, actor: @owner).id == member.id
    conn = context.conn |> authenticate_owner() |> get(path)
    assert conn.status == 404
    refute Enum.any?(Monolith.TestMail.calls(), &match?({:attachment, _, _, _}, &1))
  end

  test "a response already in flight cannot disclose bytes after a mailbox change", context do
    %{account: account, conn: conn} = context
    path = attachment_path(account.id)
    conn = authenticate_owner(conn)
    Monolith.TestMail.response({:wait_attachment, self()})
    download = Task.async(fn -> get(conn, path) end)
    assert_receive {:attachment_waiting, provider}, 2_000

    # A filing confirmed in another tab invalidates the authorization derived
    # from the cached message while its attachment is already being fetched.
    assert {:ok, :ok} =
             Ash.transact(Mail.Account, fn ->
               Mail.MailboxRevision.invalidate(account.id, account.generation)
             end)

    send(provider, :continue)
    response = Task.await(download)
    assert response.status == 404
    assert get_resp_header(response, "cache-control") == ["no-store"]
    refute response.resp_body =~ "synthetic file"
    assert get_resp_header(response, "content-disposition") == []
  end

  test "unlisted attachment IDs do not trigger provider fetch", context do
    path = attachment_path(context.account.id, "not-listed")
    conn = context.conn |> authenticate_owner() |> get(path)
    assert conn.status == 404
    refute Enum.any?(Monolith.TestMail.calls(), &match?({:attachment, _, _, _}, &1))
  end

  defp attachment_path(account_id, attachment_id \\ "part-a") do
    "/accounts/#{account_id}/mail/threads/same-id/messages/message/attachments/#{attachment_id}"
  end
end
