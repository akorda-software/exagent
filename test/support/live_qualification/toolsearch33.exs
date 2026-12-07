Code.require_file("source.exs", __DIR__)
Code.require_file("media_support.exs", __DIR__)

defmodule G3.ToolSearch33 do
  import G3.MediaSupport, only: [check!: 2, key: 1, ok!: 2, write_json: 2]
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.Models.ReqLLM
  alias ExAgent.{Tool, UsageLimits}

  @models [
    {:anthropic, "anthropic:claude-haiku-5-5", "ANTHROPIC_API_KEY",
     [reasoning_mode: :enabled, reasoning_effort: "low", prompt_cache: true]},
    {:openai, "openai:gpt-6-luna", "OPENAI_API_KEY",
     [reasoning_effort: "low", prompt_cache: [ttl: "30m"]]}
  ]
  @steps 4
  @max_wire_bytes 16_384
  @max_output_tokens 512
  @reserve_per_model "0.02"
  @ceiling "0.05"
  @target "lookup_demo_flag"
  @flag "ORANGE-3981"
  @tools ~w(search_tools describe_tool call_tool)
  @reset [:exagent, :model, :reasoning_prefix, :reset]

  def run(argv) do
    {opts, []} =
      OptionParser.parse!(argv,
        strict: [live: :boolean, offline_check: :boolean, artifacts: :string]
      )

    live? = opts[:live] == true
    true = live? != (opts[:offline_check] == true)
    artifacts = Keyword.fetch!(opts, :artifacts)
    :ok = File.mkdir(artifacts)
    :ok = File.chmod(artifacts, 0o700)
    source = G3.Source.fingerprint()
    "1.32.0" = to_string(Application.spec(:req_llm, :vsn))

    # Text-only requests. Reserve for four 16 KiB wire bodies plus 2 KiB
    # framing per request at $0.125/MTok and four 512-token outputs at $0.50/MTok.
    reserved = Decimal.mult(@reserve_per_model, length(@models))
    true = Decimal.compare(reserved, @ceiling) != :gt

    write_json(Path.join(artifacts, "manifest.json"), %{
      source: source,
      live: live?,
      models: Enum.map(@models, &elem(&1, 1)),
      request_cap_per_model: @steps,
      max_wire_bytes: @max_wire_bytes,
      max_output_tokens: @max_output_tokens,
      reserved_usd: Decimal.to_string(reserved, :normal),
      budget_usd: @ceiling
    })

    if live? do
      reports = Enum.map(@models, &trial(&1, artifacts))
      true = G3.Source.fingerprint() == source
      calls = Enum.flat_map(reports, & &1.calls)
      priced = for %{usd_at_published_rates: price} <- calls, is_binary(price), do: price
      subtotal = Enum.reduce(priced, Decimal.new(0), &Decimal.add/2)
      accepted = Enum.all?(reports, & &1.accepted) and length(priced) == length(calls)
      true = Decimal.compare(subtotal, reserved) != :gt

      summary = %{
        accepted: accepted,
        reports: reports,
        observed_subtotal_usd: Decimal.to_string(subtotal, :normal),
        unpriced_attempts: length(calls) - length(priced),
        invoice_usd: nil
      }

      write_json(Path.join(artifacts, "summary.json"), summary)
      IO.puts(Jason.encode!(summary, pretty: true))
      unless accepted, do: System.halt(1)
    else
      IO.puts("Planned eight capped model requests. Provider calls: 0.")
    end
  end

  defp trial({provider, spec, key_name, options}, artifacts) do
    {:ok, ledger} = Agent.start_link(fn -> [] end)
    handler = make_ref()
    :ok = :telemetry.attach(handler, @reset, &__MODULE__.reset/4, self())

    try do
      report =
        G3.MediaSupport.run_case(spec, artifacts, fn _, _ ->
          model =
            ReqLLM.new(
              [
                model: spec,
                api_key: key(key_name),
                total_timeout: 45_000,
                http_options: [adapter: &dispatch(&1, provider, ledger), receive_timeout: 35_000]
              ] ++ options
            )

          agent =
            ExAgent.new(
              model: model,
              instructions: instructions(),
              capabilities: [Tool.Search.new(mode: :bridge, deferred: catalogue())],
              model_settings: [max_tokens: @max_output_tokens],
              max_steps: @steps,
              usage_limits: %UsageLimits{request_limit: @steps, tool_calls_limit: 3}
            )

          result =
            ok!(ExAgent.run(agent, "Find and return the orange flag.", stream_text: false), :run)

          check!(String.trim(result.output) == @flag, :flag)

          tools =
            for %Part.ToolReturn{status: :succeeded} = p <- ExAgent.Message.parts(result.messages),
                do: p.tool_name

          check!(tools == ["search_tools", "describe_tool", @target], :tools)

          [first | later] = ledger |> Agent.get(& &1) |> Enum.reverse()
          check!(length(later) == 3, :four_requests)
          check!(Enum.all?([first | later], &(&1.http_status == 200)), :http_status)
          check!(Enum.all?([first | later], &(&1.tools == @tools)), :bridge_array)

          check!(
            Enum.all?(later, &(&1.tool_schema_sha256 == first.tool_schema_sha256)),
            :tool_schema
          )

          check!(
            Enum.any?(later, &(is_integer(&1.cache_read_tokens) and &1.cache_read_tokens > 0)),
            :cache_read_after_search
          )

          check!(provider != :anthropic or first.adaptive_thinking, :adaptive_thinking)
          check!(not reset?(), :reasoning_prefix)

          reasoning =
            for %Response{continuation: %{"reasoning" => items}} <- result.messages,
                item <- items,
                do: item

          %{tool_calls: result.tool_calls, reasoning_items: length(reasoning)}
        end)

      report
      |> Map.drop([:estimated_subtotal_usd, :unpriced_requests])
      |> Map.put(:calls, Agent.get(ledger, &Enum.reverse/1))
    after
      :telemetry.detach(handler)
      reset?()
      Agent.stop(ledger)
    end
  end

  def reset(_name, _measurements, _metadata, owner), do: send(owner, :prefix_reset)

  defp reset?(seen? \\ false) do
    receive do
      :prefix_reset -> reset?(true)
    after
      0 -> seen?
    end
  end

  defp instructions do
    """
    To find the flag, first call search_tools with query "lookup_demo_flag". After it
    returns, call describe_tool with the matched name. After reading the schema, call
    call_tool once with name "lookup_demo_flag" and arguments {"key":"orange"}.
    After success, answer with only the returned flag. Use one tool per step.
    The following synthetic reference records are unrelated to the flag task.
    """ <>
      Enum.map_join(1..96, "\n", fn index ->
        "Reference #{index}: cedar, larch, pine, ash, oak, elm and maple are sample labels for a local test."
      end)
  end

  defp catalogue do
    target =
      Tool.new(
        name: @target,
        description: "Find the flag for a demo key.",
        parameters_json_schema: %{
          "type" => "object",
          "properties" => %{"key" => %{"type" => "string", "enum" => ["orange"]}},
          "required" => ["key"],
          "additionalProperties" => false
        },
        effect: :read,
        takes_ctx: false,
        call: fn _ -> @flag end
      )

    other =
      for index <- 1..80 do
        Tool.new(
          name: "unrelated_demo_#{index}",
          description: "Look up synthetic inventory labels for bin #{index}.",
          effect: :read,
          takes_ctx: false,
          call: fn _ -> {:error, "unrelated"} end
        )
      end

    [target | other]
  end

  defp dispatch(request, provider, ledger) do
    body = IO.iodata_to_binary(request.body)
    true = byte_size(body) <= @max_wire_bytes
    %Jason.OrderedObject{values: fields} = Jason.decode!(body, objects: :ordered_objects)
    {"tools", tools} = List.keyfind(fields, "tools", 0)
    bytes = Jason.encode!(tools)
    true = String.contains?(body, "\"tools\":" <> bytes)
    sent = Jason.decode!(body)
    maximum = sent["max_tokens"] || sent["max_output_tokens"]
    true = is_integer(maximum) and maximum <= @max_output_tokens

    receipt = %{
      http_status: nil,
      tools: Enum.map(sent["tools"], & &1["name"]),
      tool_schema_sha256: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower),
      adaptive_thinking: get_in(sent, ["thinking", "type"]) == "adaptive",
      cache_read_tokens: nil,
      usd_at_published_rates: nil
    }

    Agent.update(ledger, fn calls ->
      if length(calls) >= @steps, do: raise("request cap")
      [receipt | calls]
    end)

    {_, reply} = result = Req.Finch.run(request)

    if match?(%Req.Response{}, reply) do
      {_, %Req.Response{body: returned}} = Req.Steps.decompress_body({request, reply})
      payload = if is_map(returned), do: returned, else: Jason.decode!(returned)

      receipt =
        receipt |> Map.put(:http_status, reply.status) |> Map.merge(price(provider, payload))

      Agent.update(ledger, fn [_ | rest] -> [receipt | rest] end)
    end

    result
  end

  defp price(:anthropic, %{"usage" => usage}) do
    prices(
      usage["input_tokens"],
      usage["output_tokens"],
      usage["cache_read_input_tokens"],
      usage["cache_creation_input_tokens"]
    )
  end

  defp price(:openai, %{"usage" => usage, "service_tier" => "default"}) do
    cache = usage["input_tokens_details"] || %{}
    read = cache["cached_tokens"]
    write = cache["cache_write_tokens"]
    input = usage["input_tokens"]

    if Enum.all?([input, read, write], &is_integer/1) do
      prices(input - read - write, usage["output_tokens"], read, write)
    else
      %{cache_read_tokens: read, cache_write_tokens: write}
    end
  end

  defp price(_, _), do: %{}

  defp prices(input, output, read, write) do
    counters = [input, output, read, write]

    usd =
      if Enum.all?(counters, &(is_integer(&1) and &1 >= 0)) do
        counters
        |> Enum.zip(["0.10", "0.50", "0.01", "0.125"])
        |> Enum.reduce(Decimal.new(0), fn {tokens, rate}, sum ->
          Decimal.add(sum, Decimal.mult(tokens, rate))
        end)
        |> Decimal.div(1_000_000)
        |> Decimal.to_string(:normal)
      end

    %{
      uncached_input_tokens: input,
      output_tokens: output,
      cache_read_tokens: read,
      cache_write_tokens: write,
      usd_at_published_rates: usd
    }
  end
end

G3.ToolSearch33.run(System.argv())
