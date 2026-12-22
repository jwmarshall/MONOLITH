defmodule Monolith.Integrations.Google.MailBytes do
  @moduledoc false
  # Absolute byte offsets address the original backing segments, never a flattened message.
  @slice 65_536
  @limit 36_700_160
  defstruct [:segments, :starts, :size]

  def new(segments, limit \\ 67_108_864) do
    {segments, starts, size} =
      Enum.reduce(segments, {[], [], 0}, fn
        <<>>, acc ->
          acc

        data, {ss, os, n} when is_binary(data) ->
          if n + byte_size(data) > limit, do: throw(:source_too_large)

          Enum.reduce(chunks(data), {ss, os, n}, fn s, {a, b, p} ->
            {[s | a], [p | b], p + byte_size(s)}
          end)

        _, _ ->
          throw(:edit_in_gmail)
      end)

    %__MODULE__{
      segments: segments |> Enum.reverse() |> List.to_tuple(),
      starts: starts |> Enum.reverse() |> List.to_tuple(),
      size: size
    }
  end

  def chunks(<<>>), do: []
  def chunks(<<s::binary-size(@slice), rest::binary>>), do: [source_slice(s) | chunks(rest)]
  def chunks(s) when is_binary(s), do: [source_slice(s)]

  defp source_slice(s) do
    if :binary.referenced_byte_size(s) > @slice, do: :binary.copy(s), else: s
  end

  defp bounded_backing(s) do
    if :binary.referenced_byte_size(s) > byte_size(s), do: :binary.copy(s), else: s
  end

  def range(_, p, p), do: []

  def range(%{size: size} = src, p, e) when p >= 0 and p < e and e <= size do
    range_at(src, locate(src.starts, p, 0, tuple_size(src.starts) - 1), p, e)
  end

  defp locate(_, _, l, l), do: l

  defp locate(t, p, l, r) do
    m = div(l + r + 1, 2)
    if elem(t, m) <= p, do: locate(t, p, m, r), else: locate(t, p, l, m - 1)
  end

  defp range_at(_, _, p, p), do: []

  defp range_at(src, i, p, e) do
    s = elem(src.segments, i)
    o = p - elem(src.starts, i)
    len = min(byte_size(s) - o, e - p)
    [binary_part(s, o, len) | range_at(src, i + 1, p + len, e)]
  end

  # Keep editor text leaves on their original backing binaries. A UTF-8 sequence
  # or entity straddling a large segment needs only a small bridging leaf.
  def text_stop(src, p, e) do
    i = locate(src.starts, p, 0, tuple_size(src.starts) - 1)
    n = byte_size(elem(src.segments, i))
    available = elem(src.starts, i) + n - p

    cond do
      n < 8192 -> min(e, p + @slice)
      available <= 16 -> min(e, p + 32)
      true -> min(e, p + available)
    end
  end

  def small(src, p, e, max) when e - p <= max do
    case range(src, p, e) do
      [one] -> one
      pieces -> IO.iodata_to_binary(pieces)
    end
  end

  def small(_, _, _, _), do: throw(:edit_in_gmail)

  def find(_src, p, e, _needle) when p >= e, do: nil

  def find(src, p, e, needle) do
    i = locate(src.starts, p, 0, tuple_size(src.starts) - 1)
    find_at(src, i, p, e, needle, <<>>)
  end

  defp find_at(_, _, p, e, _, _) when p >= e, do: nil

  defp find_at(src, i, p, e, needle, tail) do
    seg = elem(src.segments, i)
    off = p - elem(src.starts, i)
    len = min(byte_size(seg) - off, e - p)
    s = binary_part(seg, off, len)
    k = byte_size(needle) - 1
    join = tail <> binary_part(s, 0, min(k, len))

    with :nomatch <- offset(join, needle, p - byte_size(tail)),
         :nomatch <- offset(s, needle, p) do
      next = if len >= k, do: binary_part(s, len - k, k), else: last(join, k)
      find_at(src, i + 1, p + len, e, needle, next)
    end
  end

  defp offset(s, needle, base) do
    case :binary.match(s, needle) do
      {pos, _} -> base + pos
      :nomatch -> :nomatch
    end
  end

  defp last(s, k), do: binary_part(s, max(byte_size(s) - k, 0), min(byte_size(s), k))

  # Repack fragmentation without retaining a list cell per token/character. The size check
  # precedes each allocation; the SHA covers the very segments returned to both uploads.
  def seal(iodata, manifest) do
    n = checked_size(iodata)

    {{rev, pending, tail_size}, hash} =
      emit(iodata, {{[], [], 0}, :crypto.hash_init(:sha256)}, fn b, {builder, hash} ->
        {walk(b, builder), :crypto.hash_update(hash, b)}
      end)

    segments = finish(rev, pending, tail_size)

    %{
      segments: segments,
      byte_length: n,
      sha256: :crypto.hash_final(hash),
      manifest: manifest
    }
  end

  def seal_source(segments, manifest) do
    n = :erlang.iolist_size(segments)
    if n > @limit, do: throw({:too_large, n, @limit})

    %{
      segments: segments,
      byte_length: n,
      sha256: digest(segments),
      manifest: manifest
    }
  end

  def reduce(io, acc, fun), do: emit(io, acc, fun)

  def digest(segments) do
    segments
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
  end

  defp finish(rev, _, 0), do: Enum.reverse(rev)

  defp finish(rev, pending, _),
    do:
      Enum.reverse([
        pending |> Enum.reverse() |> IO.iodata_to_binary() |> bounded_backing() | rev
      ])

  def checked_size(io) do
    n = wire_size(io)
    if n > @limit, do: throw({:too_large, n, @limit})
    n
  end

  defp wire_size({:base64, io}) do
    n = wire_size(io)
    4 * div(n + 2, 3) + 2 * div(n, 57)
  end

  defp wire_size({:escape, s}), do: escaped_size(s, byte_size(s))
  defp wire_size(list) when is_list(list), do: Enum.reduce(list, 0, &(wire_size(&1) + &2))
  defp wire_size(s) when is_binary(s), do: byte_size(s)
  defp wire_size(c) when c in 0..255, do: 1

  defp escaped_size(<<?&, tail::binary>>, n), do: escaped_size(tail, n + 4)
  defp escaped_size(<<?", tail::binary>>, n), do: escaped_size(tail, n + 5)
  defp escaped_size(<<c, tail::binary>>, n) when c in [?<, ?>], do: escaped_size(tail, n + 3)
  defp escaped_size(<<_, tail::binary>>, n), do: escaped_size(tail, n)
  defp escaped_size(<<>>, n), do: n

  defp emit([], a, _), do: a
  defp emit([h | t], a, f), do: emit(t, emit(h, a, f), f)
  defp emit({:escape, s}, a, f), do: escaped(s, a, f)

  defp emit({:base64, io}, a, f) do
    {a, tail} =
      emit(io, {a, ""}, fn s, {acc, tail} -> base64_batch(tail <> s, acc, f) end)

    f.(Base.encode64(tail), a)
  end

  defp emit(s, a, f) when is_binary(s) and byte_size(s) <= @slice, do: f.(s, a)
  defp emit(<<s::binary-size(@slice), rest::binary>>, a, f), do: emit(rest, f.(s, a), f)
  defp emit(c, a, f) when c in 0..255, do: f.(<<c>>, a)

  # At most 840 folded lines (65,520 octets) enter the next encoder. Recursively
  # wrapped message/rfc822 attachments cannot amplify a scratch buffer at every level.
  defp base64_batch(b, acc, f) when byte_size(b) >= 57 do
    n = min(div(byte_size(b), 57), 840) * 57
    <<prefix::binary-size(^n), rest::binary>> = b
    batch = for <<line::binary-size(57) <- prefix>>, into: <<>>, do: Base.encode64(line) <> "\r\n"
    base64_batch(rest, f.(batch, acc), f)
  end

  defp base64_batch(rest, acc, _), do: {acc, rest}

  defp escaped("", a, _), do: a

  defp escaped(s, a, f) do
    n = min(byte_size(s), 4096)
    <<b::binary-size(^n), rest::binary>> = s

    b =
      b
      |> :binary.replace("&", "&amp;", [:global])
      |> :binary.replace("<", "&lt;", [:global])
      |> :binary.replace(">", "&gt;", [:global])
      |> :binary.replace("\"", "&quot;", [:global])

    escaped(rest, f.(b, a), f)
  end

  defp walk(<<>>, a), do: a

  defp walk(s, {rev, [], 0}) when is_binary(s) and byte_size(s) >= @slice do
    <<head::binary-size(@slice), rest::binary>> = s
    walk(rest, {[bounded_backing(head) | rev], [], 0})
  end

  defp walk(s, {rev, p, n}) when is_binary(s) and byte_size(s) + n < @slice,
    do: {rev, [s | p], n + byte_size(s)}

  defp walk(s, {rev, p, n}) when is_binary(s) do
    take = @slice - n
    <<head::binary-size(^take), rest::binary>> = s
    full = [head | p] |> Enum.reverse() |> IO.iodata_to_binary()
    walk(rest, {[full | rev], [], 0})
  end

  defp walk(c, a) when is_integer(c) and c in 0..255, do: walk(<<c>>, a)
end
