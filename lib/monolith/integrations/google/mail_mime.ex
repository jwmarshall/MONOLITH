defmodule Monolith.Integrations.Google.MailMime do
  @moduledoc """
  Closed RFC message codec for protected Gmail revisions. Offsets and attachment handles
  belong to one prepared base. Only `model` leaves the protected adapter/holder boundary.
  """
  alias Monolith.Integrations.Google.{MailBytes, MailEntity, MailEnvelope, MailHtml}
  @empty %{blocks: [], prefix: [], suffix: []}
  @recipients ~w(to cc bcc)
  @allowed_quote ~w(from date subject to cc)

  def prepare(segments, opts) do
    src = MailBytes.new(segments)
    reserve = source_reservation(src.size, Map.get(opts, :reserve_source))
    root = MailEntity.parse(src, opts.kind, reserve)
    {envelope, reply} = MailEnvelope.prepare(root.headers, opts)

    {view, parts, files} =
      if opts.kind in [:resume, :forward],
        do: inventory(root, opts.kind, reserve),
        else: {@empty, %{}, []}

    files = Enum.map(files, &file_handle/1)
    {view, body} = initial_body(opts.kind, view, root)

    model = envelope |> Map.put("body", body) |> Map.put("files", Enum.map(files, & &1.model))
    unthreaded = opts.kind == :forward or opts[:compose_kind] == :forward

    {:ok,
     %{
       root: root,
       source_id: opts[:observed_source_id] || opts.source_id,
       kind: opts.kind,
       reply: reply,
       view: view,
       parts: parts,
       files: files,
       model: model,
       thread_id: if(unthreaded, do: nil, else: opts.thread_id)
     }}
  catch
    :html_limit -> {:error, :edit_in_gmail}
    reason when is_atom(reason) -> {:error, reason}
  end

  defp file_handle(%{children: [_ | _], digest: nil, blocked: false} = n) do
    file_handle(%{n | size: n.stop - n.body, digest: MailBytes.digest(MailEntity.body(n))})
  end

  defp file_handle(n) do
    handle = MailHtml.handle()

    model = %{
      "handle" => handle,
      "name" => n.name || n.type,
      "size" => n.size,
      "removed" => false
    }

    %{
      handle: handle,
      node: n,
      model: if(n.blocked, do: Map.put(model, "blocked", true), else: model)
    }
  end

  defp initial_body(:resume, view, _), do: {view, Enum.map(view.blocks, & &1.node)}

  defp initial_body(:forward, source, root) do
    anchor = MailHtml.locked()

    quote =
      for {k, v} <- root.rows,
          k in @allowed_quote,
          do: MailEnvelope.decode_words(String.replace(v, ~r/\r\n[\t ]+/, " "))

    block = %{node: anchor, raw: [], plain: [], cids: []}
    # The synthetic handle stands for the entire original body plus the quoted
    # envelope paragraph; one node for the handle itself is charged at render.
    view =
      Map.merge(@empty, %{
        blocks: [block],
        quote: quote,
        depth: Map.get(source, :depth, 1),
        overhead: source.nodes + 1 + 2 * length(quote)
      })

    {view, [MailHtml.blank(), anchor]}
  end

  defp initial_body(_, _, _), do: {@empty, [MailHtml.blank()]}

  def validate(base, model) do
    validate!(base, model)
    :ok
  catch
    reason -> {:error, reason}
  end

  def seal(base, model) do
    {bytes, removed} = wire_plan(base, model)

    files =
      for %{node: n, handle: h} <- base.files,
          not removed?(removed, n.path),
          do: %{
            source_id: base.source_id,
            handle: h,
            path: n.path,
            content_id: n.cid,
            range: {n.body, n.stop},
            encoding: n.te,
            size: n.size,
            sha256: n.digest
          }

    seal =
      if base.kind == :resume and base.model == model,
        do: MailBytes.seal_source(bytes, files),
        else: MailBytes.seal(bytes, files)

    {:ok, seal}
  catch
    reason -> {:error, reason}
  end

  def encoded_size(base, model) do
    {wire, _removed} = wire_plan(base, model)
    {:ok, MailBytes.checked_size(wire)}
  catch
    reason -> {:error, reason}
  end

  defp wire_plan(base, m) do
    {removed, rendered} = validate!(base, m)

    bytes =
      cond do
        base.kind == :resume and base.model == m ->
          MailEntity.raw(base.root)

        base.kind == :resume ->
          resume(base, m, removed, rendered)

        base.kind == :forward ->
          forward(base, m, removed)

        true ->
          {html, plain} = rendered || MailHtml.render(base.view, m["body"])
          [new_envelope(base, m), alternatives(plain, html, [])]
      end

    {bytes, removed}
  end

  defp validate!(base, m) when is_map(m) do
    if Map.drop(m, @recipients ++ ["body", "files"]) !=
         Map.drop(base.model, @recipients ++ ["body", "files"]),
       do: throw(:invalid_envelope)

    Enum.each(@recipients, &validate_addresses(m[&1]))
    removed = removed_paths(base.files, m["files"])
    validate_dependencies(base.parts, removed)

    if Enum.any?(base.files, fn %{node: n} -> n.blocked and not removed?(removed, n.path) end),
      do: throw(:remove_required)

    if m["body"] != base.model["body"] and base.view[:body_locked], do: throw(:protected_body)
    rendered = render_edits(base, m["body"], removed)

    {removed, rendered}
  end

  defp validate!(_, _), do: throw(:invalid_envelope)

  defp render_edits(%{kind: kind, model: %{"body" => same}}, same, _) when kind != :forward,
    do: nil

  defp render_edits(base, body, removed) do
    # HTML in an attached message still counts, unless its exact entity is removed.
    retained =
      Enum.reduce(Map.get(base.parts, :other_html, []), 0, fn {path, n}, acc ->
        if removed?(removed, path), do: acc, else: acc + n
      end)

    MailHtml.render(Map.update(base.view, :overhead, retained, &(&1 + retained)), body)
  end

  defp validate_addresses(l) when is_list(l) and length(l) <= 256,
    do: Enum.each(l, &MailEnvelope.mailbox!/1)

  defp validate_addresses(_), do: throw(:invalid_address)

  defp removed_paths(originals, files) when is_list(files) and length(files) == length(originals),
    do: Enum.zip_reduce(originals, files, [], &removal/3)

  defp removed_paths(_, _), do: throw(:invalid_part)

  defp removal(%{model: original, node: n}, %{"removed" => removed} = f, acc)
       when is_boolean(removed) do
    if Map.put(f, "removed", false) != original, do: throw(:invalid_part)
    if removed, do: [n.path | acc], else: acc
  end

  defp removal(_, _, _), do: throw(:invalid_part)

  defp validate_dependencies(parts, removed) do
    for {from, to} <- Map.get(parts, :refs, []) do
      if not removed?(removed, from) and removed?(removed, to), do: throw(:part_dependency)
    end

    Enum.each(Map.get(parts, :copies, []), fn paths ->
      if paths |> Enum.uniq_by(&removed?(removed, &1)) |> length() > 1,
        do: throw(:part_dependency)
    end)
  end

  defp removed?(removed, path), do: Enum.any?(removed, &List.starts_with?(path, &1))

  defp source_reservation(initial, external) do
    counter = :counters.new(1, [])
    :counters.put(counter, 1, initial)

    fn n ->
      :counters.add(counter, 1, n)
      if :counters.get(counter, 1) > 67_108_864, do: throw(:editor_busy)
      if external, do: reserve_chunks(external, n)
    end
  end

  defp reserve_chunks(_, 0), do: :ok

  defp reserve_chunks(external, n) do
    k = min(n, 65_536)
    if external.(k) != :ok, do: throw(:editor_busy)
    reserve_chunks(external, n - k)
  end

  defp inventory(root, kind, reserve) do
    count = :counters.new(1, [])
    all = MailEntity.flatten(root)
    {leaves, files} = split(root)
    {plain, html} = body_leaves(leaves)

    # Inspect every nested HTML body too: an attached message is never an opaque exception
    # to the forward envelope or CID policy. Ordinary standalone file bytes are not rendered.
    {html_views, blocked_nested} =
      Enum.reduce(all, {%{}, []}, &inspect_html(&1, &2, all, kind, reserve, count))

    files = nested_files(all, files, blocked_nested)

    refs = resolve_cids(all, html_views)
    plain_data = if plain, do: text_bytes(plain, reserve)
    html_view = if html, do: Map.fetch!(html_views, html.path)

    view = initial_view(html_view, plain_data, count)

    boundaries = for n <- all, n.children != [], do: n.params["boundary"]

    {view,
     %{
       html: html,
       plain: plain,
       other_html: for({path, v} <- html_views, !html || path != html.path, do: {path, v.nodes}),
       refs: refs,
       copies: alternative_copies(all, files),
       plain_data: plain_data,
       html_view: html_view,
       source_view: view,
       boundaries: boundaries
     }, files}
  end

  defp body_leaves(leaves) do
    if leaves == [] or length(leaves) > 2 or
         length(Enum.uniq_by(leaves, & &1.type)) != length(leaves),
       do: throw(:edit_in_gmail)

    {Enum.find(leaves, &(&1.type == "text/plain")), Enum.find(leaves, &(&1.type == "text/html"))}
  end

  defp inspect_html(
         %{type: "text/html", disp: disp} = n,
         {views, blocked},
         all,
         kind,
         reserve,
         count
       )
       when disp != "attachment" do
    view = MailHtml.parse(text_bytes(n, reserve), count)
    {Map.put(views, n.path, view), blocked}
  catch
    r when r in [:edit_in_gmail, :unsafe_link] ->
      nested = ancestor(all, n.path, "message/rfc822")

      if kind == :forward and nested,
        do: {views, [nested.path | blocked]},
        else: throw(:edit_in_gmail)
  end

  defp inspect_html(_, acc, _, _, _, _), do: acc

  defp ancestor(nodes, path, type),
    do: Enum.find(Enum.reverse(nodes), &(&1.type == type and List.starts_with?(path, &1.path)))

  defp initial_view(nil, plain, count) do
    before = :counters.get(count, 1)
    node = MailHtml.plain(plain, count)

    Map.merge(@empty, %{
      nodes: :counters.get(count, 1) - before,
      blocks: [%{node: node, raw: nil, plain: nil, cids: []}]
    })
  end

  defp initial_view(html, nil, _), do: html
  defp initial_view(html, plain, _), do: pair(html, plain)

  defp nested_files(all, files, blocked) do
    nested =
      for n <- all,
          display_file?(n),
          Enum.any?(files, &(n.path != &1.path and List.starts_with?(n.path, &1.path))),
          do: n

    (files ++ nested)
    |> Enum.uniq_by(& &1.path)
    |> Enum.map(fn n -> if n.path in blocked, do: %{n | blocked: true}, else: n end)
  end

  defp display_file?(n),
    do: n.disp == "attachment" or n.name != nil or n.type == "message/rfc822" or n.cid != nil

  # Copies under distinct alternative branches may be the same logical file. Never
  # advertise removal while a different representation still carries that file.
  defp alternative_copies(all, files) do
    for alt <- all, alt.type == "multipart/alternative", paths <- copies_in(alt, files), do: paths
  end

  defp copies_in(alt, files) do
    files
    |> Enum.filter(&(&1.digest != nil and List.starts_with?(&1.path, alt.path)))
    |> Enum.group_by(&{&1.type, &1.digest}, & &1.path)
    |> Enum.flat_map(fn {_, paths} ->
      case Enum.uniq_by(paths, &Enum.at(&1, length(alt.path))) do
        [_, _ | _] -> [paths]
        _ -> []
      end
    end)
  end

  defp split(%{children: [first | rest], type: t} = n)
       when t in ["multipart/mixed", "multipart/related"] do
    if t == "multipart/related" and n.params["start"] not in [nil, "<#{first.cid}>"],
      do: throw(:edit_in_gmail)

    {body, files} = split(first)
    {body, files ++ rest}
  end

  defp split(%{type: "multipart/alternative", children: kids}) do
    Enum.reduce(kids, {[], []}, fn child, {b, f} ->
      {bs, fs} = split(child)
      {b ++ bs, f ++ fs}
    end)
  end

  defp split(%{type: t, disp: "inline", name: nil} = n) when t in ["text/html", "text/plain"],
    do: {[n], []}

  defp split(_), do: throw(:edit_in_gmail)

  defp resolve_cids(all, views) do
    by_id = all |> Enum.filter(& &1.cid) |> Enum.group_by(& &1.cid)
    if Enum.any?(by_id, fn {_, v} -> length(v) > 1 end), do: throw(:edit_in_gmail)

    for {path, view} <- views,
        b <- view.blocks,
        cid <- b.cids,
        do: {path, cid_target(by_id[cid], ancestor(all, path, "multipart/related"))}
  end

  defp cid_target([target], %{children: [_ | resources]}) do
    if not Enum.any?(resources, &(&1.path == target.path)), do: throw(:edit_in_gmail)
    target.path
  end

  defp cid_target(_, _), do: throw(:edit_in_gmail)

  defp text_bytes(n, reserve) do
    charset = String.downcase(n.params["charset"] || "us-ascii")
    if charset not in ["utf-8", "us-ascii"], do: throw(:edit_in_gmail)

    if n.params["format"] not in [nil, "fixed"] or not is_nil(n.params["delsp"]),
      do: throw(:edit_in_gmail)

    s = MailEntity.decoded(n, reserve)

    if Enum.reduce(s, "", &text_chunk(&1, &2, charset)) != "", do: throw(:edit_in_gmail)
    s
  end

  defp text_chunk(b, carry, charset) do
    if Regex.match?(~r/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/, b) or
         (charset == "us-ascii" and Regex.match?(~r/[\x80-\xff]/, b)),
       do: throw(:edit_in_gmail)

    chunk = if carry == "", do: b, else: carry <> b

    case :unicode.characters_to_binary(chunk) do
      valid when is_binary(valid) -> ""
      {:incomplete, _, rest} -> rest
      _ -> throw(:edit_in_gmail)
    end
  end

  defp pair(view, plain) do
    # Align projections to original decoded offsets, tolerating only line-ending spelling.
    s = MailBytes.new(plain)

    try do
      {blocks, last} =
        Enum.map_reduce(Enum.with_index(view.blocks), 0, fn {b, i}, p ->
          start = if i > 0, do: match_projection(s, p, ["\n\n"]), else: p
          e = match_projection(s, start, b.plain)

          {Map.merge(b, %{
             plain: MailBytes.range(s, start, e),
             plain_before: MailBytes.range(s, p, start)
           }), e}
        end)

      if last != s.size, do: throw(:different_plain)
      %{view | blocks: blocks}
    catch
      :different_plain ->
        Map.merge(view, %{
          blocks: [%{node: MailHtml.locked(), raw: [], plain: [], cids: []}],
          body_locked: true
        })
    end
  end

  defp match_projection(s, p, bytes) do
    # Split CR/LF at arbitrary segment boundaries without treating a split CRLF twice.
    {endpos, _} =
      MailBytes.reduce(bytes, {p, false}, fn b, {off, cr} ->
        b =
          if cr and String.starts_with?(b, "\n"), do: binary_part(b, 1, byte_size(b) - 1), else: b

        {match_text(s, off, b), String.ends_with?(b, "\r")}
      end)

    endpos
  end

  defp match_text(_, p, <<>>), do: p

  defp match_text(s, p, b) do
    n =
      case :binary.match(b, ["\r", "\n"]) do
        {i, 1} -> i
        :nomatch -> byte_size(b)
      end

    if p + n > s.size or MailBytes.small(s, p, p + n, 65_536) != binary_part(b, 0, n),
      do: throw(:different_plain)

    case binary_part(b, n, byte_size(b) - n) do
      "" -> p + n
      "\r\n" <> rest -> match_text(s, newline(s, p + n), rest)
      <<_, rest::binary>> -> match_text(s, newline(s, p + n), rest)
    end
  end

  defp newline(s, p) do
    case MailBytes.small(s, p, min(s.size, p + 2), 2) do
      "\r\n" -> p + 2
      <<c, _::binary>> when c in [10, 13] -> p + 1
      _ -> throw(:different_plain)
    end
  end

  defp recipients(model, changed \\ @recipients) do
    for {key, label} <- [{"to", "To"}, {"cc", "Cc"}, {"bcc", "Bcc"}],
        key in changed,
        model[key] != [],
        do: [label, ": ", Enum.intersperse(model[key], ",\r\n "), "\r\n"]
  end

  defp new_envelope(base, m) do
    now = DateTime.utc_now() |> Calendar.strftime("%a, %d %b %Y %H:%M:%S +0000")

    [
      "From: ",
      m["from"],
      "\r\n",
      recipients(m),
      "Subject: ",
      MailEnvelope.subject(m["subject"]),
      "\r\nDate: ",
      now,
      "\r\nMessage-ID: <",
      MailHtml.handle(),
      "@monolith.invalid>\r\n",
      base.reply,
      "MIME-Version: 1.0\r\n"
    ]
  end

  defp alternatives(plain, html, reserved) do
    parts = [text_part("text/plain", plain), text_part("text/html", html)]
    # The generated children are fixed headers + RFC base64. No encoded body can
    # contain this delimiter alphabet. Check against all retained multipart delimiters.
    b = boundary(reserved)

    [
      "Content-Type: multipart/alternative; boundary=\"",
      b,
      "\"\r\n\r\n",
      Enum.map(parts, fn p -> ["--", b, "\r\n", p, "\r\n"] end),
      "--",
      b,
      "--\r\n"
    ]
  end

  defp text_part(type, content),
    do: [
      "Content-Type: ",
      type,
      "; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n",
      encode64(content)
    ]

  defp edited_part(n, content) do
    params =
      for {key, val} <- Enum.sort(n.params),
          key != "charset",
          do: ["; ", key, "=\"", String.replace(val, ["\\", "\""], &("\\" <> &1)), "\""]

    [
      "Content-Type: ",
      n.type,
      params,
      "; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n",
      encode64(content)
    ]
  end

  defp encode64(io), do: {:base64, io}

  defp boundary(reserved) do
    b = "=_monolith_" <> MailHtml.handle()

    if Enum.any?(reserved, &(&1 in [b, b <> "--"] or &1 <> "--" == b)),
      do: boundary(reserved),
      else: b
  end

  defp resume(base, m, removed, rendered) do
    replacements = resume_replacements(base.parts, m["body"], rendered)
    changed = Enum.filter(@recipients, &(m[&1] != base.model[&1]))

    # Root envelope and root MIME fields are deliberately emitted separately. Unchanged
    # body bytes, multipart boundaries and all unaffected child entity frames are borrowed.
    rows =
      Enum.reject(base.root.rows, fn {k, _} ->
        k in changed or String.starts_with?(k, "content-")
      end)

    [
      MailEntity.lines(rows),
      recipients(m, changed),
      rewrite(base.root, replacements, removed, :root)
    ]
  end

  defp resume_replacements(_, _, nil), do: %{}

  defp resume_replacements(%{plain: p, html: nil, boundaries: boundaries}, body, {html, plain}) do
    wire =
      if formatted?(body), do: alternatives(plain, html, boundaries), else: edited_part(p, plain)

    %{p.path => wire}
  end

  defp resume_replacements(%{plain: nil, html: h}, _, {html, _}),
    do: %{h.path => edited_part(h, html)}

  defp resume_replacements(%{plain: p, html: h}, _, {html, plain}),
    do: %{p.path => edited_part(p, plain), h.path => edited_part(h, html)}

  defp formatted?(nodes) do
    Enum.any?(nodes, fn n ->
      n["type"] != "p" or Enum.any?(n["children"], &(&1["type"] not in ["text", "br"]))
    end)
  end

  defp forward(base, m, removed) do
    {before, [_anchor | after_anchor]} = Enum.split_while(m["body"], &(&1["type"] != "protected"))
    after_anchor = Enum.map(after_anchor, &Map.put(&1, "gap", 0))

    quote = [
      %{"type" => "text", "text" => "---------- Forwarded message ----------"}
      | Enum.flat_map(base.view.quote, fn line ->
          [%{"type" => "br"}, %{"type" => "text", "text" => line}]
        end)
    ]

    {ih, ip} = MailHtml.render(@empty, before ++ [%{MailHtml.blank() | "children" => quote}])
    {th, tp} = MailHtml.render(@empty, after_anchor)
    p = base.parts.plain
    h = base.parts.html
    v = base.parts.html_view

    {html, projected} =
      if v do
        {[v.prefix, ih, Enum.map(v.blocks, & &1.raw), th, v.suffix],
         Enum.intersperse(Enum.map(v.blocks, & &1.plain), "\r\n\r\n")}
      else
        {source, _} = MailHtml.render(@empty, Enum.map(base.parts.source_view.blocks, & &1.node))
        {[ih, source, th], nil}
      end

    plain = [
      ip,
      "\r\n\r\n",
      base.parts.plain_data || projected,
      if(after_anchor == [], do: [], else: ["\r\n\r\n", tp])
    ]

    replacements =
      cond do
        p && h -> %{p.path => edited_part(p, plain), h.path => edited_part(h, html)}
        p -> %{p.path => alternatives(plain, html, base.parts.boundaries)}
        h -> %{h.path => alternatives(plain, html, base.parts.boundaries)}
      end

    [new_envelope(base, m), rewrite(base.root, replacements, removed, :forward_root)]
  end

  defp rewrite(n, replacements, removed, mode) do
    subtree_changed =
      Enum.any?(removed, &List.starts_with?(&1, n.path)) or
        Enum.any?(Map.keys(replacements), &List.starts_with?(&1, n.path))

    cond do
      replacement = replacements[n.path] -> [replacement_metadata(n), replacement]
      not subtree_changed and mode == :normal -> MailEntity.raw(n)
      not subtree_changed and mode == :root -> [root_content(n), "\r\n", MailEntity.body(n)]
      true -> rewrite_content(n, replacements, removed, mode)
    end
  end

  defp replacement_metadata(n) do
    n
    |> MailEntity.mime_rows()
    |> Enum.filter(fn {k, _} -> k in ["content-id", "content-disposition"] end)
    |> MailEntity.lines()
  end

  defp root_content(n),
    do: MailEntity.lines(Enum.filter(n.rows, fn {k, _} -> String.starts_with?(k, "content-") end))

  defp forwarding?(mode), do: mode in [:forward, :forward_root, :nested_forward]
  defp rewrite_content(%{blocked: true}, _, _, _), do: throw(:remove_required)

  defp rewrite_content(%{nested: sub} = n, replacements, removed, mode) when not is_nil(sub) do
    sub =
      rewrite(
        sub,
        replacements,
        removed,
        if(forwarding?(mode), do: :nested_forward, else: :nested_resume)
      )

    rows = Enum.reject(MailEntity.mime_rows(n), fn {k, _} -> k == "content-transfer-encoding" end)
    [MailEntity.lines(rows), "Content-Transfer-Encoding: base64\r\n\r\n", encode64(sub)]
  end

  defp rewrite_content(%{children: []} = n, _, _, mode),
    do: [rows(n, mode), "\r\n", MailEntity.body(n)]

  defp rewrite_content(n, replacements, removed, mode) do
    child_mode = if forwarding?(mode), do: :forward, else: :normal
    [{first, _, _} | _] = n.boundaries
    {last, _, _} = List.last(n.boundaries)

    kids =
      Enum.zip(n.children, n.boundaries)
      |> Enum.reject(fn {child, _} -> removed?(removed, child.path) end)

    if kids == [], do: throw(:part_dependency)

    content =
      Enum.map(kids, fn {child, {delim, start, _}} ->
        [MailBytes.range(n.src, delim, start), rewrite(child, replacements, removed, child_mode)]
      end)

    [
      rows(n, mode),
      "\r\n",
      MailBytes.range(n.src, n.body, first),
      content,
      MailBytes.range(n.src, last, n.stop)
    ]
  end

  defp rows(n, :nested_forward),
    do:
      MailEntity.lines(
        Enum.filter(n.rows, fn {k, _} -> k in @allowed_quote or k == "mime-version" end) ++
          MailEntity.mime_rows(n)
      )

  defp rows(n, mode) when mode in [:forward, :forward_root],
    do: MailEntity.lines(MailEntity.mime_rows(n))

  defp rows(n, :root),
    do:
      MailEntity.lines(
        Enum.filter(n.rows, fn {k, _} ->
          String.starts_with?(k, "content-") and k not in ["content-length", "content-md5"]
        end)
      )

  defp rows(n, _),
    do:
      MailEntity.lines(
        Enum.reject(n.rows, fn {k, _} -> k in ["content-length", "content-md5"] end)
      )
end
