Code.require_file("source.exs", __DIR__)
Code.require_file("wave28.exs", __DIR__)

defmodule G3.Pricing29 do
  alias ExAgent.{Result, RunError, UsageLimits}
  alias ExAgent.Message.Usage
  alias ExAgent.Models.ReqLLM, as: Adapter

  @specification "openai:gpt-6-luna"
  @tiers [{"flex", false}, {"priority", true}]
  @max_output_tokens 256
  @events Enum.map([:start, :stop, :exception, :retry], &[:req_llm, :request, &1])

  def run!(args) do
    {opts, []} =
      OptionParser.parse!(args,
        strict: [live: :boolean, offline_check: :boolean, artifacts: :string, budget_usd: :string]
      )

    live = opts[:live] == true
    true = live != (opts[:offline_check] == true)
    artifacts = Keyword.fetch!(opts, :artifacts)
    {cap, ""} = opts |> Keyword.fetch!(:budget_usd) |> Decimal.parse()

    # One cent per admission is well above the public Luna rates even with
    # the premium tier, this short fixed text and the bounded output.
    reserved = Decimal.mult("0.01", length(@tiers))
    true = Decimal.compare(cap, reserved) != :lt and Decimal.compare(cap, "0.30") != :gt
    true = to_string(Application.spec(:req_llm, :vsn)) == "1.32.0"
    {:ok, target} = ReqLLM.model(@specification)
    :ok = File.mkdir(artifacts)

    write(artifacts, "manifest.json", %{
      source: G3.Source.fingerprint(),
      req_llm: "1.32.0",
      catalog: to_string(Application.spec(:llm_db, :vsn)),
      model: target.id,
      live: live,
      tiers: Enum.map(@tiers, &elem(&1, 0)),
      max_admissions: length(@tiers),
      max_output_tokens: @max_output_tokens,
      reserved_usd: Decimal.to_string(reserved),
      budget_usd: Decimal.to_string(cap)
    })

    key = if live, do: System.fetch_env!("OPENAI_API_KEY"), else: "synthetic"
    cases = for {tier, stream?} <- @tiers, do: {agent(key, tier), tier, stream?}

    if live do
      results =
        for {agent, tier, stream?} <- cases do
          receipt = qualify(agent, tier, stream?)
          write(artifacts, tier <> ".json", receipt)
          IO.puts(Jason.encode!(receipt))
          receipt
        end

      amounts = for %{estimated_usd: price} <- results, is_number(price), do: price
      subtotal = if amounts != [], do: Enum.sum(amounts)
      complete? = length(amounts) == length(results)

      write(artifacts, "summary.json", %{
        priced_admissions: length(amounts),
        subtotal_usd: subtotal,
        estimated_usd: if(complete?, do: subtotal)
      })

      Enum.all?(results, & &1.qualified)
    else
      IO.puts("Planned two requests with zero provider calls.")
      true
    end
  end

  defp agent(key, tier) do
    model =
      Adapter.new(
        model: @specification,
        api_key: key,
        service_tier: tier,
        reasoning_effort: "low",
        total_timeout: 120_000,
        http_options: [receive_timeout: 90_000]
      )

    ExAgent.new(
      model: model,
      model_settings: [max_tokens: @max_output_tokens],
      usage_limits: %UsageLimits{request_limit: 1},
      output_retries: 0
    )
  end

  defp qualify(agent, tier, stream?) do
    {:ok, observations} = Agent.start_link(fn -> [] end)
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach_many(handler, @events, &G3.Wave28.observe/4, observations)

    try do
      result = ExAgent.run(agent, "Reply with OK.", stream_text: stream?)
      calls = G3.Wave28.requests(observations)
      usage = result_usage(result)
      returned = Usage.service_tier(usage)
      prices = for %{usage: %{known_usd: usd}} <- calls, is_number(usd), do: usd
      estimated_usd = if length(prices) == 1, do: hd(prices)

      %{
        requested: tier,
        returned: returned,
        mode: if(stream?, do: :stream, else: :buffered),
        successful: match?({:ok, _}, result),
        usage: if(usage, do: G3.Wave28.usage(usage)),
        calls: calls,
        estimated_usd: estimated_usd,
        qualified:
          match?({:ok, _}, result) and match?(%{http_status: 200, retries: 0}, List.first(calls)) and
            length(calls) == 1 and is_number(estimated_usd) and
            served_tier?(tier, returned)
      }
    after
      :telemetry.detach(handler)
      Agent.stop(observations)
    end
  end

  # The live Priority request returned "fast". Luna's stock catalogue
  # applies the same multiplier to both names.
  def served_tier?("priority", tier), do: tier in ["priority", "fast"]
  def served_tier?("flex", tier), do: tier == "flex"

  defp result_usage({:ok, %Result{usage: usage}}), do: usage
  defp result_usage({:error, %RunError{partial: %Result{usage: usage}}}), do: usage
  defp result_usage(_), do: nil

  defp write(dir, name, data),
    do: File.write!(Path.join(dir, name), Jason.encode!(data, pretty: true))
end

unless G3.Pricing29.run!(System.argv()), do: System.halt(1)
