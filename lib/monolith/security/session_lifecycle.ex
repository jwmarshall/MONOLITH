defmodule Monolith.Security.SessionLifecycle do
  @moduledoc false

  # Owner supplies only its non-bearer reference. Never acquire a Vault lease
  # here: global shutdown invokes this coordinator while holding Vault closed.
  alias Monolith.Google.DispatchGate
  alias Monolith.Mail

  def open?(digest), do: DispatchGate.session_open?(digest)

  def revoke(digest, delete) do
    DispatchGate.barrier({:session, digest}, fn ->
      with :ok <- Mail.retire_editor_session(digest), do: delete.()
    end)
  end
end
