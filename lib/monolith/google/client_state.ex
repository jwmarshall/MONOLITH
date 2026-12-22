defmodule Monolith.Google.ClientState do
  @moduledoc "Durable gate for the single installed Desktop client. No credential bytes."
  use Ash.Resource,
    domain: Monolith.Google,
    data_layer: AshSqlite.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  sqlite do
    repo Monolith.Repo
    table "google_client_states"
  end

  actions do
    defaults [:read]

    update :transition do
      argument :expected_epoch, :uuid, allow_nil?: false
      argument :expected_phase, :atom, allow_nil?: false
      accept [:epoch, :phase]
      change filter(expr(epoch == ^arg(:expected_epoch) and phase == ^arg(:expected_phase)))
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_attribute_equals(:role, :google_authority)
    end
  end

  attributes do
    attribute :id, :integer, primary_key?: true, allow_nil?: false, constraints: [min: 1, max: 1]
    attribute :epoch, :uuid, allow_nil?: false

    attribute :phase, :atom,
      allow_nil?: false,
      constraints: [one_of: [:legacy, :installing, :active, :removing, :absent]]
  end
end
