defmodule ExAgent.Testing.StablePrefix do
  @moduledoc false

  import ExUnit.Assertions, only: [flunk: 1]

  alias ExAgent.{Options, Tool}
  alias ExAgent.Message.{Part, Request, Response}
  alias ExAgent.Models.Test, as: TestModel

  @output_fields ~w(output_mode allow_text_output output_object output_policy output_strict
                    output_functions json_output_tools output_tool_modules)a

  def assert(agent_or_factory, prompt, opts, count) do
    Enum.reduce(1..count, nil, fn run, baseline ->
      agent = test_agent!(agent_or_factory)
      [first | _] = requests(agent, prompt, opts, run)
      first = %{first | history: Enum.map(first.history, &without_generated_metadata/1)}

      if baseline, do: compare(baseline, first, "cross-run request 1 (run 1 vs #{run})", :exact)
      baseline || first
    end)

    :ok
  end

  defp test_agent!(source) do
    case if(is_function(source, 0), do: source.(), else: source) do
      %ExAgent{model: %TestModel{}} = agent ->
        agent

      _ ->
        Options.invalid!(
          "ExAgent.Case.assert_stable_prefix",
          :agent,
          "an agent with an ExAgent.Models.Test model or a factory returning one"
        )
    end
  end

  defp requests(agent, prompt, opts, run) do
    ref = make_ref()
    owner = self()
    observe = fn messages, params -> send(owner, {ref, projection(messages, params)}) end

    try do
      result = ExAgent.run_internal(agent, prompt, Keyword.put(opts, :on_test_request, observe))

      if match?({:error, %{reason: {:unsupported, :test_request_model}}}, result) do
        flunk("run #{run} selected a non-Test model before dispatch")
      end

      case collect(ref, []) do
        [] ->
          detail =
            case result do
              {:error, %{reason: reason}} ->
                ". Run failed with #{inspect(reason, limit: 8, printable_limit: 200)}"

              _ ->
                ""
            end

          flunk("run #{run} produced no Test model requests#{detail}")

        [first | rest] = requests ->
          Enum.reduce(Enum.with_index(rest, 1), first, fn {next, step}, previous ->
            compare(previous, next, "run #{run} step #{step} -> #{step + 1}", :prefix)
            next
          end)

          requests
      end
    after
      collect(ref, [])
    end
  end

  defp collect(ref, acc) do
    receive do
      {^ref, projection} -> collect(ref, [projection | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Compare the offered definitions and requested policy, independent of
  # callbacks, prepared validators, and per-attempt dispatch handles.
  defp projection(messages, params) do
    system = for %Request{parts: parts} <- messages, %Part.System{} = part <- parts, do: part

    %{
      system: {params.instructions, system},
      tools:
        {Enum.map(params.function_tools, &Tool.definition/1),
         Enum.map(params.output_tools, &Tool.definition/1)},
      output: Map.take(params, @output_fields),
      history: messages
    }
  end

  defp without_generated_metadata(%Request{} = message) do
    parts =
      Enum.map(message.parts, fn
        %Part.User{} = part -> %{part | timestamp: nil}
        part -> part
      end)

    %{message | parts: parts, run_id: nil, timestamp: nil}
  end

  defp without_generated_metadata(%Response{} = message), do: %{message | timestamp: nil}

  defp compare(left, right, context, mode) do
    for section <- [:system, :tools, :output], left[section] !== right[section] do
      flunk("#{context} changed #{inspect(section)}")
    end

    if index = history_change(left.history, right.history, mode, 1) do
      flunk("#{context} changed :history at message #{index} (1-based)")
    end
  end

  defp history_change([], [], _, _), do: nil
  defp history_change([], _, :prefix, _), do: nil

  defp history_change([left | before], [right | after_message], mode, index) when left === right,
    do: history_change(before, after_message, mode, index + 1)

  defp history_change(_, _, _, index), do: index
end
