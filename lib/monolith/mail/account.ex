defmodule Monolith.Mail.Account do
  @moduledoc "A Google identity, never a MONOLITH owner. Credentials live in Keychain."
  use Ash.Resource,
    domain: Monolith.Mail,
    primary_read_warning?: false,
    data_layer: AshSqlite.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  sqlite do
    repo Monolith.Repo
    table "gmail_accounts"
  end

  actions do
    read :read do
      primary? true
      prepare build(sort: [email: :asc])
    end

    read :client_accounts do
      filter expr(status != :disconnected)
    end

    read :scoped do
      argument :account_id, :uuid, allow_nil?: false
      filter expr(id == ^arg(:account_id))
    end

    create :connect do
      accept [
        :id,
        :subject,
        :email,
        :generation,
        :calendar_enabled,
        :write_enabled,
        :grant_version,
        :client_epoch,
        :credential_slot,
        :credential_version
      ]

      change set_attribute(:status, :ready)
      change set_attribute(:last_error, nil)
      change set_attribute(:inbox_unread_count, nil)
      change set_attribute(:inbox_unread_recent_count, nil)
      change set_attribute(:inbox_unread_at, nil)
      change set_attribute(:inbox_unread_error, nil)
      change set_attribute(:next_poll_at, &DateTime.utc_now/0)
    end

    update :suspend_client do
      accept []
      argument :new_generation, :uuid, allow_nil?: false
      change filter(expr(status != :disconnected))
      change set_attribute(:generation, arg(:new_generation))
      change set_attribute(:grant_version, arg(:new_generation))
      change set_attribute(:status, :reconnect)
      change set_attribute(:last_error, :reconnect)
      change set_attribute(:write_enabled, false)
      change set_attribute(:calendar_enabled, false)
      change set_attribute(:inbox_unread_count, nil)
      change set_attribute(:inbox_unread_recent_count, nil)
      change set_attribute(:inbox_unread_at, nil)
      change set_attribute(:inbox_unread_error, nil)
      change set_attribute(:last_success_at, nil)
    end

    update :publish_grant do
      argument :expected_generation, :uuid, allow_nil?: false
      argument :expected_version, :integer, allow_nil?: false
      argument :expected_slot, :uuid
      argument :expected_epoch, :uuid

      accept [
        :email,
        :generation,
        :grant_version,
        :calendar_enabled,
        :write_enabled,
        :client_epoch,
        :credential_slot,
        :credential_version,
        :status,
        :last_error,
        :next_poll_at,
        :last_success_at,
        :inbox_unread_count,
        :inbox_unread_recent_count,
        :inbox_unread_at,
        :inbox_unread_error
      ]

      change filter(
               expr(
                 generation == ^arg(:expected_generation) and
                   credential_version == ^arg(:expected_version) and
                   ((is_nil(credential_slot) and is_nil(^arg(:expected_slot))) or
                      credential_slot == ^arg(:expected_slot)) and
                   ((is_nil(client_epoch) and is_nil(^arg(:expected_epoch))) or
                      client_epoch == ^arg(:expected_epoch))
               )
             )
    end

    update :advance_mailbox do
      accept []
      argument :expected_generation, :uuid, allow_nil?: false
      argument :expected_revision, :integer, allow_nil?: false
      argument :refresh_at, :utc_datetime_usec, allow_nil?: false
      argument :read_error, :atom, constraints: [one_of: [:rate_limited]]

      change filter(
               expr(
                 generation == ^arg(:expected_generation) and
                   mailbox_revision == ^arg(:expected_revision)
               )
             )

      # A non-negative counter plus one is non-negative. SQLite cannot evaluate
      # Ash's generated type-error expression; keep the generation/revision CAS.
      change atomic_update(:mailbox_revision, expr(mailbox_revision + 1), cast_atomic?: false)
      change set_attribute(:inbox_unread_count, nil)
      change set_attribute(:inbox_unread_recent_count, nil)
      change set_attribute(:inbox_unread_at, nil)
      change set_attribute(:inbox_unread_error, nil)
      change set_attribute(:last_success_at, nil)
      change set_attribute(:last_error, arg(:read_error))
      change set_attribute(:next_poll_at, arg(:refresh_at))
    end

    update :status do
      argument :expected_generation, :uuid, allow_nil?: false

      accept [
        :status,
        :last_error,
        :last_success_at,
        :next_poll_at,
        :inbox_unread_count,
        :inbox_unread_recent_count,
        :inbox_unread_at,
        :inbox_unread_error
      ]

      change filter(expr(generation == ^arg(:expected_generation)))
      change filter(expr(status == :ready)), where: [changing(:status)]
    end
  end

  policies do
    policy action([:client_accounts, :connect, :publish_grant, :suspend_client]) do
      access_type :strict
      authorize_if actor_attribute_equals(:role, :google_authority)
    end

    policy action(:advance_mailbox) do
      access_type :strict
      forbid_unless actor_attribute_equals(:role, :mail_service)
      authorize_if Monolith.Mail.Scope
    end

    policy action([:read, :scoped, :status]) do
      access_type :strict
      authorize_if Monolith.Mail.Scope
    end
  end

  attributes do
    uuid_primary_key :id, writable?: true
    attribute :subject, :string, allow_nil?: false, sensitive?: true
    attribute :email, :string, allow_nil?: false, sensitive?: true
    attribute :generation, :uuid, allow_nil?: false
    attribute :calendar_enabled, :boolean, allow_nil?: false, default: false
    attribute :write_enabled, :boolean, allow_nil?: false, default: false
    attribute :client_epoch, :uuid
    attribute :grant_version, :uuid
    attribute :credential_slot, :uuid
    attribute :credential_version, :integer, allow_nil?: false, default: 1, constraints: [min: 0]
    attribute :mailbox_revision, :integer, allow_nil?: false, default: 0, constraints: [min: 0]

    attribute :status, :atom do
      allow_nil? false
      constraints one_of: [:ready, :reconnect, :disconnected]
      default :ready
    end

    attribute :last_error, :atom do
      constraints one_of: [:unavailable, :rate_limited, :reconnect, :keychain, :provider]
    end

    attribute :inbox_unread_count, :integer, constraints: [min: 0]
    attribute :inbox_unread_recent_count, :integer, constraints: [min: 0]
    attribute :inbox_unread_at, :utc_datetime_usec

    attribute :inbox_unread_error, :atom do
      constraints one_of: [:unavailable, :rate_limited, :reconnect, :keychain, :provider]
    end

    attribute :last_success_at, :utc_datetime_usec
    attribute :next_poll_at, :utc_datetime_usec, default: &DateTime.utc_now/0
    create_timestamp :created_at
    update_timestamp :updated_at
  end

  identities do
    identity :google_subject, [:subject]
  end
end
