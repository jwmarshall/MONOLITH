defmodule Monolith.Google.Dispatch do
  @moduledoc false
  alias Monolith.Google.{Access, DispatchGate}
  alias Monolith.Mail

  @owner %{role: :local_owner}

  @doc false
  def read(account, request, actor) do
    with true <- read_actor?(actor, account.id),
         {:ok, kind} <- read_kind(request),
         true <- same_origin?(actor, Map.get(actor, :mail_read_scope, %{})),
         binding = read_binding(account, actor),
         true <-
           binding.account_id == account.id and binding.generation == account.generation and
             Map.get(binding, :mailbox_revision) == Map.get(account, :mailbox_revision) do
      DispatchGate.read(binding, kind, request)
    else
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp read_actor?(%{role: :local_owner}, _), do: true
  defp read_actor?(%{role: :mail_service, account_id: id}, id), do: true
  defp read_actor?(_, _), do: false

  defp same_origin?(actor, scope) do
    Enum.all?([:session_digest, :workspace_id, :membership_id], fn key ->
      not Map.has_key?(scope, key) or
        (key != :session_digest and not Map.has_key?(actor, key)) or
        Map.get(scope, key) == Map.get(actor, key)
    end)
  end

  defp read_binding(account, actor) do
    binding = Map.take(account, [:generation, :client_epoch, :grant_version, :mailbox_revision])

    binding
    |> Map.put(:account_id, account.id)
    |> Map.merge(
      Map.take(actor, [
        :session_digest,
        :workspace_id,
        :membership_id,
        :calendar_read_scope,
        :read_request_id
      ])
    )
    |> Map.merge(
      Map.take(Map.get(actor, :mail_read_scope, %{}), [
        :account_id,
        :generation,
        :mailbox_revision,
        :workspace_id,
        :membership_id
      ])
    )
  end

  defp read_kind(:calendars), do: {:ok, :calendar}
  defp read_kind({:events, _, _, _}), do: {:ok, :calendar}
  defp read_kind(request) when request in [:inbox_unread, :grant_health], do: {:ok, :read}
  defp read_kind({:inbox, _}), do: {:ok, :read}
  defp read_kind({:search, _, _}), do: {:ok, :read}
  defp read_kind({:thread, _}), do: {:ok, :read}
  defp read_kind({:attachment, _, _}), do: {:ok, :read}
  defp read_kind(_), do: :error

  @doc false
  def observed(binding, kind, request) do
    with {:ok, ^kind} <- read_kind(request),
         {:ok, account} <- Mail.get_account(binding.account_id, actor: @owner),
         true <- account.generation == binding.generation,
         {:ok, token} <- Access.issue(account, kind),
         :ok <- DispatchGate.check_turn(kind) do
      observe(token, request)
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unavailable}
    end
  end

  defp observe(_token, :grant_health), do: {:ok, :accessible}
  defp observe(token, :inbox_unread), do: Access.provider().inbox_unread(token)
  defp observe(token, {:inbox, page}), do: Access.provider().inbox(token, page)
  defp observe(token, {:search, query, page}), do: Access.provider().search(token, query, page)
  defp observe(token, {:thread, id}), do: Access.provider().thread(token, id)
  defp observe(token, {:attachment, id, part}), do: Access.provider().attachment(token, id, part)

  defp observe(token, request) do
    case request do
      :calendars -> calendar().calendars(token)
      {:events, id, from, to} -> calendar().events(token, id, from, to)
    end
  rescue
    _ -> {:error, :provider}
  catch
    :throw, _ -> {:error, :provider}
  end

  defp calendar,
    do: Application.get_env(:monolith, :calendar_provider, Monolith.Integrations.Google.Calendar)

  @doc false
  def mailbox(id, mode, command, params) when mode in [:observe, :effect] do
    with {:ok, scope} <- Mail.dispatch_scope(id, mode, command) do
      DispatchGate.mailbox(scope, id, mode, command, params)
    end
  end

  @doc false
  def mailbox_callback(scope, mode, command, params) do
    with {:ok, account} <- Mail.get_account(scope.account_id, actor: @owner),
         true <- account.generation == scope.generation,
         {:ok, token} <- Access.issue(account, :write),
         :ok <- DispatchGate.check_turn(:write) do
      provider =
        Application.get_env(
          :monolith,
          :mail_write_provider,
          Monolith.Integrations.Google.MailWriter
        )

      case mode do
        :observe -> provider.observe(token, command, params)
        :effect -> provider.effect(token, command, params)
      end
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :revoked}
    end
  end
end
