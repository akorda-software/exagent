defmodule ExAgent.Eval.Provenance do
  @moduledoc false

  alias ExAgent.Eval.{Scenario, Simulator}
  alias ExAgent.Models.{Fallback, ReqLLM, Test}

  def describe_case(entry, evaluators, opts) do
    {input, reviewer, opaque?} =
      case entry.input do
        %Scenario{simulator: %Simulator{} = sim} -> simulation(sim)
        %Scenario{} = s -> {{:scenario, s.max_turns, s.turns}, s.reviewer, false}
        input -> {input, nil, false}
      end

    dimensions = [
      input,
      reviewer,
      entry.expected,
      entry.metadata,
      entry.run_opts,
      Keyword.merge(opts[:run_opts], entry.run_opts),
      {opts[:timeout], opts[:evaluator_timeout]}
    ]

    {digest, complete?} = fingerprint({:case, 1, evaluators}, dimensions, entry.version)

    verified? =
      complete? and (not opaque? or entry.version != nil) and
        Enum.all?(evaluators, &is_binary(&1.version))

    %{name: entry.name, digest: digest, verified: verified?}
  end

  defp simulation(sim) do
    {model, opaque?} = model_configuration(sim.agent.model)

    input =
      {:simulated_scenario, 1, model, sim.agent.instructions, sim.agent.model_settings,
       sim.max_turns, sim.usage_limits, sim.estimate_cost}

    {input, nil, opaque?}
  end

  def model_configuration(%ReqLLM{} = model) do
    # A custom HTTP configuration can contain credentials and callbacks.
    {Map.drop(model, [:api_key, :auth_token, :http_options]), model.http_options != []}
  end

  def model_configuration(%Test{} = model), do: {model, false}

  def model_configuration(%Fallback{} = model) do
    {models, opaque} = model.models |> Enum.map(&model_configuration/1) |> Enum.unzip()
    {%{model | models: models}, Enum.any?(opaque)}
  end

  def model_configuration(%module{}), do: {module, true}

  def evaluator_version(kind, dimensions, version, opaque?) do
    {digest, complete?} = fingerprint({:evaluator, kind, opaque?}, dimensions, version)
    if complete? and (not opaque? or version != nil), do: digest
  end

  # Keep portable fields bound even when the host versions an opaque value.
  # Never infer identity from a local callback, process or resource.
  defp fingerprint(domain, dimensions, version) do
    {snapshot, portable?} = describe(dimensions)
    {digest({domain, snapshot, version}), portable? or version != nil}
  end

  # Retain Elixir types (for example atom keys versus string keys). JSON
  # normalization is unsuitable when evaluator code can distinguish them.
  defp digest(term) do
    :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic, {:minor_version, 2}]))
    |> Base.encode16(case: :lower)
  end

  defp describe([]), do: {[], true}

  defp describe([head | tail]) do
    {head, head?} = describe(head)
    {tail, tail?} = describe(tail)
    {[head | tail], head? and tail?}
  end

  defp describe(tuple) when is_tuple(tuple) do
    {items, portable?} = describe(Tuple.to_list(tuple))
    {{:tuple, items}, portable?}
  end

  defp describe(map) when is_map(map) do
    {entries, portable?} = describe(Map.to_list(map))
    # Different opaque keys can have the same projected shape.
    {{:map, Enum.frequencies(entries)}, portable?}
  end

  defp describe(fun) when is_function(fun), do: {{:opaque, :function}, false}
  defp describe(pid) when is_pid(pid), do: {{:opaque, :pid}, false}
  defp describe(port) when is_port(port), do: {{:opaque, :port}, false}
  defp describe(ref) when is_reference(ref), do: {{:opaque, :reference}, false}
  defp describe(value), do: {{:literal, value}, true}
end
