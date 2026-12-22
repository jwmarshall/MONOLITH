defmodule Monolith.Google do
  @moduledoc "Shared local Google Desktop OAuth client settings, independent of account consent."
  use Ash.Domain

  defdelegate read(account, request, actor), to: Monolith.Google.Dispatch
  defdelegate mailbox(id, mode, command, params), to: Monolith.Google.Dispatch
  defdelegate barrier(scope, fun), to: Monolith.Google.DispatchGate
  defdelegate authorized?(binding, kind), to: Monolith.Google.DispatchGate
  defdelegate reconcile_grants(), to: Monolith.Google.Access, as: :reconcile_all
  defdelegate receipt_idle?(id), to: Monolith.Google.DispatchGate
  defdelegate dispatch_caller(), to: Monolith.Google.DispatchGate, as: :caller

  resources do
    resource Monolith.Google.ClientState
    resource Monolith.Google.GrantSwitch

    resource Monolith.Google.Operation do
      define :client_status, action: :client_status

      define :save_client_credentials,
        action: :save_client_credentials,
        args: [:client_id, :client_secret]
    end
  end
end
