defmodule Monolith.Mail.WriteAttempt do
  @moduledoc "One effect or authenticated observation; never stores mail content or replayable inputs."
  use Ash.Resource,
    domain: Monolith.Mail,
    data_layer: AshSqlite.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  sqlite do
    repo Monolith.Repo
    table "mail_write_attempts"

    custom_indexes do
      index [:job_id], unique: true, where: "job_id IS NOT NULL"

      index [:link_id],
        name: "mail_active_save",
        unique: true,
        where: "kind IN ('create','update') AND state IN ('queued','preparing','claimed')"

      index [:link_id],
        name: "mail_one_blocked_save",
        unique: true,
        where: "kind IN ('create','update') AND state = 'blocked'"

      index [:link_id],
        name: "mail_active_send",
        unique: true,
        where: "kind = 'send' AND state IN ('blocked','queued','preparing','claimed')"

      index [:intent_id], unique: true, where: "intent_id IS NOT NULL"
      index [:prerequisite_id, :intent_id], unique: true, where: "intent_id IS NOT NULL"
      index [:prerequisite_id, :state, :id]
      index [:lane, :state, :account_id]
      index [:state, :terminal_at, :id]
      index [:incarnation, :state, :created_at, :id]
      index [:account_id, :original_thread_id, :id]
      index [:link_id, :id]
    end
  end

  actions do
    defaults [:read, :destroy]

    create :admit do
      accept [
        :id,
        :link_id,
        :account_id,
        :original_thread_id,
        :source_message_id,
        :lane,
        :kind,
        :compose_kind,
        :generation,
        :grant_version,
        :client_epoch,
        :workspace_id,
        :membership_id,
        :session_digest,
        :incarnation,
        :editor_handle_id,
        :attachment_epoch,
        :revision,
        :expected_draft_id,
        :expected_message_id,
        :expected_link_version,
        :mailbox_revision,
        :intent_id,
        :prerequisite_id,
        :state,
        :label_id,
        :desired,
        :due_at,
        :large_media
      ]
    end

    update :record do
      require_atomic? false
      atomic_upgrade? false

      accept [
        :kind,
        :revision,
        :state,
        :job_id,
        :prerequisite_id,
        :expected_draft_id,
        :expected_message_id,
        :executor_token,
        :executor_incarnation,
        :claimed_at,
        :label_id,
        :draft_id,
        :message_id,
        :thread_id,
        :reason,
        :terminal_at,
        :due_at,
        :large_media
      ]

      change optimistic_lock(:row_version)
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_attribute_equals(:role, :mail_writer)
    end
  end

  attributes do
    uuid_primary_key :id, writable?: true
    attribute :lane, :atom, allow_nil?: false, constraints: [one_of: [:gmail, :gmail_media]]

    attribute :kind, :atom,
      allow_nil?: false,
      constraints: [
        one_of: [
          :labels,
          :create_label,
          :apply_label,
          :important,
          :spam,
          :trash,
          :star,
          :inspect_source,
          :observe_draft,
          :create,
          :update,
          :send
        ]
      ]

    attribute :compose_kind, :atom, constraints: [one_of: [:reply, :reply_all, :forward]]

    attribute :original_thread_id, :string,
      sensitive?: true,
      allow_nil?: false,
      constraints: [max_length: 128]

    attribute :source_message_id, :string, sensitive?: true, constraints: [max_length: 128]
    attribute :generation, :uuid, allow_nil?: false
    attribute :grant_version, :uuid, allow_nil?: false
    attribute :client_epoch, :uuid, allow_nil?: false
    attribute :workspace_id, :uuid
    attribute :membership_id, :uuid

    attribute :session_digest, :string,
      sensitive?: true,
      allow_nil?: false,
      constraints: [match: ~r/\A[0-9a-f]{64}\z/]

    attribute :incarnation, :uuid, allow_nil?: false
    attribute :editor_handle_id, :uuid
    attribute :attachment_epoch, :uuid
    attribute :revision, :integer
    attribute :expected_draft_id, :string, sensitive?: true, constraints: [max_length: 128]
    attribute :expected_message_id, :string, sensitive?: true, constraints: [max_length: 128]
    attribute :expected_link_version, :integer
    attribute :mailbox_revision, :integer, constraints: [min: 0]
    attribute :large_media, :boolean, allow_nil?: false, default: false

    attribute :state, :atom,
      allow_nil?: false,
      constraints: [
        one_of: [
          :blocked,
          :queued,
          :preparing,
          :claimed,
          :confirmed,
          :stopped,
          :rejected,
          :unknown
        ]
      ]

    attribute :job_id, :integer
    attribute :row_version, :integer, allow_nil?: false, default: 0
    attribute :executor_incarnation, :uuid
    attribute :executor_token, :uuid, sensitive?: true
    attribute :claimed_at, :utc_datetime_usec
    attribute :due_at, :utc_datetime_usec
    attribute :draft_id, :string, sensitive?: true, constraints: [max_length: 128]
    attribute :message_id, :string, sensitive?: true, constraints: [max_length: 128]
    attribute :thread_id, :string, sensitive?: true, constraints: [max_length: 128]
    attribute :label_id, :string, sensitive?: true, constraints: [max_length: 128]
    attribute :desired, :boolean
    attribute :reason, :atom
    attribute :terminal_at, :utc_datetime_usec
    create_timestamp :created_at
  end

  relationships do
    belongs_to :account, Monolith.Mail.Account, allow_nil?: false
    belongs_to :link, Monolith.Mail.DraftLink
    belongs_to :intent, Monolith.Mail.SendIntent
    belongs_to :prerequisite, __MODULE__
  end
end
