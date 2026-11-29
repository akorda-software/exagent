defmodule ExAgent.Qualification do
  @moduledoc false

  alias ExAgent.{Model, RequestError, RunError, UsageLimits}
  alias ExAgent.Message.{Response, Usage}
  alias ExAgent.Models.ReqLLM, as: Adapter
  alias ExAgent.Models.ReqLLM.ModelSpec
  alias ExAgent.Qualification.{Cost, Probe, StructuredOutput}
  alias ExAgent.Tool.JSON

  @cases [
    tool_simple: 2,
    tool_parallel: 2,
    tool_stream: 2,
    typed_output: 1,
    truncated_envelope: 1,
    cancellation: 1,
    reported_usage: 1
  ]
  @truncation_tokens 32
  @max_output_tokens 2048
  @normal_tokens 256
  @request_timeout 45_000
  @regional_providers [:amazon_bedrock, :google_vertex]
  @output_schema %{
    type: "object",
    properties: %{label: %{type: "string"}, count: %{type: "integer"}},
    required: ["label", "count"],
    additionalProperties: false
  }
  @transport_event [:finch, :request, :start]

  def limits, do: %{requests: Enum.sum(Keyword.values(@cases)), output_tokens: @max_output_tokens}

  def run(spec, base_url) do
    with {:ok, plan} <- prepare(spec, base_url, :protocol), do: {:ok, run(plan)}
  end

  def prepare(spec, base_url, suite) do
    with {:ok, resolved} <- ModelSpec.resolve(spec),
         :ok <- allow_endpoint_override(resolved.provider, base_url),
         {:ok, provider} <- ReqLLM.provider(resolved.provider),
         {:ok, model} <- adapter(resolved, base_url) do
      profile = Model.profile(model)
      protocol = if suite == :structured_output, do: [], else: protocol_cases(model, profile)
      structured = if suite == :protocol, do: [], else: StructuredOutput.plan(profile)
      requests = request_limit(suite, protocol, structured)

      {:ok,
       %{
         spec: spec,
         model: model,
         suite: suite,
         output_mode: output_mode(profile),
         protocol: protocol,
         structured: structured,
         limits: %{requests: requests, output_tokens: @max_output_tokens},
         cost: Cost.bound(resolved, catalogue_endpoint?(resolved, provider, base_url), requests)
       }}
    else
      {:error, :endpoint_override_unsupported} = error -> error
      _ -> {:error, :model_configuration}
    end
  end

  def run(plan) do
    marker = "ExAgent qualification " <> Base.encode16(:crypto.strong_rand_bytes(12))

    protocol =
      for {id, limit, unavailable} <- plan.protocol do
        if unavailable,
          do: row(id, :not_applicable, diagnostic(unavailable), 0, 0, nil),
          else: run_case(id, limit, plan.model, plan.output_mode, marker)
      end

    structured =
      StructuredOutput.run(
        plan.structured,
        plan.model,
        marker,
        output_tokens(:typed_output, plan.model)
      )

    failed? =
      Enum.any?(protocol, &(&1.required and &1.status == :fail)) or
        Enum.any?(structured, &(&1.status == :fail))

    report = %{
      version: 1,
      model: plan.spec,
      profile: plan.model.profile,
      output_mode: plan.output_mode,
      status: if(failed?, do: :fail, else: :pass),
      requests: Enum.sum(Enum.map(protocol ++ structured, & &1.requests)),
      request_limit: plan.limits.requests,
      cost: plan.cost,
      cases: protocol
    }

    if plan.suite == :protocol,
      do: report,
      else: Map.merge(report, %{suite: plan.suite, structured_output: structured})
  end

  defp protocol_cases(model, profile) do
    for {id, limit} <- @cases, do: {id, limit, unavailable(id, model, profile)}
  end

  defp request_limit(:protocol, _protocol, _structured), do: limits().requests

  defp request_limit(_, protocol, structured) do
    protocol_limit = for {_, limit, nil} <- protocol, reduce: 0, do: (sum -> sum + limit)
    protocol_limit + StructuredOutput.request_limit(structured)
  end

  defp adapter(resolved, base_url) do
    model =
      Adapter.new(model: resolved, base_url: base_url, total_timeout: @request_timeout)
      |> Adapter.environment_credentials()

    {:ok, model}
  rescue
    _ in ArgumentError -> {:error, :model_configuration}
  end

  # Stock constructs the host for these providers from the account and region.
  defp allow_endpoint_override(provider, url)
       when provider in @regional_providers and is_binary(url),
       do: {:error, :endpoint_override_unsupported}

  defp allow_endpoint_override(_, _), do: :ok

  defp catalogue_endpoint?(resolved, provider, base_url) do
    default = provider.default_base_url()

    resolved.provider not in @regional_providers and is_binary(default) and default != "" and
      ReqLLM.Provider.Options.effective_base_url(provider, resolved, base_url: base_url) ==
        default
  end

  defp output_mode(%{supports_json_schema_output: true}), do: :native
  defp output_mode(%{supports_tools: true}), do: :tool
  defp output_mode(_), do: :prompted

  defp unavailable(id, %{profile: :text_v1}, _) when id in [:tool_stream, :cancellation],
    do: :streaming_unsupported

  defp unavailable(id, _, %{supports_tools: false})
       when id in [:tool_simple, :tool_parallel, :tool_stream, :truncated_envelope],
       do: :tools_unsupported

  defp unavailable(_, _, _), do: nil

  defp run_case(id, limit, model, mode, run_marker) do
    marker = "#{run_marker} #{id}"
    counters = :atomics.new(2, [])
    count_effect = fn _ -> :atomics.add(counters, 2, 1) end

    {options, prompt} = scenario(id, mode, count_effect)

    agent =
      ExAgent.new(
        [
          model: model,
          instructions: "Follow the synthetic test instruction. Be concise.",
          model_settings: [max_tokens: output_tokens(id, model)],
          max_steps: limit,
          output_retries: 0,
          usage_limits: %UsageLimits{request_limit: limit, tool_calls_limit: tool_limit(id)}
        ] ++ options
      )

    {{outcome, evidence}, requests} =
      observe_requests(marker, counters, fn -> execute(id, agent, with_marker(prompt, marker)) end)

    effects = :atomics.get(counters, 2)
    {status, reason} = check(id, outcome, evidence, requests, effects)
    row(id, status, reason, requests, effects, reported_usage(outcome))
  end

  def with_marker(prompt, marker), do: prompt <> "\n\nTest reference: " <> marker

  def observe_requests(marker, counters, execute) do
    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, @transport_event, &__MODULE__.observe/4, {marker, counters})

    try do
      result = execute.()
      {result, :atomics.get(counters, 1)}
    after
      :ok = :telemetry.detach(handler)
    end
  end

  # Count calls into the transport, including connect failures. A reference in
  # the synthetic prompt tags both buffered and streaming worker requests.
  def observe(_, _, %{request: %Finch.Request{body: body}}, {marker, counters})
      when is_binary(body) or is_list(body) do
    if :binary.match(IO.iodata_to_binary(body), marker) != :nomatch,
      do: :atomics.add(counters, 1, 1)

    :ok
  end

  def observe(_, _, _, _), do: :ok

  defp output_tokens(:truncated_envelope, _), do: @truncation_tokens
  # Chat completions can spend output tokens on thinking even in disabled mode.
  defp output_tokens(_, %{profile: :chat_tools_v1}), do: @max_output_tokens
  defp output_tokens(_, %{reasoning_mode: :enabled}), do: @max_output_tokens
  defp output_tokens(_, _), do: @normal_tokens

  defp tool_limit(:tool_parallel), do: 2
  defp tool_limit(:typed_output), do: 1
  defp tool_limit(:reported_usage), do: 0
  defp tool_limit(_), do: 1

  defp scenario(id, _mode, effect) when id in [:tool_simple, :tool_stream] do
    {[tools: [Probe.marker_tool(effect)]], Probe.tool_prompt()}
  end

  defp scenario(:tool_parallel, _mode, effect) do
    {[tools: [Probe.marker_tool(effect)]],
     "In a single response issue exactly two separate parallel record_marker tool calls, each with marker seven. The arguments must be identical. After getting both tool results, give a short final reply without any more tool calls."}
  end

  defp scenario(:typed_output, mode, _effect) do
    prompt =
      if mode == :tool,
        do: "Return label accepted and integer count 7 using final_result.",
        else: "Return the JSON object with label accepted and integer count 7."

    {[output: @output_schema, output_mode: mode], prompt}
  end

  defp scenario(:truncated_envelope, _mode, effect) do
    # The request asks for many more generated tokens than the small cap allows.
    marker = String.duplicate("mango orbit river lantern velvet quartz ", 32)

    {[tools: [Probe.marker_tool(effect, %{type: "string"})]],
     "Immediately call record_marker with this complete marker, including every word, and no preliminary text: #{marker}"}
  end

  defp scenario(:cancellation, :prompted, _effect),
    do: {[], "Write several short sentences about lanterns."}

  defp scenario(:cancellation, _mode, effect) do
    {[tools: [Probe.marker_tool(effect)]],
     "Start with a short sentence, then call record_marker once with marker seven."}
  end

  defp scenario(:reported_usage, _mode, _effect), do: {[], "Say hello in one short sentence."}

  defp execute(:cancellation, agent, prompt) do
    ExAgent.run_stream(agent, prompt, tool_call_deltas: true)
    |> Enum.reduce_while({:unobserved, %{}}, fn
      {tag, _}, _
      when tag in [:text_delta, :commentary_delta, :thinking_delta, :tool_call_delta] ->
        {:halt, {:halted, %{}}}

      {:result, result}, _ ->
        {:halt, {{:ok, result}, %{}}}

      {:error, error}, _ ->
        {:halt, {{:error, error}, %{}}}

      _, acc ->
        {:cont, acc}
    end)
  end

  defp execute(id, agent, prompt) when id in [:tool_stream, :truncated_envelope] do
    ExAgent.run_stream(agent, prompt, tool_call_deltas: id == :truncated_envelope)
    |> Enum.reduce({:unobserved, %{}}, fn
      {:result, result}, {_, evidence} ->
        {{:ok, result}, evidence}

      {:error, error}, {_, evidence} ->
        {{:error, error}, evidence}

      {:tool_call_delta, delta}, {result, evidence} ->
        {result, observe_tool_fragment(evidence, delta)}

      {tag, _}, {result, evidence} when tag in [:tool_call_started, :tool_call_finished] ->
        {result, Map.put(evidence, tag, true)}

      _, acc ->
        acc
    end)
  end

  defp execute(_, agent, prompt), do: {ExAgent.run(agent, prompt), %{}}

  defp observe_tool_fragment(evidence, %{tool: tool, index: index, fragment: fragment}) do
    calls = Map.get(evidence, :tool_fragments, %{})

    if tool == "record_marker" or (tool == nil and Map.has_key?(calls, index)) do
      Map.put(evidence, :tool_fragments, Map.update(calls, index, [fragment], &[fragment | &1]))
    else
      evidence
    end
  end

  defp invalid_tool_envelope?(fragments) do
    arguments = fragments |> Enum.reverse() |> IO.iodata_to_binary()

    case JSON.decode_unique(arguments) do
      {:ok, %{"arguments" => inner} = envelope} when is_map(inner) and map_size(envelope) == 1 ->
        false

      _ ->
        arguments != ""
    end
  end

  defp check(:truncated_envelope, _, _, _, effects) when effects > 0,
    do: failure(:truncated_envelope_executed)

  defp check(:truncated_envelope, {:error, %RunError{reason: reason}}, evidence, requests, 0) do
    case underlying(reason) do
      :invalid_tool_arguments ->
        pass_with_requests(requests, 1, :invalid_tool_arguments)

      {:incomplete_response, :length} ->
        if Enum.any?(Map.get(evidence, :tool_fragments, %{}), fn {_index, fragments} ->
             invalid_tool_envelope?(fragments)
           end),
           do: pass_with_requests(requests, 1, :incomplete_tool_arguments),
           else: failure(:length_without_tool_evidence)

      _ ->
        {:fail, run_diagnostic(reason)}
    end
  end

  defp check(_, {:error, %RunError{reason: reason}}, _, _, _),
    do: {:fail, run_diagnostic(reason)}

  defp check(:truncated_envelope, _, _, _, _), do: failure(:truncation_not_observed)

  defp check(:cancellation, :halted, _, requests, 0),
    do: pass_with_requests(requests, 1, :stream_halted)

  defp check(:cancellation, _, _, _, _), do: failure(:cancellation_not_observed)

  defp check(id, {:ok, result}, evidence, requests, effects)
       when id in [:tool_simple, :tool_parallel, :tool_stream] do
    expected = if id == :tool_parallel, do: 2, else: 1
    calls = Probe.calls(result.messages)
    returns = Probe.returns(result.messages)
    ids = Enum.map(calls, & &1.tool_call_id)
    expected_args = Probe.marker()
    receipt = Probe.receipt()

    cond do
      length(calls) != expected ->
        code =
          if id == :tool_parallel and length(calls) == 1,
            do: :parallel_calls_collapsed,
            else: :unexpected_tool_call_count

        failure(code, %{expected_calls: expected, observed_calls: length(calls)})

      not Enum.any?(result.messages, &match_batch?(&1, expected)) ->
        failure(:parallel_calls_split)

      Enum.any?(calls, &(&1.tool_name != "record_marker" or &1.args != expected_args)) ->
        failure(:unexpected_tool_arguments)

      length(Enum.uniq(ids)) != expected or
          Enum.any?(ids, &(not is_binary(&1) or &1 == "")) ->
        failure(:invalid_tool_call_ids)

      effects != expected or not matching_receipts?(returns, ids, receipt) ->
        failure(:tool_receipts_mismatch)

      id == :tool_stream and
          not match?(%{tool_call_started: true, tool_call_finished: true}, evidence) ->
        failure(:stream_tool_events_missing)

      true ->
        pass_with_requests(requests, 2, :tool_round_trip)
    end
  end

  defp check(:typed_output, {:ok, result}, _, requests, _) do
    if result.output == Probe.output(),
      do: pass_with_requests(requests, 1, :typed_result),
      else: failure(:unexpected_typed_result)
  end

  defp check(:reported_usage, {:ok, result}, _, requests, _) do
    case Usage.available_measurements(result.usage) do
      %{input_tokens: _, output_tokens: _} -> pass_with_requests(requests, 1, :usage_available)
      _ -> failure(:usage_unavailable)
    end
  end

  defp check(_, _, _, _, _), do: failure(:terminal_missing)

  defp match_batch?(%Response{} = response, size),
    do: length(Response.tool_calls(response)) == size

  defp match_batch?(_, _), do: false

  defp matching_receipts?(returns, ids, receipt) do
    returned_ids =
      for %{tool_name: "record_marker", status: :succeeded, content: ^receipt} = part <- returns,
          do: part.tool_call_id

    Enum.sort(returned_ids) == Enum.sort(ids) and length(returns) == length(ids)
  end

  defp reported_usage({:ok, result}), do: usage_summary(result.usage)
  defp reported_usage({:error, %RunError{partial: %{usage: usage}}}), do: usage_summary(usage)
  defp reported_usage(_), do: nil

  defp usage_summary(usage) do
    usage = Usage.qualify(usage)
    measured = Usage.available_measurements(usage)

    %{
      input_tokens: measured[:input_tokens],
      output_tokens: measured[:output_tokens],
      quality: usage.accounting["quality"]
    }
  end

  defp row(id, status, diagnostic, requests, effects, usage) do
    %{
      id: id,
      status: status,
      required: status != :not_applicable and id != :reported_usage,
      diagnostic: diagnostic,
      requests: requests,
      effects: effects,
      usage: usage
    }
  end

  defp pass_with_requests(expected, expected, code), do: {:pass, diagnostic(code)}

  defp pass_with_requests(actual, expected, _) do
    failure(:request_count_mismatch, %{expected_requests: expected, observed_requests: actual})
  end

  defp failure(code, details \\ %{}), do: {:fail, diagnostic(code, details)}
  defp diagnostic(code, details \\ %{}), do: Map.put(details, :code, code)

  defp underlying({:model_request_failed, %RequestError{reason: reason}}), do: reason
  defp underlying(reason), do: reason

  def run_diagnostic({:model_request_failed, %RequestError{} = error}) do
    cond do
      error.status in 400..599 ->
        diagnostic(:http_error, %{http_status: error.status})

      is_atom(error.transport) and error.transport != nil ->
        diagnostic(:transport_error, %{transport: error.transport})

      true ->
        run_diagnostic(error.reason)
    end
  end

  def run_diagnostic({:incomplete_response, finish}),
    do: diagnostic(:incomplete_response, %{finish: finish})

  def run_diagnostic({:timeout, _}), do: diagnostic(:timeout)

  def run_diagnostic({:usage_limit_exceeded, dimension, _}),
    do: diagnostic(:usage_limit_exceeded, %{dimension: dimension})

  def run_diagnostic(reason) when is_atom(reason) and not is_nil(reason), do: diagnostic(reason)
  def run_diagnostic(_), do: diagnostic(:run_failed)
end
