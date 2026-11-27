defmodule ExAgent.Eval.ToolArguments do
  @moduledoc false

  alias ExAgent.Continuation.Record
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.{Retention, Tool.JSON}

  def expected(metadata) do
    case Map.fetch(metadata, "expected_tool_calls") do
      :error ->
        :skip

      {:ok, calls} ->
        with true <- is_list(calls),
             {:ok, calls} <- JSON.normalize(calls),
             true <- Enum.all?(calls, &expected_call?/1) do
          {:ok, Enum.group_by(calls, & &1["tool"], & &1["args"])}
        else
          _ -> {:error, "expected_tool_calls must be a list of {tool, args} objects"}
        end
    end
  end

  defp expected_call?(%{"tool" => name, "args" => args} = call),
    do: map_size(call) == 2 and Record.text?(name) and is_map(args)

  defp expected_call?(_), do: false

  def grade(expected, messages) do
    if Enum.any?(messages, &omitted_calls?/1) do
      {:error, "Model response parts were omitted. Tool argument evidence is incomplete."}
    else
      observed =
        for %Response{parts: parts} <- messages,
            %Part.ToolCall{kind: kind} = call <- parts,
            kind != :output,
            do: call

      observed = Enum.group_by(observed, & &1.tool_name, &observed_args/1)
      names = (Map.keys(expected) ++ Map.keys(observed)) |> Enum.uniq() |> Enum.sort()

      comparisons =
        Enum.flat_map(names, fn name ->
          pair_calls(Map.get(expected, name, []), Map.get(observed, name, []))
          |> Enum.with_index(1)
          |> Enum.flat_map(fn {{wanted, actual}, index} ->
            label = "#{inspect(name)} ##{index}"
            for {field, state} <- fields(wanted, actual), do: {label, field, state}
          end)
        end)

      result(comparisons)
    end
  end

  defp omitted_calls?(%Response{payload_omitted: marker}),
    do: Retention.content_omitted?(marker)

  defp omitted_calls?(_), do: false

  defp observed_args(call) do
    with {:ok, args} <- Part.ToolCall.args_as_map(call), {:ok, args} <- JSON.normalize(args) do
      args
    else
      :empty -> %{}
      {:error, _} -> :invalid
    end
  end

  defp pair_calls([wanted | rest], [actual | tail]),
    do: [{wanted, actual} | pair_calls(rest, tail)]

  defp pair_calls([], extra), do: Enum.map(extra, &{:absent, &1})
  defp pair_calls(missing, []), do: Enum.map(missing, &{&1, :absent})

  defp fields(:absent, args), do: unmatched_fields(args, :extra)
  defp fields(args, :absent), do: unmatched_fields(args, :missing)
  defp fields(wanted, :invalid), do: unmatched_fields(wanted, :invalid_arguments)
  defp fields(wanted, actual) when map_size(wanted) + map_size(actual) == 0, do: [{nil, :exact}]

  defp fields(wanted, actual) do
    keys = (Map.keys(wanted) ++ Map.keys(actual)) |> Enum.uniq() |> Enum.sort()

    for key <- keys, do: {key, compare(Map.fetch(wanted, key), Map.fetch(actual, key))}
  end

  defp unmatched_fields(args, state) when is_map(args) and map_size(args) > 0,
    do: args |> Map.keys() |> Enum.sort() |> Enum.map(&{&1, state})

  defp unmatched_fields(_, state), do: [{nil, state}]

  defp compare({:ok, wanted}, {:ok, actual}) when wanted === actual, do: :exact

  defp compare({:ok, wanted}, {:ok, actual}) do
    if canonical(wanted) == canonical(actual), do: :normalized, else: :mismatch
  end

  defp compare(:error, {:ok, _}), do: :extra
  defp compare({:ok, _}, :error), do: :missing

  defp canonical(text) when is_binary(text),
    do: text |> String.trim() |> :string.casefold() |> String.normalize(:nfc)

  defp canonical(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, canonical(v)} end)
  defp canonical(list) when is_list(list), do: Enum.map(list, &canonical/1)
  defp canonical(value), do: value

  defp result([]), do: {1.0, "No tool calls expected or observed."}

  defp result(comparisons) do
    {credits, explanations} =
      Enum.map_reduce(comparisons, [], fn {label, field, state}, lines ->
        name = if is_nil(field), do: label, else: label <> " " <> inspect(field)
        {credit(state), [name <> ": " <> Atom.to_string(state) | lines]}
      end)

    {Enum.sum(credits) / length(credits), explanations |> Enum.reverse() |> Enum.join("\n")}
  end

  defp credit(:exact), do: 1
  defp credit(:normalized), do: 0.5
  defp credit(_), do: 0
end
