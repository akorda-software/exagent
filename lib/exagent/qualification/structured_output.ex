defmodule ExAgent.Qualification.StructuredOutput do
  @moduledoc false

  alias ExAgent.{ModelProfile, Output, Qualification, RunError, UsageLimits}
  alias ExAgent.Message.Part.System, as: SystemPart

  @attempts 2
  @flat %{
    type: "object",
    properties: %{label: %{type: "string"}, count: %{type: "integer"}},
    required: ["label", "count"],
    additionalProperties: false
  }
  @nested %{
    type: "object",
    properties: %{
      record: %{
        type: "object",
        properties: %{label: %{type: "string"}, note: %{type: ["string", "null"]}},
        required: ["label"],
        additionalProperties: false
      }
    },
    required: ["record"],
    additionalProperties: false
  }
  @enum %{
    type: "object",
    properties: %{
      state: %{type: "string", enum: ["ready", "waiting"], description: "Review state"}
    },
    required: ["state"],
    additionalProperties: false
  }
  @object_list %{
    type: "object",
    properties: %{items: %{type: "array", items: @flat}},
    required: ["items"],
    additionalProperties: false
  }

  def plan(profile) do
    for {schema, output, example} <- scenarios(),
        mode <- [:tool, :native, :prompted],
        format <- [:json_schema, :compact],
        repair <- [:none, :lenient],
        strict <- [false, true] do
      id =
        Enum.join([schema, mode, format, repair, if(strict, do: "strict", else: "default")], "_")

      row = %{
        id: id,
        schema: schema,
        mode: mode,
        schema_format: format,
        repair: repair,
        strict: strict
      }

      {row, output, example, unavailable(row, profile)}
    end
  end

  def request_limit(plan), do: Enum.count(plan, &is_nil(elem(&1, 3))) * @attempts

  def run(plan, model, marker, tokens) do
    Enum.map(plan, fn
      {row, output, example, nil} -> run_cell(row, output, example, model, marker, tokens)
      {row, _, _, reason} -> format(row, :not_applicable, reason)
    end)
  end

  defp scenarios do
    flat = %{"label" => "lantern", "count" => 7}

    [
      {:flat, @flat, flat},
      {:nested_optional, @nested, %{"record" => %{"label" => "lumen", "note" => nil}}},
      {:enum, @enum, %{"state" => "ready"}},
      {:union, [Output.tool(@flat, name: "record"), Output.tool(@enum, name: "review")], flat},
      {:object_list, @object_list, %{"items" => [flat, %{"label" => "candle", "count" => 2}]}}
    ]
  end

  defp unavailable(%{schema_format: :compact, mode: mode}, _) when mode != :prompted,
    do: :compact_requires_prompted

  defp unavailable(%{schema: :union, mode: :native}, _), do: :native_union_unsupported
  defp unavailable(%{mode: :tool}, %{supports_tools: false}), do: :tools_unsupported

  defp unavailable(%{mode: :native}, %{supports_json_schema_output: false}),
    do: :native_output_unsupported

  defp unavailable(%{strict: true, mode: mode}, profile) do
    unless mode in ModelProfile.strict_output_modes(profile), do: :strict_output_unsupported
  end

  defp unavailable(_, _), do: nil

  defp run_cell(row, output, example, model, root_marker, tokens) do
    agent =
      ExAgent.new(
        model: model,
        output: output,
        output_mode: row.mode,
        output_schema_format: row.schema_format,
        output_repair: row.repair,
        output_strict: row.strict,
        model_settings: [max_tokens: tokens],
        max_steps: @attempts,
        output_retries: @attempts - 1,
        usage_limits: %UsageLimits{request_limit: @attempts, tool_calls_limit: 0}
      )

    marker = "#{root_marker} structured_output #{row.id}"
    prompt = row |> prompt(example) |> Qualification.with_marker(marker)
    bytes = instruction_bytes(agent, prompt)
    start = System.monotonic_time(:millisecond)

    {outcome, requests} =
      Qualification.observe_requests(marker, :atomics.new(1, []), fn ->
        ExAgent.run(agent, prompt)
      end)

    elapsed = System.monotonic_time(:millisecond) - start

    row
    |> result(outcome, requests)
    |> Map.merge(%{requests: requests, schema_instruction_bytes: bytes, latency_ms: elapsed})
  end

  defp prompt(%{schema: :union, mode: :prompted}, example),
    do: "Return this object: " <> Jason.encode!(%{"record" => example})

  defp prompt(%{schema: :union, mode: :tool}, example),
    do: "Call record with these fields: " <> Jason.encode!(example)

  defp prompt(%{mode: :tool}, example),
    do: "Call final_result with these fields: " <> Jason.encode!(example)

  defp prompt(_, example), do: "Return this object: " <> Jason.encode!(example)

  defp instruction_bytes(%{output_mode: :prompted} = agent, prompt) do
    {:ok, %{system_parts: parts}} = ExAgent.preview_request(agent, prompt)

    Enum.sum(
      for %SystemPart{content: content} <- parts, is_binary(content), do: byte_size(content)
    )
  end

  defp instruction_bytes(_, _), do: 0

  defp result(row, {:ok, %{request_count: count} = result}, count) when count in 1..@attempts do
    kinds = if result.output_repair, do: result.output_repair.kinds, else: []
    first? = count == 1 and kinds == []

    code =
      cond do
        first? -> :valid_first_attempt
        kinds != [] -> :valid_after_repair
        true -> :valid_after_retry
      end

    row
    |> format(:pass, code)
    |> Map.merge(%{
      first_attempt_valid: first?,
      repaired_valid: kinds != [],
      repair_kinds: kinds,
      retries: count - 1
    })
  end

  defp result(row, {:error, %RunError{reason: reason, partial: partial}}, _requests) do
    count = if partial, do: partial.request_count, else: 0
    row |> format(:fail, run_diagnostic(reason)) |> Map.put(:retries, max(count - 1, 0))
  end

  defp result(row, {:ok, _}, _), do: format(row, :fail, :request_count_mismatch)

  defp run_diagnostic({:output_retries_exhausted, _}), do: %{code: :output_retries_exhausted}
  defp run_diagnostic(reason), do: Qualification.run_diagnostic(reason)

  defp format(row, status, code) do
    Map.merge(row, %{
      status: status,
      first_attempt_valid: false,
      repaired_valid: false,
      repair_kinds: [],
      retries: 0,
      schema_instruction_bytes: 0,
      latency_ms: 0,
      requests: 0,
      diagnostic: if(is_map(code), do: code, else: %{code: code})
    })
  end
end
