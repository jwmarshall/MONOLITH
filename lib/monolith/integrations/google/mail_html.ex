defmodule Monolith.Integrations.Google.MailHtml do
  @moduledoc false
  alias Monolith.Integrations.Google.MailBytes
  @block ~w(p ul ol)
  @inline ~w(br strong b em i a code span img)
  @types %{
    "p" => "p",
    "ul" => "ul",
    "ol" => "ol",
    "li" => "li",
    "strong" => "bold",
    "b" => "bold",
    "em" => "italic",
    "i" => "italic",
    "a" => "link"
  }
  @tags %{
    "p" => "p",
    "ul" => "ul",
    "ol" => "ol",
    "li" => "li",
    "bold" => "strong",
    "italic" => "em",
    "link" => "a"
  }
  @entity %{
    "amp" => "&",
    "lt" => "<",
    "gt" => ">",
    "quot" => "\"",
    "apos" => "'",
    "nbsp" => "\u00A0"
  }
  def handle, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
  def blank, do: %{"type" => "p", "children" => [], "gap" => 0}
  def locked, do: %{"type" => "protected", "handle" => handle()}

  def parse(bytes, count) do
    before = :counters.get(count, 1)
    src = MailBytes.new(bytes)
    first = space(src, 0)

    {start, wrapper} =
      case tag(src, first) do
        {:open, "html", %{} = a, n} when map_size(a) == 0 ->
          case tag(src, space(src, n)) do
            {:open, "body", %{} = b, p} when map_size(b) == 0 -> {p, true}
            _ -> throw(:edit_in_gmail)
          end

        _ ->
          {0, false}
      end

    depth = if wrapper, do: wrapper_depth(count), else: 1
    ctx = %{src: src, count: count, depth: depth}
    {blocks, last, hidden} = blocks(ctx, start, 0, {[], 0})

    if wrapper do
      with {:close, "body", p} <- tag(src, space(src, last)),
           {:close, "html", p} <- tag(src, space(src, p)),
           true <- space(src, p) == src.size do
        :ok
      else
        _ -> throw(:edit_in_gmail)
      end
    else
      if space(src, last) != src.size, do: throw(:edit_in_gmail)
    end

    %{
      blocks: blocks,
      depth: depth,
      nodes: :counters.get(count, 1) - before,
      overhead: depth - 1 + hidden,
      prefix: MailBytes.range(src, 0, start),
      suffix: MailBytes.range(src, last, src.size)
    }
  end

  defp space(s, p) when p == s.size, do: p

  defp space(s, p) do
    case MailBytes.small(s, p, p + 1, 1) do
      <<c>> when c in [9, 10, 13, 32] ->
        e = min(p + 4096, s.size)
        b = MailBytes.small(s, p, e, 4096)

        case Regex.run(~r/[^\t\r\n ]/, b, return: :index) do
          [{off, 1}] -> p + off
          nil -> space(s, e)
        end

      _ ->
        p
    end
  end

  defp wrapper_depth(count) do
    count!(count, 1)
    count!(count, 2)
    3
  end

  defp blocks(ctx, p, gap, {acc, hidden}) do
    start = space(ctx.src, p)

    case tag(ctx.src, start) do
      {:open, name, attrs, n}
      when name in @block or name in ["code", "span", "div", "blockquote", "img"] ->
        before = :counters.get(ctx.count, 1)
        {node, proj, locked, cids, e} = element(ctx, name, attrs, n, ctx.depth, false)
        model = if locked, do: locked(), else: Map.put(node, "gap", gap)
        block = %{node: model, raw: MailBytes.range(ctx.src, p, e), plain: proj, cids: cids}
        hidden = if locked, do: hidden + :counters.get(ctx.count, 1) - before - 1, else: hidden
        blocks(ctx, e, if(locked, do: gap + 1, else: gap), {[block | acc], hidden})

      _ ->
        {Enum.reverse(acc), p, hidden}
    end
  end

  defp tag(src, p) when p >= src.size, do: nil

  defp tag(src, p) do
    if MailBytes.small(src, p, p + 1, 1) == "<" do
      stop = MailBytes.find(src, p + 1, min(p + 8192, src.size), ">") || throw(:edit_in_gmail)
      s = MailBytes.small(src, p + 1, stop, 8192)

      parse_tag(s, stop + 1)
    end
  end

  defp parse_tag(s, next) do
    case Regex.run(~r/\A(\/?)([A-Za-z]+)(.*)\z/s, s, capture: :all_but_first) do
      ["/", n, ""] ->
        {:close, String.downcase(n), next}

      ["", n, rest] ->
        name = String.downcase(n)
        rest = if name in ["img", "br"], do: String.replace_suffix(rest, "/", ""), else: rest
        {:open, name, attributes(rest, %{}), next}

      _ ->
        throw(:edit_in_gmail)
    end
  end

  defp attributes("", a), do: a

  defp attributes(s, a) do
    if Regex.match?(~r/\A[\t\r\n ]*\z/, s) do
      a
    else
      attribute(s, a)
    end
  end

  defp attribute(s, a) do
    case Regex.run(~r/\A[\t\r\n ]+([a-zA-Z]+)\s*=\s*(["'])([^<>]*?)\2(.*)\z/s, s,
           capture: :all_but_first
         ) do
      [key, _, value, rest] ->
        k = String.downcase(key)
        if k not in ["href", "src", "alt"] or Map.has_key?(a, k), do: throw(:edit_in_gmail)
        attributes(rest, Map.put(a, k, unescape(value)))

      _ ->
        throw(:edit_in_gmail)
    end
  end

  defp element(ctx, name, attrs, p, depth, in_link) do
    count!(ctx.count, depth)
    parse_element(name, attrs, ctx, p, depth, in_link)
  end

  defp parse_element("br", a, _, p, _, _) when map_size(a) == 0,
    do: {%{"type" => "br"}, "\n", false, [], p}

  defp parse_element("img", %{"src" => "cid:" <> id} = a, _, p, _, _) when map_size(a) <= 2 do
    if Map.has_key?(a, "href") or not Regex.match?(~r/\A[\x21-\x3b\x3d\x3f-\x7e]{1,254}\z/, id),
      do: throw(:edit_in_gmail)

    {nil, Map.get(a, "alt", ""), true, [id], p}
  end

  defp parse_element("a", %{"href" => href} = a, ctx, p, depth, false) when map_size(a) == 1 do
    url!(href)
    {children, projs, locked, cids, e} = children(ctx, "a", p, depth, true, {[], [], false, []})

    {%{"type" => "link", "children" => children, "href" => href}, link_projection(projs, href),
     locked, cids, e}
  end

  defp parse_element(n, a, ctx, p, depth, in_link)
       when map_size(a) == 0 and n in ~w(p li ul ol strong b em i span code div blockquote) do
    {children, projs, locked, cids, e} = children(ctx, n, p, depth, in_link, {[], [], false, []})

    {%{"type" => @types[n], "children" => children}, project_list(n, projs),
     locked or n in ["code", "span", "div", "blockquote"], cids, e}
  end

  defp parse_element(_, _, _, _, _, _), do: throw(:edit_in_gmail)

  defp link_projection(projection, nil), do: projection

  defp link_projection(projection, href) do
    if :erlang.iolist_size(projection) == byte_size(href) and
         IO.iodata_to_binary(projection) == href,
       do: projection,
       else: [projection, " <", href, ">"]
  end

  defp children(ctx, parent, p, depth, in_link, {nodes, projs, locked, cids} = acc) do
    case tag(ctx.src, p) do
      {:close, ^parent, e} ->
        {Enum.reverse(nodes), Enum.reverse(projs), locked, cids, e}

      {:open, n, a, q} ->
        if not legal?(parent, n), do: throw(:edit_in_gmail)
        {node, proj, l, ids, e} = element(ctx, n, a, q, depth + 1, in_link)

        children(
          ctx,
          parent,
          e,
          depth,
          in_link,
          {[node | nodes], [proj | projs], l or locked, ids ++ cids}
        )

      nil when p < ctx.src.size ->
        q = MailBytes.find(ctx.src, p, ctx.src.size, "<") || throw(:edit_in_gmail)

        children(ctx, parent, q, depth, in_link, add_text(ctx, parent, p, q, depth, acc))

      _ ->
        throw(:edit_in_gmail)
    end
  end

  defp add_text(ctx, parent, p, q, _depth, acc) when parent in ["ul", "ol"] do
    if space(ctx.src, p) != q, do: throw(:edit_in_gmail)
    acc
  end

  defp add_text(_ctx, _parent, _p, _q, depth, _acc) when depth >= 32, do: throw(:html_limit)

  defp add_text(ctx, _, p, q, _depth, {nodes, projs, locked, cids}) do
    leaves = text(ctx.src, p, q, true, ctx.count, [])

    {Enum.reverse(leaves, nodes), Enum.reduce(leaves, projs, fn n, a -> [n["text"] | a] end),
     locked, cids}
  end

  defp legal?(parent, n) when parent in ["ul", "ol"], do: n == "li"
  defp legal?(_, n), do: n in @inline

  defp project_list(t, projs) when t in ["ol", "ul"] do
    projs
    |> Enum.with_index(1)
    |> Enum.map(fn {p, i} -> [if(t == "ul", do: "- ", else: [Integer.to_string(i), ". "]), p] end)
    |> Enum.intersperse("\r\n")
  end

  defp project_list(_, p), do: p

  defp text(_, p, p, _, _, a), do: Enum.reverse(a)

  defp text(s, p, e, entities, count, a) do
    stop = MailBytes.text_stop(s, p, e)
    bin = MailBytes.small(s, p, stop, 65_536)
    len = if stop == e, do: byte_size(bin), else: complete(bin, entities)
    if len == 0, do: throw(:edit_in_gmail)
    bytes = binary_part(bin, 0, len)

    if not String.valid?(bytes) or Regex.match?(~r/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/, bytes),
      do: throw(:edit_in_gmail)

    count!(count, 1)
    val = if entities, do: unescape(bytes), else: bytes
    text(s, p + len, e, entities, count, [%{"type" => "text", "text" => val} | a])
  end

  defp complete(b, entities) do
    n = byte_size(b)

    n =
      case :unicode.characters_to_binary(b) do
        binary when is_binary(binary) -> n
        {:incomplete, _, tail} -> n - byte_size(tail)
        _ -> throw(:edit_in_gmail)
      end

    if entities do
      tail = binary_part(b, max(n - 16, 0), min(n, 16))

      case Regex.run(~r/&[#a-zA-Z0-9]*\z/, tail, return: :index) do
        [{i, _}] -> n - byte_size(tail) + i
        _ -> n
      end
    else
      n
    end
  end

  defp unescape(s) do
    if String.contains?(s, "&") do
      Regex.replace(~r/&(?:([^;&\s]{1,14});)?/, s, fn
        _, "" -> throw(:edit_in_gmail)
        _, "#x" <> hex -> numeric(hex, 16)
        _, "#X" <> hex -> numeric(hex, 16)
        _, "#" <> dec -> numeric(dec, 10)
        _, ent -> Map.get(@entity, ent) || throw(:edit_in_gmail)
      end)
    else
      s
    end
  end

  defp numeric(<<sign, _::binary>>, _) when sign in [?+, ?-], do: throw(:edit_in_gmail)

  defp numeric(d, base) do
    case Integer.parse(d, base) do
      {n, ""}
      when n in [9, 10, 13] or
             (n in 32..0x10FFFF and n not in 0xD800..0xDFFF and n not in 127..159) ->
        <<n::utf8>>

      _ ->
        throw(:edit_in_gmail)
    end
  end

  defp count!(c, depth) do
    :counters.add(c, 1, 1)
    if depth > 32 or :counters.get(c, 1) > 32_768, do: throw(:html_limit)
  end

  def url!(s) when is_binary(s) and byte_size(s) <= 4096 do
    with {:ok, uri} <- URI.new(s),
         true <- safe_authority?(uri),
         false <- Regex.match?(~r/[\s\x00-\x1f\x7f\\<>"']/, s) do
      s
    else
      _ -> throw(:unsafe_link)
    end
  end

  def url!(_), do: throw(:unsafe_link)

  defp safe_authority?(%URI{scheme: scheme, host: host, port: port, userinfo: nil}),
    do: scheme in ["http", "https"] and is_binary(host) and host != "" and port in 1..65_535

  defp safe_authority?(_), do: false

  def plain(bytes, c) do
    count!(c, 1)
    s = MailBytes.new(bytes)
    # A long line becomes several adjacent text leaves, not artificial hard breaks.
    nodes = plain_lines(s, 0, c, [])
    %{blank() | "children" => nodes}
  end

  defp plain_lines(s, p, c, acc) do
    case MailBytes.find(s, p, s.size, "\n") do
      nil ->
        Enum.reverse(acc, text(s, p, s.size, false, c, []))

      n ->
        e = if n > p and MailBytes.small(s, n - 1, n, 1) == "\r", do: n - 1, else: n
        leaves = text(s, p, e, false, c, [])
        count!(c, 1)
        plain_lines(s, n + 1, c, [%{"type" => "br"} | Enum.reverse(leaves, acc)])
    end
  end

  # Compile validated typed edits and splice source blocks. A client handle names only an
  # anchor; its bytes and position always come from this specific server-side inventory.
  def render(base, body) when is_list(body) do
    c = :counters.new(1, [])
    :counters.put(c, 1, Map.get(base, :overhead, 0))
    depth = Map.get(base, :depth, 1)
    anchors = for %{node: %{"type" => "protected"} = a} <- base.blocks, do: a
    originals = Enum.group_by(base.blocks, & &1.node)

    gaps =
      Enum.reduce(base.blocks, %{}, fn %{node: node}, acc ->
        Map.update(acc, Map.delete(node, "gap"), [node["gap"]], &[node["gap"] | &1])
      end)

    {rendered, {_, left, _}} =
      Enum.map_reduce(body, {0, anchors, originals}, fn node, state ->
        count!(c, depth)
        render_block(node, state, {c, depth}, gaps)
      end)

    if left != [], do: throw(:invalid_anchor)
    {h, p} = Enum.unzip(rendered)
    separators = Enum.map(base.blocks, &Map.get(&1, :plain_before, "\r\n\r\n"))
    {[base.prefix, h, base.suffix], join_plain(p, separators, true)}
  catch
    :html_limit -> throw(:invalid_body)
  end

  def render(_, _), do: throw(:invalid_body)

  defp render_block(%{"type" => "protected"} = node, {gap, [node | rest], unused}, _, _) do
    [b] = Map.fetch!(unused, node)
    {{b.raw, b.plain}, {gap + 1, rest, Map.delete(unused, node)}}
  end

  defp render_block(
         %{"type" => type, "gap" => gap} = node,
         {gap, remaining, unused},
         {c, depth},
         gaps
       )
       when type in @block do
    n = Map.delete(node, "gap")
    {html, plain} = emit(n, c, depth, false)
    if gaps[n] && gap not in gaps[n], do: throw(:invalid_anchor)

    case unused[node] do
      [b | rest] when not is_nil(b.raw) ->
        {{b.raw, b.plain}, {gap, remaining, Map.put(unused, node, rest)}}

      _ ->
        {{html, plain}, {gap, remaining, unused}}
    end
  end

  defp render_block(_, _, _, _), do: throw(:invalid_anchor)
  defp join_plain([], _, _), do: []

  defp join_plain([p | ps], [sep | ss], first),
    do: [if(first, do: [], else: sep), p | join_plain(ps, ss, false)]

  defp join_plain(ps, [], first),
    do: [if(first, do: [], else: "\r\n\r\n"), Enum.intersperse(ps, "\r\n\r\n")]

  defp emit(%{"type" => "text", "text" => s} = n, _c, _, _)
       when map_size(n) == 2 and is_binary(s) and byte_size(s) <= 65_536 do
    if not String.valid?(s) or Regex.match?(~r/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/, s),
      do: throw(:invalid_body)

    {escape(s), s}
  end

  defp emit(%{"type" => "br"} = n, _, _, _) when map_size(n) == 1, do: {"<br>", "\r\n"}

  defp emit(%{"type" => t, "children" => children} = n, c, depth, linked)
       when is_list(children) do
    tag = @tags[t] || throw(:invalid_body)

    attrs = emit_attrs(n, t, linked)

    {html, projs} =
      Enum.map(children, &emit_child(&1, t, c, depth + 1, linked))
      |> Enum.unzip()

    proj = link_projection(project_list(t, projs), n["href"])

    {["<", tag, attrs, ">", html, "</", tag, ">"], proj}
  end

  defp emit(_, _, _, _), do: throw(:invalid_body)

  defp emit_attrs(%{"href" => url} = n, "link", false) when map_size(n) == 3,
    do: [" href=\"", escape(url!(url)), "\""]

  defp emit_attrs(n, t, _) when map_size(n) == 2 and t != "link", do: []
  defp emit_attrs(_, _, _), do: throw(:invalid_body)

  defp emit_child(%{"type" => childtype} = child, parent, c, depth, linked) do
    count!(c, depth)

    allowed =
      if parent in ["ul", "ol"],
        do: childtype == "li",
        else: childtype in ~w(text br bold italic link)

    if not allowed, do: throw(:invalid_body)
    emit(child, c, depth, linked or parent == "link")
  end

  defp emit_child(_, _, _, _, _), do: throw(:invalid_body)
  defp escape(s), do: {:escape, s}
end
