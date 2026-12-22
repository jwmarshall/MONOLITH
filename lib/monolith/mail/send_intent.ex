defmodule Monolith.Mail.SendIntent do
  @moduledoc "Digest-only one-use gesture authorization with a non-renewable deadline."
  use Ash.Resource,
    domain: Monolith.Mail,
    data_layer: AshSqlite.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  sqlite do
    repo Monolith.Repo
    table "mail_send_intents"

    custom_indexes do
      index [:verifier], unique: true
      index [:editor_handle_id, :attachment_epoch, :click_id], unique: true
      index [:link_id], unique: true, where: "state = 'issued'"
      index [:send_attempt_id], unique: true, where: "send_attempt_id IS NOT NULL"
      index [:state, :expires_at, :id]
    end
  end

  actions do
    defaults [:read, :destroy]

    create :issue do
      accept [
        :id,
        :verifier,
        :link_id,
        :account_id,
        :original_thread_id,
        :source_message_id,
        :click_id,
        :editor_handle_id,
        :attachment_epoch,
        :incarnation,
        :session_digest,
        :generation,
        :grant_version,
        :client_epoch,
        :workspace_id,
        :membership_id,
        :revision,
        :expected_draft_id,
        :expected_message_id,
        :proof_id,
        :reserved_slots,
        :expires_at
      ]
    end

    update :record do
      require_atomic? false
      atomic_upgrade? false
      accept [:state, :send_attempt_id, :reserved_slots]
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
    attribute :verifier, :binary, sensitive?: true, allow_nil?: false
    attribute :click_id, :uuid, allow_nil?: false
    attribute :editor_handle_id, :uuid, allow_nil?: false
    attribute :attachment_epoch, :uuid, allow_nil?: false
    attribute :incarnation, :uuid, allow_nil?: false

    attribute :session_digest, :string,
      sensitive?: true,
      allow_nil?: false,
      constraints: [match: ~r/\A[0-9a-f]{64}\z/]

    attribute :original_thread_id, :string,
      sensitive?: true,
      allow_nil?: false,
      constraints: [max_length: 128]

    attribute :source_message_id, :string,
      sensitive?: true,
      allow_nil?: false,
      constraints: [max_length: 128]

    attribute :generation, :uuid, allow_nil?: false
    attribute :grant_version, :uuid, allow_nil?: false
    attribute :client_epoch, :uuid, allow_nil?: false
    attribute :workspace_id, :uuid
    attribute :membership_id, :uuid
    attribute :revision, :integer, allow_nil?: false
    attribute :proof_id, :uuid
    attribute :expected_draft_id, :string, sensitive?: true, constraints: [max_length: 128]
    attribute :expected_message_id, :string, sensitive?: true, constraints: [max_length: 128]

    attribute :state, :atom,
      allow_nil?: false,
      default: :issued,
      constraints: [one_of: [:issued, :used, :expired, :retired]]

    attribute :row_version, :integer, allow_nil?: false, default: 0
    attribute :reserved_slots, :integer, allow_nil?: false, constraints: [min: 0, max: 2]
    attribute :send_attempt_id, :uuid
    attribute :expires_at, :utc_datetime_usec, allow_nil?: false
    create_timestamp :issued_at
  end

  relationships do
    belongs_to :link, Monolith.Mail.DraftLink, allow_nil?: false
    belongs_to :account, Monolith.Mail.Account, allow_nil?: false
  end
end
