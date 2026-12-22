defmodule Monolith.Mail.Writes do
  @moduledoc false
  use Ash.Resource.Actions.Implementation
  require Ash.Query
  alias Monolith.{Google, Mail, Owner}
  alias Monolith.Mail.{DraftBuffer, DraftLink, ViewData, WriteAttempt, WriteExecution}
  alias Monolith.Mail.WriteStore, as: S
  alias Monolith.Security.Vault

  @editor [
    :open_editor,
    :editor_status,
    :editor_presentation,
    :begin_edit,
    :edit_page,
    :seal_edit,
    :retry_save,
    :prepare_send,
    :accept_send,
    :retire_editor
  ]
  @filing [:labels, :create_apply, :apply_label, :important, :spam, :trash, :star]
  @owner %{role: :local_owner}
  @reader_stamp [
    :account_id,
    :generation,
    :client_epoch,
    :grant_version,
    :workspace_id,
    :membership_id,
    :original_thread_id
  ]

  @impl true
  def run(%{action: %{name: :mailbox_request}, arguments: %{command: cmd, params: p}}, _, %{
        actor: actor
      }) do
    result = Vault.with_access(fn -> request(cmd, p, actor) end)

    case result do
      {:ok, map} when is_map(map) -> {:ok, map}
      {:error, why} when is_atom(why) -> {:ok, %{error: why}}
      _ -> {:ok, %{error: :unavailable}}
    end
  rescue
    _ -> {:ok, %{error: :unavailable}}
  catch
    _, _ -> {:ok, %{error: :unavailable}}
  end

  def run(
        %{action: %{name: :perform_write}, arguments: %{attempt_id: id, lane: lane, job_id: job}},
        _,
        %{actor: %{role: :mail_writer}}
      ) do
    {:ok, Vault.with_access(fn -> WriteExecution.perform(id, lane, job) end) == :ok}
  end

  def request(:bind, p, %{role: :local_owner, session_digest: digest}) do
    with true <- enabled?(),
         {:ok, %{digest: ^digest}} <- verify(digest),
         {:ok, %{binding: key} = reply} <- ViewData.bind(p[:ref] || p["ref"], digest),
         {:ok, scope} <- request_scope(:open_editor, p, key, digest) do
      {:ok, Map.put(reply, :authority, Map.take(scope, @reader_stamp))}
    else
      {:error, :reader_expired} -> {:error, :reader_expired}
      _ -> {:error, :revoked}
    end
  end

  # A mounted view keeps this content-free stamp only to classify lost reader
  # observations. It does not recover any binding, editor, receipt, or command.
  def request(:reader_authority, stamp, %{role: :local_owner, session_digest: digest})
      when is_map(stamp) do
    valid = Enum.all?(@reader_stamp, &Map.has_key?(stamp, &1))
    {:ok, %{authorized: valid and authorized?(Map.put(stamp, :session_digest, digest))}}
  end

  def request(cmd, p, %{role: :local_owner, session_digest: digest}) when is_map(p) do
    binding = p["binding"] || p[:binding]

    with {:ok, scope} <- request_scope(cmd, p, binding, digest) do
      perform(cmd, p, scope)
    end
  end

  def request(_, _, _), do: {:error, :revoked}

  defp perform(:retire_editor, p, %{attachment_only: true} = scope) do
    ViewData.with_retirement(scope.binding, scope.session_digest, arg(p, :handle), fn ->
      result = command(:retire_editor, p, scope)

      with {:ok, lease} <-
             ViewData.resolve(
               scope.binding,
               scope.session_digest,
               {:editor, {:retiring, scope.lease_handle}}
             ),
           true <- same_origin?(scope, lease) and authorized?(scope),
           do: project_editor(result, scope),
           else: (_ -> {:error, :revoked})
    end)
  end

  defp perform(cmd, p, scope) do
    result = command(cmd, p, scope)
    # No admission is undone on loss of publication authority.
    view =
      if cmd in [:status, :links] or (cmd in @editor and cmd != :open_editor),
        do: cmd,
        else: :reader_publication

    with {:ok, final} <- request_scope(view, p, scope.binding, scope.session_digest),
         true <- authorized?(scope),
         do: publish(cmd, result, scope, final),
         else: (_ -> refusal(cmd, p, scope.binding, scope.session_digest))
  end

  defp publish(:status, {:ok, %{labels: _}} = result, scope, final) do
    if scope.mailbox_revision == final.mailbox_revision and current_reader?(scope),
      do: result,
      else: {:ok, %{state: :expired}}
  end

  defp publish(:editor_status, result, _, %{attachment_only: true} = scope),
    do: project_editor(result, scope)

  defp publish(_, result, _, _), do: result

  defp project_editor({:ok, info}, scope) do
    safe = Map.drop(info, [:pending_attempt_id, :disposition, :message_id, :read_only])
    pending = info[:pending_attempt_id]

    if pending && owns_receipt?(scope, pending),
      do: {:ok, Map.put(safe, :pending_attempt_id, pending)},
      else: {:ok, safe}
  end

  defp project_editor(result, _), do: result

  defp request_scope(cmd, p, binding, digest) do
    with true <- enabled?(),
         {:ok, target} <- resolve_target(cmd, p, binding, digest),
         {:ok, account} <- Mail.get_account(target.account_id, actor: @owner),
         scope =
           account
           |> Map.take([:grant_version, :client_epoch])
           |> Map.merge(target)
           |> Map.merge(%{binding: binding, session_digest: digest}),
         true <- authorized?(scope) do
      {:ok, scope}
    else
      _ -> refusal(cmd, p, binding, digest)
    end
  end

  defp resolve_target(cmd, p, binding, digest)
       when cmd == :status or (cmd in @editor and cmd != :open_editor) do
    case resolve(cmd, binding, digest) do
      {:ok, _} = current -> current
      _ -> leased_target(cmd, p, binding, digest)
    end
  end

  defp resolve_target(cmd, _, binding, digest), do: resolve(cmd, binding, digest)

  defp leased_target(:status, p, binding, digest) do
    with {:ok, scope} <- attached_target(p, binding, digest),
         true <- owns_receipt?(scope, arg(p, :attempt_id)),
         do: {:ok, scope},
         else: (_ -> {:error, :revoked})
  end

  defp leased_target(_, p, binding, digest), do: attached_target(p, binding, digest)

  defp owns_receipt?(scope, id) do
    with {:ok, _} <- Ecto.UUID.cast(id),
         %WriteAttempt{lane: :gmail_media} = row <- S.get(WriteAttempt, id) do
      row.editor_handle_id == scope.lease_handle and row.attachment_epoch == scope.lease_epoch and
        row.incarnation == DraftBuffer.incarnation() and S.matches?(row, scope)
    else
      _ -> false
    end
  end

  defp same_origin?(original, lease) do
    keys = [
      :account_id,
      :generation,
      :workspace_id,
      :membership_id,
      :original_thread_id,
      :session_digest
    ]

    Map.take(original, keys) == Map.take(lease, keys)
  end

  defp attached_target(p, binding, digest) do
    with {:ok, lease} <- ViewData.resolve(binding, digest, {:editor, arg(p, :handle)}),
         {:ok, original} <-
           DraftBuffer.attachment_scope(arg(p, :handle), arg(p, :epoch), binding, digest),
         true <- same_origin?(original, lease) and authorized?(original) do
      {:ok,
       Map.merge(original, %{
         attachment_only: true,
         lease_handle: arg(p, :handle),
         lease_epoch: arg(p, :epoch)
       })}
    else
      _ -> {:error, :revoked}
    end
  end

  # Reader navigation/expiry is distinguishable only to the exact still-authorized
  # editor. This never authorizes a read, an edit, or a Send on that old binding.
  defp refusal(:open_editor, _, binding, digest), do: expired_reader(binding, digest)

  defp refusal(cmd, p, binding, digest) when cmd in @editor or cmd == :status do
    with {:error, _} <- resolve(:status, binding, digest),
         {:ok, lease} <- ViewData.resolve(binding, digest, :editor),
         {:ok, scope} <- original_scope(cmd, p, binding, digest),
         true <- same_origin?(scope, lease) and authorized?(scope) do
      {:error, :reader_expired}
    else
      _ -> {:error, :revoked}
    end
  end

  defp refusal(:links, _, binding, digest), do: expired_reader(binding, digest)
  defp refusal(_, _, _, _), do: {:error, :revoked}

  defp original_scope(cmd, p, binding, digest) do
    case DraftBuffer.attachment_scope(arg(p, :handle), arg(p, :epoch), binding, digest) do
      {:ok, _} = scope -> scope
      _ when cmd == :status -> receipt_scope(p, digest)
      _ -> {:error, :revoked}
    end
  end

  # A retired editor may know a receipt correlation, but it must not learn the
  # receipt's state without its reader. It can distinguish loss of origin from
  # actual owner/session/grant revocation using the exact old tuple.
  defp receipt_scope(p, digest) do
    with {:ok, id} <- Ecto.UUID.cast(arg(p, :attempt_id)),
         %{session_digest: ^digest, attachment_epoch: epoch, editor_handle_id: handle} = row <-
           S.get(WriteAttempt, id),
         true <- is_binary(handle) and handle == arg(p, :handle) and epoch == arg(p, :epoch) do
      {:ok, S.scope(row)}
    else
      _ -> {:error, :revoked}
    end
  end

  defp lease_scope(binding, digest) do
    target =
      case ViewData.resolve(binding, digest, :observe) do
        {:ok, _} = observed -> observed
        _ -> ViewData.resolve(binding, digest, :editor)
      end

    with {:ok, target} <- target,
         {:ok, account} <- Mail.get_account(target.account_id, actor: @owner) do
      {:ok, Map.merge(target, Map.take(account, [:grant_version, :client_epoch]))}
    end
  end

  defp expired_reader(binding, digest) do
    with {:error, _} <- ViewData.resolve(binding, digest),
         {:ok, scope} <- lease_scope(binding, digest),
         true <- authorized?(scope),
         do: {:error, :reader_expired},
         else: (_ -> {:error, :revoked})
  end

  defp arg(p, key), do: Map.get(p, Atom.to_string(key), Map.get(p, key))

  defp resolve(cmd, binding, digest)
       when cmd in [:links, :status, :reader_publication] or
              (cmd in @editor and cmd != :open_editor),
       do: ViewData.resolve(binding, digest, :observe)

  defp resolve(_, binding, digest), do: ViewData.resolve(binding, digest)
  defp enabled?, do: Application.get_env(:monolith, :gmail_writes_enabled, false) === true
  defp verify(digest), do: Owner.verify_digest(digest, actor: %{role: :owner_auth_service})

  def authorized?(scope),
    do:
      enabled?() and is_binary(scope.session_digest) and
        Google.authorized?(S.scope(scope), :write)

  defdelegate dispatch_scope(id, mode, cmd), to: WriteExecution

  defp command(cmd, p, scope) when cmd in @editor do
    DraftBuffer.request(cmd, p, scope, &editor_tx(&1, scope, &2))
  end

  defp command(:labels, p, scope) do
    with {:ok, id} <- DraftBuffer.label_source(scope),
         %{kind: :labels, state: :confirmed} = row <- S.get(WriteAttempt, id),
         true <-
           S.matches?(row, scope) and row.mailbox_revision == scope.mailbox_revision and
             inventory_current?(row) and S.visible?(row) do
      {:ok, S.public(row)}
    else
      _ -> file(:labels, p, scope)
    end
  end

  defp command(cmd, p, scope) when cmd in @filing, do: file(cmd, p, scope)
  defp command(:links, p, scope), do: {:ok, links(scope, p)}
  defp command(:status, p, scope), do: status(scope, p["attempt_id"] || p[:attempt_id])
  defp command(_, _, _), do: {:error, :invalid_request}

  defp editor_tx(:resolve_admission, scope, data) do
    # Internal ownership reconciliation can outlive reader authority. This read
    # never admits work or exposes content; the outer request rechecks publication.
    result = S.transaction(fn -> editor_event(:resolve_admission, scope, data) end)

    if data.event == :open and result == {:error, :not_admitted},
      do: ViewData.release_editor(data.data.handle)

    result
  end

  defp editor_tx(:open, scope, data) do
    S.transaction(fn ->
      S.check(authorized?(scope) and current_reader?(scope), :revoked)
      out = S.open(scope, data)

      S.check(
        ViewData.retain_editor(scope.binding, scope.session_digest, data.handle) == :ok,
        :revoked
      )

      out
    end)
  end

  defp editor_tx(event, scope, data) do
    S.transaction(fn ->
      S.check(authorized?(scope) and editor_origin?(event, scope, data.handle), :revoked)
      editor_event(event, scope, data)
    end)
  end

  # A command can wait behind another editor in the holder. Revalidate its
  # binding at admission, not just at ingress and response publication.
  defp editor_origin?(event, scope, handle) do
    case ViewData.resolve(scope.binding, scope.session_digest, {:editor, handle}) do
      {:ok, origin} ->
        same_origin?(scope, origin)

      _ when event == :retire ->
        match?({:ok, _}, ViewData.resolve(scope.binding, scope.session_digest, :observe))

      _ ->
        false
    end
  end

  def inventory_current?(%{mailbox_revision: rev} = row) when is_integer(rev) do
    authorized?(row) and
      match?({:ok, %{mailbox_revision: ^rev}}, Mail.get_account(row.account_id, actor: @owner))
  end

  def inventory_current?(_), do: false

  defp editor_event(:retry_save, s, d), do: S.retry_save(s, d)
  defp editor_event(:check_head, s, d), do: S.check_head(s, d)
  defp editor_event(:seal, s, d), do: S.edit(s, d)
  defp editor_event(:prepare_send, s, d), do: S.issue(s, d)
  defp editor_event(:accept_send, s, d), do: S.consume(s, d)
  defp editor_event(:retire, s, d), do: S.retire(s, d)
  defp editor_event(:status, s, d), do: S.click_status(s, d)

  defp editor_event(:resolve_admission, s, %{event: event, data: data}),
    do: S.resolve_admission(event, s, data)

  defp file(cmd, p, scope) do
    id = S.new_id()
    inc = DraftBuffer.incarnation()
    label_verified = cmd != :apply_label or label_target?(p, scope)
    fun = fn -> file_tx(cmd, p, scope, id, inc, label_verified) end

    if cmd == :create_apply,
      do: hold_name(arg(p, :name), id, fun, scope.session_digest),
      else: fun.()
  end

  defp file_tx(cmd, p, scope, id, inc, label_verified) do
    S.transaction(fn ->
      S.check(authorized?(scope) and current_reader?(scope), :revoked)
      S.check(label_verified, :invalid_request)

      S.capacity(
        if(cmd == :labels, do: :labels, else: :gmail),
        scope.account_id,
        if(cmd == :create_apply, do: 2, else: 1)
      )

      attrs = %{id: id, lane: :gmail, kind: cmd, state: :queued, incarnation: inc}
      admit_file(cmd, p, scope, attrs)
    end)
  end

  defp admit_file(:create_apply, _, scope, attrs) do
    parent = S.admit(scope, %{attrs | kind: :create_label}) |> S.enqueue()

    S.admit(
      scope,
      Map.merge(attrs, %{
        id: S.new_id(),
        kind: :apply_label,
        state: :blocked,
        prerequisite_id: parent.id,
        desired: true
      })
    )
    |> S.public()
  end

  defp admit_file(:labels, _, scope, attrs),
    do:
      S.admit(scope, Map.put(attrs, :mailbox_revision, scope.mailbox_revision))
      |> S.enqueue()
      |> S.public()

  defp admit_file(cmd, p, scope, attrs),
    do: S.admit(scope, Map.merge(attrs, target(cmd, p, scope))) |> S.enqueue() |> S.public()

  defp hold_name(name, id, fun, digest) when is_binary(name) and byte_size(name) in 1..225 do
    if String.valid?(name) and String.trim(name) != "" and
         not Regex.match?(~r/[\x00-\x1F\x7F]/, name),
       do: DraftBuffer.hold_label(id, name, fun, digest),
       else: {:error, :invalid_request}
  end

  defp hold_name(_, _, _, _), do: {:error, :invalid_request}

  defp current_reader?(scope) do
    case ViewData.resolve(scope.binding, scope.session_digest) do
      {:ok, current} ->
        Enum.all?(
          [
            :generation,
            :account_id,
            :workspace_id,
            :membership_id,
            :original_thread_id,
            :mailbox_revision
          ],
          &(Map.get(current, &1) == Map.get(scope, &1))
        )

      _ ->
        false
    end
  end

  defp label_target?(p, scope) do
    source = arg(p, :label_source)
    label = arg(p, :label_id)

    with {:ok, _} <- Ecto.UUID.cast(source),
         %WriteAttempt{} = row <- S.get(WriteAttempt, source),
         true <- S.matches?(row, scope) and S.visible?(row) do
      (row.kind != :labels or row.mailbox_revision == scope.mailbox_revision) and
        selected_label?(row, label)
    else
      _ -> false
    end
  end

  defp selected_label?(%{kind: :labels, state: :confirmed} = row, label) do
    case current_labels(row) do
      {:ok, rows} -> Enum.any?(rows, &(&1.id == label))
      _ -> false
    end
  end

  defp selected_label?(%{kind: :create_label, state: :confirmed, label_id: label}, label),
    do: is_binary(label)

  defp selected_label?(%{kind: :apply_label, state: phase, label_id: label}, label)
       when phase in [:stopped, :rejected, :unknown], do: is_binary(label)

  defp selected_label?(_, _), do: false

  defp target(cmd, _, _) when cmd in [:labels, :trash], do: %{}

  defp target(cmd, p, s) do
    desired = arg(p, :desired)
    S.check(is_boolean(desired), :invalid_request)
    Map.put(filing_target(cmd, p, s), :desired, desired)
  end

  defp filing_target(:star, p, s) do
    id = arg(p, :message_id)

    S.check(
      Enum.any?(s.messages, &(&1.id == id and &1.eligible? and is_boolean(&1.starred))),
      :invalid_request
    )

    %{source_message_id: id}
  end

  defp filing_target(:important, _, s) do
    S.check(s.importance in [:all, :mixed, :none], :invalid_request)
    %{}
  end

  defp filing_target(:spam, _, _), do: %{}

  defp filing_target(:apply_label, p, _) do
    id = arg(p, :label_id)

    S.check(
      is_binary(id) and byte_size(id) <= 128 and Regex.match?(~r/\A[a-zA-Z0-9_-]+\z/, id),
      :invalid_request
    )

    %{label_id: id}
  end

  defp status(scope, id) do
    with {:ok, _} <- Ecto.UUID.cast(id),
         row when not is_nil(row) <- S.get(WriteAttempt, id),
         true <- S.matches?(row, scope) and S.visible?(row) do
      {:ok, Map.merge(S.public(row), status_details(row))}
    else
      _ -> {:ok, %{state: :expired}}
    end
  end

  defp status_details(%{kind: :labels, state: :confirmed} = row) do
    case current_labels(row) do
      {:ok, labels} -> %{labels: labels}
      _ -> %{state: :expired}
    end
  end

  defp status_details(%{kind: :apply_label, label_id: id}) when is_binary(id), do: %{label_id: id}
  defp status_details(_), do: %{}

  defp current_labels(row) do
    if inventory_current?(row), do: DraftBuffer.labels(row.id), else: {:error, :expired}
  end

  defp links(s, p) do
    id = arg(p, :link_id)
    cursor = arg(p, :after)

    q =
      DraftLink
      |> Ash.Query.filter(
        account_id == ^s.account_id and original_thread_id == ^s.original_thread_id and
          disposition in [:linked, :save_unknown, :create_unknown, :send_unknown]
      )

    rows =
      q |> link_filter(id, cursor) |> Ash.Query.sort(id: :asc) |> Ash.Query.limit(21) |> S.read()

    presented =
      for l <- Enum.take(rows, 20),
          do: %{
            link_id: l.id,
            kind: l.kind,
            source_message_id: l.source_message_id,
            disposition: l.disposition
          }

    %{links: presented, recent: recent(s), more?: length(rows) > 20}
  end

  defp link_filter(q, nil, nil), do: q
  defp link_filter(q, nil, cursor), do: Ash.Query.filter(q, id > ^cursor)
  defp link_filter(q, id, _), do: Ash.Query.filter(q, id == ^id)

  defp recent(s) do
    cutoff = DateTime.add(S.now(), -86_400)

    WriteAttempt
    |> Ash.Query.filter(
      account_id == ^s.account_id and original_thread_id == ^s.original_thread_id and
        generation == ^s.generation and session_digest == ^s.session_digest and
        grant_version == ^s.grant_version and client_epoch == ^s.client_epoch and
        (is_nil(terminal_at) or terminal_at > ^cutoff)
    )
    |> origin(s)
    |> Ash.Query.sort(created_at: :desc, id: :desc)
    |> Ash.Query.limit(20)
    |> S.read()
    |> Enum.map(&S.public/1)
  end

  defp origin(q, %{workspace_id: nil, membership_id: nil}),
    do: Ash.Query.filter(q, is_nil(workspace_id) and is_nil(membership_id))

  defp origin(q, s),
    do: Ash.Query.filter(q, workspace_id == ^s.workspace_id and membership_id == ^s.membership_id)
end
