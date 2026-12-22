defmodule Monolith.Integrations.Google.ClientCredentials do
  @moduledoc "Local Google OAuth client credentials, stored only in the dedicated vault."

  alias Monolith.Security.{Keychain, Vault}

  @account "710dd510-61ed-4e6a-975c-78ce13f5d6e2"
  @service "MONOLITH Google OAuth"
  @max_json 16 * 1024

  @doc "Native slot only. The Google issuer decides whether this encoding may be selected."
  def load do
    access(fn ->
      case keychain().get(@account, @service) do
        {:ok, json} -> decode(json)
        {:error, :not_found} -> {:error, :not_found}
        {:error, reason} -> safe_error(reason)
        _ -> {:error, :unavailable}
      end
    end)
  end

  def encode(client_id, client_secret, epoch) do
    if is_binary(epoch) and Ecto.UUID.cast(epoch) == {:ok, epoch},
      do: encode_pair(client_id, client_secret, %{epoch: epoch}),
      else: {:error, :invalid_configuration}
  end

  @doc "Encode a legacy item for the explicit, stopped vault migration only."
  def encode_legacy(client_id, client_secret), do: encode_pair(client_id, client_secret, %{})

  defp encode_pair(id, secret, version) do
    with :ok <- validate(id, secret),
         json <- Jason.encode!(Map.merge(version, %{client_id: id, client_secret: secret})),
         true <- byte_size(json) <= @max_json do
      {:ok, json}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def install(json) do
    case decode(json) do
      {:ok, %{epoch: epoch}} when is_binary(epoch) -> access(fn -> store(json) end)
      _ -> {:error, :invalid_configuration}
    end
  end

  defp store(json) do
    case keychain().put(@account, json, @service) do
      :ok -> :ok
      {:error, reason} -> safe_error(reason)
      _ -> {:error, :unavailable}
    end
  end

  def delete do
    access(fn ->
      case keychain().delete(@account, @service) do
        :ok -> :ok
        {:error, :not_found} -> :ok
        {:error, reason} -> safe_error(reason)
        _ -> {:error, :unavailable}
      end
    end)
  end

  defp validate(client_id, client_secret) do
    if valid?(client_id) and valid?(client_secret),
      do: :ok,
      else: {:error, :invalid_configuration}
  end

  defp decode(json) when is_binary(json) and byte_size(json) <= @max_json do
    with {:ok, %{"client_id" => id, "client_secret" => secret} = data} <- Jason.decode(json),
         :ok <- validate(id, secret),
         {:ok, epoch} <- stored_epoch(data) do
      {:ok, %{client_id: id, client_secret: secret, epoch: epoch}}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  defp decode(_), do: {:error, :invalid_configuration}

  defp stored_epoch(%{"epoch" => epoch} = data) when is_binary(epoch) and map_size(data) == 3 do
    case Ecto.UUID.cast(epoch) do
      {:ok, ^epoch} -> {:ok, epoch}
      _ -> :error
    end
  end

  defp stored_epoch(data) when map_size(data) == 2, do: {:ok, :legacy}
  defp stored_epoch(_), do: :error

  defp valid?(value) when is_binary(value) and byte_size(value) in 1..8192,
    do: String.valid?(value) and not Regex.match?(~r/[\s\x00]/u, value)

  defp valid?(_), do: false

  defp keychain,
    do: Application.get_env(:monolith, :google_client_keychain, Keychain)

  defp access(fun) do
    Vault.with_access(fun)
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp safe_error(:not_found), do: {:error, :invalid_configuration}
  defp safe_error(:locked), do: {:error, :locked}
  defp safe_error(_), do: {:error, :unavailable}
end
