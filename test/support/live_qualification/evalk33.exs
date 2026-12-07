Code.require_file("source.exs", __DIR__)

defmodule G3.EvalK33 do
  alias ExAgent.{Eval, Fixture, UsageLimits}
  alias ExAgent.Eval.{Case, Report, Scenario, Simulator}
  alias ExAgent.Models.{ReqLLM, Test}

  @model "anthropic:claude-haiku-5-5"
  @wire_model "claude-haiku-5-5"
  @max_tokens 64
  @max_body_bytes 2_048
  @limit 2

  def run(argv) do
    {opts, []} =
      OptionParser.parse!(argv,
        strict: [live: :boolean, offline_check: :boolean, artifacts: :string, budget_usd: :string]
      )

    live? = opts[:live] == true
    true = live? != (opts[:offline_check] == true)
    {budget, ""} = opts |> Keyword.fetch!(:budget_usd) |> Decimal.parse()
    true = Decimal.compare(budget, "0.02") != :lt and Decimal.compare(budget, "0.05") != :gt
    artifacts = Keyword.fetch!(opts, :artifacts)
    :ok = File.mkdir(artifacts)
    :ok = File.chmod(artifacts, 0o700)
    source = G3.Source.fingerprint()
    "1.32.0" = to_string(Application.spec(:req_llm, :vsn))

    # Reserve 8,192 input tokens per 2,048-byte body (including message overhead)
    # at the higher long-context cache write rate and 64 output tokens at the
    # higher long-context output rate. Two calls reserve under $0.02.
    write_json(artifacts, "manifest.json", %{
      source: source,
      live: live?,
      model: @model,
      request_cap: @limit,
      max_output_tokens: @max_tokens,
      max_wire_bytes: @max_body_bytes,
      reserved_usd: "0.02",
      budget_usd: Decimal.to_string(budget, :normal)
    })

    if live? do
      verify(artifacts, budget)
      true = G3.Source.fingerprint() == source
    else
      IO.puts("Planned one conversation with up to two small Haiku requests. Provider calls: 0.")
    end
  end

  defp verify(artifacts, budget) do
    {:ok, transport} = Agent.start_link(fn -> [] end)

    model =
      ReqLLM.new(
        model: @model,
        api_key: System.fetch_env!("ANTHROPIC_API_KEY"),
        reasoning_mode: :disabled,
        total_timeout: 25_000,
        http_options: [adapter: &dispatch(&1, transport), receive_timeout: 20_000]
      )

    simulator =
      Simulator.new(
        model: model,
        persona: "A customer collecting an order. Keep every message short.",
        objective: "Ask for the pickup code for order 42.",
        stop_when: "The assistant has provided a pickup code. Then reply with exactly [STOP].",
        max_turns: @limit,
        model_settings: [max_tokens: @max_tokens],
        usage_limits: %UsageLimits{
          accounting: :estimated,
          request_limit: @limit,
          input_tokens_limit: 8_192,
          max_budget_cents: Decimal.to_float(budget) * 100
        }
      )

    entry =
      Case.new("pickup-code", Scenario.simulated(simulator), expected: "Pickup code PINE-42.")

    target = ExAgent.new(model: %Test{label: "Pickup code PINE-42."})
    owner = self()

    observe =
      Eval.evaluator("exchanges", fn outcome ->
        send(owner, {:exchanges, Enum.map(outcome.trajectory, &{&1.prompt, &1.output})})
        outcome.simulation.stop == :condition_met
      end)

    run = fn mode ->
      Eval.run(target, [entry],
        evaluators: [Eval.equals(), observe],
        fixtures: [dir: Path.join(artifacts, "cassettes"), mode: mode],
        timeout: 55_000
      )
    end

    recorded = run.(:record)
    write_json(artifacts, "record.json", to_map(recorded))
    recorded_exchanges = exchanges()

    Fixture.deny_live_models(allow: [])
    replayed = run.(:replay)
    write_json(artifacts, "replay.json", to_map(replayed))
    replay_exchanges = exchanges()
    [rec] = recorded.results
    [rep] = replayed.results
    statuses = Agent.get(transport, &Enum.reverse/1)
    usage = recorded.summary.simulation
    price = priced_usage(usage)

    accepted =
      statuses == [200, 200] and Fixture.denials() == 0 and
        rec.passed and rep.passed and rec.fixture == :record and rep.fixture == :replay and
        rec.simulation == rep.simulation and recorded_exchanges == replay_exchanges and
        is_struct(price, Decimal) and Decimal.compare(price, budget) != :gt

    summary = %{
      accepted: accepted,
      http_statuses: statuses,
      identical_replay:
        rec.simulation == rep.simulation and recorded_exchanges == replay_exchanges,
      simulator_usage: usage,
      usd_at_published_rates: if(price, do: Decimal.to_string(price, :normal)),
      invoice_usd: nil
    }

    write_json(artifacts, "summary.json", summary)
    IO.puts(Jason.encode!(summary))
    if not accepted, do: System.halt(1)
  end

  defp dispatch(request, transport) do
    body = IO.iodata_to_binary(request.body)
    true = byte_size(body) <= @max_body_bytes
    true = request.url.host == "api.anthropic.com" and request.url.path == "/v1/messages"
    %{"model" => @wire_model, "max_tokens" => @max_tokens} = sent = Jason.decode!(body)
    true = Map.get(sent, "tools", []) == []

    true =
      Agent.get_and_update(transport, fn statuses ->
        {length(statuses) < @limit, [:pending | statuses]}
      end)

    {_, response} = result = Req.Finch.run(request)
    status = if is_struct(response, Req.Response), do: response.status
    Agent.update(transport, fn [:pending | statuses] -> [status | statuses] end)
    result
  end

  defp priced_usage(%{token_coverage: %{input: :complete, output: :complete}} = usage) do
    # Short prompts, global Anthropic API and no cache control.
    Decimal.add(
      Decimal.mult(usage.input_tokens, "0.0000001"),
      Decimal.mult(usage.output_tokens, "0.0000005")
    )
  end

  defp priced_usage(_), do: nil

  defp exchanges do
    receive do
      {:exchanges, value} -> value
    after
      0 -> nil
    end
  end

  defp to_map(report) do
    {:ok, doc} = Report.to_map(report)
    doc
  end

  defp write_json(dir, file, value) do
    File.write!(Path.join(dir, file), Jason.encode!(value, pretty: true) <> "\n")
  end
end

G3.EvalK33.run(System.argv())
