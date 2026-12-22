# Loaded only inside the disposable `mix test.ui` BEAM. All state and observed
# RFC bytes disappear with this process. There are no HTTP or native adapters.
defmodule Monolith.BrowserMailbox do
  @behaviour Monolith.Mail.WriteProvider
  alias Monolith.Google.DispatchGate
  alias Monolith.Integrations.Google.MailWriter

  @token "synthetic-access:writer"
  @thread "writer-conversation"
  @source "writer-earlier"
  @subject "Synthetic review"
  @owner "unattached@example.test"
  @label "Label_41"
  @draft "draft-stable-ui"
  @protected "<ul><li>A <code>x</code></li></ul>"
  @file_line Base.encode64(:binary.copy("f", 57)) <> "\r\n"

  def start_link do
    Agent.start_link(
      fn ->
        %{
          items: %{},
          applied_labels: MapSet.new(),
          draft: nil,
          sent: nil,
          calls: [],
          observed: []
        }
      end,
      name: __MODULE__
    )
  end

  def get(slot) do
    case Agent.get(__MODULE__, &Map.get(&1.items, slot)) do
      nil -> {:error, :not_found}
      :locked -> {:error, :locked}
      token -> {:ok, token}
    end
  end

  def put(slot, token), do: Agent.update(__MODULE__, &put_in(&1, [:items, slot], token))
  def lock_slot!(slot) when is_binary(slot), do: put(slot, :locked)

  def delete(slot),
    do: Agent.update(__MODULE__, &update_in(&1.items, fn items -> Map.delete(items, slot) end))

  def inbox do
    row = %{
      id: @thread,
      subject: @subject,
      from: "newest@example.test",
      snippet: "Synthetic review",
      date: "Today",
      unread: false,
      importance: "mixed"
    }

    {:ok, %{threads: [row], next_page_token: nil}}
  end

  def thread(@thread) do
    Process.sleep(650)

    messages =
      for {id, from, starred} <- [
            {@source, "alice@example.test", true},
            {"writer-latest", "newest@example.test", false}
          ] do
        %{
          id: id,
          subject: @subject,
          from: from,
          to: @owner,
          date: "Mon, 16 Nov 2026 09:00:00 +0000",
          text: "Fixture message from " <> from,
          attachments: [],
          draft: false,
          important: starred,
          starred: starred
        }
      end

    {:ok, %{id: @thread, messages: messages, importance: "mixed"}}
  end

  def thread(_), do: {:error, :not_found}

  # Only pure codec operations are shared. Neither observe nor effect
  # delegates to Google's transport, including on an unexpected token or target.
  @impl true
  defdelegate prepare(segments, opts), to: MailWriter
  @impl true
  defdelegate validate(base, snapshot), to: MailWriter
  @impl true
  defdelegate encoded_size(base, snapshot), to: MailWriter
  @impl true
  defdelegate seal(base, snapshot), to: MailWriter

  @impl true
  def observe(@token, :labels, _),
    do: {:ok, [%{id: @label, name: "Quarterly Review"}, %{id: "Label_42", name: "Reading"}]}

  def observe(@token, :send_as, _),
    do: {:ok, [%{email: @owner, primary: true, accepted: true, default: true}]}

  def observe(@token, :raw_message, %{message_id: @source, thread_id: @thread} = params) do
    raw =
      "From: Alice <alice@example.test>\r\nReply-To: team@example.test\r\nTo: #{@owner}, bo@example.test\r\nCc: cy@example.test, bo@example.test\r\nSubject: #{@subject}\r\nMessage-ID: <earlier@example.test>\r\nMIME-Version: 1.0\r\nContent-Type: text/plain; charset=UTF-8\r\n\r\nSelected earlier message."

    raw_result(params, %{message_id: @source, thread_id: @thread}, raw)
  end

  def observe(@token, kind, %{draft_id: @draft} = params)
      when kind in [:raw_draft, :draft_revision] do
    case Agent.get(__MODULE__, & &1.draft) do
      nil ->
        {:error, :not_found}

      %{id: id, raw: raw} ->
        result = %{draft_id: @draft, message_id: id, thread_id: @thread}

        if kind == :raw_draft do
          Agent.update(__MODULE__, &%{&1 | observed: [id | &1.observed]})
          raw_result(params, result, raw)
        else
          {:ok, result}
        end
    end
  end

  def observe(_, _, _), do: unexpected()

  defp raw_result(%{reserve: reserve}, ids, raw) do
    with {:ok, pieces} <- chunks(raw, reserve, []) do
      {:ok, Map.put(ids, :segments, Enum.reverse(pieces))}
    end
  end

  defp chunks(<<>>, _, acc), do: {:ok, acc}

  defp chunks(raw, reserve, acc) do
    size = min(byte_size(raw), 65_536)

    with :ok <- reserve.(size) do
      <<part::binary-size(^size), rest::binary>> = raw
      # A sub-binary pointing back to the whole synthetic RFC would repeatedly
      # charge that whole backing. Model actual bounded network receive buffers.
      chunks(rest, reserve, [:binary.copy(part) | acc])
    end
  end

  @impl true
  def effect(@token, :apply_label, %{thread_id: @thread, label_id: @label, desired: desired})
      when is_boolean(desired) do
    with :ok <- DispatchGate.before_mutation() do
      Agent.update(__MODULE__, &apply_review_label(&1, desired))

      {:ok, %{}}
    end
  end

  def effect(@token, kind, %{thread_id: @thread, seal: seal} = params)
      when kind in [:create_draft, :update_draft, :send_draft] do
    raw = IO.iodata_to_binary(seal.segments)

    with true <- byte_size(raw) == seal.byte_length and :crypto.hash(:sha256, raw) == seal.sha256,
         :ok <- DispatchGate.before_mutation() do
      if kind == :update_draft and params[:message_id] == "contained-external" do
        # Hold the older save in this synthetic provider, not in the editor.
        assert_headers!(raw, ["outside@example.test"], ["last@example.test"], [
          "private-review@example.test"
        ])

        root = Application.fetch_env!(:monolith, :browser_autosave_barrier)
        File.touch!(Path.join(root, "older-save-pending"))

        await_release!(
          Path.join(root, "release-older-save"),
          System.monotonic_time(:millisecond) + 20_000
        )
      end

      Agent.get_and_update(__MODULE__, &receive_draft(&1, kind, params, raw))
    else
      false -> unexpected()
      {:error, _} = denied -> denied
    end
  end

  def effect(_, _, _), do: unexpected()

  defp apply_review_label(state, desired) do
    labels =
      if desired,
        do: MapSet.put(state.applied_labels, @label),
        else: MapSet.delete(state.applied_labels, @label)

    %{state | applied_labels: labels, calls: [:apply_label | state.calls]}
  end

  defp await_release!(path, deadline) do
    cond do
      File.exists?(path) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        raise "Older synthetic autosave was never released"

      true ->
        Process.sleep(25)
        await_release!(path, deadline)
    end
  end

  defp receive_draft(%{draft: nil, sent: nil} = state, :create_draft, _, raw) do
    id = "contained-ui-1"
    result = %{draft_id: @draft, message_id: id, thread_id: @thread}
    {{:ok, result}, %{state | calls: [:create_draft | state.calls], draft: %{id: id, raw: raw}}}
  end

  defp receive_draft(
         %{draft: %{id: id}} = state,
         :update_draft,
         %{draft_id: @draft, message_id: id},
         raw
       ) do
    next = Ecto.UUID.generate()
    result = %{draft_id: @draft, message_id: next, thread_id: @thread}
    {{:ok, result}, %{state | calls: [:update_draft | state.calls], draft: %{id: next, raw: raw}}}
  end

  defp receive_draft(
         %{draft: %{id: id, raw: raw}, sent: nil} = state,
         :send_draft,
         %{draft_id: @draft, message_id: id},
         raw
       ) do
    {{:ok, %{message_id: "sent-ui", thread_id: @thread}},
     %{state | sent: raw, draft: nil, calls: [:send_draft | state.calls]}}
  end

  defp receive_draft(state, _, _, _),
    do: {{:error, :invalid_request}, %{state | calls: [:unexpected | state.calls]}}

  defp unexpected do
    Agent.update(__MODULE__, &%{&1 | calls: [:unexpected | &1.calls]})
    {:error, :forbidden}
  end

  # This is the other client of the synthetic mailbox. Run BETWEEN two owned
  # browser processes, not on a read, so observing an editor can never mutate it.
  def edit_in_synthetic_gmail! do
    state = Agent.get(__MODULE__, & &1)

    unless Enum.reverse(state.calls) == [:apply_label, :create_draft] and
             MapSet.member?(state.applied_labels, @label) and state.sent == nil,
           do: raise("Expected one independent filing and one first save without a send")

    assert_headers!(
      state.draft.raw,
      ["team@example.test", "bo@example.test"],
      ["cy@example.test"],
      []
    )

    unless Regex.match?(~r/^In-Reply-To: <earlier@example.test>\r?$/im, state.draft.raw),
      do: raise("First save must reply to the selected earlier message")

    unless text_body!(state.draft.raw, "plain") == "Browser first revision",
      do: raise("The first save did not contain the authored paragraph")

    raw =
      IO.iodata_to_binary([
        "From: #{@owner}\r\nTo: outside@example.test\r\nCc: last@example.test\r\nBcc: private-review@example.test\r\nSubject: #{@subject}\r\nMessage-ID: <outside@example.test>\r\nIn-Reply-To: <earlier@example.test>\r\nReferences: <earlier@example.test>\r\nMIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=browser-mix\r\n\r\n",
        "--browser-mix\r\nContent-Type: multipart/alternative; boundary=browser-alt\r\n\r\n",
        "--browser-alt\r\nContent-Type: text/plain; charset=UTF-8\r\n\r\nIntro\r\n\r\n- A x\r\n\r\nEnd\r\n",
        "--browser-alt\r\nContent-Type: text/html; charset=UTF-8\r\n\r\n<p>Intro</p>",
        @protected,
        "<p>End</p>\r\n--browser-alt--\r\n",
        "--browser-mix\r\nContent-Type: text/plain; name=large.txt\r\nContent-Disposition: attachment; filename=\"large.txt\"\r\nContent-Transfer-Encoding: base64\r\n\r\n",
        :binary.copy(@file_line, 19_000),
        "\r\n--browser-mix--\r\n"
      ])

    Agent.update(__MODULE__, &%{&1 | draft: %{id: "contained-external", raw: raw}})
  end

  def assert_delivery! do
    %{sent: raw, calls: calls, observed: observed} = Agent.get(__MODULE__, & &1)

    unless "contained-external" in observed and is_binary(raw) and
             confirmed_sequence?(Enum.reverse(calls)),
           do: raise("Unexpected mailbox effects or Send without its exact confirmed final save")

    assert_headers!(raw, ["outside@example.test"], [], ["private-review@example.test"])

    unless byte_size(raw) > 1_048_576 and String.contains?(raw, :binary.copy(@file_line, 19_000)),
      do: raise("The retained attachment changed or was lost")

    unless text_body!(raw, "html") == "<p>Intro</p>" <> @protected <> "<p><em>Reviewed</em></p>" and
             text_body!(raw, "plain") == "Intro\r\n\r\n- A x\r\n\r\nReviewed",
           do:
             raise(
               "Editing beside a protected region did not preserve the region and authored emphasis"
             )
  end

  # One independent label, one first create, the older and final saves, then
  # exactly one Send. Additional ordinary saves are legal only before that Send.
  defp confirmed_sequence?([:apply_label, :create_draft, :update_draft, :update_draft | tail]),
    do: Enum.drop_while(tail, &(&1 == :update_draft)) == [:send_draft]

  defp confirmed_sequence?(_other), do: false

  defp assert_headers!(raw, to, cc, bcc) do
    [headers, _] = :binary.split(raw, "\r\n\r\n")
    headers = Regex.replace(~r/\r\n[ \t]+/, headers, " ")

    for {key, expected} <- [{"to", to}, {"cc", cc}, {"bcc", bcc}, {"from", [@owner]}] do
      values =
        for line <- String.split(headers, "\r\n"),
            [field, values] <- [String.split(line, ":", parts: 2)],
            String.downcase(field) == key,
            do: values

      actual =
        Enum.flat_map(values, &String.split(&1, ",", trim: true)) |> Enum.map(&String.trim/1)

      unless actual == expected,
        do: raise("Synthetic #{key} envelope differs from the reviewed envelope")
    end
  end

  # The retained attachment is also text/plain; the first alternative is the
  # editable body. Bound headers and stop at the next MIME boundary.
  defp text_body!(raw, subtype) do
    pattern =
      Regex.compile!(
        "^Content-Type: text/#{subtype}([^\\r\\n]*(?:\\r\\n[^\\r\\n]+)*)\\r\\n\\r\\n(.*?)\\r\\n--",
        "ims"
      )

    [_, headers, body] = Regex.run(pattern, raw)

    if Regex.match?(~r/Content-Transfer-Encoding:\s*base64/i, headers),
      do: Base.decode64!(body, ignore: :whitespace),
      else: body
  end
end
