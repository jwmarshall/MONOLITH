defmodule MonolithWeb.Plugs.MailEditor do
  @moduledoc "Consumes private mailbox POSTs before Endpoint instrumentation and parameter parsing."
  @behaviour Plug
  import Plug.Conn
  alias Monolith.{Mail, Owner}
  alias Monolith.Security.Vault
  alias Plug.Conn.Utils

  @page 1_048_576
  @commands %{
    labels: [],
    create_apply: ~w(name),
    apply_label: ~w(label_id label_source desired),
    important: ~w(desired),
    spam: ~w(desired),
    trash: [],
    star: ~w(message_id desired),
    status: ~w(attempt_id handle epoch),
    links: ~w(link_id after),
    open_editor: ~w(kind link source),
    editor_status: ~w(handle epoch click_id attempt_id recover_receipt),
    editor_presentation: ~w(handle epoch cursor presentation),
    begin_edit: ~w(handle epoch sequence base_revision observed_message_id pages bytes snapshot),
    edit_page: ~w(handle epoch snapshot page items),
    seal_edit: ~w(handle epoch snapshot sequence),
    retry_save: ~w(handle epoch revision sequence snapshot),
    prepare_send: ~w(handle epoch click_id revision sequence snapshot),
    accept_send: ~w(handle epoch click_id intent),
    retire_editor: ~w(handle epoch previous_binding click_id recover_receipt)
  }
  @wire Map.new(@commands, fn {command, fields} ->
          {Atom.to_string(command), {command, ["binding" | fields]}}
        end)
  @reasons ~w(busy filing_busy editor_busy forbidden unavailable invalid_request locked disabled expired reader_expired conflict stale invalid_recipients invalid_nodes invalid_snapshot invalid_part invalid_address remove_required part_dependency protected_body duplicate read_only edit_in_gmail identity_review unknown gone not_found unauthorized too_large preparation_failed invalid_binding write_disabled send_unknown save_unknown revoked prerequisite_failed not_attempted stale_edit stale_page incomplete invalid_model)a

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    if private_path?(conn) do
      consume(%{conn | params: %{}, query_params: %{}, body_params: %{}})
    else
      conn
    end
  end

  # Consume descendants and escaped separators as well: malformed commands must
  # not fall through to telemetry, not even when the router would return 404.
  defp private_path?(conn) do
    case conn.request_path |> URI.decode() |> String.split("/", trim: true, parts: 3) do
      ["mail", "editor" | _] -> true
      _ -> false
    end
  end

  defp consume(conn) do
    cond do
      conn.query_string != "" or conn.request_path != "/mail/editor" ->
        reject(conn, 400, :invalid_request)

      conn.method != "POST" ->
        reject(conn, 405, :invalid_request)

      not same_origin?(conn) ->
        reject(conn, 403, :forbidden)

      not json?(conn) ->
        reject(conn, 415, :invalid_request)

      not valid_length?(conn) ->
        reject(conn, 413, :too_large)

      true ->
        authorize(fetch_session(conn))
    end
  rescue
    Plug.CSRFProtection.InvalidCSRFTokenError -> reject(conn, 403, :forbidden)
    _ -> reject(conn, 400, :invalid_request)
  catch
    :exit, _ -> reject(conn, 503, :unavailable)
  end

  defp authorize(conn) do
    conn = Plug.CSRFProtection.call(conn, Plug.CSRFProtection.init(with: :exception))
    token = get_session(conn, :owner_session_token)

    with {:ok, %{digest: digest}} <- Owner.verify_session(token),
         true <- Application.get_env(:monolith, :gmail_writes_enabled, false) === true,
         %Plug.Conn{} = response <- Vault.with_access(fn -> reserved(conn, token, digest) end) do
      response
    else
      false -> reject(conn, 403, :disabled)
      _ -> reject(conn, 403, :locked)
    end
  end

  defp reserved(conn, token, digest) do
    # Covers request, bounded decoded terms, return page and encoder within the shared scratch pool.
    case Mail.with_editor_ingress(@page, fn -> respond(conn, token, digest) end) do
      %Plug.Conn{} = sent -> sent
      _ -> reject(conn, 429, :busy)
    end
  end

  defp respond(conn, token, digest) do
    with {:ok, body, conn} <-
           read_body(conn, length: @page, read_length: 65_536, read_timeout: 5_000),
         :ok <- if(byte_size(body) <= @page, do: :ok, else: :too_large),
         {tail, _} <- json_value(space(body), 0, 24_640),
         "" <- space(tail),
         {:ok, ordered} <- Jason.decode(body, objects: :ordered_objects),
         %{"command" => name, "params" => %{"binding" => binding} = params} = envelope <-
           unpack(ordered),
         true <- map_size(envelope) == 2 and is_binary(binding) and byte_size(binding) <= 128,
         {:ok, {command, fields}} <- Map.fetch(@wire, name),
         true <- Enum.all?(params, fn {k, _} -> k in fields end),
         {:ok, %{digest: ^digest}} <- Owner.verify_session(token) do
      result =
        Mail.mailbox_request(command, params,
          actor: %{role: :local_owner, session_digest: digest}
        )

      case Owner.verify_session(token) do
        {:ok, %{digest: ^digest}} -> deliver(conn, result)
        _ -> reject(conn, 403, :locked)
      end
    else
      {:more, _, conn} -> reject(conn, 413, :too_large)
      :too_large -> reject(conn, 413, :too_large)
      _ -> reject(conn, 400, :invalid_request)
    end
  catch
    :invalid_json -> reject(conn, 400, :invalid_request)
  end

  # Bound structural expansion and decoded UTF-8 string sizes *before* Jason
  # builds any terms. The wire vocabulary only needs nonnegative integers.
  defp space(<<c, tail::binary>>) when c in [9, 10, 13, 32], do: space(tail)
  defp space(rest), do: rest

  defp json_value(_, depth, budget) when depth > 8 or budget <= 0, do: throw(:invalid_json)
  defp json_value(<<?{, rest::binary>>, d, n), do: members(space(rest), :object, d + 1, n - 1, 0)
  defp json_value(<<?[, rest::binary>>, d, n), do: members(space(rest), :array, d + 1, n - 1, 0)
  defp json_value(<<?", rest::binary>>, _, n), do: {string_end(rest, 65_536), n - 1}
  defp json_value(<<"true", rest::binary>>, _, n), do: {rest, n - 1}
  defp json_value(<<"false", rest::binary>>, _, n), do: {rest, n - 1}
  defp json_value(<<"null", rest::binary>>, _, n), do: {rest, n - 1}
  defp json_value(<<c, rest::binary>>, _, n) when c in ?0..?9, do: {number_end(rest, 15), n - 1}
  defp json_value(_, _, _), do: throw(:invalid_json)

  defp members(<<?}, rest::binary>>, :object, _, n, 0), do: {rest, n}
  defp members(<<?], rest::binary>>, :array, _, n, 0), do: {rest, n}

  defp members(<<?", rest::binary>>, :object, d, n, count) when count < 40 do
    case space(string_end(rest, 64)) do
      <<?:, tail::binary>> -> member_value(space(tail), :object, d, n - 1, count)
      _ -> throw(:invalid_json)
    end
  end

  defp members(rest, :array, d, n, count) when count < 4096,
    do: member_value(rest, :array, d, n, count)

  defp members(_, _, _, _, _), do: throw(:invalid_json)

  defp member_value(rest, type, d, n, count) do
    {rest, n} = json_value(rest, d, n)

    case space(rest) do
      <<?,, tail::binary>> -> members(space(tail), type, d, n, count + 1)
      <<?}, tail::binary>> when type == :object -> {tail, n}
      <<?], tail::binary>> when type == :array -> {tail, n}
      _ -> throw(:invalid_json)
    end
  end

  defp number_end(<<c, rest::binary>>, left) when c in ?0..?9 and left > 0,
    do: number_end(rest, left - 1)

  defp number_end(rest, _), do: rest

  defp string_end(_, left) when left < 0, do: throw(:invalid_json)
  defp string_end(<<?", rest::binary>>, _), do: rest

  defp string_end(<<"\\u", quad::binary-size(4), rest::binary>>, left) do
    case Integer.parse(quad, 16) do
      {n, ""} when n in 0..127 -> string_end(rest, left - 1)
      {n, ""} when n in 128..2047 -> string_end(rest, left - 2)
      {n, ""} when n in 0xD800..0xDFFF -> string_end(rest, left - 2)
      {n, ""} when n in 2048..0xFFFF -> string_end(rest, left - 3)
      _ -> throw(:invalid_json)
    end
  end

  defp string_end(<<?\\, c, rest::binary>>, left) when c in ~c"\"\\/bfnrt",
    do: string_end(rest, left - 1)

  defp string_end(<<c, rest::binary>>, left) when c >= 32 and c != ?\\,
    do: string_end(rest, left - 1)

  defp string_end(_, _), do: throw(:invalid_json)

  defp unpack(%Jason.OrderedObject{values: fields}) do
    Enum.reduce(fields, %{}, fn {key, value}, acc ->
      if map_size(acc) >= 40 or byte_size(key) > 64 or Map.has_key?(acc, key),
        do: throw(:invalid_json)

      Map.put(acc, key, unpack(value))
    end)
  end

  defp unpack(list) when is_list(list) and length(list) <= 4096, do: Enum.map(list, &unpack/1)
  defp unpack(list) when is_list(list), do: throw(:invalid_json)
  defp unpack(str) when is_binary(str) and byte_size(str) > 65_536, do: throw(:invalid_json)
  defp unpack(value), do: value

  defp same_origin?(conn) do
    origin =
      URI.to_string(%URI{scheme: Atom.to_string(conn.scheme), host: conn.host, port: conn.port})

    get_req_header(conn, "origin") == [origin] and
      get_req_header(conn, "sec-fetch-site") in [[], ["same-origin"]]
  end

  defp json?(conn) do
    get_req_header(conn, "content-encoding") == [] and
      case get_req_header(conn, "content-type") do
        [type] -> match?({:ok, "application", "json", _}, Utils.content_type(type))
        _ -> false
      end
  end

  defp valid_length?(conn) do
    case get_req_header(conn, "content-length") do
      [] ->
        true

      [value] when byte_size(value) <= 8 ->
        case Integer.parse(value) do
          {n, ""} when n in 0..@page -> true
          _ -> false
        end

      _ ->
        false
    end
  end

  defp deliver(conn, {:ok, %{error: :too_large, actual_size: actual, limit: limit}})
       when is_integer(actual) and actual > limit and actual <= 9_007_199_254_740_991 and
              is_integer(limit) and limit > 0 do
    send_json(conn, 413, Jason.encode!(%{error: :too_large, actual_size: actual, limit: limit}))
  end

  defp deliver(conn, {:ok, %{error: reason}}) when reason in @reasons,
    do: reject(conn, 409, reason)

  defp deliver(conn, {:ok, %{error: _}}), do: reject(conn, 409, :unavailable)

  defp deliver(conn, {:ok, model}) when is_map(model) do
    payload = Jason.encode_to_iodata!(model)

    if IO.iodata_length(payload) <= @page,
      do: send_json(conn, 200, payload),
      else: reject(conn, 413, :too_large)
  end

  defp deliver(conn, {:error, reason}) when reason in @reasons, do: reject(conn, 409, reason)
  defp deliver(conn, _), do: reject(conn, 409, :unavailable)
  defp reject(conn, status, reason), do: send_json(conn, status, Jason.encode!(%{error: reason}))

  defp send_json(conn, status, body) do
    %{conn | query_string: "", request_path: "/mail/editor", path_info: ["mail", "editor"]}
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("content-security-policy", "default-src 'none'; frame-ancestors 'none'")
    |> put_resp_content_type("application/json")
    |> send_resp(status, body)
    |> halt()
  end
end
