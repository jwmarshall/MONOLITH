defmodule Monolith.Mail.DraftLink do
  @moduledoc "Canonical draft slot. A missing Google ID does not authorize another creation."
  use Ash.Resource,
    domain: Monolith.Mail,
    data_layer: AshSqlite.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  sqlite do
    repo Monolith.Repo
    table "mail_draft_links"

    custom_indexes do
      index [:account_id, :gmail_draft_id], unique: true, where: "gmail_draft_id IS NOT NULL"
      index [:account_id, :original_thread_id, :id]
      index [:disposition, :updated_at, :id]
    end
  end

  actions do
    defaults [:read, :destroy]

    create :open do
      accept [:id, :account_id, :source_message_id, :original_thread_id, :kind]
    end

    update :record do
      require_atomic? false
      atomic_upgrade? false

      accept [
        :disposition,
        :gmail_draft_id,
        :gmail_message_id,
        :head_revision,
        :confirmed_revision,
        :prerequisite_id,
        :active_save_id,
        :pending_save_id,
        :pending_revision,
        :frozen_intent_id,
        :first_unsaved_at,
        :last_edited_at,
        :due_at,
        :last_upload_started_at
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

    attribute :original_thread_id, :string,
      sensitive?: true,
      allow_nil?: false,
      constraints: [max_length: 128]

    attribute :source_message_id, :string,
      sensitive?: true,
      allow_nil?: false,
      constraints: [max_length: 128]

    attribute :kind, :atom,
      allow_nil?: false,
      constraints: [one_of: [:reply, :reply_all, :forward]]

    attribute :disposition, :atom,
      allow_nil?: false,
      default: :provisional,
      constraints: [
        one_of: [
          :provisional,
          :linked,
          :gone,
          :create_unknown,
          :send_unknown,
          :sent,
          :save_unknown
        ]
      ]

    attribute :row_version, :integer, allow_nil?: false, default: 0
    attribute :head_revision, :integer, allow_nil?: false, default: 0
    attribute :confirmed_revision, :integer
    attribute :gmail_draft_id, :string, sensitive?: true, constraints: [max_length: 128]
    attribute :gmail_message_id, :string, sensitive?: true, constraints: [max_length: 128]
    attribute :prerequisite_id, :uuid
    attribute :active_save_id, :uuid
    attribute :pending_save_id, :uuid
    attribute :pending_revision, :integer
    attribute :frozen_intent_id, :uuid
    attribute :first_unsaved_at, :utc_datetime_usec
    attribute :last_edited_at, :utc_datetime_usec
    attribute :due_at, :utc_datetime_usec
    attribute :last_upload_started_at, :utc_datetime_usec
    create_timestamp :created_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :account, Monolith.Mail.Account, allow_nil?: false
  end
end
