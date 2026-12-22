defmodule Monolith.Google.GrantSwitch do
  @moduledoc "One in-progress or retired credential slot per account. Never stores token bytes."
  use Ash.Resource,
    domain: Monolith.Google,
    data_layer: AshSqlite.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  sqlite do
    repo Monolith.Repo
    table "google_grant_switches"
  end

  actions do
    defaults [:read]

    create :reserve do
      accept [
        :account_id,
        :subject,
        :client_epoch,
        :generation,
        :old_slot,
        :old_version,
        :candidate_slot,
        :intent,
        :workspace_id,
        :membership_id
      ]
    end

    update :advance do
      argument :expected_phase, :atom, allow_nil?: false
      argument :expected_candidate, :uuid, allow_nil?: false

      accept [
        :phase,
        :rotated,
        :surviving_read,
        :surviving_write,
        :surviving_calendar,
        :requested_write,
        :requested_calendar,
        :retired_slot
      ]

      change filter(
               expr(
                 phase == ^arg(:expected_phase) and candidate_slot == ^arg(:expected_candidate)
               )
             )
    end

    destroy :finish do
      argument :expected_phase, :atom, allow_nil?: false
      argument :expected_candidate, :uuid, allow_nil?: false

      change filter(
               expr(
                 phase == ^arg(:expected_phase) and candidate_slot == ^arg(:expected_candidate)
               )
             )
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_attribute_equals(:role, :google_authority)
    end
  end

  attributes do
    attribute :account_id, :uuid, primary_key?: true, allow_nil?: false, writable?: true
    attribute :subject, :string, allow_nil?: false, sensitive?: true
    attribute :client_epoch, :uuid, allow_nil?: false
    attribute :generation, :uuid
    attribute :old_slot, :uuid
    attribute :old_version, :integer, allow_nil?: false
    attribute :candidate_slot, :uuid, allow_nil?: false

    attribute :intent, :atom,
      allow_nil?: false,
      constraints: [one_of: [:refresh, :gmail, :write, :calendar]]

    attribute :workspace_id, :uuid
    attribute :membership_id, :uuid

    attribute :phase, :atom,
      allow_nil?: false,
      default: :reserved,
      constraints: [
        one_of: [:reserved, :exchanging, :exposed, :staged_distinct, :staged_active, :published]
      ]

    attribute :rotated, :boolean, allow_nil?: false, default: false
    attribute :surviving_read, :boolean, allow_nil?: false, default: false
    attribute :surviving_write, :boolean, allow_nil?: false, default: false
    attribute :surviving_calendar, :boolean, allow_nil?: false, default: false
    attribute :requested_write, :boolean, allow_nil?: false, default: false
    attribute :requested_calendar, :boolean, allow_nil?: false, default: false
    attribute :retired_slot, :uuid
  end
end
