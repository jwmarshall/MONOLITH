defmodule Monolith.Mail do
  @moduledoc "Gmail connections, workspace-scoped reads and explicitly authorized mailbox effects."
  use Ash.Domain

  resources do
    resource Monolith.Mail.Account do
      define :list_accounts, action: :read
      define :get_account, action: :read, get_by: [:id]
      define :find_account, action: :read, get_by: [:subject], not_found_error?: false
      define :update_account, action: :status
    end

    resource Monolith.Mail.WorkspaceAccount do
      define :get_membership, action: :by_id, get_by: [:id], not_found_error?: false

      define :find_membership,
        action: :by_id,
        get_by: [:workspace_id, :account_id],
        not_found_error?: false

      define :workspace_accounts, action: :read, args: [:workspace_id]
      define :list_workspace_accounts, action: :directory
      define :attach_account, action: :attach
      define :detach_account, action: :detach
    end

    resource Monolith.Mail.CacheEntry
    resource Monolith.Mail.Disconnection
    resource Monolith.Mail.ReadRequest
    resource Monolith.Mail.DraftLink
    resource Monolith.Mail.SendIntent
    resource Monolith.Mail.WriteAttempt

    resource Monolith.Mail.Summary do
      define :home_summary, action: :home_summary
    end

    resource Monolith.Mail.Operation do
      define :mailbox_request, action: :mailbox_request, args: [:command, :params]
      define :perform_write, action: :perform_write, args: [:attempt_id, :lane, :job_id]
      define :link, action: :link, args: [:workspace_id, :account_id]
      define :unlink, action: :unlink, args: [:workspace_id, :account_id, :membership_id]
      define :disconnect, action: :disconnect, args: [:account_id]
      define :disconnect_status, action: :disconnect_status, args: [:account_id]
      define :finish_disconnect, action: :finish_disconnect, args: [:operation_id]
      define :request_read, action: :request_read
      define :read_status, action: :read_status, args: [:operation_id]
      define :cancel_read, action: :cancel_read, args: [:operation_id]
      define :perform_read, action: :perform_read, args: [:operation_id]
      define :check_credentials, action: :check_credentials, args: [:account_id, :generation]
      define :mail_page, action: :page, args: [:workspace_id, :account_id]
      define :thread, action: :thread, args: [:workspace_id, :account_id, :thread_id]
      define :account_page, action: :account_page, args: [:account_id]
      define :account_thread, action: :account_thread, args: [:account_id, :thread_id]

      define :attachment,
        action: :attachment,
        args: [:account_id, :thread_id, :message_id, :attachment_id]

      define :poll, action: :poll, args: [:account_id, :generation]
    end
  end

  defdelegate with_editor_ingress(bytes, fun), to: Monolith.Mail.DraftBuffer, as: :with_ingress
  defdelegate retire_editor_session(digest), to: Monolith.Mail.DraftBuffer, as: :retire_session
  defdelegate dispatch_scope(id, mode, command), to: Monolith.Mail.Writes
  defdelegate claim_dispatch(id, command), to: Monolith.Mail.WriteExecution
  defdelegate read_dispatch_current?(id, binding), to: Monolith.Mail.Reads, as: :dispatch_current?
  defdelegate attachment_current?(scope, actor), to: Monolith.Mail.Operations
  defdelegate enqueue_refresh(account), to: Monolith.Mail.PollWorker, as: :enqueue
  defdelegate notify_change(id), to: Monolith.Mail.Operations, as: :broadcast
end
