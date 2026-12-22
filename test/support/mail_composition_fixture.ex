defmodule Monolith.MailCompositionFixture do
  @moduledoc false

  import Ecto.Query
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Monolith.Integrations.Google.{MailBytes, MailEntity}
  alias Monolith.Mail
  alias Monolith.Mail.{EditorPages, MediaWorker, ViewData}
  alias Monolith.Owner
  alias Monolith.Repo
  alias Monolith.TestGoogleWire

  # Only the HTTP peer is synthetic. In particular the real scanner, writer,
  # final revision GET and registered dispatch owner run in the worker flow.
  defmodule Gmail do
    @moduledoc false

    alias Monolith.Google.DispatchGate
    alias Monolith.Integrations.Google.MailUpload

    @api "/gmail/v1/users/me/"
    @upload "/resumable/upload/gmail/v1/users/me/drafts"
    @draft "stable-draft"
    @thread "thread-1"

    def start(owner, observer) do
      {:ok, pid} =
        Agent.start_link(fn ->
          %{
            owner: owner,
            observer: observer,
            draft: nil,
            revision: 0,
            events: [],
            hold: nil,
            change_at_open: false
          }
        end)

      pid
    end

    def events(pid), do: Agent.get(pid, &Enum.reverse(&1.events))
    def draft(pid), do: Agent.get(pid, & &1.draft)
    def hold_create(pid), do: Agent.update(pid, &%{&1 | hold: :terminal})
    def hold_initiation(pid), do: Agent.update(pid, &%{&1 | hold: :initiation})
    def change_at_open(pid), do: Agent.update(pid, &%{&1 | change_at_open: true})
    def replace(pid), do: Agent.update(pid, &outside/1)
    def replace_with_file(pid), do: Agent.update(pid, &outside(&1, :attached))

    defp outside(s, attachment \\ :none) do
      {id, body} =
        if s.draft.id == "external-version",
          do: {"external-newer", "Newer outside copy."},
          else: {"external-version", "Outside copy."}

      raw =
        "From: #{s.owner}\r\nTo: outside@example.test\r\nSubject: External review\r\n" <>
          "Message-ID: <other@example.test>\r\nIn-Reply-To: <older@example.test>\r\n" <>
          "References: <older@example.test>\r\n" <> external_entity(body, attachment)

      %{s | draft: %{id: id, raw: raw}, change_at_open: false}
    end

    defp external_entity(body, :none),
      do: "Content-Type: text/plain; charset=utf-8\r\n\r\n" <> body

    defp external_entity(body, :attached) do
      "MIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=retained\r\n\r\n" <>
        "--retained\r\n" <>
        external_entity(body, :none) <>
        "\r\n--retained\r\nContent-Type: application/octet-stream\r\n" <>
        "Content-Disposition: attachment; filename=\"review.txt\"\r\n" <>
        "Content-Transfer-Encoding: base64\r\n\r\ncmV0YWluZWQ=\r\n--retained--\r\n"
    end

    def writer_request(%{method: "GET"} = req, opts) do
      with :ok <- DispatchGate.check_turn(:write), do: get(req, opts[:peer])
    end

    def writer_request(req, opts) do
      with :ok <- DispatchGate.before_mutation(), do: upload(req, opts[:peer])
    end

    defp get(%{path: @api <> "settings/sendAs?" <> _}, peer) do
      address = Agent.get(peer, & &1.owner)
      json(%{sendAs: [%{sendAsEmail: address, isPrimary: true, isDefault: true}]})
    end

    defp get(%{path: @api <> "messages/older?format=raw&fields=id,threadId,raw"} = req, peer) do
      owner = Agent.get(peer, & &1.owner)

      raw =
        "From: Alice <alice@example.test>\r\nReply-To: desk@example.test\r\nTo: #{owner}\r\n" <>
          "Subject: Selected message\r\nMessage-ID: <older@example.test>\r\nContent-Type: text/plain\r\n\r\nEarlier."

      streamed(req, %{id: "older", threadId: @thread, raw: Base.url_encode64(raw, padding: false)})
    end

    defp get(%{path: @api <> "drafts/" <> @draft <> "?format=" <> query} = req, peer) do
      %{id: id, raw: bytes} = Agent.get(peer, & &1.draft)
      message = %{id: id, threadId: @thread}

      case query do
        "raw&fields=id,message(id,threadId,raw)" ->
          record(peer, {:observe, id})

          streamed(req, %{
            id: @draft,
            message: Map.put(message, :raw, Base.url_encode64(bytes, padding: false))
          })

        "minimal&fields=id,message(id,threadId)" ->
          record(peer, {:compare, id})
          json(%{id: @draft, message: message})
      end
    end

    defp streamed(%{response: {:raw, scanner}}, doc) do
      with {:ok, next} <- MailUpload.raw_feed(scanner, Jason.encode!(doc)),
           {:ok, result} <- MailUpload.raw_finish(next),
           do: response(result)
    end

    defp upload(%{method: method, path: path, body: body, headers: headers}, peer) do
      [target, query] = String.split(path, "?", parts: 2)

      case query do
        "uploadType=resumable" ->
          op =
            case {method, target, Jason.decode!(body)} do
              {"POST", @upload, %{"message" => %{"threadId" => @thread}}} ->
                :create

              {"PUT", @upload <> "/" <> @draft,
               %{"id" => @draft, "message" => %{"threadId" => @thread}}} ->
                :update

              {"POST", @upload <> "/send",
               %{"id" => @draft, "message" => %{"threadId" => @thread}}} ->
                :send
            end

          initiate(peer, target, op, headers)

        "upload_id=" <> op when method == "PUT" ->
          terminal(peer, op, IO.iodata_to_binary(body))
      end
    end

    defp initiate(peer, target, op, headers) do
      barrier =
        Agent.get_and_update(peer, fn s ->
          next = opened(s, op)
          if s.hold == :initiation, do: {s.observer, %{next | hold: nil}}, else: {nil, next}
        end)

      if barrier do
        {_, size} = List.keyfind(headers, "x-upload-content-length", 0)
        send(barrier, {:initiation, self(), op, String.to_integer(size)})

        receive do
          {:refuse, status} -> {:ok, %{status: status, headers: [], body: ""}}
        after
          10_000 -> raise "synthetic initiation not released"
        end
      else
        response("", [
          {"location", "https://gmail.googleapis.com" <> target <> "?upload_id=#{op}"}
        ])
      end
    end

    defp opened(s, op) do
      s = %{s | events: [{:open, op} | s.events]}
      if s.change_at_open, do: outside(s), else: s
    end

    defp terminal(peer, op, raw) do
      {doc, barrier} =
        Agent.get_and_update(peer, fn s ->
          n = s.revision + 1
          id = "contained-#{n}"

          {doc, draft} =
            case {op, s.draft} do
              {"send", %{}} ->
                {%{id: "sent", threadId: @thread}, nil}

              {"create", nil} ->
                {%{id: @draft, message: %{id: id, threadId: @thread}}, %{id: id, raw: raw}}

              {"update", %{}} ->
                # Gmail's stored representation need not be its uploaded wire image.
                rendition =
                  String.replace(raw, "To: review@example.test", "To:\r\n review@example.test")

                {%{id: @draft, message: %{id: id, threadId: @thread}}, %{id: id, raw: rendition}}
            end

          barrier = if s.hold == :terminal and op == "create", do: s.observer

          {{doc, barrier},
           %{s | draft: draft, revision: n, events: [{:media, op, raw} | s.events]}}
        end)

      if barrier do
        send(barrier, {:create_transmitted, self()})

        receive do
          :return_response -> json(doc)
          :omit_resource -> json(%{})
        after
          10_000 -> raise "synthetic response not released"
        end
      else
        json(doc)
      end
    end

    defp record(pid, event), do: Agent.update(pid, &%{&1 | events: [event | &1.events]})
    defp json(doc), do: response(Jason.encode!(doc))
    defp response(body, headers \\ []), do: {:ok, %{status: 200, headers: headers, body: body}}
  end

  def setup_reader do
    TestGoogleWire.install()
    assert {:ok, _} = Owner.Actions.configure_or_authenticate("synthetic composition password")
    actor = actor()
    {account, scope} = TestGoogleWire.linked(actor.session_digest)
    peer = Gmail.start(account.email, self())
    TestGoogleWire.env(:gmail, transport: Gmail, transport_options: [peer: peer])
    %{account: account, scope: scope, reader: reader(scope, actor), peer: peer}
  end

  def assert_dependency_stopped(_reader, nil), do: :ok

  def assert_dependency_stopped(reader, id) do
    assert %{state: :stopped, reason: :prerequisite_failed} = status(reader, id)
    assert job(id) == nil
  end

  def resumed(c, replace \\ &Gmail.replace/1) do
    {editor, model} = open(c.reader)
    edit(c.reader, editor, authored(model))
    create = recent(c.reader, :create, :queued).attempt_id
    perform(create)
    assert status(c.reader, create).state == :confirmed
    assert %{status: :retired} = command(c.reader, :retire_editor, editor)
    replace.(c.peer)
    other = actor()
    reader = reader(%{c.scope | session_digest: other.session_digest}, other)
    refute reader.binding == c.reader.binding

    assert %{links: [%{kind: :reply, source_message_id: "older", link_id: link}], recent: []} =
             command(reader, :links)

    assert link == editor.link_id
    {new, model} = open(reader, %{"kind" => "resume", "link" => link})
    refute new.handle == editor.handle
    {reader, new, model}
  end

  defp actor do
    digest = Owner.Actions.digest(Ash.UUID.generate())

    Owner.issue_session!(digest, DateTime.add(DateTime.utc_now(), 600),
      actor: %{role: :owner_auth_service}
    )

    on_exit(fn -> Mail.retire_editor_session(digest) end)
    %{role: :local_owner, session_digest: digest}
  end

  defp reader(scope, actor) do
    account = Mail.get_account!(scope.account_id, actor: actor)

    messages =
      for {id, from} <- [{"older", "Alice"}, {"latest", "Other"}],
          do: %{"id" => id, "draft" => false, "from" => from, "starred" => false}

    data = %{"id" => scope.original_thread_id, "messages" => messages}
    ref = ViewData.put(data, self(), Map.put(scope, :mailbox_revision, account.mailbox_revision))
    assert %{binding: binding} = Mail.mailbox_request!(:bind, %{ref: ref}, actor: actor)
    %{actor: actor, binding: binding}
  end

  def command(reader, cmd, editor \\ %{}, params \\ %{}) do
    attachment =
      if editor[:handle], do: %{"handle" => editor.handle, "epoch" => editor.epoch}, else: %{}

    Mail.mailbox_request!(cmd, Map.merge(attachment, Map.put(params, "binding", reader.binding)),
      actor: reader.actor
    )
  end

  def open(reader, params \\ %{"kind" => "reply", "source" => "older"}) do
    assert %{status: :preparing} = editor = command(reader, :open_editor, %{}, params)
    kind = if params["kind"] == "resume", do: :observe_draft, else: :inspect_source
    observation = recent(reader, kind, :queued)
    perform(observation.attempt_id)
    assert %{state: :confirmed} = status(reader, observation.attempt_id)

    assert {%{status: :ready, read_only: false}, _} = ready = presentation(reader, editor)
    ready
  end

  def presentation(reader, editor) do
    assert %{pages: 1} = manifest = command(reader, :editor_presentation, editor)

    assert %{page: 0, cursor: nil, items: items} =
             command(reader, :editor_presentation, editor, %{
               "presentation" => manifest.presentation,
               "cursor" => manifest.cursor
             })

    assert {:ok, staged} = EditorPages.append(EditorPages.empty(), items, 1_048_576, 1_048_576)
    assert {:ok, model} = EditorPages.model(staged)
    {manifest, model}
  end

  def authored(model),
    do: %{
      model
      | "to" => ["review@example.test"],
        "cc" => ["copy@example.test"],
        "bcc" => ["blind@example.test"],
        "body" => body("Autosaved review", "bold")
    }

  def body(text, style),
    do: [
      %{
        "type" => "p",
        "gap" => 0,
        "children" => [
          %{"type" => style, "children" => [%{"type" => "text", "text" => text}]}
        ]
      }
    ]

  def edit(reader, e, model) do
    seq = e.sequence + 1
    {items, [], bytes} = EditorPages.page(EditorPages.start(model))

    assert %{status: :staging, snapshot: snapshot} =
             command(reader, :begin_edit, e, %{
               "observed_message_id" => e.observed_message_id,
               "base_revision" => e.revision,
               "sequence" => seq,
               "pages" => 1,
               "bytes" => bytes
             })

    assert %{status: :staged} =
             command(reader, :edit_page, e, %{
               "snapshot" => snapshot,
               "page" => 0,
               "items" => items
             })

    assert %{status: :acknowledged, sequence: ^seq, snapshot: ^snapshot} =
             ack =
             command(reader, :seal_edit, e, %{"snapshot" => snapshot, "sequence" => seq})

    assert ack.revision == e.revision + 1
    ack
  end

  def prepare(reader, e),
    do:
      command(reader, :prepare_send, e, %{
        "click_id" => Ash.UUID.generate(),
        "sequence" => e.sequence,
        "snapshot" => e.snapshot,
        "revision" => e.revision
      })

  def click(reader, e) do
    assert %{status: :issued, click_id: click, intent: intent} = prepare(reader, e)
    command(reader, :accept_send, e, %{"click_id" => click, "intent" => intent})
  end

  def recent(reader, kind, state) do
    %{recent: recent} = command(reader, :links)
    assert [match] = Enum.filter(recent, &(&1.kind == kind and &1.state == state))
    match
  end

  def status(reader, attempt), do: command(reader, :status, %{}, %{"attempt_id" => attempt})

  def job(attempt) do
    args = %{"attempt_id" => attempt}
    Repo.one(from j in Oban.Job, where: j.args == ^args and j.queue == "gmail_media")
  end

  def perform(attempt) do
    assert %Oban.Job{args: args, worker: worker} = job = job(attempt)
    assert args == %{"attempt_id" => attempt} and worker == Oban.Worker.to_string(MediaWorker)
    # Wait only for the actual persisted due instant, never guess how much
    # time elapsed since the edit or fake a committed receipt/authorization.
    wait = DateTime.diff(job.scheduled_at, DateTime.utc_now(), :microsecond)
    if wait > 0, do: Process.sleep(div(wait + 999, 1000))

    job =
      job
      |> Ecto.Changeset.change(
        state: "executing",
        attempt: job.attempt + 1,
        attempted_at: DateTime.utc_now()
      )
      |> Repo.update!()

    assert :ok = Oban.Testing.perform_job(job, repo: Repo, engine: Oban.Engines.Lite)
    assert :ok = Oban.Engine.complete_job(Oban.config(), job)
    job
  end

  def assert_message(raw, cc, text, tag) do
    [header, _] = :binary.split(raw, "\r\n\r\n")
    assert header =~ "To: review@example.test\r\n"
    assert header =~ "Bcc: blind@example.test\r\n"
    assert header =~ "In-Reply-To: <older@example.test>"

    assert Regex.scan(~r/^Cc: ([^\r\n]+)/m, header, capture: :all_but_first) ==
             Enum.map(cc, &[&1])

    root = MailEntity.parse(MailBytes.new([raw]), :resume)

    alternative =
      case root do
        %{type: "multipart/mixed", children: [only]} -> only
        %{type: "multipart/alternative"} -> root
      end

    assert %{type: "multipart/alternative", children: [plain, html]} = alternative
    assert {plain.type, html.type} == {"text/plain", "text/html"}
    assert IO.iodata_to_binary(MailEntity.decoded(plain)) == text
    assert IO.iodata_to_binary(MailEntity.decoded(html)) == "<p><#{tag}>#{text}</#{tag}></p>"
  end
end
