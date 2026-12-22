defmodule Monolith.Mail.EditorPages do
  @moduledoc false
  # A page is a stream of structural records, not HTML and not a giant JSON
  # document. A list (or a single paragraph) can span arbitrarily many pages.
  @max_page 768 * 1024
  @max_tokens 4_096
  @max_input 40 * 1024 * 1024
  @max_index 16 * 1024 * 1024
  @max_string 65_536
  @keys ~w(from to cc bcc subject source body files)

  def start(model), do: [{:value, model}]

  def describe(model) do
    acc =
      describe_pages(start(model), %{
        pages: 0,
        bytes: 0,
        typed: 0,
        index: 0,
        leaves: %{},
        hash: :crypto.hash_init(:sha256)
      })

    {:ok, acc |> Map.delete(:hash) |> Map.put(:digest, :crypto.hash_final(acc.hash))}
  catch
    :invalid -> {:error, :invalid_model}
  end

  defp describe_pages([], result), do: result

  defp describe_pages(cursor, acc) do
    {records, next, bytes} = page(cursor)

    {typed, index, hash, leaves} =
      Enum.reduce(records, {acc.typed, acc.index, acc.hash, acc.leaves}, fn rec,
                                                                            {t, i, h, dict} ->
        {data, heap} = cost(rec)

        dict =
          case rec do
            ["value", v] when is_binary(v) and byte_size(v) >= 4096 ->
              Map.put_new(dict, :crypto.hash(:sha256, v), {:base, v})

            _ ->
              dict
          end

        {t + data, i + heap, :crypto.hash_update(h, [Jason.encode_to_iodata!(rec), 0]), dict}
      end)

    if typed > @max_input or index > @max_index, do: throw(:invalid)

    describe_pages(next, %{
      acc
      | pages: acc.pages + 1,
        bytes: acc.bytes + bytes,
        typed: typed,
        index: index,
        hash: hash,
        leaves: leaves
    })
  end

  def page(cursor), do: page(cursor, [], 0, 2)
  defp page([], acc, _, n), do: {Enum.reverse(acc), [], n}
  defp page(cursor, acc, @max_tokens, n), do: {Enum.reverse(acc), cursor, n}

  defp page(cursor, acc, count, n) do
    {token, rest} = advance(cursor)
    size = :erlang.iolist_size(Jason.encode_to_iodata!(token)) + if(count == 0, do: 0, else: 1)
    if size + 2 > @max_page, do: throw(:invalid)

    if n + size > @max_page do
      {Enum.reverse(acc), cursor, n}
    else
      page(rest, [token | acc], count + 1, n + size)
    end
  end

  defp advance([{:value, value} | tail]) when is_map(value) and not is_struct(value),
    do: {["object"], [{:fields, Enum.sort(value)} | tail]}

  defp advance([{:value, value} | tail]) when is_list(value),
    do: {["array"], [{:items, value} | tail]}

  defp advance([{:value, value} | tail]), do: {["value", value], tail}

  defp advance([{:fields, [{key, value} | rest]} | tail]),
    do: {["key", key], [{:value, value}, {:fields, rest} | tail]}

  defp advance([{:items, [first | rest]} | tail]),
    do: advance([{:value, first}, {:items, rest} | tail])

  defp advance([{kind, []} | tail]) when kind in [:fields, :items], do: {["end"], tail}

  def empty,
    do: %{
      stack: [],
      root: :missing,
      depth: 0,
      typed: 0,
      index: 0,
      count: 0,
      allocated: 0,
      small: 0,
      leaves: %{}
    }

  def append(staged, records, input_left, index_left),
    do: append_shared(staged, records, input_left, index_left, input_left, [])

  def append_shared(staged, records, input_left, index_left, reserved, reuse)
      when is_list(records) do
    result =
      Enum.reduce(records, {staged, 0}, fn record, {s, n} ->
        if n >= @max_tokens, do: throw(:invalid)
        {typed, index} = cost(record)

        if typed + s.typed > min(@max_input, input_left) or
             index + s.index > min(@max_index, index_left),
           do: throw(:busy)

        next = append_item(record, s, typed, reserved, reuse)
        {%{next | typed: s.typed + typed, index: s.index + index, count: s.count + 1}, n + 1}
      end)

    case result do
      {_, 0} -> {:error, :invalid_model}
      {s, _} -> {:ok, s}
    end
  catch
    :invalid -> {:error, :invalid_model}
    :busy -> {:error, :editor_busy}
  end

  def append_shared(_, _, _, _, _, _), do: {:error, :invalid_model}

  # Keep the exact old backing, not just a matching digest. Unique identities
  # let the holder charge a shared leaf once even after the initial pin retires.
  defp append_item(["value", v], s, n, limit, reuse) when is_binary(v) and n >= 4096 do
    hash = :crypto.hash(:sha256, v)
    known = Map.get(s.leaves, hash) || Enum.find_value(reuse, &Map.get(&1, hash))

    {entry, charge} =
      case known do
        {_, ^v} = existing ->
          {existing, 0}

        nil ->
          if s.allocated + n > limit, do: throw(:busy)
          {{make_ref(), :binary.copy(v)}, n}

        _ ->
          throw(:invalid)
      end

    attach(elem(entry, 1), %{
      s
      | allocated: s.allocated + charge,
        leaves: Map.put(s.leaves, hash, entry)
    })
  end

  defp append_item(record, s, n, limit, _) do
    if s.allocated + n > limit, do: throw(:busy)
    add(record, %{s | allocated: s.allocated + n, small: s.small + n})
  end

  def model(%{stack: [], root: root}) when is_map(root) do
    if map_size(root) == length(@keys) and Enum.all?(@keys, &Map.has_key?(root, &1)),
      do: {:ok, root},
      else: {:error, :invalid_model}
  end

  def model(_), do: {:error, :invalid_model}

  defp add([open], %{depth: depth, stack: stack} = s)
       when open in ["object", "array"] and depth < 64 do
    if not expecting?(s), do: throw(:invalid)
    entry = if open == "object", do: {:object, %{}, nil}, else: {:array, []}
    %{s | stack: [entry | stack], depth: depth + 1}
  end

  defp add(["key", key], %{stack: [{:object, map, nil} | tail]} = s) do
    if Map.has_key?(map, key) or map_size(map) >= 32, do: throw(:invalid)
    %{s | stack: [{:object, map, :binary.copy(key)} | tail]}
  end

  defp add(["end"], %{stack: [entry | tail], depth: depth} = s) do
    value =
      case entry do
        {:array, values} -> Enum.reverse(values)
        {:object, map, nil} -> map
        _ -> throw(:invalid)
      end

    attach(value, %{s | stack: tail, depth: depth - 1})
  end

  defp add(["value", value], s),
    do: attach(if(is_binary(value), do: :binary.copy(value), else: value), s)

  defp add(_, _), do: throw(:invalid)
  defp expecting?(%{stack: [], root: :missing}), do: true
  defp expecting?(%{stack: [{:array, _} | _]}), do: true
  defp expecting?(%{stack: [{:object, _, k} | _]}), do: is_binary(k)
  defp expecting?(_), do: false
  defp attach(value, %{stack: [], root: :missing} = s), do: %{s | root: value}

  defp attach(value, %{stack: [{:array, acc} | tail]} = s),
    do: %{s | stack: [{:array, [value | acc]} | tail]}

  defp attach(value, %{stack: [{:object, map, key} | tail]} = s) when is_binary(key),
    do: %{s | stack: [{:object, Map.put(map, key, value), nil} | tail]}

  defp attach(_, _), do: throw(:invalid)

  defp cost([op]) when op in ["object", "array", "end"], do: {0, 64}

  defp cost(["key", key]) when is_binary(key) and byte_size(key) in 1..64,
    do: {byte_size(key), 96}

  defp cost(["value", v]) when is_binary(v) and byte_size(v) <= @max_string do
    if String.valid?(v),
      do: {byte_size(v), if(byte_size(v) >= 4096, do: 256, else: 96)},
      else: throw(:invalid)
  end

  defp cost(["value", v]) when is_integer(v) and v >= 0 and v <= 9_007_199_254_740_991,
    do: {0, 32}

  defp cost(["value", v]) when is_boolean(v) or is_nil(v), do: {0, 32}
  defp cost(_), do: throw(:invalid)
end
