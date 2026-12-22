defmodule Monolith.Integrations.Google.MailUpload do
  @moduledoc false
  @chunk 4 * 1024 * 1024
  @slice 64 * 1024
  @max 36_700_160
  @root "/resumable/upload/gmail/v1/users/me/drafts"
  @host "gmail.googleapis.com"
  @id ~r/\A[a-zA-Z0-9_-]+\z/

  def id?(value), do: is_binary(value) and byte_size(value) in 1..128 and Regex.match?(@id, value)

  def upload(effect, params, exchange, revision, pause \\ &Process.sleep/1) do
    limit = System.monotonic_time(:millisecond) + 300_000
    deadline = min(Map.get(params, :deadline, limit), limit)

    with %{seal: seal} <- params,
         :ok <- check_seal(seal),
         {:ok, {method, path, json}} <- target(effect, params),
         :ok <- compare(effect, params, revision, deadline),
         {:ok, %{status: 200, headers: headers}} <-
           exchange.(
             method,
             path <> "?uploadType=resumable",
             [
               {"content-type", "application/json; charset=UTF-8"},
               {"content-length", Integer.to_string(byte_size(json))},
               {"x-upload-content-type", "message/rfc822"},
               {"x-upload-content-length", Integer.to_string(seal.byte_length)}
             ],
             json,
             :json,
             deadline
           ),
         [location] <- values(headers, "location"),
         {:ok, session} <- session_path(location, path) do
      media(%{
        effect: effect,
        params: params,
        session: session,
        n: seal.byte_length,
        exchange: exchange,
        revision: revision,
        pause: pause,
        deadline: deadline,
        next: 0,
        puts: 0,
        probes: 0,
        stalled: 0
      })
    else
      {:error, reason} -> {:error, reason}
      {:ok, %{status: code}} when code in [400, 401, 403, 413, 422, 429] -> refusal(code)
      _ -> {:error, :session_not_opened}
    end
  end

  defp check_seal(%{byte_length: n}) when n > @max, do: {:error, :message_too_large}

  defp check_seal(%{byte_length: n, segments: segments, sha256: digest})
       when is_integer(n) and n in 1..@max and is_list(segments) and byte_size(digest) == 32 do
    result = Enum.reduce_while(segments, {0, :crypto.hash_init(:sha256)}, &hash_part(&1, &2, n))

    case result do
      {^n, hash} -> if :crypto.hash_final(hash) == digest, do: :ok, else: {:error, :invalid_seal}
      _ -> {:error, :invalid_seal}
    end
  end

  defp check_seal(_), do: {:error, :invalid_seal}

  defp hash_part(part, {size, hash}, n)
       when is_binary(part) and byte_size(part) in 1..@slice and size + byte_size(part) <= n,
       do: {:cont, {size + byte_size(part), :crypto.hash_update(hash, part)}}

  defp hash_part(_, _, _), do: {:halt, :invalid}

  defp target(effect, p) do
    case Map.get(p, :thread_id) do
      nil ->
        draft_target(effect, p, %{})

      thread ->
        if id?(thread),
          do: draft_target(effect, p, %{"threadId" => thread}),
          else: {:error, :invalid_target}
    end
  end

  defp draft_target(:create_draft, p, metadata) do
    if is_nil(p[:draft_id]),
      do: {:ok, {"POST", @root, Jason.encode!(%{message: metadata})}},
      else: {:error, :invalid_target}
  end

  defp draft_target(effect, %{draft_id: d, message_id: m}, metadata)
       when effect in [:update_draft, :send_draft] do
    if id?(d) and id?(m) do
      {method, suffix} = if effect == :send_draft, do: {"POST", "send"}, else: {"PUT", d}
      {:ok, {method, @root <> "/" <> suffix, Jason.encode!(%{id: d, message: metadata})}}
    else
      {:error, :invalid_target}
    end
  end

  defp draft_target(_, _, _), do: {:error, :invalid_target}

  defp compare(:create_draft, _, _, _), do: :ok

  defp compare(_, p, revision, deadline) do
    case revision.(p.draft_id, deadline) do
      {:ok, %{draft_id: d, message_id: m, thread_id: t}}
      when d == p.draft_id and m == p.message_id ->
        if is_nil(Map.get(p, :thread_id)) or p.thread_id == t,
          do: :ok,
          else: {:error, :draft_conflict}

      {:ok, _} ->
        {:error, :draft_conflict}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def session_path(location, init_path)
      when is_binary(location) and byte_size(location) <= 4096 do
    # Compare the wire spelling, not a normalized URI: encoding, userinfo, fragments,
    # host suffixes and path normalization must never create an equivalent destination.
    with [authority_path, query] <- :binary.split(location, "?"),
         [_, host, path] <- Regex.run(~r/\Ahttps:\/\/([^\/]+)(\/[^?]+)\z/, authority_path),
         true <- host in [@host, @host <> ":443"],
         true <-
           path in [init_path, String.replace_prefix(init_path, "/resumable/upload/", "/upload/")],
         true <- valid_query?(query) do
      {:ok, path <> "?" <> query}
    else
      _ -> {:error, :invalid_session}
    end
  end

  def session_path(_, _), do: {:error, :invalid_session}

  defp valid_query?(query) do
    case String.split(query, "&") |> Enum.sort() do
      ["upload_id=" <> id] -> upload_id?(id)
      ["uploadType=resumable", "upload_id=" <> id] -> upload_id?(id)
      _ -> false
    end
  end

  defp upload_id?(id), do: byte_size(id) in 1..4000 and Regex.match?(~r/\A[A-Za-z0-9._~-]+\z/, id)

  defp media(%{puts: 12}), do: {:error, :upload_interrupted}

  defp media(s) do
    size = min(@chunk, s.n - s.next)
    hi = s.next + size
    final = hi == s.n

    with true <- remaining(s) > 0,
         :ok <- if(final, do: compare(s.effect, s.params, s.revision, s.deadline), else: :ok) do
      headers = [
        {"content-type", "message/rfc822"},
        {"content-length", to_string(size)},
        {"content-range", "bytes #{s.next}-#{hi - 1}/#{s.n}"}
      ]

      result =
        s.exchange.(
          "PUT",
          s.session,
          headers,
          range(s.params.seal.segments, s.next, size),
          :json,
          s.deadline
        )

      resolve(result, %{s | puts: s.puts + 1}, hi, final, false)
    else
      false -> {:error, :timeout}
      {:error, _} = error -> error
    end
  end

  defp resolve({:ok, %{status: code, body: body}}, s, _, true, _) when code in [200, 201] do
    with {:ok, doc} <- json(body),
         {:ok, ids} <- resource(doc, s.effect, s.params),
         do: {:ok, ids},
         else: (_ -> :unknown)
  end

  defp resolve({:ok, %{status: 308}}, _, _, true, _), do: :unknown

  defp resolve({:ok, %{status: 308, headers: headers}}, s, hi, false, probe?) do
    with {:ok, next} <- acknowledged(values(headers, "range"), s.next, hi, s.n, probe?),
         stalled = if(next == s.next, do: s.stalled + 1, else: 0),
         true <- stalled <= 2 do
      media(%{s | next: next, stalled: stalled})
    else
      _ -> {:error, :invalid_progress}
    end
  end

  defp resolve({:ok, %{status: code}}, s, hi, final, _) when code in 500..599 or code == 408,
    do: probe(s, hi, final)

  defp resolve({:error, :not_emitted}, _, _, _, false), do: {:error, :not_emitted}

  defp resolve({:error, reason}, _, _, final, _) when reason in [:not_emitted, :emission_stopped],
    do: if(final, do: :unknown, else: {:error, :upload_interrupted})

  defp resolve({:error, _}, s, hi, final, _), do: probe(s, hi, final)

  defp resolve({:ok, %{status: code}}, _, _, _, false)
       when code in [400, 401, 403, 413, 422, 429],
       do: refusal(code)

  defp resolve(_, _, _, true, _), do: :unknown
  defp resolve(_, _, _, false, _), do: {:error, :upload_interrupted}

  defp refusal(401), do: {:error, :unauthorized}
  defp refusal(403), do: {:error, :forbidden}
  defp refusal(413), do: {:error, :message_too_large}
  defp refusal(429), do: {:error, :rate_limited}
  defp refusal(_), do: {:error, :provider_refused}

  defp probe(s, hi, final) do
    delay = (s.probes + 1) * 1000

    if s.probes < 2 and remaining(s) > delay do
      s.pause.(delay)

      result =
        s.exchange.(
          "PUT",
          s.session,
          [{"content-length", "0"}, {"content-range", "bytes */#{s.n}"}],
          "",
          :json,
          s.deadline
        )

      resolve(result, %{s | probes: s.probes + 1}, hi, final, true)
    else
      if final, do: :unknown, else: {:error, :upload_interrupted}
    end
  end

  defp remaining(s), do: s.deadline - System.monotonic_time(:millisecond)

  defp acknowledged([], 0, _, _, _), do: {:ok, 0}

  defp acknowledged([value], last, hi, n, probe?) when byte_size(value) <= 32 do
    pattern =
      if probe?, do: ~r/\A(?:bytes=)?0-([0-9]{1,10})\z/, else: ~r/\Abytes=0-([0-9]{1,10})\z/

    with [_, digits] <- Regex.run(pattern, value),
         next = String.to_integer(digits) + 1,
         true <- next >= last and next <= hi and next < n,
         do: {:ok, next},
         else: (_ -> :error)
  end

  defp acknowledged(_, _, _, _, _), do: :error

  defp range(_, _, 0), do: []

  defp range([part | rest], start, count) when byte_size(part) <= start,
    do: range(rest, start - byte_size(part), count)

  defp range([part | rest], start, count) do
    size = min(byte_size(part) - start, count)
    [binary_part(part, start, size) | range(rest, 0, count - size)]
  end

  def resource(%{"id" => d, "message" => %{"id" => m, "threadId" => t} = inner} = doc, effect, p)
      when effect in [:create_draft, :update_draft, :draft_revision] do
    if not Map.has_key?(doc, "error") and not Map.has_key?(inner, "error") and
         Enum.all?([d, m, t], &id?/1) and expected_draft?(effect, p, d, m) and
         p[:thread_id] in [nil, t],
       do: {:ok, %{draft_id: d, message_id: m, thread_id: t}},
       else: {:error, :invalid_response}
  end

  def resource(%{"id" => m, "threadId" => t} = doc, :send_draft, p) do
    if not Map.has_key?(doc, "error") and not Map.has_key?(doc, "message") and id?(m) and id?(t) and
         Map.get(p, :thread_id) in [nil, t],
       do: {:ok, %{message_id: m, thread_id: t}},
       else: {:error, :invalid_response}
  end

  def resource(_, _, _), do: {:error, :invalid_response}

  defp expected_draft?(:create_draft, _, _, _), do: true
  defp expected_draft?(:update_draft, p, d, m), do: p[:draft_id] == d and p[:message_id] != m
  defp expected_draft?(:draft_revision, p, d, _), do: p[:draft_id] == d

  def values(headers, name), do: for({^name, value} <- headers, do: value)

  def json(body) when is_binary(body) and byte_size(body) <= 1_048_576 do
    with true <- shape_budget?(body, 0, 0, :outside, 0),
         {:ok, %Jason.OrderedObject{} = obj} <- Jason.decode(body, objects: :ordered_objects),
         {:ok, doc} <- unique(obj, 0),
         false <- Map.has_key?(doc, "error") do
      {:ok, doc}
    else
      _ -> {:error, :invalid_response}
    end
  end

  def json(_), do: {:error, :invalid_response}

  # Charge shape before Jason materializes lists/maps, not after decoding a
  # one-megabyte array of empty objects or a million-digit integer.
  defp shape_budget?(_, depth, count, _, size)
       when depth < 0 or depth > 16 or count > 32_768 or size > 16_384, do: false

  defp shape_budget?(<<>>, depth, _, mode, _), do: depth == 0 and mode == :outside

  defp shape_budget?(<<?\\, _, tail::binary>>, d, n, :string, k),
    do: shape_budget?(tail, d, n, :string, k + 2)

  defp shape_budget?(<<?", tail::binary>>, d, n, :string, _),
    do: shape_budget?(tail, d, n, :outside, 0)

  defp shape_budget?(<<_, tail::binary>>, d, n, :string, k),
    do: shape_budget?(tail, d, n, :string, k + 1)

  defp shape_budget?(<<?", tail::binary>>, d, n, :outside, _),
    do: shape_budget?(tail, d, n, :string, 0)

  defp shape_budget?(<<c, tail::binary>>, d, n, _, _) when c in [?[, ?{],
    do: shape_budget?(tail, d + 1, n + 1, :outside, 0)

  defp shape_budget?(<<c, tail::binary>>, d, n, _, _) when c in [?], ?}],
    do: shape_budget?(tail, d - 1, n, :outside, 0)

  defp shape_budget?(<<c, tail::binary>>, d, n, _, _) when c in [?,, ?:],
    do: shape_budget?(tail, d, n + 1, :outside, 0)

  defp shape_budget?(<<c, tail::binary>>, d, n, _, _) when c in [32, 9, 13, 10],
    do: shape_budget?(tail, d, n, :outside, 0)

  defp shape_budget?(<<_, tail::binary>>, d, n, :outside, k) when k < 32,
    do: shape_budget?(tail, d, n, :outside, k + 1)

  defp shape_budget?(_, _, _, _, _), do: false

  defp unique(_, depth) when depth > 16, do: :error

  defp unique(%Jason.OrderedObject{values: pairs}, depth) do
    Enum.reduce_while(pairs, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      with false <- Map.has_key?(acc, key), {:ok, value} <- unique(value, depth + 1) do
        {:cont, {:ok, Map.put(acc, key, value)}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  defp unique(list, depth) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case unique(item, depth + 1) do
        {:ok, item} -> {:cont, {:ok, [item | acc]}}
        _ -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      _ -> :error
    end
  end

  defp unique(value, _), do: {:ok, value}

  # Closed JSON grammar for the two fields projections. Lex quoted identifiers and
  # raw independently; the latter is never a JSON token in a general-purpose tree.
  def raw_start(kind, expected, reserve)
      when kind in [:raw_message, :raw_draft] and is_function(reserve, 1) do
    %{
      kind: kind,
      expected: expected,
      reserve: reserve,
      state: :start,
      object: nil,
      fields: %{},
      key: nil,
      token: "",
      pending: [],
      pending_size: 0,
      segments: [],
      decoded: 0,
      wire: 0,
      framing: 0
    }
  end

  def raw_feed(state, data) when is_binary(data) do
    wire = state.wire + byte_size(data)

    if wire <= 86 * 1024 * 1024,
      do: scan(%{state | wire: wire}, data),
      else: {:error, :source_too_large}
  end

  def raw_finish(%{state: :done, decoded: n} = s) when n > 0 do
    m = %{message_id: s.fields[{:message, "id"}], thread_id: s.fields[{:message, "threadId"}]}
    ids = if s.kind == :raw_draft, do: Map.put(m, :draft_id, s.fields[{:draft, "id"}]), else: m

    if Enum.all?(ids, fn {key, value} ->
         id?(value) and Map.get(s.expected, key) in [nil, value]
       end),
       do: {:ok, Map.put(ids, :segments, Enum.reverse(s.segments))},
       else: {:error, :source_conflict}
  end

  def raw_finish(_), do: {:error, :invalid_response}

  defp scan(s, <<>>), do: {:ok, s}

  defp scan(%{state: :raw} = s, data) do
    case :binary.split(data, "\"") do
      [part] ->
        raw_part(s, part)

      [part, tail] ->
        with {:ok, s} <- raw_part(s, part), {:ok, s} <- decode_pending(s, true) do
          scan(%{s | state: :separator}, tail)
        end
    end
  end

  defp scan(%{framing: n}, _) when n >= 16_384, do: {:error, :invalid_response}

  defp scan(s, <<c, tail::binary>>) do
    s = %{s | framing: s.framing + 1}

    case step(s, c) do
      {:ok, s} -> scan(s, tail)
      error -> error
    end
  end

  defp step(%{state: state} = s, c) when c in [32, 9, 10, 13] and state not in [:key, :id],
    do: {:ok, s}

  defp step(%{state: :start} = s, ?{),
    do:
      {:ok,
       %{s | state: :key_start, object: if(s.kind == :raw_draft, do: :draft, else: :message)}}

  defp step(%{state: :key_start} = s, ?"), do: {:ok, %{s | state: :key, token: ""}}

  defp step(%{state: :key, token: key} = s, ?") do
    keys = if s.object == :draft, do: ["id", "message"], else: ["id", "threadId", "raw"]

    if key in keys and not Map.has_key?(s.fields, {s.object, key}),
      do:
        {:ok, %{s | key: key, state: :colon, fields: Map.put(s.fields, {s.object, key}, :seen)}},
      else: {:error, :invalid_response}
  end

  defp step(%{state: :key, token: token} = s, c) when byte_size(token) < 8 and c in ?A..?z,
    do: {:ok, %{s | token: <<token::binary, c>>}}

  defp step(%{state: :colon} = s, ?:), do: {:ok, %{s | state: :value}}

  defp step(%{state: :value, object: :draft, key: "message"} = s, ?{),
    do: {:ok, %{s | state: :key_start, object: :message}}

  defp step(%{state: :value, key: "raw"} = s, ?"), do: {:ok, %{s | state: :raw}}

  defp step(%{state: :value, key: key} = s, ?") when key in ["id", "threadId"],
    do: {:ok, %{s | state: :id, token: ""}}

  defp step(%{state: :id, token: token} = s, ?") when byte_size(token) > 0,
    do: {:ok, %{s | state: :separator, fields: Map.put(s.fields, {s.object, s.key}, token)}}

  defp step(%{state: :id, token: token} = s, c)
       when byte_size(token) < 128 and
              (c in ?0..?9 or c in ?A..?Z or c in ?a..?z or c in [?_, ?-]),
       do: {:ok, %{s | token: <<token::binary, c>>}}

  defp step(%{state: :separator} = s, ?,), do: {:ok, %{s | state: :key_start}}

  defp step(%{state: :separator} = s, ?}) do
    required = if s.object == :message, do: ["id", "threadId", "raw"], else: ["id", "message"]

    if Enum.all?(required, &Map.has_key?(s.fields, {s.object, &1})) do
      if s.object == :message and s.kind == :raw_draft,
        do: {:ok, %{s | object: :draft}},
        else: {:ok, %{s | state: :done}}
    else
      {:error, :invalid_response}
    end
  end

  defp step(_, _), do: {:error, :invalid_response}

  defp raw_part(s, <<>>), do: {:ok, s}

  defp raw_part(%{pending_size: @slice} = s, part) do
    with {:ok, s} <- decode_pending(s, false), do: raw_part(s, part)
  end

  defp raw_part(s, part) do
    take = min(byte_size(part), @slice - s.pending_size)
    <<chunk::binary-size(^take), rest::binary>> = part
    chunk = if :binary.referenced_byte_size(chunk) > take, do: :binary.copy(chunk), else: chunk
    raw_part(%{s | pending_size: s.pending_size + take, pending: [chunk | s.pending]}, rest)
  end

  defp decode_pending(s, last?) do
    text = s.pending |> Enum.reverse() |> IO.iodata_to_binary()
    length = byte_size(text)
    padding = if last?, do: length - byte_size(String.trim_trailing(text, "=")), else: 0
    unpadded = length - padding
    n = div(unpadded * 6, 8)

    cond do
      not valid_encoding?(text, unpadded, padding, last?) -> {:error, :invalid_response}
      s.decoded + n > 64 * 1024 * 1024 -> {:error, :source_too_large}
      n == 0 -> {:ok, s}
      true -> decode_reserved(s, text, n, last?, padding)
    end
  end

  defp valid_encoding?(text, unpadded, padding, last?) do
    padding <= 2 and rem(unpadded, 4) != 1 and
      (padding == 0 or rem(byte_size(text), 4) == 0) and
      Regex.match?(~r/\A[A-Za-z0-9_-]*={0,2}\z/, text) and
      (last? or not String.contains?(text, "="))
  end

  defp decode_reserved(s, text, n, last?, padding) do
    with :ok <- s.reserve.(n),
         {:ok, decoded} <- Base.url_decode64(text, padding: false),
         true <-
           byte_size(decoded) == n and
             (not last? or Base.url_encode64(decoded, padding: padding > 0) == text) do
      decoded =
        if :binary.referenced_byte_size(decoded) == n, do: decoded, else: :binary.copy(decoded)

      {:ok,
       %{
         s
         | segments: [decoded | s.segments],
           decoded: s.decoded + n,
           pending: [],
           pending_size: 0
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_response}
    end
  end
end
