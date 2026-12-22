defmodule Monolith.Integrations.Google.MailWriter do
  @moduledoc """
  Private `/users/me` observations and explicit one-shot writes. No token issuance,
  queues, retries of effects, connection pool, content logging or browser context.
  """
  @behaviour Monolith.Mail.WriteProvider
  alias Monolith.Integrations.Google.{MailMime, MailUpload, Transport}
  @root "/gmail/v1/users/me"
  @labels @root <> "/labels?fields=labels(id,name,type)"
  @aliases @root <>
             "/settings/sendAs?fields=sendAs(sendAsEmail,isPrimary,isDefault,verificationStatus)"
  @media [:create_draft, :update_draft, :send_draft]

  @impl true
  defdelegate prepare(segments, opts), to: MailMime
  @impl true
  defdelegate validate(base, model), to: MailMime
  @impl true
  defdelegate encoded_size(base, model), to: MailMime
  @impl true
  defdelegate seal(base, model), to: MailMime

  @impl true
  def observe(token, operation, p) do
    with {:ok, wire} <- wire(token), do: outcome(observe(operation, p, wire, deadline()))
  rescue
    _ -> {:error, :invalid_response}
  catch
    _, _ -> {:error, :unavailable}
  end

  @impl true
  def effect(token, operation, p) do
    case wire(token) do
      {:ok, wire} -> outcome(run_effect(operation, p, wire))
      error -> outcome(error)
    end
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end

  defp run_effect(operation, params, wire) when operation in @media,
    do: MailUpload.upload(operation, params, wire, &draft_revision(&1, wire, &2))

  defp run_effect(operation, params, wire), do: filing(operation, params, wire, deadline())

  # Preserve the domain distinction between a definite refusal/pre-emission
  # failure and a lost effect. Never let a new provider error imply safe replay.
  defp outcome({:error, why}) when why in [:source_conflict, :draft_conflict],
    do: {:error, :conflict}

  defp outcome({:error, why}) when why in [:source_too_large, :message_too_large],
    do: {:error, :too_large}

  defp outcome({:error, why}) when why in [:invalid_target, :invalid_label],
    do: {:error, :invalid_request}

  defp outcome({:error, why})
       when why in [:session_not_opened, :invalid_progress, :invalid_session],
       do: {:error, :invalid_response}

  defp outcome({:error, :invalid_seal}), do: {:error, :preparation_failed}
  defp outcome({:error, :not_emitted}), do: {:error, :not_attempted}
  defp outcome({:error, :upload_interrupted}), do: {:error, :transport_error}
  defp outcome({:error, :provider_refused}), do: {:error, :provider_error}
  defp outcome(result), do: result

  defp deadline, do: System.monotonic_time(:millisecond) + 120_000

  defp wire(token) when is_binary(token) and byte_size(token) in 1..8192 do
    cfg = Application.get_env(:monolith, :gmail, [])
    transport = cfg[:transport] || Transport
    options = cfg[:transport_options] || []

    headers = [
      {"authorization", "Bearer " <> token},
      {"accept", "application/json"},
      {"accept-encoding", "identity"}
    ]

    {:ok,
     fn method, path, extra, body, response, until ->
       req = %{
         method: method,
         path: path,
         host: "gmail.googleapis.com",
         headers: headers ++ extra,
         body: body,
         response: response,
         deadline: until
       }

       with :ok <- Transport.writer_validate(req),
            do: checked_response(transport.writer_request(req, options), response)
     end}
  end

  defp wire(_), do: {:error, :unauthorized}

  defp checked_response({:ok, %{status: code, headers: hs, body: data} = result}, mode)
       when is_integer(code) and is_list(hs) do
    bytes = Enum.reduce(hs, 0, fn {k, v}, n -> byte_size(k) + byte_size(v) + n end)

    if bytes <= 65_536 and MailUpload.values(hs, "content-encoding") in [[], ["identity"]] and
         valid_response_body?(data, mode, code),
       do: {:ok, result},
       else: {:error, :invalid_response}
  end

  defp checked_response({:error, reason}, _)
       when reason in [
              :timeout,
              :not_emitted,
              :emission_stopped,
              :editor_busy,
              :invalid_response,
              :source_too_large,
              :source_conflict
            ],
       do: {:error, reason}

  defp checked_response(_, _), do: {:error, :transport_error}

  defp valid_response_body?(data, _, _) when is_binary(data), do: byte_size(data) <= 1_048_576
  defp valid_response_body?(data, {:raw, _}, 200), do: is_map(data)
  defp valid_response_body?(_, _, _), do: false

  defp observe(:labels, _, wire, until) do
    with {:ok, %{"labels" => list}} <- get(@labels, wire, until),
         true <- is_list(list) and length(list) <= 4096,
         {:ok, labels, _} <- Enum.reduce_while(list, {:ok, [], MapSet.new()}, &collect_label/2) do
      {:ok, Enum.reverse(labels)}
    else
      {:error, _} = e -> e
      _ -> {:error, :invalid_response}
    end
  end

  defp observe(:send_as, _, wire, until) do
    with {:ok, %{"sendAs" => list}} <- get(@aliases, wire, until),
         true <- is_list(list) and length(list) in 1..256,
         {:ok, rows} <- Enum.reduce_while(list, {:ok, []}, &collect_identity/2),
         true <- valid_identities?(rows) do
      {:ok, Enum.reverse(rows)}
    else
      {:error, _} = e -> e
      _ -> {:error, :invalid_response}
    end
  end

  defp observe(:draft_revision, %{draft_id: d}, wire, until), do: draft_revision(d, wire, until)

  defp observe(kind, %{reserve: reserve} = p, wire, until)
       when kind in [:raw_message, :raw_draft] and is_function(reserve, 1) do
    {type, id, fields} =
      if kind == :raw_message,
        do: {"messages", p[:message_id], "id,threadId,raw"},
        else: {"drafts", p[:draft_id], "id,message(id,threadId,raw)"}

    if MailUpload.id?(id) and (kind != :raw_message or MailUpload.id?(p[:thread_id])) do
      scanner =
        MailUpload.raw_start(kind, Map.take(p, [:thread_id, :draft_id, :message_id]), reserve)

      case wire.(
             "GET",
             "#{@root}/#{type}/#{id}?format=raw&fields=#{fields}",
             [],
             "",
             {:raw, scanner},
             until
           ) do
        {:ok, %{status: 200, body: %{segments: _} = result}} -> {:ok, result}
        {:ok, %{status: status}} -> {:error, http_error(status)}
        error -> error
      end
    else
      {:error, :invalid_target}
    end
  end

  defp observe(_, _, _, _), do: {:error, :invalid_request}

  defp collect_label(%{"type" => "system"}, acc), do: {:cont, acc}

  defp collect_label(%{"type" => "user", "id" => id, "name" => name}, {:ok, acc, seen}) do
    if MailUpload.id?(id) and valid_name?(name) and not MapSet.member?(seen, id),
      do: {:cont, {:ok, [%{id: id, name: name} | acc], MapSet.put(seen, id)}},
      else: {:halt, :error}
  end

  defp collect_label(_, _), do: {:halt, :error}

  defp collect_identity(%{"sendAsEmail" => e} = item, {:ok, acc}) do
    with true <- valid_email?(e),
         primary when is_boolean(primary) <- Map.get(item, "isPrimary", false),
         default when is_boolean(default) <- Map.get(item, "isDefault", false),
         status when status in [nil, "accepted", "pending"] <- Map.get(item, "verificationStatus"),
         false <- primary and status == "pending" do
      row = %{
        email: e,
        primary: primary,
        default: default,
        accepted: primary or status == "accepted"
      }

      {:cont, {:ok, [row | acc]}}
    else
      _ -> {:halt, :error}
    end
  end

  defp collect_identity(_, _), do: {:halt, :error}

  defp valid_email?(email) when is_binary(email) and byte_size(email) in 3..320 do
    String.valid?(email) and
      Regex.match?(~r/\A[^\x00-\x20\x7f<>(),;:\\"@]+@[^\x00-\x20\x7f<>(),;:\\"@]+\z/, email)
  end

  defp valid_email?(_), do: false

  defp valid_identities?(rows) do
    Enum.count(rows, & &1.primary) == 1 and Enum.count(rows, & &1.default) <= 1 and
      rows == Enum.uniq_by(rows, &String.downcase(&1.email))
  end

  defp draft_revision(id, wire, until) do
    with true <- MailUpload.id?(id),
         {:ok, doc} <-
           get("#{@root}/drafts/#{id}?format=minimal&fields=id,message(id,threadId)", wire, until) do
      MailUpload.resource(doc, :draft_revision, %{draft_id: id})
    else
      false -> {:error, :invalid_target}
      error -> error
    end
  end

  defp get(path, wire, until) do
    case wire.("GET", path, [], "", :json, until) do
      {:ok, %{status: 200, body: body}} -> MailUpload.json(body)
      {:ok, %{status: code}} -> {:error, http_error(code)}
      error -> error
    end
  end

  defp created_label(%{"id" => id, "type" => "user", "name" => name}, name) do
    if MailUpload.id?(id), do: {:ok, %{label_id: id}}, else: :unknown
  end

  defp created_label(_, _), do: :unknown

  defp filing(:create_label, %{name: name}, wire, until) do
    if valid_name?(name) do
      mutate(
        @root <> "/labels?fields=id,name,type",
        %{name: name},
        wire,
        until,
        &created_label(&1, name)
      )
    else
      {:error, :invalid_label}
    end
  end

  defp filing(:apply_label, %{thread_id: t, label_id: l, desired: desired}, wire, until)
       when is_boolean(desired) do
    with true <- MailUpload.id?(l) and MailUpload.id?(t),
         {:ok, labels} <- observe(:labels, %{}, wire, until),
         true <- Enum.any?(labels, &(&1.id == l)) do
      modify("threads", t, l, desired, wire, until)
    else
      {:error, _} = e -> e
      _ -> {:error, :invalid_label}
    end
  end

  defp filing(:star, %{message_id: m, desired: value}, wire, until) when is_boolean(value),
    do: modify("messages", m, "STARRED", value, wire, until)

  defp filing(op, %{thread_id: t, desired: value}, wire, until)
       when op in [:important, :spam] and is_boolean(value),
       do:
         modify(
           "threads",
           t,
           if(op == :important, do: "IMPORTANT", else: "SPAM"),
           value,
           wire,
           until
         )

  defp filing(:trash, %{thread_id: t}, wire, until) do
    if MailUpload.id?(t),
      do: mutate("#{@root}/threads/#{t}/trash?fields=id", %{}, wire, until, &matching(&1, t)),
      else: {:error, :invalid_target}
  end

  defp filing(_, _, _, _), do: {:error, :invalid_request}

  defp valid_name?(name),
    do:
      is_binary(name) and byte_size(name) in 1..225 and String.valid?(name) and
        String.trim(name) != "" and not Regex.match?(~r/[\x00-\x1f\x7f]/, name)

  defp modify(type, id, label, desired, wire, until) do
    if MailUpload.id?(id) do
      key = if desired, do: "addLabelIds", else: "removeLabelIds"

      mutate(
        "#{@root}/#{type}/#{id}/modify?fields=id",
        %{key => [label]},
        wire,
        until,
        &matching(&1, id)
      )
    else
      {:error, :invalid_target}
    end
  end

  defp matching(%{"id" => id}, id), do: {:ok, %{}}
  defp matching(_, _), do: :unknown

  defp mutate(path, doc, wire, until, check) do
    body = Jason.encode!(doc)

    hs = [
      {"content-type", "application/json; charset=UTF-8"},
      {"content-length", to_string(byte_size(body))}
    ]

    case wire.("POST", path, hs, body, :json, until) do
      {:ok, %{status: status, body: result}} when status in [200, 201] ->
        case MailUpload.json(result) do
          {:ok, parsed} -> check.(parsed)
          _ -> :unknown
        end

      {:ok, %{status: status}} when status in [400, 401, 403, 404, 409, 413, 422, 429] ->
        {:error, http_error(status)}

      {:error, :not_emitted} ->
        {:error, :not_emitted}

      _ ->
        :unknown
    end
  end

  defp http_error(401), do: :unauthorized
  defp http_error(403), do: :forbidden
  defp http_error(404), do: :not_found
  defp http_error(429), do: :rate_limited
  defp http_error(_), do: :provider_error
end
