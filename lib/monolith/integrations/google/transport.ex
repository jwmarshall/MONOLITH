defmodule Monolith.Integrations.Google.Transport do
  @moduledoc """
  Private Google wire boundary. No Req/Finch, pools, proxy, telemetry, logging,
  decompression, redirects or retries. Re-audit Mint's instrumentation on upgrades.

  A trusted fake implements `request/2` and is explicitly selected by :gmail's
  :transport setting. Neither requests nor responses may be logged/instrumented.
  Test builds categorically refuse the production connector.
  """

  alias Monolith.Google.DispatchGate
  alias Monolith.Integrations.Google.MailUpload

  @callback request(map(), keyword()) ::
              {:ok, %{status: integer(), headers: list(), body: binary()}} | {:error, atom()}

  @max_body 10 * 1024 * 1024
  @max_headers 64 * 1024

  def request(request, _options \\ []),
    do: guarded(request, &connect/2, &DispatchGate.check_turn/0)

  if Mix.env() == :test do
    @doc false
    def request_on_loopback(request, port) when port in 1..65_535 do
      guarded(
        request,
        fn host, timeout ->
          Mint.HTTP.connect(:http, {127, 0, 0, 1}, port,
            hostname: host,
            protocols: [:http1],
            mode: :passive,
            log: false,
            max_header_list_size: @max_headers,
            transport_opts: [
              timeout: timeout,
              send_timeout: min(timeout, 1000),
              send_timeout_close: true
            ]
          )
        end,
        fn -> :ok end
      )
    end
  end

  defp guarded(request, connector, turn) do
    with :ok <- validate(request),
         :ok <- turn.(),
         deadline = now() + request.timeout_ms,
         {:ok, conn} <- connector.(request.host, min(request.timeout_ms, 10_000)) do
      try do
        with :ok <- turn.(), do: send_request(conn, request, deadline)
      after
        Mint.HTTP.close(conn)
      end
    else
      {:error, reason} -> normalize_error(reason)
      _ -> {:error, :transport_error}
    end
  rescue
    _ -> {:error, :transport_error}
  catch
    _, _ -> {:error, :transport_error}
  end

  @doc false
  def validate(request) do
    valid? =
      is_map(request) and request.method in ["GET", "POST"] and
        allowed_target?(request.method, request.host, request.path) and
        valid_timeout_and_body?(request) and valid_headers?(request.headers)

    if valid?, do: :ok, else: {:error, :invalid_request}
  rescue
    _ -> {:error, :invalid_request}
  end

  defp valid_timeout_and_body?(request),
    do:
      is_integer(request.timeout_ms) and request.timeout_ms in 1..30_000 and
        is_binary(request.body) and byte_size(request.body) <= 64 * 1024

  defp valid_headers?(headers) do
    is_list(headers) and header_bytes(headers) <= 16 * 1024 and
      Enum.all?(headers, fn {name, value} ->
        name in ["accept", "accept-encoding", "authorization", "content-type"] and
          is_binary(value) and not String.contains?(value, ["\r", "\n", "\0"])
      end)
  end

  defp allowed_target?("POST", "oauth2.googleapis.com", path),
    do: path in ["/token", "/revoke"]

  defp allowed_target?("GET", "openidconnect.googleapis.com", "/v1/userinfo"), do: true

  defp allowed_target?("GET", "gmail.googleapis.com", "/gmail/v1/users/me/labels/INBOX"),
    do: true

  defp allowed_target?("GET", "gmail.googleapis.com", path) when is_binary(path) do
    [base | _] = String.split(path, "?", parts: 2)

    byte_size(path) <= 24 * 1024 and not String.contains?(path, ["#", "\r", "\n", "\0"]) and
      (Regex.match?(~r"\A/gmail/v1/users/me/threads(?:/[a-zA-Z0-9_-]{1,256})?\z", base) or
         (path == base and
            Regex.match?(
              ~r"\A/gmail/v1/users/me/messages/[a-zA-Z0-9_-]{1,256}/attachments/[-a-zA-Z0-9_.+=~]{1,2048}\z",
              base
            )))
  end

  defp allowed_target?("GET", "www.googleapis.com", path) when is_binary(path) do
    [base | _] = String.split(path, "?", parts: 2)

    byte_size(path) <= 24 * 1024 and not String.contains?(path, ["#", "\r", "\n", "\0"]) and
      Regex.match?(
        ~r"\A/calendar/v3/(?:users/me/calendarList|calendars/(?:[A-Za-z0-9._~-]|%[A-Fa-f0-9]{2})+/events)\z",
        base
      ) and not String.contains?(base, ["/../", "/./"])
  end

  defp allowed_target?(_, _, _), do: false

  # Writer requests use a separate, closed wire grammar and never inherit the read
  # path's body allowance, redirect behavior or buffer. The caller owns the socket.
  @slice 65_536
  @writer_headers ~w(authorization accept accept-encoding content-type content-length content-range x-upload-content-length x-upload-content-type)

  def writer_request(req, _opts \\ []) do
    writer(
      req,
      &connect(&1, &2, buffer: @slice, send_timeout: 1000),
      fn -> DispatchGate.check_turn(:write) end,
      &DispatchGate.before_mutation/0
    )
  end

  if Mix.env() == :test do
    @doc false
    def writer_on_loopback(req, port, turn, mutation \\ &DispatchGate.before_mutation/0)
        when port in 1..65_535 and is_function(turn, 0) and is_function(mutation, 0) do
      writer(
        req,
        fn host, timeout ->
          Mint.HTTP.connect(:http, {127, 0, 0, 1}, port,
            protocols: [:http1],
            hostname: host,
            log: false,
            mode: :passive,
            max_header_list_size: @max_headers,
            transport_opts: [
              buffer: @slice,
              timeout: timeout,
              send_timeout: 1000,
              send_timeout_close: true
            ]
          )
        end,
        turn,
        mutation
      )
    end
  end

  defp writer(req, connector, turn, mutation) do
    deadline = min(req.deadline, now() + 120_000)

    with :ok <- writer_validate(req),
         :ok <- turn.(),
         left when left > 0 <- deadline - now(),
         {:ok, conn} <- connector.(req.host, min(10_000, left)) do
      try do
        writer_emit(conn, req, turn, mutation, deadline)
      after
        Mint.HTTP.close(conn)
      end
    else
      _ -> {:error, :not_emitted}
    end
  rescue
    _ -> {:error, :transport_error}
  catch
    _, _ -> {:error, :transport_error}
  end

  def writer_validate(req) do
    valid =
      req.host == "gmail.googleapis.com" and is_integer(req.deadline) and
        byte_size(req.path) <= 4096 and writer_target?(req.method, req.path, req.response) and
        valid_writer_headers?(req.headers) and
        writer_body?(req.body, MailUpload.values(req.headers, "content-length"))

    if valid, do: :ok, else: {:error, :invalid_request}
  rescue
    _ -> {:error, :invalid_request}
  end

  defp valid_writer_headers?(headers) do
    names = Enum.map(headers, &elem(&1, 0))

    Enum.uniq(names) == names and header_bytes(headers) <= 16 * 1024 and
      Enum.all?(headers, &valid_writer_header?/1)
  end

  defp valid_writer_header?({name, value}) do
    name in @writer_headers and is_binary(value) and not Regex.match?(~r/[\x00-\x1f\x7f]/, value)
  end

  defp writer_body?("", []), do: true

  defp writer_body?(body, [length]) when is_binary(body),
    do: byte_size(body) <= @slice and length == to_string(byte_size(body))

  defp writer_body?(body, [length]) when is_list(body) do
    Enum.all?(body, &(is_binary(&1) and byte_size(&1) in 1..@slice)) and
      IO.iodata_length(body) in 1..4_194_304 and length == to_string(IO.iodata_length(body))
  end

  defp writer_body?(_, _), do: false

  defp writer_target?("GET", path, {:raw, _}) do
    Regex.match?(
      ~r|\A/gmail/v1/users/me/messages/[A-Za-z0-9_-]{1,256}\?format=raw&fields=id,threadId,raw\z|,
      path
    ) or
      Regex.match?(
        ~r|\A/gmail/v1/users/me/drafts/[A-Za-z0-9_-]{1,256}\?format=raw&fields=id,message\(id,threadId,raw\)\z|,
        path
      )
  end

  defp writer_target?("GET", path, :json) do
    path in [
      "/gmail/v1/users/me/labels?fields=labels(id,name,type)",
      "/gmail/v1/users/me/settings/sendAs?fields=sendAs(sendAsEmail,isPrimary,isDefault,verificationStatus)"
    ] or
      Regex.match?(
        ~r|\A/gmail/v1/users/me/drafts/[A-Za-z0-9_-]{1,256}\?format=minimal&fields=id,message\(id,threadId\)\z|,
        path
      )
  end

  defp writer_target?("POST", path, :json) do
    path == "/gmail/v1/users/me/labels?fields=id,name,type" or
      Regex.match?(
        ~r"\A/gmail/v1/users/me/(?:threads/[A-Za-z0-9_-]{1,256}/(?:modify|trash)|messages/[A-Za-z0-9_-]{1,256}/modify)\?fields=id\z",
        path
      ) or
      path in [
        "/resumable/upload/gmail/v1/users/me/drafts?uploadType=resumable",
        "/resumable/upload/gmail/v1/users/me/drafts/send?uploadType=resumable"
      ]
  end

  defp writer_target?("PUT", path, :json) do
    case :binary.split(path, "?") do
      [base, "uploadType=resumable"] ->
        Regex.match?(
          ~r"\A/resumable/upload/gmail/v1/users/me/drafts/[A-Za-z0-9_-]{1,256}\z",
          base
        )

      [base, _query] ->
        Regex.match?(
          ~r"\A/(?:resumable/)?upload/gmail/v1/users/me/drafts(?:/[A-Za-z0-9_-]{1,256})?\z",
          base
        ) and
          match?(
            {:ok, ^path},
            MailUpload.session_path("https://gmail.googleapis.com" <> path, base)
          )

      _ ->
        false
    end
  end

  defp writer_target?(_, _, _), do: false

  defp writer_emit(conn, req, turn, mutation, deadline) do
    streaming = is_list(req.body)
    first = if streaming, do: :stream, else: req.body

    with :ok <- before_emission(turn, deadline),
         :ok <- before_mutation(req.method, mutation),
         {:ok, conn, ref} <- Mint.HTTP.request(conn, req.method, req.path, req.headers, first),
         {:ok, conn} <- writer_body(conn, ref, req.body, turn, deadline) do
      acc = %{
        status: nil,
        headers: [],
        header_size: 0,
        size: 0,
        chunks: [],
        pending: [],
        pending_size: 0,
        response: req.response
      }

      writer_recv(conn, ref, acc, deadline)
    else
      {:error, stop} when stop in [:not_emitted, :emission_stopped] -> {:error, stop}
      _ -> {:error, :transport_error}
    end
  end

  defp before_mutation("GET", _mutation), do: :ok

  defp before_mutation(_, mutation) do
    if mutation.() == :ok, do: :ok, else: {:error, :not_emitted}
  end

  defp before_emission(turn, deadline) do
    if now() < deadline and turn.() == :ok, do: :ok, else: {:error, :not_emitted}
  end

  defp writer_body(conn, _, body, _, _) when is_binary(body), do: {:ok, conn}

  defp writer_body(conn, ref, [], turn, deadline) do
    # With Content-Length the final media slice (not Mint's :eof bookkeeping)
    # may already have completed the mutation.
    if before_emission(turn, deadline) == :ok,
      do: Mint.HTTP.stream_request_body(conn, ref, :eof),
      else: {:error, :emission_stopped}
  end

  defp writer_body(conn, ref, [slice | rest], turn, deadline) do
    case before_emission(turn, deadline) do
      :ok ->
        with {:ok, conn} <- Mint.HTTP.stream_request_body(conn, ref, slice),
             do: writer_body(conn, ref, rest, turn, deadline)

      _ ->
        {:error, :emission_stopped}
    end
  end

  defp writer_recv(conn, ref, acc, deadline) do
    left = deadline - now()

    if left > 0 do
      case Mint.HTTP.recv(conn, 0, min(15_000, left)) do
        {:ok, conn, events} -> writer_events(events, conn, ref, acc, deadline)
        {:error, _, reason, _} -> normalize_error(reason)
      end
    else
      {:error, :timeout}
    end
  end

  defp writer_events([], conn, ref, acc, deadline), do: writer_recv(conn, ref, acc, deadline)

  defp writer_events([{:status, ref, status} | rest], conn, ref, %{status: nil} = acc, deadline),
    do: writer_events(rest, conn, ref, %{acc | status: status}, deadline)

  defp writer_events([{:headers, ref, hs} | rest], conn, ref, acc, deadline) do
    size = acc.header_size + header_bytes(hs)
    headers = acc.headers ++ hs

    if size <= @max_headers and
         MailUpload.values(headers, "content-encoding") in [[], ["identity"]],
       do: writer_events(rest, conn, ref, %{acc | headers: headers, header_size: size}, deadline),
       else: {:error, :invalid_response}
  end

  defp writer_events([{:data, ref, chunk} | rest], conn, ref, acc, deadline) do
    case writer_data(acc, chunk) do
      {:ok, acc} -> writer_events(rest, conn, ref, acc, deadline)
      error -> error
    end
  end

  defp writer_events([{:done, ref}], _, ref, %{status: 200, response: {:raw, scanner}} = acc, _) do
    with {:ok, result} <- MailUpload.raw_finish(scanner),
         do: {:ok, %{status: 200, headers: acc.headers, body: result}}
  end

  defp writer_events([{:done, ref}], _, ref, acc, _) do
    body = IO.iodata_to_binary([Enum.reverse(acc.chunks), Enum.reverse(acc.pending)])
    {:ok, %{status: acc.status, headers: acc.headers, body: body}}
  end

  defp writer_events(_, _, _, _, _), do: {:error, :invalid_response}

  defp writer_data(%{status: 200, response: {:raw, scanner}} = acc, chunk) do
    with {:ok, scanner} <- raw_slices(scanner, chunk),
         do: {:ok, %{acc | response: {:raw, scanner}}}
  end

  defp writer_data(acc, chunk) do
    size = byte_size(chunk) + acc.size

    cond do
      size > 1_048_576 ->
        {:error, :response_too_large}

      byte_size(chunk) == 0 ->
        {:ok, acc}

      true ->
        # A one-byte HTTP chunk may reference a whole TLS record. Bound the
        # number of retained fragments independently of the wire byte allowance.
        part =
          if :binary.referenced_byte_size(chunk) == byte_size(chunk),
            do: chunk,
            else: :binary.copy(chunk)

        pending = [part | acc.pending]
        n = acc.pending_size + byte_size(part)

        if n >= 4096 do
          packed = IO.iodata_to_binary(Enum.reverse(pending))
          {:ok, %{acc | size: size, pending: [], pending_size: 0, chunks: [packed | acc.chunks]}}
        else
          {:ok, %{acc | size: size, pending: pending, pending_size: n}}
        end
    end
  end

  defp raw_slices(scanner, <<slice::binary-size(@slice), rest::binary>>) do
    with {:ok, scanner} <- MailUpload.raw_feed(scanner, slice), do: raw_slices(scanner, rest)
  end

  defp raw_slices(scanner, tail), do: MailUpload.raw_feed(scanner, tail)

  defp connect(host, timeout), do: connect(host, timeout, [])

  if Mix.env() == :test do
    defp connect(_host, _timeout, _overrides), do: {:error, :test_network_disabled}
  else
    defp connect(host, timeout, overrides) do
      Mint.HTTP.connect(:https, host, 443,
        protocols: [:http1],
        mode: :passive,
        log: false,
        max_header_list_size: @max_headers,
        transport_opts:
          Keyword.merge(
            [
              timeout: timeout,
              send_timeout: min(timeout, 1000),
              send_timeout_close: true,
              verify: :verify_peer,
              server_name_indication: String.to_charlist(host),
              cacerts: :public_key.cacerts_get(),
              versions: [:"tlsv1.3", :"tlsv1.2"]
            ],
            overrides
          )
      )
    end
  end

  defp send_request(conn, request, deadline) do
    case Mint.HTTP.request(conn, request.method, request.path, request.headers, request.body) do
      {:ok, conn, ref} -> receive_response(conn, ref, {nil, [], [], 0, 0}, deadline)
      {:error, _conn, reason} -> normalize_error(reason)
    end
  end

  defp receive_response(conn, ref, acc, deadline) do
    remaining = deadline - now()

    if remaining <= 0 do
      {:error, :timeout}
    else
      case Mint.HTTP.recv(conn, 0, remaining) do
        {:ok, conn, events} -> consume(events, conn, ref, acc, deadline)
        {:error, _conn, reason, _events} -> normalize_error(reason)
      end
    end
  end

  defp consume([], conn, ref, acc, deadline),
    do: receive_response(conn, ref, acc, deadline)

  defp consume([{:status, ref, status} | rest], conn, ref, {_, _, chunks, bytes, hs}, deadline),
    do: consume(rest, conn, ref, {status, [], chunks, bytes, hs}, deadline)

  defp consume(
         [{:headers, ref, headers} | rest],
         conn,
         ref,
         {status, old, chunks, bytes, hs},
         deadline
       ) do
    hs = hs + header_bytes(headers)

    if hs > @max_headers do
      {:error, :response_too_large}
    else
      consume(rest, conn, ref, {status, old ++ headers, chunks, bytes, hs}, deadline)
    end
  end

  defp consume(
         [{:data, ref, chunk} | rest],
         conn,
         ref,
         {status, headers, chunks, bytes, hs},
         deadline
       ) do
    bytes = bytes + byte_size(chunk)

    if bytes > @max_body do
      {:error, :response_too_large}
    else
      consume(rest, conn, ref, {status, headers, [chunk | chunks], bytes, hs}, deadline)
    end
  end

  defp consume([{:done, ref} | _], _conn, ref, {status, headers, chunks, _, _}, _deadline),
    do:
      {:ok,
       %{
         status: status,
         headers: headers,
         body: chunks |> Enum.reverse() |> IO.iodata_to_binary()
       }}

  defp consume(_, _conn, _ref, _acc, _deadline), do: {:error, :transport_error}

  defp normalize_error(%Mint.TransportError{reason: reason}), do: normalize_error(reason)

  defp normalize_error(%Mint.HTTPError{reason: {kind, _, _}})
       when kind in [:max_header_list_size_exceeded, :response_line_too_long],
       do: {:error, :response_too_large}

  defp normalize_error(:timeout), do: {:error, :timeout}
  defp normalize_error(_), do: {:error, :transport_error}

  defp header_bytes(headers),
    do: Enum.reduce(headers, 0, fn {key, value}, n -> n + byte_size(key) + byte_size(value) end)

  defp now, do: System.monotonic_time(:millisecond)
end
