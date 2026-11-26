defmodule ExAgent.Eval.Provenance do
  @moduledoc false

  alias ExAgent.Eval.Scenario

  def describe_case(entry, evaluators, opts) do
    {input, reviewer} =
      case entry.input do
        %Scenario{} = s -> {{:scenario, s.max_turns, s.turns}, s.reviewer}
        input -> {input, nil}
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
    verified? = complete? and Enum.all?(evaluators, &is_binary(&1.version))
    %{name: entry.name, digest: digest, verified: verified?}
  end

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
