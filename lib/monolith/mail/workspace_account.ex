defmodule Monolith.Mail.WorkspaceAccount do
  @moduledoc "Workspace membership reuses a connection without merging mailboxes."
  use Ash.Resource,
    domain: Monolith.Mail,
    primary_read_warning?: false,
    data_layer: AshSqlite.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  sqlite do
    repo Monolith.Repo
    table "workspace_gmail_accounts"

    references do
      reference :workspace, on_delete: :delete
      reference :account, on_delete: :delete
    end
  end

  actions do
    read :read do
      primary? true
      argument :workspace_id, :uuid, allow_nil?: false
      filter expr(workspace_id == ^arg(:workspace_id))
    end

    # Local-owner connection overview; never reads cached messages or credentials.
    read :directory

    read :by_id

    read :for_account do
      argument :account_id, :uuid, allow_nil?: false
      filter expr(account_id == ^arg(:account_id))
    end

    create :attach do
      accept [:workspace_id, :account_id]
      upsert? true
      upsert_identity :membership
      upsert_fields []
    end

    destroy :detach do
      require_atomic? false

      change fn changeset, _ ->
        Ash.Changeset.around_transaction(changeset, fn changeset, destroy ->
          Monolith.Google.barrier({:membership, changeset.data.id}, fn -> destroy.(changeset) end)
        end)
      end
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if Monolith.Workspaces.LocalOwner
    end
  end

  attributes do
    uuid_primary_key :id
    create_timestamp :created_at
  end

  relationships do
    belongs_to :workspace, Monolith.Workspaces.Workspace, allow_nil?: false
    belongs_to :account, Monolith.Mail.Account, allow_nil?: false
  end

  identities do
    identity :membership, [:workspace_id, :account_id]
  end
end
