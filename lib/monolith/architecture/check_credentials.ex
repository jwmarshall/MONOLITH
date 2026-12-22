defmodule Monolith.Architecture.CheckCredentials do
  @moduledoc false

  @reader Monolith.Google.Credentials
  @adapter Monolith.Integrations.Google
  @selector :google_client_credentials
  @projections [:read, :active_epoch, :status]

  def check(index, configs) do
    Enum.flat_map(configs, &config/1) ++
      Enum.flat_map(index.calls, &edge/1) ++ projection_paths(index)
  end

  defp config({"config/test.exs", _}), do: []

  defp config({path, source}) do
    nodes =
      case Code.string_to_quoted!(source, file: path) do
        {:__block__, _, xs} -> xs
        node -> [node]
      end

    {bindings, rest} = Enum.split_with(nodes, &literal_binding?/1)
    default? = path == "config/config.exs"
    expected = if default?, do: 1, else: 0

    if length(bindings) == expected and not Enum.any?(rest, &mentions_selector?/1),
      do: [],
      else:
        violation(
          %{file: path, line: 1},
          "bind the production credential projection once in config/config.exs"
        )
  end

  defp literal_binding?(
         {:config, _,
          [:monolith, @selector, {:__aliases__, _, [:Monolith, :Google, :Credentials]}]}
       ),
       do: true

  defp literal_binding?(_), do: false

  defp mentions_selector?(ast) do
    {_, found} =
      Macro.prewalk(ast, false, fn node, found -> {node, found or node == @selector} end)

    found
  end

  defp edge(%{target: Application, arguments: [:monolith, @selector | _]} = site) do
    if {site.function, site.name, site.arity} == {{@adapter, :credentials, 0}, :fetch_env, 2},
      do: [],
      else:
        violation(site, "credential configuration is read only at the adapter's projection edge")
  end

  defp edge(%{target: Application, name: :put_all_env, arguments: args} = site) do
    if mentions_selector?(args),
      do: violation(site, "do not replace the production credential projection"),
      else: []
  end

  defp edge(%{function: {@adapter, :credentials, 0}, target: nil, name: :read, arity: 0}), do: []

  defp edge(%{function: {@adapter, :credentials, 0}, target: @adapter, name: syntax})
       when syntax in [:case, :->], do: []

  defp edge(%{function: {@adapter, :credentials, 0}} = site),
    do: violation(site, "the adapter may invoke only configured read/0")

  defp edge(%{target: @reader, name: :read, module: caller} = site) when caller != @reader,
    do: violation(site, "do not bypass the configured credential projection")

  defp edge(%{target: @reader, name: :reconcile} = site),
    do: sweep_edge(site, {Monolith.Google.Access, :reconcile_all, 0})

  defp edge(%{target: Monolith.Google.Access, name: :reconcile_all} = site),
    do: sweep_edge(site, {Monolith.Google, :reconcile_grants, 0})

  defp edge(%{target: Monolith.Google, name: :reconcile_grants} = site),
    do: sweep_edge(site, {Monolith.Mail.SweepWorker, :sweep, 0})

  defp edge(_), do: []

  defp sweep_edge(site, caller) do
    if site.function == caller and site.arity == 0,
      do: [],
      else: violation(site, "durable credential reconciliation belongs to the protected sweep")
  end

  # Stop at the read-only Ash and native storage ports; inspect every local helper
  # on the way there, including a capture or delegate that disguises publication.
  defp projection_paths(index) do
    entries = for name <- @projections, do: {@reader, name, 0}
    calls = Enum.group_by(index.calls, & &1.function)
    visit(entries, calls, MapSet.new(), [])
  end

  defp visit([], _, _, findings), do: findings

  defp visit([entry | rest], calls, seen, findings) do
    if MapSet.member?(seen, entry) do
      visit(rest, calls, seen, findings)
    else
      {next, faults} =
        Enum.reduce(Map.get(calls, entry, []), {rest, findings}, &projection_edge/2)

      visit(next, calls, MapSet.put(seen, entry), faults)
    end
  end

  defp projection_edge(%{target: @reader, name: name, arity: n}, {next, faults})
       when name not in [:send, :spawn, :spawn_link, :apply],
       do: {[{@reader, name, n} | next], faults}

  defp projection_edge(%{target: Ash, first_module: schema, name: op, arity: 3} = site, acc)
       when op in [:get, :get!] do
    if Atom.to_string(schema) == "Elixir.Monolith.Google.ClientState",
      do: acc,
      else: projection_fault(site, acc)
  end

  defp projection_edge(
         %{
           function: {@reader, :state, 0},
           target: Monolith.Security.Vault,
           name: :open?,
           arity: 0
         },
         acc
       ),
       do: acc

  defp projection_edge(
         %{target: Monolith.Integrations.Google.ClientCredentials, name: :load, arity: 0},
         acc
       ),
       do: acc

  defp projection_edge(%{target: Map, name: :take, arity: 2}, acc), do: acc
  defp projection_edge(%{target: nil, field?: true, arity: 0}, acc), do: acc
  defp projection_edge(site, acc), do: projection_fault(site, acc)

  defp projection_fault(site, {next, faults}),
    do:
      {next,
       violation(
         site,
         "credential projection reaches a non-read operation: #{site.name}/#{site.arity}"
       ) ++ faults}

  defp violation(site, message),
    do: [%{file: site.file, line: site.line, rule: :credential_projection, message: message}]
end
