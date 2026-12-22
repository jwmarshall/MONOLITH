defmodule Monolith.ArchitectureCheckTest do
  use ExUnit.Case, async: true

  alias Monolith.Architecture.{Check, Source}
  alias Monolith.Example
  alias Monolith.Example.Group.Leaf
  alias Monolith.Example.{Inner, Sibling}
  alias Monolith.Explicit

  test "core/web references resolve renamed aliases and reject configuration discovery" do
    violations =
      check("""
      defmodule Monolith.GitHub.Auth do
        alias MonolithWeb.Endpoint, as: Browser
        def callback, do: Application.get_env(:monolith, Browser)
      end
      """)

    assert_rule(violations, :core_to_web)
    assert Enum.all?(violations, &(&1.file == "fixture.ex" and is_integer(&1.line)))
  end

  test "nested application modules retain their core namespace" do
    violations =
      check("""
      defmodule Monolith.Example do
        defmodule Inner do
          def callback, do: MonolithWeb.Endpoint.url()
        end
      end
      """)

    assert_rule(violations, :core_to_web)
    assert Enum.any?(violations, &String.contains?(&1.message, "Monolith.Example.Inner"))
  end

  test "nested integration modules retain their adapter namespace" do
    violations =
      check("""
      defmodule Monolith.Integrations.Example do
        defmodule Transport do
          def fetch, do: Monolith.GitHub.Operations.poll("id")
        end
      end
      """)

    assert_rule(violations, :adapter_to_orchestration)

    assert Enum.any?(
             violations,
             &String.contains?(&1.message, "Monolith.Integrations.Example.Transport")
           )
  end

  test "nested declarations install sibling aliases without reusing an existing name alias" do
    source = """
    defmodule Monolith.Example do
      alias Monolith.SharedHelper, as: Inner
      defmodule Inner do
        def value, do: :ok
      end
      defmodule Group.Leaf do
        def value, do: :ok
      end
      defmodule Sibling do
        def value, do: {Inner.value(), Group.Leaf.value()}
      end
      def value, do: Sibling.value()
      defmodule Elixir.Monolith.Explicit do
        def value, do: :ok
      end
    end
    """

    assert [] == check(source)
    index = Source.parse!([{"nested.ex", source}])

    for module <- [Inner, Leaf, Sibling, Explicit] do
      assert MapSet.member?(index.definitions, {module, :value, 0})
    end

    for target <- [Inner, Leaf] do
      assert Enum.any?(index.calls, fn call ->
               call.function == {Sibling, :value, 0} and call.target == target
             end)
    end

    assert Enum.any?(index.calls, fn call ->
             call.function == {Example, :value, 0} and call.target == Sibling
           end)
  end

  test "composition exceptions are exact edges, not namespace exemptions" do
    assert [] ==
             check("""
             defmodule Monolith.Application do
               def children, do: [MonolithWeb.Endpoint, MonolithWeb.Telemetry]
             end
             defmodule Monolith.Security.Bootstrap do
               def port, do: Application.fetch_env!(:monolith, MonolithWeb.Endpoint)
             end
             """)

    assert_rule(
      check("""
      defmodule Monolith.Application do
        def forbidden, do: MonolithWeb.HomeLive.mount(nil, nil, nil)
      end
      defmodule Monolith.Security.Other do
        def forbidden, do: MonolithWeb.Endpoint.config(:url)
      end
      """),
      :core_to_web
    )
  end

  test "adapters cannot discover configuration through orchestration aliases" do
    assert_rule(
      check("""
      defmodule Monolith.Integrations.GitHub.Transport do
        alias Monolith.GitHub.{Auth, Operations}
        def callback, do: Auth.callback_uri()
        def snapshot, do: Operations.poll("id")
      end
      """),
      :adapter_to_orchestration
    )
  end

  test "cache policy stays in the application and persistence stays behind its capability" do
    assert_rule(
      check("""
      defmodule Monolith.Integrations.Example do
        def policy, do: Monolith.Caching.policy!(:gmail)
      end
      """),
      :adapter_to_orchestration
    )

    assert_rule(
      check("""
      defmodule MonolithWeb.Example do
        def preferences, do: Ash.read!(Monolith.Caching.Preference)
      end
      """),
      :private_domain_persistence
    )

    assert [] ==
             check("""
             defmodule Monolith.Mail.Example do
               def policy, do: Monolith.Caching.policy!(:gmail)
             end
             """)
  end

  test "UI cannot escape into provider work through a helper and local function" do
    violations =
      check("""
      defmodule MonolithWeb.ProviderHelper do
        def fetch(id), do: perform(id)
        defp perform(id), do: Monolith.Integrations.Google.thread(id)
      end
      defmodule MonolithWeb.ExampleLive do
        alias MonolithWeb.ProviderHelper, as: Helper
        def handle_event(id), do: Helper.fetch(id)
      end
      """)

    assert_rule(violations, :ui_provider_work)

    assert Enum.any?(
             violations,
             &String.contains?(
               &1.message,
               "ExampleLive.handle_event/1 -> MonolithWeb.ProviderHelper.fetch/1"
             )
           )
  end

  test "UI reachability follows imports, pipelines, captures, defaults, delegates and static apply" do
    violations =
      check(~S'''
      defmodule Monolith.ProviderHelper do
        def fetch(id, opts \\ []), do: Monolith.Integrations.GitHub.snapshot(id, opts)
      end
      defmodule MonolithWeb.ExampleLive do
        import Monolith.ProviderHelper, only: [fetch: 1]
        def piped(id), do: id |> fetch()
        def captured, do: &Monolith.ProviderHelper.fetch/1
        def applied(id), do: apply(Monolith.ProviderHelper, :fetch, [id])
        def remote_applied(id), do: Kernel.apply(Monolith.ProviderHelper, :fetch, [id])
        defdelegate delegated(id), to: Monolith.ProviderHelper, as: :fetch
      end
      ''')

    for function <- ["piped/1", "captured/0", "applied/1", "remote_applied/1", "delegated/1"] do
      assert Enum.any?(
               violations,
               &(&1.rule == :ui_provider_work and String.contains?(&1.message, function))
             )
    end
  end

  test "guarded helpers cannot hide provider work behind local captures and nested modules" do
    violations =
      check("""
      defmodule Monolith.ReadHelper do
        alias Monolith.Integrations.Google, as: Provider
        defmodule Transport do
          def fetch(id) when is_binary(id), do: Provider.thread(id)
        end
        def fetch(ids) when is_list(ids), do: Enum.map(ids, &read/1)
        defp read(id), do: __MODULE__.Transport.fetch(id)
      end
      defmodule MonolithWeb.ExampleLive do
        alias Monolith.ReadHelper, as: Helper
        def load(ids), do: Helper.fetch(ids)
      end
      """)

    assert Enum.any?(violations, fn violation ->
             violation.rule == :ui_provider_work and
               violation.message ==
                 "UI provider path: MonolithWeb.ExampleLive.load/1 -> " <>
                   "Monolith.ReadHelper.fetch/1 -> Monolith.ReadHelper.read/1 -> " <>
                   "Monolith.ReadHelper.Transport.fetch/1 -> " <>
                   "Monolith.Integrations.Google.thread/1"
           end)
  end

  test "literal module atoms cannot hide orchestration configuration from an adapter" do
    violations =
      check("""
      defmodule Monolith.Integrations.GitHub.Transport do
        def configuration do
          Application.fetch_env!(:monolith, :"Elixir.Monolith.GitHub.Auth")
        end
      end
      """)

    assert Enum.any?(violations, fn violation ->
             violation.rule == :adapter_to_orchestration and
               violation.message ==
                 "adapter Elixir.Monolith.Integrations.GitHub.Transport depends on " <>
                   "orchestration Elixir.Monolith.GitHub.Auth"
           end)
  end

  test "non-Kernel apply follows its own implementation rather than executing its MFA arguments" do
    violations =
      check("""
      defmodule Monolith.CallSpec do
        def apply(module, function, args), do: %{module: module, function: function, args: args}
        def project(id), do: %{id: id}
      end
      defmodule Monolith.ReadHelper do
        def fetch(id), do: Monolith.Integrations.GitHub.user(id)
        def apply(_resource, _field, [id]), do: __MODULE__.fetch(id)
      end
      defmodule MonolithWeb.ExampleLive do
        alias Monolith.CallSpec, as: Spec
        alias Monolith.ReadHelper, as: Helper
        def describe(id), do: Spec.apply(Helper, :fetch, [id])
        def load(id), do: Helper.apply(Spec, :project, [id])
      end
      """)

    assert [violation] = violations
    assert violation.rule == :ui_provider_work

    assert violation.message ==
             "UI provider path: MonolithWeb.ExampleLive.load/1 -> " <>
               "Monolith.ReadHelper.apply/3 -> Monolith.ReadHelper.fetch/1 -> " <>
               "Monolith.Integrations.GitHub.user/1"
  end

  test "a pure helper projection is not tainted by an unrelated provider function" do
    assert [] ==
             check("""
             defmodule Monolith.SharedHelper do
               def project(value), do: %{count: length(value)}
               def provider(id), do: Monolith.Integrations.GitHub.user(id)
             end
             defmodule MonolithWeb.ExampleLive do
               def render(values), do: Monolith.SharedHelper.project(values)
             end
             """)
  end

  test "an application helper is not a transitive provider escape" do
    assert_rule(
      check("""
      defmodule Monolith.ReadHelper do
        def load(id), do: Monolith.Integrations.Google.thread(id)
      end
      defmodule MonolithWeb.ExampleLive do
        def load(id), do: Monolith.ReadHelper.load(id)
      end
      """),
      :ui_provider_work
    )
  end

  test "Ash domains, resources, contracts and local credential status are allowed" do
    assert [] ==
             check("""
             defmodule Monolith.Mail do
               use Ash.Domain
               resources do
                 resource Monolith.Mail.Account
               end
             end
             defmodule Monolith.Mail.Provider do
               @callback page(binary()) :: {:ok, map()}
             end
             defmodule Monolith.Integrations.Google do
               @behaviour Monolith.Mail.Provider
               def page(id), do: {:ok, %{id: id}}
             end
             defmodule Monolith.Calendar.Projection do
               alias Monolith.Mail.Account
               def account_type, do: Account
             end
             defmodule MonolithWeb.ExampleLive do
               def load, do: Monolith.Mail.accounts(actor: %{role: :local_owner})
               def local_status, do: Monolith.Integrations.Google.ClientCredentials.status()
             end
             """)
  end

  test "cross-domain persistence is rejected without banning resource references" do
    assert_rule(
      check("""
      defmodule Monolith.Onboarding.CalendarSetup do
        alias Monolith.Calendar.State, as: CalendarState
        def load, do: CalendarState |> Ash.Query.for_read(:read) |> Ash.read!()
      end
      """),
      :private_domain_persistence
    )

    assert [] ==
             check("""
             defmodule Monolith.Calendar.Operations do
               def load, do: Monolith.Calendar.State |> Ash.Query.for_read(:read) |> Ash.read!()
             end
             defmodule Monolith.Google.Access do
               def account, do: Ash.get(Monolith.Mail.Account, "synthetic-id")
               def transact(fun), do: Ash.transact([Monolith.Mail.Account, Monolith.Mail.WorkspaceAccount], fun)
             end
             """)
  end

  test "foreign private capabilities and borrowed lock identities are rejected" do
    assert_rule(
      check("""
      defmodule Monolith.Calendar.Operations do
        def token(id), do: Monolith.Mail.Operations.access_token(id)
      end
      """),
      :private_domain_capability
    )

    assert_rule(
      check("""
      defmodule Monolith.GitHub.ClientCredentials do
        alias Monolith.GitHub.Operations
        def change(fun), do: :global.trans({{Operations, :state}, self()}, fun)
      end
      """),
      :private_lock_identity
    )
  end

  test "the coordination owner may call orchestration inside its own lock" do
    assert [] ==
             check("""
             defmodule Monolith.GitHub.Coordination do
               def change do
                 :global.trans({{__MODULE__, :state}, self()}, fn ->
                   Monolith.GitHub.Operations.commit()
                 end)
               end
             end
             """)
  end

  test "web callers cannot bypass private persistence or private domain capabilities" do
    violations =
      check("""
      defmodule MonolithWeb.ExampleLive do
        def private_state, do: Ash.read!(Monolith.Calendar.State)
        def private_call, do: Monolith.Mail.Operations.account_page("id")
      end
      """)

    assert_rule(violations, :private_domain_persistence)
    assert_rule(violations, :private_domain_capability)
  end

  test "private mail and grant resources cannot be borrowed through aliases or static indirection" do
    for {module, body, rule} <- [
          {"MonolithWeb.Reader",
           "alias Monolith.Mail.DraftBuffer, as: B; def peek(id), do: GenServer.call(B, id)",
           :mail_private},
          {"Monolith.Calendar.Job",
           "alias Monolith.Mail.{SendIntent, DraftLink}; def read, do: Ash.read!(SendIntent)",
           :mail_private},
          {"Monolith.Google.Report", "alias Monolith.Google.{ClientState, GrantSwitch}",
           :grant_private},
          {"Monolith.Diagnostics",
           "defdelegate trigger(x), to: Monolith.Mail.WriteExecution, as: :run", :mail_private},
          {"Monolith.Mail.Reads",
           "alias Monolith.Google.GrantSwitch, as: Switch; def read, do: Ash.read!(Switch)",
           :grant_private},
          {"MonolithWeb.Editor", "alias Monolith.Google.Access, as: A; def issue, do: &A.issue/2",
           :google_dispatch},
          {"Monolith.Mail.Helper",
           "def access(a), do: apply(Monolith.Google.DispatchGate, :read, [a, :read, :inbox_unread])",
           :google_dispatch},
          {"Monolith.Security.Other",
           "def check(d), do: Monolith.Google.DispatchGate.session_open?(d)", :google_dispatch},
          {"Monolith.Security.SessionLifecycle",
           "def issue, do: Monolith.Google.DispatchGate.caller()", :google_dispatch},
          {"Monolith.Security.ProtectedSupervisor",
           "def runtime_children, do: Monolith.Mail.DraftBuffer.peek()", :google_dispatch},
          {"Monolith.Security.ProtectedSupervisor",
           "def runtime_children, do: [borrow(Monolith.Google.DispatchGate)]", :google_dispatch},
          {"MonolithWeb.Editor",
           "def perform(id), do: Monolith.Mail.perform_write(id, :gmail, 1)", :google_dispatch},
          {"MonolithWeb.Editor", "def actor, do: %{role: :mail_writer}", :private_authority},
          {"Monolith.Mail.Helper", "def actor, do: %{role: :google_authority}",
           :private_authority}
        ] do
      assert_rule(check("defmodule #{module} do\n#{body}\nend"), rule)
    end
  end

  test "raw token APIs and direct grant publication stay retired, even without callers" do
    for {module, body, rule} <- [
          {"Monolith.Google.Access", "def access_token(_account), do: :ok", :retired_google_api},
          {"Monolith.Google.Access", "def accept(_account, _grant), do: :ok",
           :retired_google_api},
          {"Monolith.Mail.Helper",
           "import Monolith.Google.Access, only: [access_token: 1]; def run(a), do: access_token(a)",
           :retired_google_api},
          {"Monolith.Mail", "def save_connection(_attrs), do: :ok", :retired_google_api},
          {"Monolith.Mail",
           "resource Monolith.Mail.Account do\n define :save, action: :publish_grant\nend",
           :grant_publication},
          {"Monolith.Mail.Account",
           "code_interface do\n define :approve, action: :publish_grant\nend",
           :grant_publication},
          {"Monolith.Mail.Account", "update :generic do\n accept [:write_enabled]\nend",
           :grant_publication},
          {"Monolith.Mail.Account", "update :generic do\n accept :*\nend", :grant_publication},
          {"Monolith.Mail.Helper",
           "alias Ash.Changeset, as: C; def run(a), do: a |> C.for_update(:publish_grant, %{})",
           :grant_publication},
          {"Monolith.Mail.Helper", "def run(a), do: Ash.update!(a, %{credential_slot: :new})",
           :grant_publication},
          {"MonolithWeb.Setup",
           "alias Monolith.Integrations.Google.ClientCredentials, as: Native; def get, do: Native.load()",
           :grant_publication}
        ] do
      assert_rule(check("defmodule #{module} do\n#{body}\nend"), rule)
    end
  end

  test "private database paths cannot replace authorized Ash actions" do
    for body <- [
          "alias Monolith.Mail.WriteAttempt, as: Row; def all, do: Monolith.Repo.all(Row)",
          "alias Monolith.Mail.Account, as: A; import Ecto.Query, only: [from: 2]; def q, do: from(a in A, select: a)",
          ~S[alias Ecto.Adapters.SQL, as: SQL; def write(repo), do: SQL.query!(repo, "DELETE FROM mail_send_intents")],
          ~S[def read(db), do: Monolith.Security.Database.rows(db, "SELECT * FROM google_grant_switches")]
        ] do
      assert_rule(
        check("defmodule Monolith.Diagnostics.Persistence do\n#{body}\nend"),
        :private_database
      )
    end

    assert_rule(
      check(
        "defmodule Monolith.Mail.Helper do\n def dump(sql), do: Monolith.Repo.query(sql)\nend"
      ),
      :private_database
    )

    for caller <- [:publish, :commit_grant] do
      assert_rule(
        check("""
        defmodule Monolith.Google.Access do
          defp #{caller}(_, _, _, _, _), do: Monolith.Repo.rollback(:wrong_account)
        end
        """),
        :private_database
      )
    end

    assert [] ==
             check("""
             defmodule Monolith.Mail.WriteRecovery do
               defp orphan?(id), do: Monolith.Repo.get(Oban.Job, id)
             end
             defmodule Monolith.Security.DatabaseMigration do
               def export(h, _, _, _), do: Monolith.Security.Database.rows(h, "SELECT id FROM plaintext.gmail_accounts ORDER BY id")
             end
             """)
  end

  test "the production credential binding cannot select an alternative projection or override" do
    binding = "config :monolith, :google_client_credentials, Monolith.Google.Credentials"
    good = {"config/config.exs", binding}
    assert Check.check([good]) == []

    for configs <- [
          [{"config/config.exs", ""}],
          [
            {"config/config.exs", String.replace(binding, "Google.Credentials", "OtherPublisher")}
          ],
          [
            good,
            {"config/runtime.exs", "config :monolith, google_client_credentials: OtherPublisher"}
          ],
          [{"config/config.exs", "if config_env() == :dev, do: (#{binding})"}]
        ] do
      assert_rule(Check.check(configs), :credential_projection)
    end
  end

  test "the configured adapter calls only read/0 and projection helpers cannot publish" do
    getter = """
    defmodule Monolith.Integrations.Google do
      defp credentials do
        case Application.fetch_env(:monolith, :google_client_credentials) do
          {:ok, adapter} -> adapter.read()
          :error -> {:error, :invalid_configuration}
        end
      end
    end
    """

    assert check(getter) == []

    assert_rule(
      check(String.replace(getter, "adapter.read()", "adapter.reconcile()")),
      :credential_projection
    )

    assert_rule(
      check(String.replace(getter, "defp credentials", "defp other")),
      :credential_projection
    )

    for source <- [
          "defmodule Monolith.Google.Credentials do\n def read, do: lookup\n defp lookup, do: Ash.update!(%{})\nend",
          "defmodule Monolith.Google.Credentials do\n def read, do: Monolith.Security.Vault.open?()\nend",
          "defmodule Monolith.Google.Credentials do\n def read, do: state()\n defp state, do: Monolith.Security.Vault.lock()\nend",
          "defmodule Monolith.Google.Credentials do\n def active_epoch, do: Monolith.Publisher.get()\nend",
          "defmodule Monolith.Google.Credentials do\n def status, do: reconcile()\nend",
          "defmodule Monolith.Google.Access do\n alias Monolith.Google.Credentials, as: C\n def refresh, do: &C.reconcile/0\nend",
          "defmodule Monolith.Google do\n def authorize, do: Monolith.Google.Access.reconcile_all()\nend"
        ] do
      assert_rule(check(source), :credential_projection)
    end

    assert [] ==
             check("""
             defmodule Monolith.Google do
               defdelegate reconcile_grants(), to: Monolith.Google.Access, as: :reconcile_all
             end
             defmodule Monolith.Google.Access do
               def reconcile_all, do: Monolith.Google.Credentials.reconcile()
             end
             defmodule Monolith.Google.Credentials do
               def read, do: state()
               defp state do
                 if Monolith.Security.Vault.open?(), do: Monolith.Integrations.Google.ClientCredentials.load()
               end
             end
             """)
  end

  test "wire mutation hooks and receipt/read checks cannot move to other callers" do
    wire = """
    defmodule Monolith.Integrations.Google.Transport do
      alias Monolith.Google.DispatchGate, as: Gate
      def writer_request(_, _), do: &Gate.before_mutation/0
    end
    """

    assert check(wire) == []

    assert_rule(
      check(String.replace(wire, "&Gate.before_mutation/0", "Gate.before_mutation()")),
      :google_dispatch
    )

    assert_rule(check(String.replace(wire, "writer_request", "another")), :google_dispatch)

    source = """
    defmodule Monolith.Google.DispatchGate do
      defp claim_mutation({id, command}), do: Monolith.Mail.claim_dispatch(id, command)
      defp read_claim(id, binding), do: Monolith.Mail.read_dispatch_current?(id, binding)
    end
    defmodule Monolith.Google.Access do
      defp diagnostic_current?(id, binding), do: Monolith.Mail.read_dispatch_current?(id, binding)
    end
    """

    assert check(source) == []

    for caller <- ["claim_mutation", "read_claim", "diagnostic_current?"] do
      assert_rule(check(String.replace(source, caller, "another")), :google_dispatch)
    end
  end

  test "grant reconciliation may inspect its own transport only at the matching journal transition" do
    source = """
    defmodule Monolith.Google.Access do
      alias Monolith.Google.DispatchGate, as: Gate
      defp bound_exchange(id, attempt, code, authorize), do: Gate.check_turn(:oauth)
      defp refresh_source(account, switch), do: Gate.check_turn()
      defp release_account(id), do: Gate.registered?()
    end
    """

    assert check(source) == []

    for mutation <- [
          {"bound_exchange", "unbound_exchange"},
          {":oauth", ":write"},
          {"refresh_source", "issue"},
          {"release_account", "discard"}
        ] do
      {from, to} = mutation
      assert_rule(check(String.replace(source, from, to)), :google_dispatch)
    end
  end

  test "stopped legacy client inspection permits only the two bounded schema/marker reads" do
    source = """
    defmodule Monolith.Security.DatabaseMigration do
      alias Monolith.Security.Database, as: DB
      defp legacy_client_schema?(h), do: DB.rows(h, "SELECT type FROM sqlite_schema WHERE name = 'google_client_states' COLLATE NOCASE")
      defp legacy_client_marker?(h), do: DB.rows(h, "SELECT id, phase, epoch FROM google_client_states LIMIT 2")
    end
    """

    assert check(source) == []
    assert_rule(check(String.replace(source, "LIMIT 2", "LIMIT 3")), :private_database)

    assert_rule(
      check(String.replace(source, "defp legacy_client_schema?", "defp schema?")),
      :private_database
    )
  end

  test "configured and static provider work cannot be moved into admission, UI or workers" do
    for body <- [
          "alias Monolith.Integrations.Google.MailWriter, as: Adapter; def send_now, do: &Adapter.effect/3",
          "def provider, do: Application.fetch_env!(:monolith, :mail_write_provider)",
          "def run(provider, token, payload), do: provider.observe(token, :labels, payload)",
          "def perform(job), do: Req.post(job)"
        ] do
      source = "defmodule Monolith.Mail.OtherWorker do\nuse Oban.Worker\n#{body}\nend"
      assert_rule(check(source), :google_provider)
    end
  end

  test "a Gmail worker cannot borrow network or persistence through helper or schema aliases" do
    violations =
      check("""
      defmodule Monolith.SharedNetwork do
        alias Mint.HTTP, as: Wire
        def open(host), do: Wire.connect(:https, host, 443)
      end
      defmodule Monolith.Mail.OtherWorker do
        use Oban.Worker
        alias Monolith.Mail.WriteAttempt, as: Receipt
        def perform(job) do
          Ash.read!(Receipt)
          Monolith.SharedNetwork.open(job)
        end
      end
      """)

    assert_rule(violations, :mail_private)
    assert_rule(violations, :worker_network_path)
  end

  test "protected composition, exact lifecycle calls and typed receipt execution are permitted" do
    assert [] ==
             check("""
             defmodule Monolith.Security.ProtectedSupervisor do
               def runtime_children, do: [Monolith.Mail.DraftBuffer, Monolith.Mail.ReaderReturn, Monolith.Google.DispatchGate]
             end
             defmodule Monolith.Security.SessionLifecycle do
               alias Monolith.Google.DispatchGate, as: Gate
               def open?(digest), do: Gate.session_open?(digest)
             end
             defmodule Monolith.Mail.WriteExecution do
               def run(id, cmd, args), do: Monolith.Google.mailbox(id, :observe, cmd, args)
             end
             defmodule Monolith.Google.Dispatch do
               def issue(account), do: Monolith.Google.Access.issue(account, :write)
             end
             defmodule Monolith.Mail.Account do
               update :status do
                 accept [:last_error]
               end
             end
             """)
  end

  test "reader return positions can only be remembered, claimed and consumed by the designated callers" do
    for {owner, fun, args, operation} <- [
          {"MonolithWeb.HomeMail", :seal_reader_return, "a,b", "R.remember(a, b, nil)"},
          {"MonolithWeb.GoogleOAuthController", :reader_context, "a,b,c,d,e", "R.claim(a, b)"},
          {"MonolithWeb.Plugs.GoogleOAuthCallback", :reader, "a,b", "R.land(a, b, nil)"},
          {"MonolithWeb.HomeLive", :restore_reader, "a,b", "R.redeem(a, b)"}
        ] do
      source =
        "defmodule #{owner} do\n alias Monolith.Mail.ReaderReturn, as: R\n defp #{fun}(#{args}), do: #{operation}\nend"

      assert check(source) == []
      assert_rule(check(String.replace(source, "defp #{fun}", "defp other")), :mail_private)
      assert_rule(check(String.replace(source, operation, "R.start_link([])")), :mail_private)
      assert_rule(check(String.replace(source, operation, "R.take(a, b)")), :mail_private)
      assert_rule(check(String.replace(source, operation, ":sys.get_state(R)")), :google_dispatch)
    end

    assert_rule(
      check("""
      defmodule Monolith.Security.ProtectedSupervisor do
        def runtime_children, do: [borrow(Monolith.Mail.ReaderReturn)]
      end
      """),
      :mail_private
    )
  end

  test "reader return expiry is one-shot, local and carries only the opaque reference" do
    timer = "Process.send_after(self(), {:expire, ref}, expires, abs: true)"

    source = """
    defmodule Monolith.Mail.ReaderReturn do
      defp store(scope, expires, context, _entries) do
        ref = Ash.UUID.generate()
        #{timer}
      end
      def handle_info({:expire, ref}, entries), do: Map.delete(entries, ref)
    end
    """

    assert check(source) == []

    for invalid <- [
          String.replace(source, "{:expire, ref}, expires", "{:expire, context}, expires"),
          String.replace(source, "ref = Ash.UUID.generate()", "ref = context"),
          String.replace(source, "self()", "other()"),
          String.replace(source, timer, ":timer.send_interval(50, :expire)"),
          String.replace(source, "Map.delete(entries, ref)", "store(ref, 500, nil, entries)")
        ] do
      assert_rule(check(invalid), :reader_return_timer)
    end
  end

  test "comments and string contents cannot fabricate dependency findings" do
    assert [] ==
             check(~S'''
             defmodule Monolith.Example do
               # MonolithWeb.Endpoint.config(:url)
               def example, do: "MonolithWeb.Endpoint and Task.async are documentation"
             end
             ''')
  end

  test "syntax errors fail closed and results have deterministic order" do
    assert_raise TokenMissingError, fn -> check("defmodule Monolith.Bad do") end

    left =
      {"b.ex", "defmodule Monolith.B do\n def bad, do: MonolithWeb.Endpoint.config(:url)\nend"}

    right =
      {"a.ex", "defmodule Monolith.A do\n def bad, do: MonolithWeb.Endpoint.config(:url)\nend"}

    assert Check.check([left, right]) == Check.check([right, left])
  end

  test "the async inventory indexes aliases, supervision MFAs, timers and worker entries" do
    index =
      Source.parse!([
        {"inventory.ex",
         """
         defmodule Monolith.Inventory do
           use Oban.Worker, queue: :synthetic
           alias Task, as: Bounded
           def run, do: Bounded.async(fn -> :ok end)
           def child, do: {Task, :start_link, [fn -> :ok end]}
           def timer, do: Process.send_after(self(), :expire, 100)
           def ui(socket), do: Phoenix.LiveView.start_async(socket, :read, fn -> :ok end)
           def perform(_job), do: :ok
         end
         """}
      ])

    for name <- [:async, :start_link, :send_after, :start_async, :perform] do
      assert Enum.any?(index.async, &(&1.name == name and &1.file == "inventory.ex"))
    end
  end

  defp check(source), do: Check.check([{"fixture.ex", source}])

  defp assert_rule(violations, rule) do
    assert Enum.any?(violations, &(&1.rule == rule)), inspect(violations)
  end
end
