defmodule Monolith.Mail.DraftBuffer do
  @moduledoc false
  use GenServer

  alias Monolith.Mail.{EditorPages, ViewData}
  @mib 1_048_576
  @source 64 * @mib
  @typed 80 * @mib
  @per_revision 40 * @mib
  @encoded_input 6 * @per_revision + 16 * @mib
  @index 16 * @mib
  @scratch 16 * @mib
  @output 35 * @mib
  @input_ttl 30_000
  @editor_ttl 30 * 60_000
  @intent_ttl 120_000
  @commands ~w(open_editor editor_status editor_presentation begin_edit edit_page seal_edit retry_save prepare_send accept_send retire_editor)
  @retryable [
    :rate_limited,
    :transport_error,
    :unavailable,
    :timeout,
    :not_attempted,
    :busy,
    :too_large,
    :invalid_response,
    :provider_error
  ]
  @scope_keys [
    :account_id,
    :generation,
    :grant_version,
    :client_epoch,
    :workspace_id,
    :membership_id,
    :session_digest,
    :original_thread_id,
    :binding
  ]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # The caller has resolved and revalidated the opaque reader binding. No
  # provider request ever runs in this process or inside a durable transaction.
  def request(command, params, scope, transact)
      when is_map(params) and is_map(scope) and is_function(transact, 2) do
    if to_string(command) in @commands,
      do: call({:request, to_string(command), params, Map.take(scope, @scope_keys), transact}),
      else: {:error, :invalid_request}
  end

  def incarnation, do: lookup(:incarnation)
  def live?(id), do: lookup({:live, id}) == true
  def link_live?(id), do: lookup({:link_live, id}) == true
  # Only with the original still-live reader lease and fresh authorization.
  def attachment_scope(handle, epoch, binding, session_digest),
    do: lookup({:attachment_scope, handle, epoch, binding, session_digest})

  def collect_link(id, fun), do: call({:collect_link, id, fun})
  def with_ownership(fun) when is_function(fun, 0), do: call({:with_ownership, fun})
  def expire_intent(id), do: call({:expire_intent, id})
  def sweep_cursor(kind) when is_atom(kind), do: call({:cursor, kind})
  def sweep_cursor(kind, value) when is_atom(kind), do: call({:cursor, kind, value})
  def complete(id, result), do: call({:complete, id, result})
  def release(id), do: call({:release, id})

  def retire_session(digest) do
    if Process.whereis(__MODULE__), do: call({:retire_session, digest}), else: :ok
  end

  def hold_label(id, name, commit, session \\ nil),
    do: call({:hold_label, id, name, session, commit})

  def label(id), do: call({:label, id})
  def store_labels(id, rows, scope) when is_map(scope), do: call({:store_labels, id, rows, scope})
  def label_source(scope) when is_map(scope), do: lookup({:label_source, label_key(scope)})
  def labels(id), do: call({:labels, id})

  def with_ingress(bytes, fun)
      when is_integer(bytes) and bytes >= 0 and bytes <= @mib and is_function(fun, 0) do
    :erlang.process_flag(:sensitive, true)
    # Includes encoded body, bounded decoder heap, transient copies and the outgoing page.
    charge = max(4 * @mib, 6 * bytes)

    with {:ok, lease} <- call({:scratch, charge}) do
      try do
        fun.()
      after
        call({:free_scratch, lease})
      end
    end
  end

  def with_ingress(_, _), do: {:error, :editor_busy}

  def inspect_source(attempt, observe) do
    :erlang.process_flag(:sensitive, true)
    id = attempt.id

    with {:ok, opts} <- call({:start_inspect, id, attempt.incarnation}),
         {:ok, identities} <- observe.(:send_as, %{}),
         resume? = attempt.kind == :observe_draft,
         target = inspection_target(attempt, resume?),
         reserve = fn n -> call({:source_slice, id, n}) end,
         {:ok, raw} <-
           observe.(
             if(resume?, do: :raw_draft, else: :raw_message),
             Map.put(target, :reserve, reserve)
           ),
         true <- valid_target?(raw, target),
         :ok <- call({:verify_source, id, source_capacity(raw.segments)}),
         {:ok, base} <- prepare_source(opts, identities, raw, attempt, resume?, reserve),
         {:ok, description} <- EditorPages.describe(base.model),
         proof = Map.take(raw, [:draft_id, :message_id, :thread_id]),
         index = copied_words({base, description}) + description.index,
         :ok <- call({:install_capacity, id, index}),
         :ok <- call({:install, id, base, description, proof, index}) do
      {:ok, proof}
    else
      false -> {:error, :invalid_response}
      {:error, reason} -> {:error, safe_error(reason)}
    end
  rescue
    _ -> {:error, :invalid_response}
  catch
    _, _ -> {:error, :unavailable}
  end

  # A local BEAM message shares large binaries but copies the term skeleton.
  # Check the actual flattened heap size before sending nested MIME indexes.
  defp copied_words(term), do: :erts_debug.flat_size(term) * :erlang.system_info(:wordsize)

  defp prepare_source(opts, identities, raw, attempt, resume?, reserve) do
    codec().prepare(
      raw.segments,
      Map.merge(opts, %{
        identities: identities,
        thread_id: raw.thread_id,
        compose_kind: attempt.compose_kind,
        observed_source_id: raw.message_id,
        reserve_source: reserve,
        kind: if(resume?, do: :resume, else: attempt.compose_kind)
      })
    )
  end

  defp inspection_target(attempt, false),
    do: %{message_id: attempt.source_message_id, thread_id: attempt.original_thread_id}

  defp inspection_target(%{compose_kind: :forward} = a, true),
    do: %{draft_id: a.expected_draft_id}

  defp inspection_target(a, true),
    do: %{draft_id: a.expected_draft_id, thread_id: a.original_thread_id}

  defp codec,
    do:
      Application.get_env(
        :monolith,
        :mail_write_provider,
        Monolith.Integrations.Google.MailWriter
      )

  defp source_capacity(segments) do
    Enum.reduce(segments, 0, fn segment, total ->
      if not is_binary(segment) or byte_size(segment) not in 1..65_536,
        do: throw(:invalid_response)

      total + :binary.referenced_byte_size(segment)
    end)
  end

  # Expensive assembly happens on the admitted media worker. Only installation
  # into the write-once revision slot is serialized, never Gmail or socket I/O.
  def media(target) do
    :erlang.process_flag(:sensitive, true)
    id = if is_map(target), do: target.id, else: target

    case call({:take_media, target}) do
      {:ok, sealed} ->
        {:ok, sealed}

      {:build, base, model, ticket} ->
        with {:ok, seal} <- codec().seal(base, model),
             :ok <- check_seal(seal),
             index = copied_words(seal),
             :ok <- call({:reserve_manifest, id, ticket, index}),
             :ok <- call({:seal_media, id, ticket, seal, index}) do
          {:ok, seal}
        else
          {:error, {:too_large, n, @output}} when is_integer(n) and n > @output ->
            call({:oversize, id, n})
            {:error, :too_large}

          error ->
            error
        end

      error ->
        error
    end
  rescue
    _ -> {:error, :invalid_model}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp valid_target?(raw, target) when is_map(raw) do
    is_list(raw[:segments]) and id?(raw[:message_id]) and id?(raw[:thread_id]) and
      Enum.all?(target, fn {key, expected} -> not is_nil(expected) and raw[key] == expected end)
  end

  defp valid_target?(_, _), do: false

  defp check_seal(%{segments: segments, byte_length: n, sha256: sha, manifest: manifest})
       when is_list(segments) and n in 1..@output and is_binary(sha) and byte_size(sha) == 32 and
              is_list(manifest) do
    {size, hash} = Enum.reduce(segments, {0, :crypto.hash_init(:sha256)}, &hash_segment/2)

    if size == n and :crypto.hash_final(hash) == sha, do: :ok, else: {:error, :invalid_media}
  catch
    :invalid -> {:error, :invalid_media}
  end

  defp check_seal(_), do: {:error, :invalid_media}

  defp hash_segment(segment, {size, hash})
       when is_binary(segment) and byte_size(segment) in 1..65_536 do
    if :binary.referenced_byte_size(segment) > 65_536, do: throw(:invalid)
    {size + byte_size(segment), :crypto.hash_update(hash, segment)}
  end

  defp hash_segment(_, _), do: throw(:invalid)

  defp call(msg) do
    GenServer.call(__MODULE__, msg, :infinity)
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp lookup(q) do
    case Process.get(__MODULE__) do
      nil -> call({:lookup, q})
      state -> query(state, q)
    end
  end

  @impl true
  def init(opts) do
    :erlang.process_flag(:sensitive, true)
    Process.flag(:message_queue_data, :off_heap)
    Process.send_after(self(), :reap, 15_000)

    {:ok,
     %{
       incarnation: uuid(),
       editors: %{},
       pins: %{},
       revisions: %{},
       bases: %{},
       names: %{},
       lists: %{},
       scratch: %{},
       cursors: %{},
       uncertain: %{},
       clock: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end)
     }}
  end

  @impl true
  def format_status(_), do: %{state: :redacted}
  @impl true
  def handle_info(:reap, s) do
    Process.send_after(self(), :reap, 15_000)
    {:noreply, release_leases(s, reconcile(reap(s)))}
  end

  def handle_info({:DOWN, ref, :process, _pid, _}, s) do
    # A dead executor cannot publish a partial read or resume an assembly. The
    # receipt owner classifies its durable phase; age alone never steals a pin.
    pins =
      Map.new(s.pins, fn {id, p} ->
        pin = if p[:monitor] == ref, do: Map.merge(p, %{dead: true, monitor: nil}), else: p

        {id,
         if(match?({_, ^ref}, pin[:transfer]),
           do: Map.drop(pin, [:transfer, :index_work]),
           else: pin
         )}
      end)

    {:noreply, gc(%{s | scratch: Map.delete(s.scratch, ref), pins: pins})}
  end

  @impl true
  def handle_call(msg, from, s) do
    # format_status redacts crashes; malformed input must never crash the holder
    # or be returned as an inspected exception in an OTP caller exit.
    current = reap(s)
    {reply, next} = dispatch(msg, from, current)
    {:reply, reply, release_leases(s, gc(next))}
  rescue
    _ -> {:reply, {:error, :unavailable}, s}
  catch
    _, _ -> {:reply, {:error, :unavailable}, s}
  end

  defp dispatch({:lookup, q}, _, s), do: {query(s, q), s}
  defp dispatch({:with_ownership, fun}, _, s), do: {local(s, fun), s}
  defp dispatch({:cursor, kind}, _, s), do: {s.cursors[kind], s}

  defp dispatch({:cursor, kind, nil}, _, s),
    do: {:ok, %{s | cursors: Map.delete(s.cursors, kind)}}

  defp dispatch({:cursor, kind, {%DateTime{}, id} = cursor}, _, s)
       when is_binary(id) and byte_size(id) <= 128 do
    if Map.has_key?(s.cursors, kind) or map_size(s.cursors) < 8,
      do: {:ok, put_in(s.cursors[kind], cursor)},
      else: {{:error, :busy}, s}
  end

  defp dispatch({:collect_link, id, fun}, _, s) do
    if query(s, {:link_live, id}), do: {{:error, :busy}, s}, else: {local(s, fun), s}
  end

  defp dispatch({:expire_intent, id}, _, s),
    do:
      {:ok,
       update_editors(s, fn e ->
         if e.freeze && e.freeze.intent_id == id, do: %{e | freeze: nil}, else: e
       end)}

  defp dispatch({:release, id}, _, s),
    do: {:ok, drop_pin(%{s | names: Map.delete(s.names, id)}, id)}

  defp dispatch({:retire_session, digest}, _, s) do
    editors = Map.reject(s.editors, fn {_, e} -> e.scope.session_digest == digest end)

    s =
      Enum.reduce(s.pins, s, fn {id, p}, st ->
        if p.session == digest, do: drop_pin(st, id), else: st
      end)

    clear = fn rows -> Map.reject(rows, fn {_, row} -> row.session == digest end) end

    {:ok,
     %{
       s
       | editors: editors,
         names: clear.(s.names),
         lists: clear.(s.lists),
         uncertain: clear.(s.uncertain)
     }}
  end

  defp dispatch({:scratch, n}, {pid, _}, s) do
    if transient(s) + n <= @scratch do
      lease = Process.monitor(pid)
      {{:ok, lease}, put_in(s.scratch[lease], n)}
    else
      {{:error, :editor_busy}, s}
    end
  end

  defp dispatch({:free_scratch, lease}, _, s) do
    Process.demonitor(lease, [:flush])
    {:ok, %{s | scratch: Map.delete(s.scratch, lease)}}
  end

  defp dispatch({:hold_label, id, name, session, fun}, _, s) do
    if is_binary(name) and byte_size(name) in 1..225 and String.valid?(name) and
         map_size(s.names) < 8 and not Map.has_key?(s.names, id) do
      next = put_in(s.names[id], %{name: :binary.copy(name), session: session})

      case local(next, fun) do
        {:ok, _} = ok -> {ok, next}
        err -> {err, s}
      end
    else
      {{:error, :busy}, s}
    end
  end

  defp dispatch({:label, id}, _, s), do: {fetch_value(s.names[id], :name), s}

  defp dispatch({:store_labels, id, rows, scope}, _, s) do
    key = label_key(scope)

    with true <- valid_label_key?(key) and valid_labels?(rows),
         {:ok, lists} <- replace_inventory(s.lists, key) do
      rows =
        Enum.map(rows, fn %{id: key, name: name} ->
          %{id: :binary.copy(key), name: :binary.copy(name)}
        end)

      entry = %{rows: rows, key: key, session: key.session_digest, until: now(s) + 600_000}
      {:ok, %{s | lists: Map.put(lists, id, entry)}}
    else
      false -> {{:error, :busy}, s}
      {:error, _} = err -> {err, s}
    end
  end

  defp dispatch({:labels, id}, _, s), do: {fetch_value(s.lists[id], :rows), s}
  defp dispatch({:request, "open_editor", p, scope, tx}, _, s), do: open(p, scope, tx, s)

  defp dispatch({:request, "retire_editor", p, scope, tx}, _, s) do
    with %{scope: old} = e <- s.editors[p["handle"]],
         true <- e.epoch == p["epoch"],
         true <-
           scope == old or
             (p["previous_binding"] == old.binding and
                Map.delete(scope, :binding) == Map.delete(old, :binding)) do
      command("retire_editor", p, e, tx, s)
    else
      _ -> {{:error, :expired}, s}
    end
  end

  defp dispatch({:request, cmd, p, scope, tx}, _, s) do
    with %{scope: ^scope} = e <- s.editors[p["handle"]], true <- e.epoch == p["epoch"] do
      if Map.has_key?(s.uncertain, e.id) and cmd != "editor_status",
        do: {{:error, :editor_busy}, s},
        else: command(cmd, p, e, tx, s)
    else
      _ -> {{:error, :expired}, s}
    end
  end

  defp dispatch({:start_inspect, id, incarnation}, {pid, _}, s) do
    with true <- incarnation == s.incarnation,
         %{kind: :inspect, monitor: nil, dead: false} = pin <- s.pins[id],
         true <-
           usage(s, :typed) - 65_536 + @per_revision <= @typed and
             usage(s, :index) - 65_536 + 4 * @mib <= @index and
             transient(s) + 4 * @mib <= @scratch do
      opts = %{
        source_id: pin.source,
        source_descriptor: pin.descriptor,
        editor: pin.handle,
        thread_id: pin.thread,
        compose_kind: pin.compose
      }

      p = Map.merge(pin, %{monitor: Process.monitor(pid), working: true})
      {{:ok, opts}, put_in(s.pins[id], p)}
    else
      false -> {{:error, :editor_busy}, s}
      _ -> {{:error, :expired}, s}
    end
  end

  defp dispatch({:source_slice, id, n}, _, s) do
    with %{kind: :inspect, working: true, dead: false} = p <- s.pins[id],
         true <- is_integer(n) and n in 1..65_536,
         true <- usage(s, :source) + n <= @source do
      {:ok, put_in(s.pins[id], %{p | source_bytes: p.source_bytes + n})}
    else
      _ -> {{:error, :editor_busy}, s}
    end
  end

  defp dispatch({:verify_source, id, bytes}, _, s) do
    case s.pins[id] do
      %{kind: :inspect, working: true, source_bytes: reserved}
      when bytes > 0 and bytes <= reserved ->
        {:ok, s}

      _ ->
        {{:error, :editor_busy}, s}
    end
  end

  defp dispatch({:install_capacity, id, index}, _, s) do
    with %{kind: :inspect, working: true, dead: false} = p <- s.pins[id],
         true <- usage(s, :index) - 4 * @mib + 2 * index <= @index do
      {:ok, put_in(s.pins[id], Map.put(p, :index_work, 2 * index))}
    else
      _ -> {{:error, :editor_busy}, s}
    end
  end

  defp dispatch({:install, id, base, desc, proof, index}, _, s) do
    with %{kind: :inspect, working: true, dead: false} = p <- s.pins[id],
         true <- desc.typed <= @per_revision,
         true <- p.index_work == 2 * index do
      base_ref = id
      revision = uuid()

      value = %{
        codec: base,
        source: p.source_bytes,
        typed: desc.typed,
        index: index,
        leaves: desc.leaves,
        link: p.link
      }

      rev = %{
        base: base_ref,
        model: base.model,
        meta: desc,
        seal: nil,
        builder: nil,
        charged: false,
        reserved: 0,
        proof: nil
      }

      p =
        Map.merge(p, %{
          working: false,
          source_bytes: 0,
          rev: revision,
          observed: proof,
          index_work: index
        })

      {:ok,
       %{
         s
         | bases: Map.put(s.bases, base_ref, value),
           revisions: Map.put(s.revisions, revision, rev),
           pins: Map.put(s.pins, id, p)
       }}
    else
      _ -> {{:error, :editor_busy}, s}
    end
  end

  defp dispatch({:take_media, %{id: id, incarnation: inc, revision: revision} = row}, from, s) do
    s = prove_revision(s, row)

    if inc == s.incarnation and match?(%{revision: ^revision}, s.pins[id]),
      do: dispatch({:take_media, id}, from, s),
      else: {{:error, :expired}, s}
  end

  defp dispatch({:take_media, id}, {pid, _}, s) do
    with %{rev: key, dead: false} = p when not is_nil(key) <- s.pins[id],
         %{base: base} = rev <- s.revisions[key] do
      if transfer_available?(p, pid) and transient(s) + transfer_cost(p) <= @scratch,
        do: take_revision(s, id, key, p, rev, base, pid),
        else: {{:error, :editor_busy}, s}
    else
      _ -> {{:error, :expired}, s}
    end
  end

  defp dispatch({:reserve_manifest, id, ticket, index}, _, s) do
    with %{rev: key, index_work: previous} <- s.pins[id],
         %{builder: {^id, ^ticket}} <- s.revisions[key],
         true <- usage(s, :index) + 2 * index <= @index do
      {:ok, put_in(s.pins[id].index_work, previous + 2 * index)}
    else
      _ -> {{:error, :editor_busy}, s}
    end
  end

  defp dispatch({:seal_media, id, ticket, seal, index}, _, s) do
    with %{rev: key, dead: false, monitor: monitor} = p <- s.pins[id],
         %{builder: {^id, ^ticket}, seal: nil} = rev <- s.revisions[key],
         true <- Map.get(rev, :encoded_size, seal.byte_length) == seal.byte_length do
      Process.demonitor(monitor, [:flush])
      s = put_in(s.pins[id], %{p | monitor: nil, index_work: p.index_work - index})

      value =
        Map.merge(rev, %{seal: seal, builder: nil, reserved: seal.byte_length, seal_index: index})

      {:ok, put_in(s.revisions[key], value)}
    else
      _ -> {{:error, :expired}, s}
    end
  end

  defp dispatch({:oversize, id, size}, _, s) do
    case s.pins[id] do
      %{handle: handle} ->
        {:ok,
         update_editors(s, fn e ->
           if e.id == handle,
             do: Map.put(e, :oversize, %{actual_size: size, limit: @output}),
             else: e
         end)}

      nil ->
        {{:error, :expired}, s}
    end
  end

  defp dispatch({:complete, id, result}, _, s), do: {:ok, finish(s, id, result)}

  defp open(p, scope, tx, s) do
    kind =
      %{"reply" => :reply, "reply_all" => :reply_all, "forward" => :forward, "resume" => :resume}[
        p["kind"]
      ]

    resume = kind == :resume
    link = if resume, do: p["link"], else: uuid()

    with :ok <- open_capacity(s),
         true <- valid_open?(p, scope, kind, link) do
      attrs = %{
        link_id: link,
        kind: kind,
        source_message_id: p["source"],
        handle: uuid(),
        epoch: uuid(),
        attempt_id: uuid(),
        resume?: resume
      }

      case event(s, scope, tx, :open, attrs) do
        {:ok, out} ->
          opened(s, scope, attrs, out)

        {:error, :ambiguous} ->
          s = put_in(s.pins[attrs.attempt_id], inspection_pin(scope, attrs, %{}))
          uncertain(s, tx, :open, attrs, scope.session_digest)

        error ->
          {error, s}
      end
    else
      {:error, :editor_busy} -> {{:error, :editor_busy}, s}
      false -> {{:error, :invalid_request}, s}
    end
  end

  defp opened(s, scope, d, out) do
    e = %{
      id: d.handle,
      epoch: d.epoch,
      scope: scope,
      link: out.link_id,
      revision: out.revision,
      observed: out[:message_id],
      confirmed: nil,
      refused: nil,
      previous_observed: :none,
      status: :preparing,
      read_only: out[:read_only] == true or busy_link?(s, out.link_id),
      rev: nil,
      snapshot: uuid(),
      seq: 0,
      stage: nil,
      freeze: nil,
      presentation: nil,
      cursor: nil,
      hydrated: false,
      last: now(s),
      accepted: nil
    }

    s = put_in(s.pins[d.attempt_id], inspection_pin(scope, d, out))
    respond(s, e, status(e))
  end

  defp inspection_pin(scope, d, out) do
    %{
      kind: :inspect,
      link: d.link_id,
      session: scope.session_digest,
      handle: d.handle,
      epoch: d.epoch,
      source: out[:source_message_id] || d.source_message_id,
      descriptor: out[:source_descriptor],
      thread: scope.original_thread_id,
      compose: out[:kind] || d.kind,
      resume: d.resume?,
      rev: nil,
      monitor: nil,
      dead: false,
      source_bytes: 0,
      working: false
    }
  end

  defp valid_open?(p, scope, kind, link) do
    kind != nil and id?(scope[:account_id]) and id?(scope[:binding]) and
      is_binary(scope[:session_digest]) and
      id?(scope[:original_thread_id]) and id?(if(kind == :resume, do: link, else: p["source"]))
  end

  defp open_capacity(s) do
    # A lost admission acknowledgement still owns its slot until the exact
    # transaction is resolved; a subsequent open must not count it as free.
    opening = Enum.count(s.uncertain, fn {_, pending} -> pending.event == :open end)

    if map_size(s.editors) + opening < 4 and usage(s, :typed) + 65_536 <= @typed and
         usage(s, :index) + 65_536 <= @index and usage(s, :source) + 65_536 <= @source and
         usage(s, :sealed) + 65_536 <= 2 * @output, do: :ok, else: {:error, :editor_busy}
  end

  defp command("editor_status", p, e, tx, s) do
    case event(
           s,
           e.scope,
           tx,
           :status,
           Map.merge(identity(e), %{click_id: p["click_id"], attempt_id: p["attempt_id"]})
         ) do
      {:ok, more} when is_map(more) -> {{:ok, Map.merge(more, status(e))}, s}
      other -> {other, s}
    end
  end

  defp command("retire_editor", p, e, tx, s) do
    case event(s, e.scope, tx, :retire, Map.merge(identity(e), %{click_id: p["click_id"]})) do
      {:ok, outcome} ->
        {{:ok, Map.put(outcome, :status, :retired)}, %{s | editors: Map.delete(s.editors, e.id)}}

      other ->
        {other, s}
    end
  end

  defp command("editor_presentation", p, e, _tx, s) when not is_nil(e.rev) do
    rev = s.revisions[e.rev]

    cond do
      is_nil(p["cursor"]) ->
        cursor = uuid()
        presentation = uuid()

        e = %{
          e
          | cursor: {cursor, 0, EditorPages.start(rev.model)},
            presentation: presentation,
            hydrated: false,
            last: now(s)
        }

        respond(
          s,
          e,
          Map.merge(status(e), %{
            presentation: presentation,
            cursor: cursor,
            pages: rev.meta.pages,
            bytes: rev.meta.bytes,
            read_only: e.read_only,
            incarnation: s.incarnation
          })
        )

      match?({_, _, _}, e.cursor) and elem(e.cursor, 0) == p["cursor"] and
          e.presentation == p["presentation"] ->
        {_, index, position} = e.cursor
        {items, tail, _} = EditorPages.page(position)
        cursor = if tail != [], do: uuid()

        e = %{
          e
          | cursor: if(cursor, do: {cursor, index + 1, tail}),
            hydrated: is_nil(cursor),
            last: now(s)
        }

        respond(s, e, %{presentation: e.presentation, page: index, items: items, cursor: cursor})

      true ->
        {{:error, :stale_page}, s}
    end
  end

  defp command("begin_edit", p, e, _, s) do
    free = @typed - usage(s, :typed)

    cond do
      not editable?(e) ->
        {{:error, :conflict}, s}

      same_ack?(p, e) ->
        respond(s, e, ack(e))

      stale_sequence?(p, e) ->
        {{:error, :stale_edit}, s}

      not current_head?(p, e) ->
        {{:error, :conflict}, s}

      not valid_shape?(p) ->
        {{:error, :invalid_model}, s}

      free < min(65_536, p["bytes"]) ->
        {{:error, :editor_busy}, s}

      true ->
        stage = %{
          id: uuid(),
          seq: p["sequence"],
          base_rev: e.revision,
          observed: e.observed,
          pages: p["pages"],
          bytes: p["bytes"],
          reserved: min(free, min(@per_revision, p["bytes"])),
          received: 0,
          next: 0,
          until: now(s) + @input_ttl,
          data: EditorPages.empty()
        }

        respond(s, %{e | stage: stage, last: now(s)}, %{
          snapshot: stage.id,
          sequence: stage.seq,
          handle: e.id,
          epoch: e.epoch,
          status: :staging
        })
    end
  end

  defp command("edit_page", p, %{stage: stage} = e, _, s) when not is_nil(stage) do
    rev = s.revisions[e.rev]
    reuse = [s.bases[rev.base].leaves, rev.meta.leaves]

    with true <-
           stage.id == p["snapshot"] and p["page"] === stage.next and stage.next < stage.pages,
         size = :erlang.iolist_size(Jason.encode_to_iodata!(p["items"])),
         true <- size <= 768 * 1024 and stage.received + size <= stage.bytes,
         {:ok, data} <-
           EditorPages.append_shared(
             stage.data,
             p["items"],
             stage.bytes,
             @index - usage(s, :index) + stage.data.index,
             stage.reserved,
             reuse
           ) do
      next = %{stage | data: data, next: stage.next + 1, received: stage.received + size}

      respond(s, %{e | stage: next, last: now(s)}, %{
        snapshot: stage.id,
        page: stage.next,
        status: :staged
      })
    else
      false -> {{:error, :stale_page}, s}
      err -> {err, s}
    end
  end

  defp command("seal_edit", p, e, tx, s) do
    cond do
      same_ack?(p, e) -> respond(s, e, ack(e))
      not editable?(e) -> {{:error, :conflict}, s}
      not staged?(p, e.stage) -> {{:error, :stale_edit}, s}
      not complete_stage?(e.stage) -> {{:error, :incomplete}, s}
      true -> seal_edit(e, tx, s)
    end
  end

  defp command("retry_save", p, e, tx, s) do
    with true <-
           e.status == :save_refused and e.refused != nil and e.stage == nil and
             acknowledged?(p, e),
         true <- not busy_link?(s, e.link),
         rev = s.revisions[e.rev],
         :ok <- output_available(s, rev),
         {:ok, n} <- size_of_revision(s, rev),
         :ok <- valid_output(n) do
      d =
        Map.merge(identity(e), %{
          attempt_id: uuid(),
          observed_message_id: e.observed,
          failed_attempt_id: e.refused,
          encoded_size: n
        })

      next = pin_revision(s, d.attempt_id, e, :save)
      reservation = if rev.seal, do: rev.seal.byte_length, else: @output
      next = put_in(next.revisions[e.rev].reserved, max(rev.reserved, reservation))

      case event(next, e.scope, tx, :retry_save, d) do
        {:ok, %{attempt_id: id}} when id == d.attempt_id ->
          respond(next, %{e | status: :ready, refused: nil, last: now(s)}, ack(e))

        {:error, :ambiguous} ->
          uncertain(next, tx, :retry_save, d, e.scope.session_digest)

        {:error, _} = err ->
          {err, s}

        _ ->
          uncertain(next, tx, :retry_save, d, e.scope.session_digest)
      end
    else
      false -> {{:error, :conflict}, s}
      err -> {err, s}
    end
  end

  defp command("prepare_send", p, e, tx, s) do
    with true <-
           e.status == :ready and editable?(e) and e.stage == nil and acknowledged?(p, e) and
             id?(p["click_id"]),
         true <- not frozen_link?(s, e.link),
         rev = s.revisions[e.rev],
         :ok <- recipients_present(rev.model),
         :ok <- output_available(s, rev),
         :ok <- sendable_size(s, rev),
         data =
           Map.merge(identity(e), %{
             click_id: p["click_id"],
             unchanged_proof_id: rev.proof,
             observed_message_id: e.observed
           }),
         {:ok, out} <- event(s, e.scope, tx, :prepare_send, data) do
      freeze = %{
        click: p["click_id"],
        intent_id: out.intent_id,
        until: now(s) + @intent_ttl,
        send: uuid(),
        save: uuid(),
        revision: e.revision,
        rev: e.rev
      }

      s =
        put_in(s.revisions[e.rev], %{
          rev
          | reserved: max(rev.reserved, if(rev.seal, do: rev.seal.byte_length, else: @output))
        })

      respond(s, %{e | freeze: freeze, last: now(s)}, %{
        intent: out.intent,
        status: :issued,
        revision: e.revision,
        click_id: freeze.click
      })
    else
      false ->
        {{:error, :conflict}, s}

      {:error, {:too_large, n, @output}} ->
        {{:ok, %{error: :too_large, actual_size: n, limit: @output}}, s}

      other ->
        {other, s}
    end
  end

  defp command("accept_send", p, e, tx, s) do
    cond do
      e.accepted && e.accepted.click_id == p["click_id"] ->
        {resolve_event(
           s,
           tx,
           :accept_send,
           Map.merge(identity(e), Map.merge(e.accepted, %{intent: p["intent"]}))
         ), s}

      not is_nil(e.freeze) and e.freeze.click == p["click_id"] and e.freeze.revision == e.revision ->
        accept(e, p["intent"], tx, s)

      true ->
        {{:error, :expired}, s}
    end
  end

  defp command(_, _, _, _, s), do: {{:error, :unavailable}, s}

  defp same_ack?(p, e), do: e.snapshot == p["snapshot"] and e.seq === p["sequence"]

  defp stale_sequence?(p, e),
    do: not is_integer(p["sequence"]) or p["sequence"] <= e.seq or not is_nil(e.stage)

  defp current_head?(p, e),
    do:
      p["base_revision"] === e.revision and Map.has_key?(p, "observed_message_id") and
        p["observed_message_id"] in [e.observed, e.previous_observed]

  defp valid_shape?(p),
    do:
      is_integer(p["pages"]) and p["pages"] in 1..16_384 and is_integer(p["bytes"]) and
        p["bytes"] in 1..@encoded_input

  defp staged?(_, nil), do: false
  defp staged?(p, stage), do: stage.id == p["snapshot"] and stage.seq === p["sequence"]
  defp complete_stage?(stage), do: stage.next == stage.pages and stage.received == stage.bytes

  defp accept(e, intent, tx, s) do
    f = e.freeze

    data =
      Map.merge(identity(e), %{
        click_id: f.click,
        intent: intent,
        send_id: f.send,
        save_id: f.save
      })

    tentative = pin_revision(s, f.send, e, :send) |> pin_revision(f.save, e, :save)

    case event(tentative, e.scope, tx, :accept_send, data) do
      {:ok, out} -> {{:ok, out}, accepted(tentative, data, out)}
      {:error, :ambiguous} -> uncertain(tentative, tx, :accept_send, data, e.scope.session_digest)
      err -> {err, s}
    end
  end

  defp accepted(s, d, out) do
    s = if out[:prerequisite_id] == d.save_id, do: s, else: drop_pin(s, d.save_id)
    s = if out.attempt_id == d.send_id, do: s, else: drop_pin(s, d.send_id)

    update_editor(s, d.handle, fn e ->
      %{
        e
        | freeze: nil,
          accepted: Map.take(d, [:send_id, :save_id, :click_id]),
          read_only: true,
          last: now(s)
      }
    end)
  end

  defp seal_edit(e, tx, s) do
    rev = s.revisions[e.rev]

    with true <- not frozen_link?(s, e.link),
         {:ok, model} <- EditorPages.model(e.stage.data),
         :ok <- codec().validate(s.bases[rev.base].codec, model),
         {:ok, meta} <- EditorPages.describe(model) do
      if rev.meta.digest == meta.digest and rev.model == model do
        unchanged_revision(s, e, tx)
      else
        changed_revision(s, e, rev, tx, model, meta)
      end
    else
      false ->
        {{:error, :conflict}, s}

      {:error, reason} ->
        {{:error, safe_error(reason)}, put_in(s.editors[e.id], %{e | stage: nil})}
    end
  end

  defp unchanged_revision(s, %{status: :save_refused} = e, _tx),
    do: discard_stage(s, e, {:error, :save_refused})

  defp unchanged_revision(s, e, tx) do
    data = Map.put(identity(e), :observed_message_id, e.observed)

    case event(s, e.scope, tx, :check_head, data) do
      {:ok, _} -> commit_ack(s, e)
      err -> discard_stage(s, e, err)
    end
  end

  defp sendable_size(s, rev) do
    with {:ok, n} <- size_of_revision(s, rev), do: valid_output(n)
  end

  defp size_of_revision(_, %{encoded_size: n}), do: {:ok, n}
  defp size_of_revision(_, %{seal: %{byte_length: n}}), do: {:ok, n}

  defp size_of_revision(s, rev) do
    with :ok <- size_workspace(s), do: codec().encoded_size(s.bases[rev.base].codec, rev.model)
  end

  defp changed_revision(s, e, rev, tx, model, meta) do
    with {:ok, reuse} <- reserve_output(s, e),
         :ok <- size_workspace(s),
         {:ok, bytes} <- codec().encoded_size(s.bases[rev.base].codec, model),
         :ok <- valid_output(bytes) do
      key = uuid()

      data =
        Map.merge(identity(e), %{
          revision: e.revision + 1,
          base_revision: e.revision,
          observed_message_id: e.observed,
          encoded_size: bytes,
          attempt_id: uuid(),
          reuse_attempt_id: reuse
        })

      meta = Map.merge(meta, %{leaves: e.stage.data.leaves, small: e.stage.data.small})

      value = %{
        base: rev.base,
        model: model,
        meta: meta,
        seal: nil,
        builder: nil,
        charged: true,
        reserved: @output,
        proof: nil,
        encoded_size: bytes
      }

      next = put_in(s.revisions[key], value)

      case event(next, e.scope, tx, :seal, data) do
        {:ok, out} -> install_revision(next, e, key, out)
        {:error, :ambiguous} -> hold_revision(next, e, key, tx, data)
        err -> discard_stage(s, e, err)
      end
    else
      {:error, {:too_large, n, @output}} when n > @output ->
        discard_stage(s, e, {:ok, %{error: :too_large, actual_size: n, limit: @output}})

      {:error, reason} ->
        discard_stage(s, e, {:error, safe_error(reason)})
    end
  end

  defp size_workspace(s),
    do: if(transient(s) + 4 * @mib <= @scratch, do: :ok, else: {:error, :editor_busy})

  defp valid_output(n) when n in 1..@output, do: :ok
  defp valid_output(n) when is_integer(n) and n > @output, do: {:error, {:too_large, n, @output}}
  defp valid_output(_), do: {:error, :invalid_media}
  defp discard_stage(s, e, error), do: {error, put_in(s.editors[e.id], %{e | stage: nil})}

  defp install_revision(s, e, key, out) do
    e = %{
      e
      | rev: key,
        revision: out.revision,
        cursor: nil,
        presentation: nil,
        status: :ready,
        refused: nil
    }

    s = pin_revision(s, out.attempt_id, e, :save)
    commit_ack(invalidate_peers(s, e), e)
  end

  defp invalidate_peers(s, e),
    do:
      update_editors(s, fn
        %{link: link, id: id, read_only: false, status: :ready} = other
        when link == e.link and id != e.id ->
          %{other | read_only: true, status: :conflict}

        other ->
          other
      end)

  defp commit_ack(s, e) do
    e = %{e | snapshot: e.stage.id, seq: e.stage.seq, stage: nil, last: now(s)}
    respond(s, e, ack(e))
  end

  defp pin_revision(s, id, e, kind) do
    p = %{
      kind: kind,
      link: e.link,
      session: e.scope.session_digest,
      rev: e.rev,
      revision: e.revision,
      handle: e.id,
      epoch: e.epoch,
      monitor: nil,
      dead: false
    }

    put_in(s.pins[id], p)
  end

  defp finish(s, id, result), do: finished(drop_pin(s, id), id, s.pins[id], result)
  defp finished(s, _, nil, _), do: s

  defp finished(s, id, %{kind: :inspect, rev: key, observed: proof} = p, {:ok, committed})
       when not is_nil(key) do
    case s.editors[p.handle] do
      %{epoch: epoch} = e when epoch == p.epoch ->
        if Map.take(committed, Map.keys(proof)) == proof,
          do: observed(s, id, p, e),
          else: put_in(s.editors[e.id], %{e | status: :conflict, read_only: true})

      _ ->
        s
    end
  end

  defp finished(s, id, %{kind: :save, rev: key} = p, {:ok, %{draft_id: d, message_id: m}})
       when is_binary(d) and is_binary(m) do
    s = put_in(s.revisions[key].proof, id)

    update_editor(s, p.handle, fn e ->
      %{e | confirmed: p.revision, previous_observed: e.observed, observed: m}
    end)
  end

  defp finished(s, id, %{kind: :save} = pin, {:error, why}) when why in @retryable do
    update_editor(s, pin.handle, fn e ->
      latest = refused_head(s, e, id, pin)

      if latest && (e.status == :ready or e.status == :awaiting_save_outcome),
        do: %{
          e
          | status: :save_refused,
            read_only: false,
            refused: latest,
            freeze: nil,
            accepted: nil
        },
        else: e
    end)
  end

  # Stopping a dependency is not a new Gmail failure. Preserve the root's
  # definite refusal, ambiguity or conflict regardless of release ordering.
  defp finished(s, id, %{kind: :save, rev: key} = pin, {:error, :prerequisite_failed}) do
    update_editor(s, pin.handle, fn
      %{rev: ^key, status: :ready} = e ->
        %{e | status: :awaiting_save_outcome, refused: id, read_only: true}

      e ->
        e
    end)
  end

  defp finished(s, _, %{kind: :send}, {:error, :prerequisite_failed}), do: s

  defp finished(s, _, %{kind: :send, link: link}, {:ok, _}), do: close_link(s, link, :sent)

  defp finished(s, _, %{kind: :inspect, handle: h}, err),
    do: update_editor(s, h, &%{&1 | status: failure(err), read_only: true})

  defp finished(s, _, %{kind: :send, link: link}, :unknown),
    do: close_link(s, link, :send_unknown)

  defp finished(s, _, %{link: link}, :unknown), do: close_link(s, link, :save_unknown)
  defp finished(s, _, %{link: link}, err), do: close_link(s, link, failure(err))

  defp refused_head(_, %{rev: key}, id, %{rev: key}), do: id
  defp refused_head(_, %{status: :awaiting_save_outcome, refused: child}, _, _), do: child

  defp refused_head(s, e, _, _) do
    Enum.find_value(s.pins, fn
      {id, %{kind: :save, rev: key, handle: handle}} when key == e.rev and handle == e.id -> id
      _ -> nil
    end)
  end

  defp observed(s, id, p, e) do
    read_only = e.read_only or busy_link?(s, e.link)
    proves_head = p.resume and not read_only

    e = %{
      e
      | rev: p.rev,
        status: :ready,
        confirmed: if(proves_head, do: e.revision),
        observed: if(p.resume, do: p.observed.message_id),
        read_only: read_only
    }

    s = put_in(s.editors[e.id], e)

    if proves_head do
      s = put_in(s.revisions[p.rev].proof, id)
      update_editors(s, &compare_observation(&1, e))
    else
      s
    end
  end

  defp compare_observation(%{link: link, status: :ready} = other, %{link: link} = e)
       when other.observed != e.observed,
       do: %{other | read_only: true, status: :conflict}

  defp compare_observation(other, _), do: other

  defp close_link(s, link, status),
    do:
      update_editors(s, fn e ->
        if e.link == link, do: %{e | status: status, read_only: true, freeze: nil}, else: e
      end)

  defp take_revision(s, id, key, pin, rev, base, pid) do
    copy_index = s.bases[base].index + rev.meta.index

    cond do
      rev.seal ->
        transfer_seal(s, id, pin, pid, rev)

      rev.builder ->
        {{:error, :editor_busy}, s}

      usage(s, :index) + copy_index > @index ->
        {{:error, :editor_busy}, s}

      output_available(s, rev) != :ok ->
        {{:error, :editor_busy}, s}

      true ->
        ticket = make_ref()
        pin = Map.merge(pin, %{monitor: Process.monitor(pid), index_work: copy_index})
        s = put_in(s.pins[id], pin) |> transfer(id, pid)

        {{:build, s.bases[base].codec, rev.model, ticket},
         put_in(s.revisions[key], %{rev | builder: {id, ticket}, reserved: @output})}
    end
  end

  defp transfer_seal(s, id, pin, pid, rev) do
    index = max(Map.get(pin, :index_work, 0), rev.seal_index)

    if usage(s, :index) - Map.get(pin, :index_work, 0) + index <= @index do
      s = transfer(s, id, pid)
      {{:ok, rev.seal}, put_in(s.pins[id], Map.put(s.pins[id], :index_work, index))}
    else
      {{:error, :editor_busy}, s}
    end
  end

  defp transfer_available?(%{transfer: {pid, _}}, pid), do: true
  defp transfer_available?(%{transfer: {other, _}}, _), do: not Process.alive?(other)
  defp transfer_available?(_, _), do: true
  defp transfer_cost(%{transfer: _}), do: 0
  defp transfer_cost(_), do: 4 * @mib

  defp transfer(s, id, pid) do
    pin = s.pins[id]

    case pin[:transfer] do
      {^pid, _} ->
        s

      previous ->
        s = if previous, do: free_transfer(s, previous), else: s
        ref = Process.monitor(pid)
        s = put_in(s.scratch[ref], 4 * @mib)
        put_in(s.pins[id], Map.put(pin, :transfer, {pid, ref}))
    end
  end

  defp free_transfer(s, {_pid, ref}) do
    Process.demonitor(ref, [:flush])
    %{s | scratch: Map.delete(s.scratch, ref)}
  end

  defp drop_pin(s, id) do
    case Map.pop(s.pins, id) do
      {nil, _} ->
        s

      {pin, pins} ->
        if pin[:monitor], do: Process.demonitor(pin.monitor, [:flush])
        s = if pin[:transfer], do: free_transfer(s, pin.transfer), else: s
        s = clear_builder(s, pin.rev, id)
        %{s | pins: pins}
    end
  end

  defp clear_builder(s, key, id) do
    case s.revisions[key] do
      %{builder: {^id, _}} -> put_in(s.revisions[key].builder, nil)
      _ -> s
    end
  end

  defp status(e) do
    info = %{
      handle: e.id,
      epoch: e.epoch,
      link_id: e.link,
      revision: e.revision,
      observed_message_id: e.observed,
      sequence: e.seq,
      snapshot: e.snapshot,
      confirmed_revision: e.confirmed,
      status: if(e.status == :ready and e.read_only, do: :read_only, else: e.status)
    }

    if e.status == :too_large, do: Map.merge(info, Map.get(e, :oversize, %{})), else: info
  end

  defp ack(e), do: Map.put(status(e), :status, :acknowledged)
  defp respond(s, e, data), do: {{:ok, data}, put_in(s.editors[e.id], e)}
  defp identity(e), do: %{handle: e.id, epoch: e.epoch, link_id: e.link, revision: e.revision}

  defp acknowledged?(p, e),
    do: p["sequence"] === e.seq and p["snapshot"] == e.snapshot and p["revision"] === e.revision

  defp editable?(e),
    do:
      e.hydrated and e.status in [:ready, :save_refused] and not e.read_only and not is_nil(e.rev) and
        is_nil(e.freeze) and is_nil(e.accepted)

  # Indeterminate local commit is not rollback. The registry keeps at most one
  # unresolved admission per attachment and four globally. Recovery consults
  # only the exact SQL receipt; it never runs the originating command twice.
  defp event(s, _scope, tx, name, attrs) do
    if name in [:open, :seal, :retry_save, :accept_send] and map_size(s.uncertain) >= 4 do
      {:error, :editor_busy}
    else
      result = local(s, fn -> tx.(name, Map.put(attrs, :incarnation, s.incarnation)) end)

      if result == {:error, :unavailable} and
           name in [:open, :seal, :retry_save, :accept_send, :retire],
         do: resolve_event(s, tx, name, attrs),
         else: result
    end
  end

  defp resolve_event(s, tx, event, attrs) do
    payload = %{
      event: event,
      data: Map.put(attrs, :incarnation, s.incarnation),
      incarnation: s.incarnation
    }

    case local(s, fn -> tx.(:resolve_admission, payload) end) do
      {:ok, _} = committed -> committed
      {:error, :not_admitted} = absent -> absent
      _ -> {:error, :ambiguous}
    end
  rescue
    _ -> {:error, :ambiguous}
  catch
    _, _ -> {:error, :ambiguous}
  end

  defp uncertain(s, tx, event, d, session) do
    item = %{tx: tx, event: event, data: d, session: session}
    {{:error, :unavailable}, put_in(s.uncertain[d.handle], item)}
  end

  defp hold_revision(s, e, key, tx, data) do
    proposed = %{e | rev: key, revision: data.revision}
    s = pin_revision(s, data.attempt_id, proposed, :save)
    s = if data.reuse_attempt_id, do: put_in(s.revisions[key].reserved, 0), else: s
    data = Map.merge(data, %{snapshot: e.stage.id, sequence: e.stage.seq})
    s = put_in(s.editors[e.id], %{e | stage: nil})
    uncertain(s, tx, :seal, data, e.scope.session_digest)
  end

  defp reconcile(s),
    do:
      Enum.reduce(s.uncertain, s, fn {_h, item}, st ->
        case resolve_event(st, item.tx, item.event, item.data) do
          {:error, :ambiguous} -> st
          result -> settle(st, item.event, item.data, result)
        end
      end)

  defp settle(s, event, d, result) do
    s = %{s | uncertain: Map.delete(s.uncertain, d.handle)}

    case {event, result} do
      {:accept_send, {:ok, out}} -> accepted(s, d, out)
      {:accept_send, {:error, _}} -> drop_pin(drop_pin(s, d.send_id), d.save_id)
      {:seal, {:ok, out}} -> promote_revision(s, d, out)
      {:retry_save, {:ok, _}} -> update_editor(s, d.handle, &%{&1 | status: :ready, refused: nil})
      {_, {:error, _}} -> drop_pin(s, d.attempt_id)
      {:open, {:ok, _}} -> s
    end
  end

  defp promote_revision(s, d, out) do
    case s.pins[d.attempt_id] do
      nil ->
        s

      pin ->
        s = drop_pin(s, d.attempt_id) |> drop_pin(out.attempt_id)
        s = put_in(s.pins[out.attempt_id], pin)
        s = put_in(s.revisions[pin.rev].reserved, @output)

        update_editor(s, d.handle, fn e ->
          %{
            e
            | rev: pin.rev,
              revision: out.revision,
              status: :ready,
              refused: nil,
              cursor: nil,
              presentation: nil,
              seq: d.sequence,
              snapshot: d.snapshot
          }
        end)
    end
  end

  # A claimed row already establishes the exact immutable revision even while
  # the admission caller is unable to read its acknowledgement.
  defp prove_revision(s, %{
         kind: kind,
         editor_handle_id: h,
         attachment_epoch: epoch,
         incarnation: inc,
         link_id: link,
         revision: rev,
         id: id
       })
       when kind in [:create, :update] and inc == s.incarnation do
    case s.uncertain[h] do
      %{event: :seal, data: %{link_id: ^link, epoch: ^epoch, revision: ^rev} = d} ->
        settle(s, :seal, d, {:ok, %{revision: rev, attempt_id: id}})

      %{
        event: :retry_save,
        data: %{attempt_id: ^id, link_id: ^link, epoch: ^epoch, revision: ^rev} = d
      } ->
        settle(s, :retry_save, d, {:ok, %{revision: rev, attempt_id: id}})

      _ ->
        s
    end
  end

  defp prove_revision(s, _), do: s

  defp local(s, fun) do
    Process.put(__MODULE__, s)

    try do
      fun.()
    after
      Process.delete(__MODULE__)
    end
  end

  defp fetch_value(nil, _), do: {:error, :expired}
  defp fetch_value(map, key), do: {:ok, Map.fetch!(map, key)}
  defp failure({:error, reason}), do: safe_error(reason)
  defp failure(:unknown), do: :unknown
  defp failure(_), do: :unavailable

  defp safe_error({:too_large, actual, limit}) when is_integer(actual) and is_integer(limit),
    do: :too_large

  defp safe_error(:protected_body), do: :protected_body

  defp safe_error(reason)
       when reason in [
              :busy,
              :editor_busy,
              :expired,
              :stale_edit,
              :stale_page,
              :invalid_request,
              :invalid_response,
              :invalid_model,
              :conflict,
              :gone,
              :not_found,
              :identity_review,
              :remove_required,
              :too_large,
              :part_dependency,
              :edit_in_gmail,
              :invalid_address,
              :invalid_envelope,
              :invalid_part,
              :missing_reply_headers,
              :unsafe_link,
              :invalid_protected,
              :invalid_body,
              :read_only,
              :unauthorized,
              :revoked,
              :unavailable,
              :locked
            ],
       do: reason

  defp safe_error(_), do: :unavailable
  defp query(s, :incarnation), do: s.incarnation

  defp query(s, {:label_source, key}),
    do: Enum.find_value(s.lists, :none, fn {id, entry} -> if entry.key == key, do: {:ok, id} end)

  defp query(s, {:attachment_scope, handle, epoch, binding, session_digest}) do
    case s.editors[handle] do
      %{epoch: ^epoch, scope: %{binding: ^binding, session_digest: ^session_digest} = scope} ->
        {:ok, scope}

      _ ->
        {:error, :expired}
    end
  end

  defp query(s, {:live, id}),
    do: (not is_nil(s.pins[id]) and s.pins[id].dead == false) or Map.has_key?(s.names, id)

  defp query(s, {:link_live, id}),
    do:
      Enum.any?(s.editors, fn {_, e} -> e.link == id end) or
        Enum.any?(s.pins, fn {_, p} -> p.link == id end)

  defp frozen_link?(s, id),
    do:
      Enum.any?(s.editors, fn {_, e} -> e.link == id and not is_nil(e.freeze) end) or
        Enum.any?(s.pins, fn {_, p} -> p.link == id and p.kind == :send end)

  defp busy_link?(s, id),
    do:
      frozen_link?(s, id) or Enum.any?(s.pins, fn {_, p} -> p.link == id and p.kind == :save end)

  defp update_editors(s, fun),
    do: %{s | editors: Map.new(s.editors, fn {id, e} -> {id, fun.(e)} end)}

  defp update_editor(s, id, fun) do
    case s.editors[id] do
      nil -> s
      e -> put_in(s.editors[id], fun.(e))
    end
  end

  defp release_leases(old, next) do
    Enum.each(old.editors, fn {handle, _} ->
      if not Map.has_key?(next.editors, handle), do: ViewData.release_editor(handle)
    end)

    Enum.each(old.uncertain, fn
      {handle, %{event: :open}} when not is_map_key(next.uncertain, handle) ->
        ViewData.release_editor(handle)

      _ ->
        :ok
    end)

    next
  end

  defp reap(s) do
    t = now(s)

    editors =
      for {id, e} <- s.editors, e.last + @editor_ttl > t, into: %{} do
        stage = if e.stage && e.stage.until > t, do: e.stage
        freeze = if e.freeze && e.freeze.until > t, do: e.freeze
        {id, %{e | stage: stage, freeze: freeze}}
      end

    gc(%{s | editors: editors, lists: Map.reject(s.lists, fn {_, r} -> r.until <= t end)})
  end

  defp gc(s) do
    keys = Enum.reduce(s.editors, MapSet.new(), fn {_, e}, a -> MapSet.put(a, e.rev) end)
    keys = Enum.reduce(s.pins, keys, fn {_, p}, a -> MapSet.put(a, p.rev) end)
    held = Enum.reduce(s.pins, MapSet.new(), fn {_, p}, set -> MapSet.put(set, p.rev) end)

    held =
      Enum.reduce(s.editors, held, fn {_, e}, set ->
        if e.freeze, do: MapSet.put(set, e.rev), else: set
      end)

    revisions =
      for {k, r} <- s.revisions, MapSet.member?(keys, k), into: %{} do
        {k,
         if(r.seal == nil and r.builder == nil and not MapSet.member?(held, k),
           do: %{r | reserved: 0},
           else: r
         )}
      end

    base_keys = Enum.map(revisions, fn {_, r} -> r.base end)
    %{s | revisions: revisions, bases: Map.take(s.bases, base_keys)}
  end

  defp output_available(s, rev) do
    if rev.reserved > 0 or usage(s, :sealed) + @output <= 2 * @output,
      do: :ok,
      else: {:error, :editor_busy}
  end

  # A reservation for a not-yet-built pending save may move with its durable
  # slot, never with an active save. The receipt CAS must require this same ID.
  defp reserve_output(s, e) do
    case output_available(s, %{reserved: 0}) do
      :ok ->
        {:ok, nil}

      err ->
        rev = s.revisions[e.rev]
        held = Enum.filter(s.pins, fn {_id, p} -> p.rev == e.rev end)

        other =
          Enum.any?(s.editors, fn {_, editor} -> editor.id != e.id and editor.rev == e.rev end)

        case held do
          [{id, %{kind: :save, dead: false}}]
          when not other and is_nil(rev.builder) and is_nil(rev.seal) and rev.reserved == @output ->
            {:ok, id}

          _ ->
            err
        end
    end
  end

  defp label_key(scope),
    do:
      Map.take(scope, [
        :session_digest,
        :account_id,
        :generation,
        :client_epoch,
        :grant_version,
        :membership_id,
        :workspace_id,
        :original_thread_id,
        :mailbox_revision
      ])

  defp valid_label_key?(key),
    do: map_size(key) == 9 and is_integer(key.mailbox_revision) and is_binary(key.session_digest)

  defp valid_labels?(rows) when is_list(rows) and length(rows) <= 1_000 do
    Enum.reduce_while(rows, 0, fn
      %{id: key, name: name}, n
      when is_binary(key) and is_binary(name) and byte_size(key) <= 512 and byte_size(name) <= 225 ->
        size = n + byte_size(key) + byte_size(name) + 128
        if size <= 256 * 1024, do: {:cont, size}, else: {:halt, false}

      _, _ ->
        {:halt, false}
    end) != false
  end

  defp valid_labels?(_), do: false

  defp replace_inventory(lists, key) do
    origin = Map.delete(key, :mailbox_revision)

    {prior, others} =
      Map.split_with(lists, fn {_, v} -> Map.delete(v.key, :mailbox_revision) == origin end)

    cond do
      Enum.any?(prior, fn {_, v} -> v.key.mailbox_revision > key.mailbox_revision end) ->
        {:error, :expired}

      map_size(others) >= 4 ->
        {:error, :busy}

      true ->
        {:ok, others}
    end
  end

  defp recipients_present(model) do
    cond do
      Enum.any?(model["files"], &(&1["blocked"] === true and &1["removed"] !== true)) ->
        {:error, :remove_required}

      Enum.any?(~w(to cc bcc), &(model[&1] != [])) ->
        :ok

      true ->
        {:error, :invalid_address}
    end
  end

  defp opening(%{kind: :inspect, working: false, rev: nil, dead: false}), do: 65_536
  defp opening(_), do: 0

  defp usage(s, :typed) do
    # Base models include every logical byte, including source-backed leaves.
    # Descendant models count only small strings and distinct allocated backing
    # IDs, not content hashes. Two equal but separately copied buffers cost two.
    {small, unique} =
      Enum.reduce(s.revisions, {0, %{}}, fn
        {_, %{charged: true, meta: m}}, {n, seen} ->
          refs =
            Enum.reduce(m.leaves, seen, fn
              {_, {:base, _}}, acc -> acc
              {_, {ref, b}}, acc -> Map.put_new(acc, ref, byte_size(b))
            end)

          {n + m.small, refs}

        _, acc ->
          acc
      end)

    sum(s.bases, & &1.typed) + small + Enum.sum(Map.values(unique)) +
      sum(s.editors, &if(&1.stage, do: &1.stage.reserved, else: 0)) +
      sum(s.pins, &if(&1[:working], do: @per_revision, else: opening(&1)))
  end

  defp usage(s, :index),
    do:
      sum(s.bases, & &1.index) + sum(s.revisions, &revision_index/1) +
        sum(s.editors, &if(&1.stage, do: &1.stage.data.index, else: 0)) +
        sum(s.pins, &Map.get(&1, :index_work, if(&1[:working], do: 4 * @mib, else: opening(&1))))

  defp usage(s, :source),
    do: sum(s.bases, & &1.source) + sum(s.pins, &(Map.get(&1, :source_bytes, 0) + opening(&1)))

  defp usage(s, :sealed), do: sum(s.revisions, & &1.reserved) + sum(s.pins, &opening/1)

  defp transient(s),
    do:
      Enum.sum(Map.values(s.scratch)) + sum(s.pins, &if(&1[:working], do: 4 * @mib, else: 0)) +
        sum(s.lists, fn _ -> 256 * 1024 end)

  defp revision_index(rev),
    do: Map.get(rev, :seal_index, 0) + if(rev.charged, do: rev.meta.index, else: 0)

  defp sum(map, fun), do: Enum.reduce(map, 0, fn {_, val}, n -> n + fun.(val) end)
  defp id?(id), do: is_binary(id) and byte_size(id) in 1..512
  defp now(s), do: s.clock.()
  defp uuid, do: Ash.UUID.generate()
end
