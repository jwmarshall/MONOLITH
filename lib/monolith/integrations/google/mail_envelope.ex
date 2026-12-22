defmodule Monolith.Integrations.Google.MailEnvelope do
  @moduledoc false
  @addr ~r/\A[A-Za-z0-9!#$%&'*+\/=?^_`{|}~-]+(?:\.[A-Za-z0-9!#$%&'*+\/=?^_`{|}~-]+)*@(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)*[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\z/
  @msgid ~r/\A<[^\s<>@\x00-\x1F\x7F]+@[^\s<>@\x00-\x1F\x7F]+>\z/

  def addresses(nil), do: []

  def addresses(s) when is_binary(s) and byte_size(s) <= 16_384 do
    safe!(s)
    list(s, 0, 0, false, false, false, [], s) |> Enum.reverse()
  end

  def addresses(_), do: throw(:invalid_address)
  defp list(<<>>, start, pos, false, false, false, acc, s), do: entry(s, start, pos, acc)

  defp list(<<92, _, rest::binary>>, start, pos, true, a, g, acc, s),
    do: list(rest, start, pos + 2, true, a, g, acc, s)

  defp list(<<34, rest::binary>>, start, pos, q, a, g, acc, s),
    do: list(rest, start, pos + 1, !q, a, g, acc, s)

  defp list(<<60, rest::binary>>, start, pos, false, false, g, acc, s),
    do: list(rest, start, pos + 1, false, true, g, acc, s)

  defp list(<<62, rest::binary>>, start, pos, false, true, g, acc, s),
    do: list(rest, start, pos + 1, false, false, g, acc, s)

  defp list(<<58, rest::binary>>, start, pos, false, false, false, acc, s) do
    phrase!(binary_part(s, start, pos - start))
    list(rest, pos + 1, pos + 1, false, false, true, acc, s)
  end

  defp list(<<c, rest::binary>>, start, pos, false, false, g, acc, s)
       when c == 44 or (c == 59 and g) do
    list(rest, pos + 1, pos + 1, false, false, g and c != 59, entry(s, start, pos, acc), s)
  end

  defp list(<<c, rest::binary>>, start, pos, q, a, g, acc, s) when q or c not in [58, 59, 60, 62],
    do: list(rest, start, pos + 1, q, a, g, acc, s)

  defp list(_, _, _, _, _, _, _, _), do: throw(:invalid_address)

  defp entry(s, start, pos, acc) do
    case s |> binary_part(start, pos - start) |> String.trim() do
      "" ->
        acc

      str ->
        [mailbox!(extract_mailbox(str)) | acc]
    end
  end

  defp extract_mailbox(s) do
    case Regex.run(~r/\A(.*)<([^<>]+)>\z/s, s, capture: :all_but_first) do
      [name, addr] ->
        if String.trim(name) != "", do: phrase!(name)
        String.trim(addr)

      nil ->
        s
    end
  end

  defp phrase!(name) do
    if not Regex.match?(~r/\A(?:"(?:[^"\\]|\\.)+"|[^,:;<>@"()\\])+\z/u, String.trim(name)),
      do: throw(:invalid_address)
  end

  def mailbox!(s) when is_binary(s) and byte_size(s) <= 254 do
    if not Regex.match?(@addr, s) or byte_size(hd(:binary.split(s, "@"))) > 64,
      do: throw(:invalid_address)

    s
  end

  def mailbox!(_), do: throw(:invalid_address)

  def prepare(h, opts) do
    ids = accepted_identities(opts.identities)
    self = Map.new(ids, fn i -> {String.downcase(i.email), i.email} end)
    from = addresses(h["from"])
    to = addresses(h["to"])
    cc = addresses(h["cc"])
    if length(from) > 1, do: throw(:invalid_address)

    validate_sender(opts.kind, h, from)
    authored = Enum.find_value(from, &self[String.downcase(&1)])
    identity = select_identity(ids, self, authored, to ++ cc, opts.kind)
    subject = decode_words(h["subject"] || "")
    {to, cc, bcc, thread_headers} = destinations(opts.kind, h, {from, to, cc}, self, authored)
    validate_saved_reply(opts, h)

    {%{
       "from" => identity,
       "to" => to,
       "cc" => cc,
       "bcc" => bcc,
       "source" => source_label(opts),
       "subject" => if(opts.kind == :forward, do: "Fwd: " <> subject, else: subject)
     }, thread_headers}
  end

  # The raw MIME on resume is Gmail's current draft, not the message the
  # owner chose. Only the authorized original reader can describe that target.
  defp source_label(%{
         source_id: id,
         source_descriptor: %{message_id: id, position: pos, sender: sender}
       })
       when is_binary(id) and byte_size(id) in 1..1024 and pos in 1..1_000_000 do
    "Message #{pos} · " <> display_sender(sender)
  end

  defp source_label(_), do: throw(:edit_in_gmail)

  defp display_sender(nil), do: "(unknown sender)"

  defp display_sender(s) when is_binary(s) and byte_size(s) <= 1024 do
    if not String.valid?(s), do: throw(:edit_in_gmail)

    case s |> String.replace(~r/[\p{Cc}\p{Cf}\p{Z}]+/u, " ") |> String.trim() do
      "" -> "(unknown sender)"
      s when byte_size(s) <= 254 -> s
      s -> binary_part(s, 0, utf8_prefix(s, 251)) <> "…"
    end
  end

  defp display_sender(_), do: throw(:edit_in_gmail)

  defp select_identity(_, _, nil, _, :resume), do: throw(:identity_review)
  defp select_identity(_, _, authored, _, _) when is_binary(authored), do: authored

  defp select_identity(ids, self, nil, visible, _) do
    Enum.find_value(visible, &self[String.downcase(&1)]) ||
      Enum.find_value(ids, &(&1.default && &1.email)) ||
      Enum.find_value(ids, &(&1.primary && &1.email)) || throw(:identity_review)
  end

  defp accepted_identities(rows) when is_list(rows) and length(rows) <= 256 do
    ids = Enum.filter(rows, &(&1.primary or &1.accepted))
    Enum.each(ids, &mailbox!(&1.email))
    ids
  end

  defp accepted_identities(_), do: throw(:identity_review)

  defp validate_sender(:resume, h, from) do
    if Enum.any?(Map.keys(h), &String.starts_with?(&1, "resent-")) or
         (h["sender"] && not same_sender?(h["sender"], from)),
       do: throw(:edit_in_gmail)
  end

  defp validate_sender(_, _, _), do: :ok

  # A saved From still has to match an accepted account identity. Gmail self
  # addresses are case-insensitive; preserve the original header spelling.
  defp same_sender?(sender, [from]) do
    case addresses(sender) do
      [address] -> String.downcase(address) == String.downcase(from)
      _ -> false
    end
  end

  defp same_sender?(_, _), do: false

  defp validate_saved_reply(%{kind: :resume, compose_kind: :forward}, h) do
    if Map.has_key?(h, "references") or Map.has_key?(h, "in-reply-to"), do: throw(:edit_in_gmail)
  end

  defp validate_saved_reply(%{kind: :resume, compose_kind: k}, h)
       when k in [:reply, :reply_all] do
    if not Map.has_key?(h, "subject"), do: throw(:missing_reply_headers)
    parent = message_id!(h["in-reply-to"])

    last =
      Enum.reduce(String.split(h["references"] || ""), nil, fn ref, _ -> message_id!(ref) end)

    if last != parent or parent == h["message-id"], do: throw(:missing_reply_headers)
  end

  defp validate_saved_reply(_, _), do: :ok

  defp destinations(:resume, h, {_, to, cc}, _, _), do: {to, cc, addresses(h["bcc"]), []}
  defp destinations(:forward, _, _, _, _), do: {[], [], [], []}

  defp destinations(kind, h, {from, to, cc}, self, authored) when kind in [:reply, :reply_all] do
    if from == [] or not Map.has_key?(h, "subject"), do: throw(:missing_reply_headers)
    id = message_id!(h["message-id"])
    refs = Enum.map(String.split(h["references"] || ""), &message_id!/1)
    if id in refs, do: throw(:missing_reply_headers)

    thread = [
      "In-Reply-To: ",
      id,
      "\r\nReferences: ",
      Enum.intersperse(Enum.uniq(refs ++ [id]), "\r\n "),
      "\r\n"
    ]

    to = visible(to, self)
    cc = visible(cc, self)
    first = reply_to(authored, addresses(h["reply-to"]), from, to, cc, self)
    {to, cc} = visible_recipients(kind, first, to, cc)
    {to, cc, [], thread}
  end

  defp visible(addrs, self), do: Enum.reject(addrs, &Map.has_key?(self, String.downcase(&1)))
  defp reply_to(nil, [], from, _, _, self), do: visible(from, self)
  defp reply_to(nil, reply_to, _, _, _, self), do: visible(reply_to, self)
  defp reply_to(_, _, _, [], cc, _), do: cc
  defp reply_to(_, _, _, to, _, _), do: to
  defp visible_recipients(:reply, first, _, _), do: {unique(first), []}

  defp visible_recipients(:reply_all, first, to, cc) do
    tos = unique(first ++ to)
    seen = MapSet.new(tos, &key/1)
    {tos, cc |> unique() |> Enum.reject(&MapSet.member?(seen, key(&1)))}
  end

  defp key(s) do
    [l, d] = String.split(s, "@", parts: 2)
    {l, String.downcase(d)}
  end

  defp unique(l), do: Enum.uniq_by(l, &key/1)

  defp message_id!(s) when is_binary(s) and byte_size(s) <= 998 do
    if not Regex.match?(@msgid, s), do: throw(:missing_reply_headers)
    s
  end

  defp message_id!(_), do: throw(:missing_reply_headers)

  def safe!(s) do
    if not String.valid?(s) or Regex.match?(~r/[\x00-\x1F\x7F]/, s), do: throw(:edit_in_gmail)
    s
  end

  def decode_words(s) do
    # Whitespace between adjacent encoded words is not display text (RFC 2047).
    s = Regex.replace(~r/\?=[ \t]+(?==\?)/, s, "?=")

    Regex.split(~r/(=\?[^?\s]+\?[bBqQ]\?[^?\s]+\?=)/, s, include_captures: true)
    |> Enum.map_join(&word/1)
  end

  defp word("=?" <> word) do
    case Regex.run(~r/\A(UTF-8|US-ASCII)\?([BQ])\?([^?]+)\?=\z/i, word, capture: :all_but_first) do
      [charset, enc, text] ->
        bytes = decode_word(String.downcase(enc), text)

        if String.upcase(charset) == "US-ASCII" and Regex.match?(~r/[\x80-\xff]/, bytes),
          do: throw(:edit_in_gmail)

        safe!(bytes)

      _ ->
        throw(:edit_in_gmail)
    end
  end

  defp word(other) do
    if String.contains?(other, "=?"), do: throw(:edit_in_gmail), else: safe!(other)
  end

  defp decode_word("b", text) do
    case Base.decode64(text) do
      {:ok, b} -> b
      _ -> throw(:edit_in_gmail)
    end
  end

  defp decode_word("q", text) do
    if Regex.match?(~r/=(?![0-9a-fA-F]{2})/, text), do: throw(:edit_in_gmail)

    Regex.replace(~r/=([0-9A-Fa-f]{2})/, String.replace(text, "_", " "), fn _, h ->
      <<String.to_integer(h, 16)>>
    end)
  end

  def subject(s) do
    safe!(s)
    s |> split_word([]) |> Enum.intersperse("\r\n ")
  end

  defp split_word("", acc), do: Enum.reverse(acc)

  defp split_word(s, acc) do
    n = utf8_prefix(s, min(byte_size(s), 45))
    <<b::binary-size(^n), rest::binary>> = s
    split_word(rest, [["=?UTF-8?B?", Base.encode64(b), "?="] | acc])
  end

  def utf8_prefix(s, n) when n == byte_size(s), do: n

  def utf8_prefix(s, n) do
    if :binary.at(s, n) in 128..191 and n > 0, do: utf8_prefix(s, n - 1), else: n
  end
end
