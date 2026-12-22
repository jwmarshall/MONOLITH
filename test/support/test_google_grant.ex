defmodule Monolith.TestGoogleClientKeychain do
  @moduledoc false
  def get("710dd510-61ed-4e6a-975c-78ce13f5d6e2", "MONOLITH Google OAuth"),
    do: {:ok, ~s({"client_id":"synthetic-client","client_secret":"synthetic-secret"})}

  def put(_, _, _), do: {:error, :unavailable}
  def delete(_, _), do: {:error, :unavailable}
end

defmodule Monolith.TestGoogleGrant do
  @moduledoc false
  alias Monolith.Google.{Access, ClientState, Scopes}
  alias Monolith.Mail
  alias Monolith.Mail.{Account, OAuth}
  alias Monolith.OAuth.Worker
  alias Monolith.Owner
  alias Monolith.Owner.Actions
  @issuer %{role: :google_authority}
  @owner %{role: :local_owner}

  # Create initial data only. Subsequent grant changes go through real OAuth.
  def create!(attrs) do
    epoch = Ash.get!(ClientState, 1, actor: @issuer).epoch

    base = %{
      client_epoch: epoch,
      credential_slot: Ash.UUID.generate(),
      credential_version: 1,
      generation: Ash.UUID.generate(),
      grant_version: Ash.UUID.generate()
    }

    Account
    |> Ash.Changeset.for_create(:connect, Map.merge(base, attrs), actor: @issuer)
    |> Ash.create!()
  end

  def accept(workspace, identity, token, capability \\ :gmail) when is_binary(token) do
    attrs =
      Map.merge(identity, %{
        write_enabled: capability in [:write, :calendar_write],
        calendar_enabled: capability in [:calendar, :calendar_write]
      })

    a = create!(attrs)
    :ok = Access.vault().put(a.credential_slot, token)
    Mail.attach_account!(%{workspace_id: workspace, account_id: a.id}, actor: @owner)
    {:ok, a}
  end

  def consent(workspace, a, token, capability \\ :gmail, opts \\ []) do
    previous = Application.fetch_env(:monolith, :gmail_provider)
    code = Ash.UUID.generate()
    scope = Scopes.request(capability, a)

    returned = %{
      access_token: code,
      expires_in: 3600,
      scopes: Keyword.get(opts, :scopes, Scopes.list(scope))
    }

    returned = if token, do: Map.put(returned, :refresh_token, token), else: returned

    fixture = %{
      code: code,
      tokens: returned,
      proof: opts[:proof],
      identity: %{subject: opts[:subject] || a.subject, email: a.email}
    }

    Application.put_env(:monolith, :synthetic_grant_exchange, fixture)
    Application.put_env(:monolith, :gmail_provider, Monolith.TestGrantEndpoint)

    try do
      session = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      if is_nil(Owner.read_credential!(actor: %{role: :owner_auth_service})) do
        Owner.configure!("fixture-only local owner password", actor: %{role: :owner_setup})
      end

      Owner.issue_session!(Actions.digest(session), DateTime.add(DateTime.utc_now(), 600),
        actor: %{role: :owner_auth_service}
      )

      {origin, ws} = if capability == :write, do: {:home, nil}, else: {:connections, workspace}

      with {:ok, state, _} <- OAuth.begin(ws, session, a.id, capability, a.generation, origin),
           {:ok, ref} <- OAuth.admit(state, session, %{"code" => code}),
           :ok <- Worker.perform(Monolith.Repo.get!(Oban.Job, ref.job_id)),
           {:ok, _} <- OAuth.result(ref.id) do
        Mail.get_account(a.id, actor: @owner)
      else
        {:error, {_stage, reason}, _} -> {:error, reason}
        result -> result
      end
    after
      Application.delete_env(:monolith, :synthetic_grant_exchange)

      case previous do
        {:ok, provider} -> Application.put_env(:monolith, :gmail_provider, provider)
        :error -> Application.delete_env(:monolith, :gmail_provider)
      end
    end
  end
end

defmodule Monolith.TestGrantEndpoint do
  @moduledoc false
  def exchange_code(code, _, _) do
    case Application.fetch_env!(:monolith, :synthetic_grant_exchange) do
      %{code: ^code, tokens: tokens} -> {:ok, tokens}
      _ -> {:error, :invalid_grant}
    end
  end

  def identity(token) do
    f = Application.fetch_env!(:monolith, :synthetic_grant_exchange)

    if token == f.code or (is_map(f.proof) and token == f.proof.access_token),
      do: {:ok, f.identity},
      else: {:error, :invalid_response}
  end

  def refresh(_) do
    case Application.fetch_env!(:monolith, :synthetic_grant_exchange).proof do
      %{} = response -> {:ok, response}
      _ -> {:error, :invalid_grant}
    end
  end
end
