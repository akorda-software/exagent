defmodule ExAgent.Test.OpenModelQualification do
  @moduledoc false

  alias ExAgent.{RequestError, RunError, Tool, UsageLimits}
  alias ExAgent.Message.Part.ToolReturn
  alias ExAgent.Models.ReqLLM, as: Adapter
  alias ExAgent.Qualification.Probe
  alias ReqLLM.Streaming.SSE

  # Task 12 of the skills scorecard, with the model and endpoint supplied by P1.
  @tool "lookup_stock"
  @prompt "Check stock for RIVET-42 at warehouse 3."
  @arguments %{"sku" => "RIVET-42", "warehouse" => 3}
  @receipt "Warehouse 3 has 17 units."
  @answer "RIVET-42 is available in warehouse 3 (17 units)."
  @schema %{
    type: "object",
    properties: %{sku: %{type: "string"}, warehouse: %{type: "integer"}},
    required: ["sku", "warehouse"],
    additionalProperties: false
  }
  @modes ~w(buffered stream)
  @failures ~w(flattened double_envelope truncated invalid_envelope)
  @classes @failures ++ ~w(correct wrong_tool no_call unobserved)

  def run(route, relay_url, repetitions, path) do
    File.open!(path, [:write], fn file ->
      for mode <- @modes, sample <- 1..repetitions do
        base_url = "#{relay_url}/stock/#{mode}/#{sample}/v1"
        model = Adapter.new(model: route, base_url: base_url, total_timeout: 60_000)
        model = Adapter.environment_credentials(model)
        oracle = probe(model, mode)
        IO.puts(file, Jason.encode!(%{mode: mode, sample: sample, oracle: oracle}))
      end
    end)
  end

  defp probe(model, mode) do
    effects = :atomics.new(1, [])

    tool =
      Tool.new(
        name: @tool,
        description: "Look up the stock quantity for a SKU at a warehouse.",
        parameters_json_schema: @schema,
        takes_ctx: false,
        max_retries: 0,
        call: fn _ ->
          :atomics.add(effects, 1, 1)
          @receipt
        end
      )

    agent =
      ExAgent.new(
        model: model,
        tools: [tool],
        model_settings: [max_tokens: 512],
        max_steps: 2,
        usage_limits: %UsageLimits{request_limit: 2, tool_calls_limit: 1}
      )

    result = execute(agent, mode)
    result |> check() |> Map.put(:effects, :atomics.get(effects, 1))
  end

  defp execute(agent, "buffered"), do: ExAgent.run(agent, @prompt)

  defp execute(agent, "stream") do
    ExAgent.run_stream(agent, @prompt)
    |> Enum.reduce(:missing_terminal, fn
      {:result, result}, _ -> {:ok, result}
      {:error, error}, _ -> {:error, error}
      _, result -> result
    end)
  end

  defp check({:ok, result}) do
    calls = Probe.calls(result.messages)
    returns = Probe.returns(result.messages)

    receipt_matches =
      case {calls, returns} do
        {[%{tool_name: @tool, args: @arguments, tool_call_id: id}],
         [%ToolReturn{tool_name: @tool, content: @receipt, tool_call_id: id, status: :succeeded}]} ->
          is_binary(id) and id != ""

        _ ->
          false
      end

    %{
      status: result.status,
      tool_calls: result.tool_calls,
      receipt_matches: receipt_matches,
      final_text_exact: result.output == @answer
    }
  end

  defp check({:error, %RunError{reason: {:model_request_failed, %RequestError{reason: reason}}}}),
    do: check_error(reason)

  defp check({:error, %RunError{reason: reason}}), do: check_error(reason)
  defp check(_), do: check_error(:missing_terminal)

  defp check_error({:incomplete_response, finish}),
    do: %{status: :error, reason: :incomplete_response, finish: finish}

  defp check_error(reason) when is_atom(reason), do: %{status: :error, reason: reason}
  defp check_error(_), do: %{status: :error, reason: :run_failed}

  def report(repetitions, oracle_path, wire_path, trials_path) do
    oracles = Map.new(records(oracle_path), &{sample_key(&1), &1["oracle"]})

    journal =
      wire_path
      |> records()
      |> Enum.group_by(&sample_key/1, fn record ->
        %{
          followup: record["followup"],
          tool_results: record["tool_results"],
          response: observe(record)
        }
      end)

    rows =
      File.open!(trials_path, [:write], fn file ->
        for mode <- @modes, sample <- 1..repetitions do
          key = {mode, sample}
          row = trial(mode, sample, oracles[key], Map.get(journal, key, []))
          IO.puts(file, Jason.encode!(row))
          row
        end
      end)

    %{
      total: summarize(rows),
      modes: Map.new(@modes, &{&1, summarize(Enum.filter(rows, fn row -> row.mode == &1 end))})
    }
  end

  defp records(path), do: path |> File.stream!() |> Stream.map(&Jason.decode!/1)
  defp sample_key(row), do: {row["mode"], row["sample"]}

  defp trial(mode, sample, oracle, records) do
    {initials, followups} = Enum.split_with(records, &(not &1.followup))

    initial =
      case initials do
        [record] -> record.response
        _ -> unobserved(nil)
      end

    matched_receipt =
      case {initial.calls, followups} do
        {[%{id: id, class: "correct"}],
         [%{tool_results: [%{"tool_call_id" => id, "content" => @receipt}]}]} ->
          is_binary(id) and id != ""

        _ ->
          false
      end

    passed =
      matched_receipt and
        match?(
          %{
            "status" => "succeeded",
            "tool_calls" => 1,
            "effects" => 1,
            "receipt_matches" => true,
            "final_text_exact" => true
          },
          oracle
        )

    %{
      mode: mode,
      sample: sample,
      oracle: oracle,
      oracle_passed: passed,
      followup_receipt_matched: matched_receipt,
      initial: initial,
      followups: Enum.map(followups, & &1.response)
    }
  end

  defp summarize(rows) do
    counts = Enum.frequencies(for row <- rows, call <- row.initial.calls, do: call.class)
    counts = Map.new(@classes, &{&1, Map.get(counts, &1, 0)})
    failures = Enum.sum(Map.take(counts, @failures) |> Map.values())
    observed = failures + counts["correct"] + counts["wrong_tool"]

    %{
      trials: length(rows),
      observed_calls: observed,
      counts: counts,
      unobserved: counts["unobserved"],
      envelope_failures: failures,
      envelope_failure_rate: rate(failures, observed),
      envelope_valid_rate: rate(observed - failures, observed),
      oracle_passes: Enum.count(rows, & &1.oracle_passed),
      oracle_missing: Enum.count(rows, &is_nil(&1.oracle))
    }
  end

  defp rate(_, 0), do: nil
  defp rate(numerator, denominator), do: numerator / denominator

  defp observe(%{"status" => 200, "mode" => "buffered", "complete" => true, "body" => body}) do
    case Jason.decode(body) do
      {:ok, %{"choices" => [%{"message" => message, "finish_reason" => finish}]}}
      when is_map(message) and is_binary(finish) ->
        observed(finish, message["tool_calls"] || [])

      _ ->
        unobserved(200)
    end
  end

  defp observe(%{"status" => 200, "mode" => "stream", "body" => body}) do
    choices = for %{data: %{"choices" => [choice]}} <- SSE.parse_sse_binary(body), do: choice
    finish = Enum.find_value(Enum.reverse(choices), & &1["finish_reason"])

    if is_binary(finish) do
      calls =
        choices
        |> Enum.flat_map(fn choice ->
          Enum.with_index(get_in(choice, ["delta", "tool_calls"]) || [])
        end)
        |> Enum.group_by(fn {call, index} -> call["index"] || index end, &elem(&1, 0))
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.map(fn {_index, parts} -> assemble(parts) end)

      observed(finish, calls)
    else
      unobserved(200)
    end
  end

  defp observe(record), do: unobserved(record["status"])

  defp assemble(parts) do
    id = Enum.find_value(parts, & &1["id"])

    names =
      for part <- parts, name = get_in(part, ["function", "name"]), is_binary(name), do: name

    args =
      for part <- parts, args = get_in(part, ["function", "arguments"]), args != nil, do: args

    arguments =
      case args do
        [one] -> one
        fragments -> if Enum.all?(fragments, &is_binary/1), do: IO.iodata_to_binary(fragments)
      end

    %{
      "id" => id,
      "function" => %{"name" => Enum.join(Enum.dedup(names)), "arguments" => arguments}
    }
  end

  defp observed(finish, []) do
    %{http_status: 200, finish: finish, calls: [%{class: "no_call"}]}
  end

  defp observed(finish, calls) when is_list(calls) do
    %{http_status: 200, finish: finish, calls: Enum.map(calls, &classify(&1, finish))}
  end

  defp observed(_, _), do: unobserved(200)

  defp unobserved(status),
    do: %{http_status: status, finish: nil, calls: [%{class: "unobserved"}]}

  defp classify(%{"function" => function} = call, finish) when is_map(function) do
    name = function["name"]
    arguments = function["arguments"]

    class =
      case if(finish == "length", do: "truncated", else: envelope(arguments)) do
        "correct" when name != @tool -> "wrong_tool"
        class -> class
      end

    %{class: class, id: call["id"], name: name, arguments: arguments}
  end

  defp classify(_, _), do: %{class: "invalid_envelope"}

  defp envelope(arguments) when is_binary(arguments) and arguments != "" do
    case Tool.JSON.decode_unique(arguments) do
      {:ok, decoded} ->
        shape(decoded)

      {:error, %Jason.DecodeError{position: end_at}} when end_at == byte_size(arguments) ->
        "truncated"

      {:error, _} ->
        "invalid_envelope"
    end
  end

  defp envelope(arguments), do: shape(arguments)

  defp shape(%{"arguments" => %{"arguments" => nested} = inner} = outer)
       when map_size(outer) == 1 and map_size(inner) == 1 and is_map(nested),
       do: "double_envelope"

  defp shape(%{"arguments" => args} = outer) when map_size(outer) == 1 and is_map(args),
    do: "correct"

  defp shape(args) when is_map(args) and not is_map_key(args, "arguments"), do: "flattened"
  defp shape(_), do: "invalid_envelope"
end

case System.argv() do
  ["run", route, relay_url, repetitions, oracle] ->
    ExAgent.Test.OpenModelQualification.run(
      route,
      relay_url,
      String.to_integer(repetitions),
      oracle
    )

  ["report", repetitions, oracle, wire, trials] ->
    report =
      ExAgent.Test.OpenModelQualification.report(
        String.to_integer(repetitions),
        oracle,
        wire,
        trials
      )

    IO.puts(Jason.encode!(report))
end
