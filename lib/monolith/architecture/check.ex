defmodule Monolith.Architecture.Check do
  @moduledoc """
  Deterministic, non-evaluating architecture rules over parsed Elixir syntax.

  Static calls, captures, imports, aliases, delegates, pipelines and literal MFA
  child specs are indexed. UI reachability is function-level, not a module-cycle
  heuristic: a helper's unrelated provider function cannot taint its projection.
  Ash's generated action APIs are intentional admission boundaries, not expanded.

  This is not whole-program analysis. Runtime-selected modules, arbitrary apply,
  generated macro bodies, quoted code and callbacks cannot be proven transitively.
  Review and runtime tests remain necessary for those paths and for authorization,
  secret safety, durable admission and one-shot execution semantics.

  A configured provider is not itself I/O. The mail rules restrict known provider
  selectors, callback names, grant declarations, raw database access and privileged
  entry points, but do not infer arbitrary dynamic targets or evaluate Ash macros.
  General persistence checks recognize inline resources, not arbitrary variables.
  Lock checks inspect module identities in the lock argument,
  not unrelated calls inside its protected callback; computed identities require
  review. Legitimate Ash resource/type references and infrastructure Repo use remain allowed.
  """

  alias Monolith.Architecture.{CheckCredentials, MailBoundary, Source}

  # Exact infrastructure references, not an exemption for either namespace.
  @composition [
    {"Elixir.Monolith.Application", "Elixir.MonolithWeb.Endpoint"},
    {"Elixir.Monolith.Application", "Elixir.MonolithWeb.Telemetry"},
    {"Elixir.Monolith.Security.Bootstrap", "Elixir.MonolithWeb.Endpoint"}
  ]
  @private_resources [
    "Elixir.Monolith.Caching.Preference",
    "Elixir.Monolith.Calendar.State",
    "Elixir.Monolith.Mail.CacheEntry",
    "Elixir.Monolith.Mail.ReadRequest",
    "Elixir.Monolith.Mail.Disconnection",
    "Elixir.Monolith.OAuth.Exchange",
    "Elixir.Monolith.ConnectionDiagnostics.State",
    "Elixir.Monolith.GitHub.Connection",
    "Elixir.Monolith.StageDesigner.State",
    "Elixir.Monolith.StageDesigner.Attempt"
  ]
  # These adapters perform local credential storage only. Their static function
  # bodies are still followed: introducing HTTP there does not waive the rule.
  @local_credentials [
    "Elixir.Monolith.Integrations.Google.ClientCredentials",
    "Elixir.Monolith.Integrations.Google.Keychain",
    "Elixir.Monolith.Integrations.Gemini.Credentials",
    "Elixir.Monolith.Integrations.Gemini.Keychain",
    "Elixir.Monolith.Integrations.GitHub.Keychain"
  ]

  def check(sources) do
    {config, code} =
      Enum.split_with(sources, fn {path, _} -> String.starts_with?(path, "config/") end)

    index = Source.parse!(code)

    (reference_violations(index) ++
       call_violations(index) ++
       ui_violations(index) ++
       MailBoundary.check(index) ++ CheckCredentials.check(index, config))
    |> Enum.uniq_by(&{&1.rule, &1.file, &1.line, &1.message})
    |> Enum.sort_by(&{&1.file, &1.line, &1.rule, &1.message})
  end

  # CLI tooling reads a fixed local source glob under a developer-controlled root.
  # This is not a runtime input or a symlink-confinement boundary.
  # sobelow_skip ["Traversal.FileModule"]
  def sources(root \\ ".") do
    ["lib/**/*.ex", "config/*.exs"]
    |> Enum.flat_map(&Path.wildcard(Path.join(root, &1)))
    |> Enum.sort()
    |> Enum.map(&{Path.relative_to(&1, root), File.read!(&1)})
  end

  def format(violation) do
    "#{violation.file}:#{violation.line}: [#{violation.rule}] #{violation.message}"
  end

  defp reference_violations(index) do
    Enum.flat_map(index.references, fn ref ->
      from = module_name(ref.module)
      target = module_name(ref.target)

      cond do
        forbidden_core_web?(from, target) ->
          [violation(ref, :core_to_web, "#{from} depends on web module #{target}")]

        forbidden_adapter_orchestration?(from, target) ->
          [
            violation(
              ref,
              :adapter_to_orchestration,
              "adapter #{from} depends on orchestration #{target}"
            )
          ]

        foreign_private_persistence?(ref, from, target) ->
          [
            violation(
              ref,
              :private_domain_persistence,
              "#{from} accesses private persistence #{target} outside its owning domain"
            )
          ]

        true ->
          []
      end
    end)
  end

  defp forbidden_core_web?(from, target),
    do: core?(from) and web?(target) and {from, target} not in @composition

  defp forbidden_adapter_orchestration?(from, target),
    do: adapter?(from) and orchestration?(target)

  defp foreign_private_persistence?(ref, from, target),
    do: ref.persistence and target in @private_resources and foreign_domain?(from, target)

  defp call_violations(index) do
    Enum.flat_map(index.calls, fn call ->
      from = module_name(call.module)
      target = module_name(call.target)

      cond do
        private_capability?(target) and foreign_domain?(from, target) ->
          [
            violation(
              call,
              :private_domain_capability,
              "#{from} calls private capability #{target}.#{call.name}/#{call.arity}"
            )
          ]

        call.target in [:global] and call.name in [:trans, :set_lock, :del_lock] ->
          private_lock_violations(call)

        true ->
          []
      end
    end)
  end

  defp private_lock_violations(call) do
    call
    |> Map.get(:lock_targets, [])
    |> Enum.filter(&(orchestration?(module_name(&1)) and &1 != call.module))
    |> Enum.map(fn target ->
      violation(
        call,
        :private_lock_identity,
        "#{module_name(call.module)} uses another module's private lock identity #{module_name(target)}"
      )
    end)
  end

  defp ui_violations(index) do
    calls = Enum.group_by(index.calls, & &1.function)

    index.definitions
    |> Enum.filter(fn {module, _, _} -> web?(module_name(module)) end)
    |> Enum.sort()
    |> Enum.flat_map(fn entry ->
      case provider_path(entry, calls, index.definitions, MapSet.new()) do
        nil ->
          []

        {site, path} ->
          [
            violation(
              site,
              :ui_provider_work,
              "UI provider path: " <> Enum.map_join(path, " -> ", &format_mfa/1)
            )
          ]
      end
    end)
  end

  defp provider_path(entry, calls, definitions, visited) do
    if MapSet.member?(visited, entry) do
      nil
    else
      find_provider_path(entry, calls, definitions, MapSet.put(visited, entry))
    end
  end

  defp find_provider_path(entry, calls, definitions, visited) do
    calls
    |> Map.get(entry, [])
    |> Enum.sort_by(&{&1.line, &1.target, &1.name, &1.arity})
    |> Enum.find_value(&provider_edge_path(&1, entry, calls, definitions, visited))
  end

  defp provider_edge_path(edge, entry, calls, definitions, visited) do
    next = {edge.target, edge.name, edge.arity}

    cond do
      provider?(module_name(edge.target)) ->
        {edge, [entry, next]}

      MapSet.member?(definitions, next) ->
        next
        |> provider_path(calls, definitions, visited)
        |> prepend_provider_path(edge, entry)

      true ->
        nil
    end
  end

  defp prepend_provider_path(nil, _edge, _entry), do: nil
  defp prepend_provider_path({_site, path}, edge, entry), do: {edge, [entry | path]}

  defp private_capability?(name) do
    String.ends_with?(name, [".Operations", ".Connections", ".Coordination"])
  end

  defp orchestration?(name) do
    core?(name) and not adapter?(name) and
      (name in [
         "Elixir.Monolith.Mail",
         "Elixir.Monolith.Calendar",
         "Elixir.Monolith.GitHub",
         "Elixir.Monolith.Caching",
         "Elixir.Monolith.StageDesigner",
         "Elixir.Monolith.Google",
         "Elixir.Monolith.Onboarding",
         "Elixir.Monolith.Workspaces",
         "Elixir.Monolith.Owner"
       ] or
         String.ends_with?(name, [
           ".Auth",
           ".Operations",
           ".Generation",
           ".Polling",
           ".Credentials",
           ".Store",
           ".Access",
           ".Disconnects",
           ".Reads",
           ".Startup",
           ".CredentialOperations",
           ".Coordination"
         ]))
  end

  defp provider?(name) do
    (adapter?(name) and name not in @local_credentials) or
      name in [
        "Elixir.Req",
        "Elixir.Finch",
        "Elixir.Mint.HTTP",
        "Elixir.Mint.HTTP1",
        "Elixir.Mint.HTTP2",
        "httpc",
        "hackney"
      ]
  end

  defp foreign_domain?(from, target) do
    left = domain(from)
    right = domain(target)
    not is_nil(left) and not is_nil(right) and left != right
  end

  defp domain(name) do
    case String.split(name, ".") do
      ["Elixir", "Monolith", domain | _] -> domain
      ["Elixir", "MonolithWeb" | _] -> :web
      _ -> nil
    end
  end

  defp core?(name), do: String.starts_with?(name, "Elixir.Monolith.") or name == "Elixir.Monolith"

  defp web?(name),
    do: String.starts_with?(name, "Elixir.MonolithWeb.") or name == "Elixir.MonolithWeb"

  defp adapter?(name), do: String.starts_with?(name, "Elixir.Monolith.Integrations.")
  defp module_name(nil), do: ""
  defp module_name(module), do: Atom.to_string(module)
  defp format_mfa({module, name, arity}), do: "#{inspect(module)}.#{name}/#{arity}"

  defp violation(site, rule, message),
    do: Map.take(site, [:file, :line]) |> Map.merge(%{rule: rule, message: message})
end
