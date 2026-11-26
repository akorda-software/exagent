defmodule G3.Wave28 do
  import ExUnit.Assertions
  alias ExAgent.{ModelSettings, Models, UsageLimits}
  alias ExAgent.Message.Usage

  # Fixed reservations in microdollars, including a margin over catalogue
  # pricing for these short synthetic inputs. All agent paths have a request
  # limit, stock retries are zero, and the direct probes have a fixed call
  # count (Judge can repeat a malformed verdict once). Reservations are never
  # credited back within a run, even when usage is missing.
  @models %{
    "openai:gpt-6.2-sol" =>
      {"OPENAI_API_KEY", [reasoning_effort: "medium"], 768, 50_000, %{"openai_prefix" => 5}},
    "anthropic:claude-fable-5-2" =>
      {"ANTHROPIC_API_KEY", [reasoning_mode: :enabled, reasoning_effort: "high"], 768, 50_000,
       %{"fable_search" => 3, "fable_skill" => 3, "fable_summary" => 4}},
    "openai:gpt-6-luna" =>
      {"OPENAI_API_KEY", [reasoning_effort: "low"], 1024, 10_000,
       %{
         "classifier" => 1,
         "judge_approval" => 4,
         "wrap_up" => 2,
         "code_mode" => 2,
         "stream_guard" => 2,
         "recovery" => 1
       }},
    "anthropic:claude-haiku-5-5" =>
      {"ANTHROPIC_API_KEY", [reasoning_mode: :disabled], 512, 10_000,
       %{"judge_approval" => 4, "wrap_up" => 2, "code_mode" => 2}},
    "google:gemini-3.5-flash-lite" =>
      {"GOOGLE_API_KEY", [reasoning_effort: "low"], 2048, 10_000,
       %{"judge_approval" => 4, "wrap_up" => 2, "code_mode" => 2}},
    "openai/gpt-5.4-nano" => {"OPENROUTER_API_KEY", [], 256, 10_000, %{"budget" => 1}}
  }
  @events Enum.map([:start, :stop, :exception, :retry], &[:req_llm, :request, &1])
  @prefix [:exagent, :model, :reasoning_prefix, :reset]

  def prepare!(config) do
    %{
      "model" => model,
      "cases" => names,
      "artifacts" => artifacts,
      "max_admissions" => max_admissions,
      "budget_usd" => budget_usd,
      "live" => live
    } = config

    {key, opts, max_tokens, unit, supported} = Map.fetch!(@models, model)
    assert names != [] and names == Enum.uniq(names)
    assert Enum.all?(names, &Map.has_key?(supported, &1)), "unknown or inapplicable case"
    reservations = Map.take(supported, names)
    admissions = reservations |> Map.values() |> Enum.sum()
    reserved = Decimal.div(admissions * unit, 1_000_000)
    assert admissions <= max_admissions and max_admissions <= 18

    {cap, ""} = Decimal.parse(budget_usd)
    assert Decimal.compare(reserved, cap) != :gt

    assert Decimal.compare(cap, if(model == "anthropic:claude-fable-5-2", do: "0.50", else: 3)) !=
             :gt

    spec = if model == "openai/gpt-5.4-nano", do: "openrouter:" <> model, else: model
    assert to_string(Application.spec(:req_llm, :vsn)) == "1.31.0"
    assert {:ok, %{cost: %{input: input, output: output}} = target} = ReqLLM.model(spec)
    assert input > 0 and output > 0

    if model == "anthropic:claude-fable-5-2" do
      assert %{input: 8.0, output: 40.0, cache_read: 0.2, cache_write: 10.0} = target.cost
    end

    manifest = %{
      live: live,
      model: model,
      catalog: to_string(Application.spec(:llm_db, :vsn)),
      req_llm: to_string(Application.spec(:req_llm, :vsn)),
      price_usd_per_mtok: target.cost,
      source: G3.Source.fingerprint(),
      requested_cases: names,
      reserved_admissions: reservations,
      max_admissions: max_admissions,
      budget_usd: budget_usd,
      reserved_usd: Decimal.to_string(reserved, :normal),
      max_output_tokens: max_tokens,
      time_utc: DateTime.utc_now()
    }

    :ok = File.mkdir(artifacts)
    File.write!(Path.join(artifacts, "manifest.json"), Jason.encode!(manifest, pretty: true))

    %{
      live: live,
      spec: spec,
      opts: opts,
      key: if(live, do: System.fetch_env!(key), else: nil),
      max_tokens: max_tokens,
      names: names,
      artifacts: artifacts,
      reservations: reservations,
      unit: unit
    }
  end

  def model(config, opts \\ []) do
    defaults = [model: config.spec, api_key: config.key, total_timeout: 40_000] ++ config.opts
    Models.ReqLLM.new(Keyword.merge(defaults, opts))
  end

  def agent(config, requests, opts \\ []) do
    defaults = [
      model: model(config),
      model_settings: [max_tokens: config.max_tokens],
      usage_limits: %UsageLimits{request_limit: requests, tool_calls_limit: 3},
      output_retries: 0,
      max_history_bytes: 32_768
    ]

    ExAgent.new(Keyword.merge(defaults, opts))
  end

  def request(config, model, history) do
    assert byte_size(ExAgent.Message.to_json(history)) <= 16_384

    ExAgent.Model.request(
      model,
      history,
      %ModelSettings{max_tokens: config.max_tokens},
      %ExAgent.ModelRequestParameters{}
    )
  end

  def run(config, name, qualify) do
    max_admissions = Map.fetch!(config.reservations, name)
    {:ok, observations} = Agent.start_link(fn -> [] end)
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach_many(handler, @events ++ [@prefix], &__MODULE__.observe/4, observations)

    try do
      if config.live do
        evidence = qualify.(name, config, observations)
        calls = requests(observations)
        assert length(calls) in 1..max_admissions
        assert Enum.all?(calls, &(&1.retries == 0))
        assert Enum.all?(calls, &(&1.model == elem(ReqLLM.model(config.spec), 1).id))
        record(config, name, :passed, max_admissions, calls, evidence)
      else
        record(config, name, :planned, max_admissions, [], %{})
      end
    rescue
      error ->
        record(config, name, :failed, max_admissions, requests(observations), %{})
        reraise error, __STACKTRACE__
    after
      :telemetry.detach(handler)
    end
  end

  def observe(@prefix, %{dropped_blocks: count}, %{reasons: reasons}, observations),
    do: collect(observations, {:prefix, %{dropped_blocks: count, reasons: reasons}})

  def observe([:req_llm, :request, event], _, %{model: model} = metadata, observations) do
    collect(
      observations,
      {event,
       %{
         id: metadata.request_id,
         model: model.id,
         provider: metadata.provider,
         operation: metadata.operation,
         mode: metadata.mode,
         http_status: metadata.http_status,
         finish_reason: metadata.finish_reason,
         time_to_first_chunk_ms:
           case get_in(metadata, [:streaming, :time_to_first_chunk]) do
             value when is_integer(value) ->
               System.convert_time_unit(value, :native, :millisecond)

             _ ->
               nil
           end,
         usage: stock_usage(metadata.usage)
       }}
    )
  end

  def started_on_peer(observations, id, model) do
    observe(
      [:req_llm, :request, :start],
      %{},
      %{
        model: model,
        provider: model.provider,
        request_id: id,
        operation: :chat,
        mode: :sync,
        http_status: nil,
        finish_reason: nil,
        usage: nil
      },
      observations
    )
  end

  defp collect(observations, event), do: Agent.update(observations, &[event | &1])

  def resets(observations) do
    for {:prefix, entry} <- observations |> Agent.get(& &1) |> Enum.reverse(), do: entry
  end

  def requests(observations) do
    events = observations |> Agent.get(& &1) |> Enum.reverse()

    for {:start, start} <- events do
      receipt =
        Enum.find_value(events, start, fn {type, data} ->
          if type in [:stop, :exception] and data.id == start.id, do: data
        end)

      retries = Enum.count(events, fn {type, data} -> type == :retry and data.id == start.id end)
      Map.put(receipt, :retries, retries)
    end
  end

  defp stock_usage(nil), do: %{known_usd: nil, provider_usd: nil}

  defp stock_usage(usage) do
    tokens = usage[:tokens] || usage
    provider_usd = get_in(tokens, [:provider_cost, :cost])

    %{
      input_tokens: tokens[:input_tokens] || tokens[:input],
      output_tokens: tokens[:output_tokens] || tokens[:output],
      cache_read_tokens: tokens[:cached_tokens] || tokens[:cached_input],
      cache_write_tokens: tokens[:cache_creation_tokens] || tokens[:cache_creation],
      known_usd: provider_usd || usage[:total_cost] || usage[:cost],
      provider_usd: provider_usd
    }
  end

  def usage(%Usage{} = usage) do
    %{
      input_tokens: usage.input_tokens,
      output_tokens: usage.output_tokens,
      cost: usage.accounting["cost"]
    }
  end

  defp record(config, name, status, admissions, requests, evidence) do
    amounts = Enum.flat_map(requests, fn call -> List.wrap(call.usage.known_usd) end)

    result = %{
      case: name,
      status: status,
      model: config.spec |> then(&ReqLLM.model/1) |> elem(1) |> Map.fetch!(:id),
      reserved_usd: Decimal.to_string(Decimal.div(admissions * config.unit, 1_000_000), :normal),
      source_of_known_usd: "stock price estimate unless provider_usd is present",
      known_usd: if(amounts != [], do: Enum.sum(amounts)),
      priced_requests: length(amounts),
      requests: requests,
      evidence: evidence
    }

    File.write!(Path.join(config.artifacts, "results.jsonl"), Jason.encode!(result) <> "\n", [
      :append
    ])

    IO.puts(Jason.encode!(result))
  end
end
