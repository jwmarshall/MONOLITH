defmodule Monolith.TestGoogleWire do
  @moduledoc false
  import ExUnit.Assertions
  alias Monolith.{Google, Mail, TestGoogleGrant, TestMailVault}
  alias Monolith.Google.{DispatchGate, Scopes}
  alias Monolith.Integrations.Google.Transport

  @owner %{role: :local_owner}
  @base "/resumable/upload/gmail/v1/users/me/drafts/send"
  @body "synthetic sealed final media"

  defmodule Client do
    @moduledoc false
    @slot "710dd510-61ed-4e6a-975c-78ce13f5d6e2"
    @service "MONOLITH Google OAuth"
    def get(@slot, @service), do: Monolith.TestMailVault.get(@slot)
    def put(@slot, value, @service), do: Monolith.TestMailVault.put(@slot, value)
    def delete(@slot, @service), do: Monolith.TestMailVault.delete(@slot)
    def seed, do: put(@slot, ~s({"client_id":"fixture","client_secret":"fixture"}), @service)
  end

  def install do
    {:ok, _} = Monolith.TestMail.start()
    install_client()
    env(:gmail_vault, TestMailVault)
    env(:gmail_provider, Monolith.TestGoogle)
    env(:mail_write_provider, Monolith.Integrations.Google.MailWriter)
    env(:gmail_writes_enabled, true)
    reusable_grant()
  end

  def reusable_grant do
    Monolith.TestMail.response(
      {:ok,
       %{
         access_token: "fixture-access",
         expires_in: 3600,
         scopes: Scopes.list(%{write: true, calendar: false})
       }}
    )
  end

  def install_client do
    env(:google_client_keychain, Client)
    Client.seed()
  end

  def env(key, value) do
    old = Application.fetch_env(:monolith, key)
    Application.put_env(:monolith, key, value)

    ExUnit.Callbacks.on_exit(fn ->
      case old do
        {:ok, previous} -> Application.put_env(:monolith, key, previous)
        :error -> Application.delete_env(:monolith, key)
      end
    end)
  end

  def linked(digest) do
    subject = Ash.UUID.generate()
    workspace = Monolith.Workspaces.create_workspace!("Dispatch #{subject}", actor: @owner)

    {:ok, a} =
      TestGoogleGrant.accept(
        workspace.id,
        %{subject: subject, email: "fixture-#{subject}@example.invalid"},
        "fixture-refresh",
        :write
      )

    [member] = Mail.workspace_accounts!(workspace.id, actor: @owner)

    scope = %{
      account_id: a.id,
      client_epoch: a.client_epoch,
      generation: a.generation,
      grant_version: a.grant_version,
      workspace_id: workspace.id,
      membership_id: member.id,
      session_digest: digest,
      original_thread_id: "thread-1"
    }

    {a, scope}
  end

  # Real receipt, grant issuer, media assembler and registered Mint socket. Only
  # the revision GET and upload initiation use canned synthetic provider replies.
  def pending_send(scope, phase, configure \\ &env/2, queue_worker \\ nil)
      when phase in [:before_claim, :before, :during] do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    observer = self()

    configure.(:gmail,
      transport: __MODULE__,
      transport_options: [observer: observer, phase: phase, port: port]
    )

    run = fn ->
      Monolith.TestMailWrite.with_preparing(scope, :send, fn attempt ->
        send(observer, {:claimed_send, self(), attempt.id})

        Google.mailbox(attempt.id, :effect, :send_draft, %{
          thread_id: "thread-1",
          draft_id: "draft-1",
          message_id: "message-1",
          deadline: System.monotonic_time(:millisecond) + 300_000,
          seal: %{
            segments: [@body],
            byte_length: byte_size(@body),
            sha256: :crypto.hash(:sha256, @body)
          }
        })
      end)
    end

    task = run_on_worker(run, queue_worker)
    assert_receive {:claimed_send, worker, attempt_id}, 5_000
    assert worker == (queue_worker || task.pid)
    at_edge = if phase == :before_claim, do: :preparing_upload, else: :terminal_put
    assert_receive {^at_edge, pid}, 5_000

    socket =
      if phase == :during do
        {:ok, accepted} = :gen_tcp.accept(listener, 5_000)
        bytes = read_media(accepted, "")
        assert bytes =~ "PUT #{@base}?upload_id=synthetic HTTP/1.1"
        assert String.ends_with?(bytes, "\r\n\r\n" <> @body)
        # The final slice reaches the peer before Mint's guarded EOF bookkeeping.
        # Wait for that check too: killing a Sandbox client mid-query would tear
        # down the shared test transaction instead of exercising a waiting socket.
        assert_receive {:waiting_for_put_response, ^pid}, 5_000
        accepted
      end

    %{task: task, attempt_id: attempt_id, owner: pid, listener: listener, socket: socket}
  end

  defp run_on_worker(run, nil), do: Task.async(run)

  defp run_on_worker(run, worker) do
    send(worker, {:run_synthetic_media, run})
    nil
  end

  defp read_media(peer, bytes) when byte_size(bytes) < 16_384 do
    if String.ends_with?(bytes, @body) do
      bytes
    else
      {:ok, part} = :gen_tcp.recv(peer, 0, 5_000)
      read_media(peer, bytes <> part)
    end
  end

  def assert_joined(wire) do
    refute Process.alive?(wire.owner)
    send(wire.owner, :permit_put)
    if wire.task, do: assert(:unknown = Task.await(wire.task))

    if wire.socket do
      assert {:error, :closed} = :gen_tcp.recv(wire.socket, 0, 1_000)
      :gen_tcp.close(wire.socket)
    end

    assert {:error, :timeout} = :gen_tcp.accept(wire.listener, 30)
    :gen_tcp.close(wire.listener)
  end

  def writer_request(%{method: "GET"}, _) do
    with :ok <- DispatchGate.check_turn(:write) do
      {:ok,
       %{
         status: 200,
         headers: [],
         body:
           Jason.encode!(%{
             id: "draft-1",
             message: %{id: "message-1", threadId: "thread-1"}
           })
       }}
    end
  end

  def writer_request(%{method: "POST", path: @base <> "?uploadType=resumable"}, opts) do
    if opts[:phase] == :before_claim do
      send(opts[:observer], {:preparing_upload, self()})

      receive do
        :permit_put -> :ok
      end
    end

    with :ok <- DispatchGate.before_mutation() do
      {:ok,
       %{
         status: 200,
         body: "",
         headers: [
           {"location", "https://gmail.googleapis.com" <> @base <> "?upload_id=synthetic"}
         ]
       }}
    end
  end

  def writer_request(%{method: "PUT", path: @base <> "?upload_id=synthetic"} = req, opts) do
    send(opts[:observer], {:terminal_put, self()})

    if opts[:phase] == :before do
      receive do
        :permit_put -> :ok
      end
    end

    turns = :counters.new(1, [])
    # Connect, headers, one turn per media slice, then EOF. The production
    # transport calls the real authority check for each of these turns.
    total = 3 + length(req.body)

    Transport.writer_on_loopback(req, opts[:port], fn ->
      with :ok <- DispatchGate.check_turn(:write), do: checked_turn(turns, total, opts[:observer])
    end)
  end

  defp checked_turn(turns, total, observer) do
    :counters.add(turns, 1, 1)
    if :counters.get(turns, 1) == total, do: send(observer, {:waiting_for_put_response, self()})
    :ok
  end

  # Standalone adapter contract tests exercise private transcript fakes without
  # an account, application database or real socket. Never used by scoped work.
  def bounded(fun, timeout) do
    task = Task.async(fun)

    case Task.yield(task, timeout) do
      {:ok, result} ->
        result

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, :timeout}
    end
  end
end
