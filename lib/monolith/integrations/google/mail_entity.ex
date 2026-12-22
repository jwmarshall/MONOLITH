defmodule Monolith.Integrations.Google.MailEntity do
  @moduledoc false
  alias Monolith.Integrations.Google.{MailBytes, MailEnvelope}

  @multiple ~w(received authentication-results x-received arc-seal arc-message-signature arc-authentication-results dkim-signature)
  @signed ~w(multipart/signed multipart/encrypted application/pkcs7-mime application/x-pkcs7-mime application/pgp-encrypted application/pgp-signature application/pkcs7-signature)
  @token "[A-Za-z0-9!#$%&'*+.^_`|~-]+"
  @param Regex.compile!(
           "\\A;[ \\t]*(#{@token})[ \\t]*=[ \\t]*(?:\"((?:[^\"\\\\]|\\\\.)*)\"|(#{@token}))[ \\t]*(.*)\\z",
           "s"
         )
  @type_re Regex.compile!("\\A#{@token}/#{@token}\\z")
  def parse(src, kind, reserve \\ nil) do
    c = :counters.new(2, [])
    entity(src, 0, src.size, [], kind, c, 1, reserve)
  catch
    :structure_limit -> throw(:edit_in_gmail)
  end

  defp entity(s, p, e, path, kind, c, depth, reserve) do
    q = header_end(s, p, e, depth, c)
    raw = MailBytes.small(s, p, q, 65_536)
    {rows, h} = headers(raw)
    {type, params, disp, filename} = part_metadata(h)

    node = %{
      src: s,
      start: p,
      body: q + 4,
      stop: e,
      path: path,
      headers: h,
      rows: rows,
      type: type,
      params: params,
      disp: disp,
      name: filename,
      cid: content_id(h["content-id"]),
      te: String.downcase(h["content-transfer-encoding"] || "7bit"),
      children: [],
      boundaries: [],
      nested: nil,
      blocked: false,
      size: 0,
      digest: nil
    }

    inspect_part(node, kind, c, depth, reserve)
  end

  defp header_end(s, p, e, depth, c) do
    :counters.add(c, 1, 1)
    if depth > 16 or :counters.get(c, 1) > 512, do: throw(:structure_limit)
    q = MailBytes.find(s, p, min(e, p + 65_536), "\r\n\r\n") || throw(:edit_in_gmail)
    :counters.add(c, 2, q + 4 - p)
    if :counters.get(c, 2) > 1_048_576, do: throw(:structure_limit)
    q
  end

  defp part_metadata(h) do
    {type, params} = parameters(h["content-type"] || "text/plain")
    {disp, dparams} = parameters(h["content-disposition"] || "inline")

    if not Regex.match?(@type_re, type) or disp not in ["inline", "attachment"],
      do: throw(:edit_in_gmail)

    if Enum.any?(Map.keys(params) ++ Map.keys(dparams), &String.contains?(&1, "*")),
      do: throw(:edit_in_gmail)

    {type, params, disp, filename(dparams["filename"], params["name"])}
  end

  defp filename(left, right) when is_binary(left) and is_binary(right) and left != right,
    do: throw(:edit_in_gmail)

  defp filename(left, right), do: decode_name(left || right)

  defp decode_name(nil), do: nil
  defp decode_name(name), do: MailEnvelope.decode_words(name)
  defp content_id(nil), do: nil

  defp content_id(value) do
    case Regex.run(~r/\A<([^<>\s\x00-\x1f]{1,254})>\z/, value, capture: :all_but_first) do
      [id] -> id
      _ -> throw(:edit_in_gmail)
    end
  end

  defp inspect_part(%{type: type, path: p} = node, :forward, _, _, _)
       when type in @signed and p != [], do: blocked(node)

  defp inspect_part(%{type: type}, _, _, _, _) when type in @signed, do: throw(:edit_in_gmail)

  defp inspect_part(%{type: "multipart/" <> _} = node, kind, c, depth, reserve) do
    if node.te not in ["7bit", "8bit"] or
         node.type not in ~w(multipart/mixed multipart/related multipart/alternative),
       do: throw(:edit_in_gmail)

    boundary = node.params["boundary"] || throw(:edit_in_gmail)

    if not Regex.match?(~r/\A[0-9A-Za-z'()+_,.\/:=? -]{1,70}\z/, boundary) or
         String.ends_with?(boundary, " "),
       do: throw(:edit_in_gmail)

    spans = boundaries(node, boundary)

    kids =
      spans
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.with_index()
      |> Enum.map(fn
        {[{_, start, false}, {stop, _, _}], i} ->
          entity(node.src, start, stop, node.path ++ [i], kind, c, depth + 1, reserve)
      end)

    %{node | children: kids, boundaries: spans}
  end

  defp inspect_part(%{type: "message/rfc822"} = node, kind, c, depth, reserve) do
    bytes = decoded(node, reserve)
    inner = MailBytes.new(bytes)
    sub = entity(inner, 0, inner.size, node.path ++ [0], kind, c, depth + 1, reserve)
    Enum.each(~w(from to cc), &MailEnvelope.addresses(sub.headers[&1]))
    for name <- ~w(subject date), value = sub.headers[name], do: MailEnvelope.decode_words(value)
    %{node | nested: sub, size: inner.size, digest: MailBytes.digest(bytes), blocked: sub.blocked}
  catch
    bad when bad in [:edit_in_gmail, :invalid_address] and kind == :forward and node.path != [] ->
      blocked(node)
  end

  defp inspect_part(%{type: "message/" <> _}, _, _, _, _), do: throw(:edit_in_gmail)

  defp inspect_part(node, kind, _, _, _) do
    {size, digest} =
      Enum.reduce(decode_stream(node, nil), {0, :crypto.hash_init(:sha256)}, fn chunk, {n, d} ->
        {n + byte_size(chunk), :crypto.hash_update(d, chunk)}
      end)

    %{node | size: size, digest: :crypto.hash_final(digest)}
  catch
    :edit_in_gmail
    when kind == :forward and node.path != [] and
           (node.disp == "attachment" or not is_nil(node.name)) ->
      blocked(node)
  end

  defp blocked(node) do
    %{node | blocked: true, size: node.stop - node.body}
  end

  defp headers(raw) do
    if Regex.match?(~r/\r(?!\n)|(?<!\r)\n|[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/, raw),
      do: throw(:edit_in_gmail)

    rows =
      raw
      |> :binary.split("\r\n", [:global])
      |> Enum.reduce([], &header_line/2)
      |> Enum.reverse()
      |> Enum.map(fn {name, rev} -> {name, rev |> Enum.reverse() |> Enum.join("\r\n")} end)

    fields =
      Enum.reduce(rows, %{}, fn {k, line}, acc ->
        if Map.has_key?(acc, k) and k not in @multiple, do: throw(:edit_in_gmail)
        [_, v] = :binary.split(line, ":")
        v = v |> String.replace(~r/\r\n[\t ]+/, " ") |> String.trim()
        Map.put(acc, k, v)
      end)

    {rows, fields}
  end

  defp header_line(<<w, _::binary>> = line, [{name, rev} | tail]) when w in [9, 32],
    do: [{name, [line | rev]} | tail]

  defp header_line(line, acc) do
    if length(acc) >= 256, do: throw(:edit_in_gmail)

    case :binary.split(line, ":") do
      [key, _] ->
        if not Regex.match?(~r/\A[A-Za-z0-9!#$%&'*+.^_`|~-]+\z/, key), do: throw(:edit_in_gmail)
        [{String.downcase(key), [line]} | acc]

      _ ->
        throw(:edit_in_gmail)
    end
  end

  defp parameters(s) do
    case :binary.split(s, ";") do
      [type] -> {String.downcase(String.trim(type)), %{}}
      [type, rest] -> {String.downcase(String.trim(type)), params(";" <> rest, %{})}
    end
  end

  defp params("", p), do: p

  defp params(s, p) do
    case Regex.run(@param, s, capture: :all_but_first) do
      [k, quoted, token, rest] ->
        name = String.downcase(k)
        if Map.has_key?(p, name) or map_size(p) >= 32, do: throw(:edit_in_gmail)
        v = if quoted == "", do: token, else: Regex.replace(~r/\\(.)/s, quoted, "\\1")
        params(rest, Map.put(p, name, v))

      _ ->
        throw(:edit_in_gmail)
    end
  end

  defp boundaries(n, b) do
    marker = "--" <> b

    first =
      if n.stop - n.body >= byte_size(marker) and
           MailBytes.small(n.src, n.body, n.body + byte_size(marker), 72) == marker,
         do: n.body

    spans(n, marker, n.body, first, []) |> Enum.reverse()
  end

  defp spans(n, m, pos, first, acc) do
    found = first || next_marker(n, m, pos)

    after_marker = found + byte_size(m)
    line_end = MailBytes.find(n.src, after_marker, min(n.stop, after_marker + 1024), "\r\n")
    stop = line_end || min(n.stop, after_marker + 1024)
    tail = MailBytes.small(n.src, after_marker, stop, 1024)
    delim_start = if found == n.body, do: found, else: found - 2

    case delimiter(tail, line_end, stop == n.stop) do
      :close when acc != [] ->
        [{delim_start, min(n.stop, stop + 2), true} | acc]

      :open ->
        if length(acc) >= 512, do: throw(:edit_in_gmail)
        spans(n, m, stop, nil, [{delim_start, stop + 2, false} | acc])

      _ ->
        spans(n, m, after_marker, nil, acc)
    end
  end

  defp next_marker(n, marker, pos) do
    case MailBytes.find(n.src, pos, n.stop, "\r\n" <> marker) do
      nil -> throw(:edit_in_gmail)
      q -> q + 2
    end
  end

  defp delimiter(tail, line_end, at_end) do
    cond do
      Regex.match?(~r/\A--[\t ]*\z/, tail) and (at_end or not is_nil(line_end)) -> :close
      Regex.match?(~r/\A[\t ]*\z/, tail) and not is_nil(line_end) -> :open
      true -> :none
    end
  end

  def raw(n), do: MailBytes.range(n.src, n.start, n.stop)
  def body(n), do: MailBytes.range(n.src, n.body, n.stop)
  def decoded(n, reserve \\ nil), do: Enum.to_list(decode_stream(n, reserve))

  defp decode_stream(%{te: te} = n, _reserve) when te in ["7bit", "8bit"] do
    Stream.map(body(n), fn s ->
      if te == "7bit" and Regex.match?(~r/[\x80-\xff]/, s), do: throw(:edit_in_gmail)
      s
    end)
  end

  defp decode_stream(%{te: "base64"} = n, reserve) do
    Stream.transform(body(n) ++ [:eof], {"", false}, fn
      :eof, {"", _} = a ->
        {[], a}

      :eof, _ ->
        throw(:edit_in_gmail)

      s, {carry, ended} ->
        s = :binary.replace(s, ["\r", "\n", " ", "\t"], "", [:global])
        if ended and s != "", do: throw(:edit_in_gmail)
        b = carry <> s
        take = byte_size(b) - rem(byte_size(b), 4)
        <<prefix::binary-size(^take), rest::binary>> = b
        if reserve && take > 0, do: reserve.(div(take, 4) * 3)

        case Base.decode64(prefix) do
          {:ok, out} -> {[out], {rest, ended or String.ends_with?(prefix, "=")}}
          _ -> throw(:edit_in_gmail)
        end
    end)
  end

  defp decode_stream(%{te: "quoted-printable"} = n, reserve) do
    Stream.transform(body(n) ++ [:eof], "", fn
      :eof, "" ->
        {[], ""}

      :eof, _ ->
        throw(:edit_in_gmail)

      s, tail ->
        s = if tail == "", do: s, else: tail <> s

        carry =
          case Regex.run(~r/=(?:\r|[0-9a-fA-F])?\z/, s, return: :index) do
            [{_, l}] -> l
            _ -> 0
          end

        size = byte_size(s) - carry
        <<prefix::binary-size(^size), rest::binary>> = s
        if Regex.match?(~r/=(?!\r\n|[0-9a-fA-F]{2})/, prefix), do: throw(:edit_in_gmail)
        out = decode_qp(prefix, reserve)
        {[out], rest}
    end)
  end

  defp decode_stream(_, _), do: throw(:edit_in_gmail)

  defp decode_qp(prefix, reserve) do
    if :binary.match(prefix, "=") == :nomatch do
      prefix
    else
      if reserve, do: reserve.(byte_size(prefix))

      Regex.replace(~r/=(\r\n|[0-9a-fA-F]{2})/, prefix, fn
        _, "\r\n" -> ""
        _, hex -> <<String.to_integer(hex, 16)>>
      end)
    end
  end

  def mime_rows(n),
    do:
      Enum.filter(n.rows, fn {k, _} ->
        k in ~w(content-type content-transfer-encoding content-disposition content-id)
      end)

  def lines(rows), do: Enum.map(rows, fn {_, l} -> [l, "\r\n"] end)
  def flatten(n), do: [n | Enum.flat_map(n.children ++ List.wrap(n.nested), &flatten/1)]
end
