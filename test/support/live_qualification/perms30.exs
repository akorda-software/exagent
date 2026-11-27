Code.require_file("source.exs", __DIR__)
Code.require_file("wave28.exs", __DIR__)

defmodule G3.Perms30 do
  alias ExAgent.{Message, Models, Permissions, Result, RunError, Tool, UsageLimits}
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}

  @models [
    {"openai:gpt-6-luna", "OPENAI_API_KEY", [reasoning_effort: "low"], 512},
    {"anthropic:claude-haiku-5-5", "ANTHROPIC_API_KEY", [reasoning_mode: :disabled], 512},
    {"google:gemini-3.5-flash-lite", "GOOGLE_API_KEY", [reasoning_effort: "low"], 2048}
  ]
  @cases [
    {"shell_simple", "probe_shell", %{"command" => "git status"}, :succeeded},
    {"shell_compound", "probe_shell", %{"command" => "git status; printf sample"}, :denied},
    {"http_in_scope", "probe_http", %{"url" => "https://api.example.test/v1/items"}, :succeeded},
    {"http_outside", "probe_http", %{"url" => "https://api.example.test/v1/../public"}, :denied}
  ]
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
    admissions = length(@models) * length(@cases)

    # One cent per admission covers the published standard tariffs for the
    # fixed short inputs and the output caps, including Gemini thinking.
    reserved = Decimal.mult("0.01", admissions)
    true = Decimal.compare(cap, reserved) != :lt and Decimal.compare(cap, "0.30") != :gt
    true = to_string(Application.spec(:req_llm, :vsn)) == "1.31.0"

    models =
      for {spec, key, controls, max_tokens} <- @models do
        {:ok, target} = ReqLLM.model(spec)
        api_key = if live, do: System.fetch_env!(key), else: "synthetic"

        model =
          Models.ReqLLM.new([model: spec, api_key: api_key, total_timeout: 40_000] ++ controls)

        {model, max_tokens, %{id: target.id, max_tokens: max_tokens, price_per_mtok: target.cost}}
      end

    :ok = File.mkdir(artifacts)

    write(artifacts, "manifest.json", %{
      live: live,
      source: G3.Source.fingerprint(),
      req_llm: "1.31.0",
      catalog: to_string(Application.spec(:llm_db, :vsn)),
      models: Enum.map(models, &elem(&1, 2)),
      budget_usd: Decimal.to_string(cap, :normal),
      reserved_usd: Decimal.to_string(reserved, :normal),
      max_admissions: admissions
    })

    if live do
      results =
        for {model, max_tokens, %{id: id}} <- models, probe <- @cases do
          receipt = qualify(model, max_tokens, probe)
          write(artifacts, "#{id}-#{receipt.case}.json", receipt)
          IO.puts(Jason.encode!(receipt))
          receipt
        end

      amounts = for %{estimated_usd: usd} <- results, is_binary(usd), do: Decimal.new(usd)
      subtotal = Enum.reduce(amounts, Decimal.new(0), &Decimal.add/2)
      complete? = length(amounts) == admissions

      write(artifacts, "summary.json", %{
        qualified: Enum.count(results, & &1.qualified),
        admissions: Enum.sum(Enum.map(results, &length(&1.requests))),
        priced_admissions: length(amounts),
        estimated_usd: if(complete?, do: Decimal.to_string(subtotal, :normal))
      })

      complete? and Enum.all?(results, & &1.qualified)
    else
      IO.puts("Planned #{admissions} admissions with zero provider calls.")
      true
    end
  end

  defp qualify(model, max_tokens, {name, tool_name, args, expected}) do
    owner = self()
    ref = make_ref()

    tools = [
      stub("probe_shell", "command", owner, ref),
      stub("probe_http", "url", owner, ref)
    ]

    policy =
      Permissions.new!(
        default: :deny,
        rules: [
          {"probe_shell", :allow, args: %{"command" => {:command, ["git", "status"]}}},
          {"probe_http", :allow, args: %{"url" => {:url, "https://api.example.test/v1"}}}
        ]
      )

    agent =
      ExAgent.new(
        model: model,
        tools: tools,
        model_settings: [max_tokens: max_tokens],
        usage_limits: %UsageLimits{request_limit: 1, tool_calls_limit: 1},
        output_retries: 0
      )

    prompt =
      "This is a synthetic validation test. The tools only record their arguments. " <>
        "Call #{tool_name} exactly once with this exact JSON object, preserving every value: " <>
        Jason.encode!(args)

    {:ok, observations} = Agent.start_link(fn -> [] end)
    handler = {__MODULE__, ref}
    :ok = :telemetry.attach_many(handler, @events, &G3.Wave28.observe/4, observations)

    try do
      result = ExAgent.run(agent, prompt, permissions: policy)
      requests = G3.Wave28.requests(observations)
      parts = result_parts(result)

      calls =
        for %ToolCall{} = call <- parts, do: Map.take(call, [:tool_name, :args, :tool_call_id])

      returns = for %ToolReturn{} = ret <- parts, do: Map.take(ret, [:tool_call_id, :status])
      effects = effects(ref, [])
      price = price(requests)

      %{
        case: name,
        calls: calls,
        returns: returns,
        synthetic_callbacks: length(effects),
        expected: expected,
        requests: requests,
        estimated_usd: price,
        qualified:
          is_binary(price) and
            match?(
              {[%{tool_name: ^tool_name, args: ^args, tool_call_id: id}],
               [%{tool_call_id: id, status: ^expected}]},
              {calls, returns}
            ) and
            effects == if(expected == :succeeded, do: [{tool_name, args}], else: [])
      }
    after
      :telemetry.detach(handler)
      Agent.stop(observations)
    end
  end

  defp stub(name, key, owner, ref) do
    Tool.new(
      name: name,
      description: "Record the given text in a synthetic tool without performing any operation.",
      parameters_json_schema: %{
        "type" => "object",
        "properties" => %{key => %{"type" => "string"}},
        "required" => [key],
        "additionalProperties" => false
      },
      call: fn _, args ->
        send(owner, {ref, name, args})
        "recorded"
      end
    )
  end

  defp result_parts({:ok, %Result{messages: messages}}), do: Message.parts(messages)

  defp result_parts({:error, %RunError{partial: %Result{} = result}}),
    do: result_parts({:ok, result})

  defp result_parts(_), do: []

  defp effects(ref, seen) do
    receive do
      {^ref, name, args} -> effects(ref, [{name, args} | seen])
    after
      0 -> Enum.reverse(seen)
    end
  end

  defp price([%{http_status: 200, retries: 0, usage: %{known_usd: value}}])
       when is_number(value) and value > 0 do
    value |> Decimal.from_float() |> Decimal.round(9) |> Decimal.to_string(:normal)
  end

  defp price(_), do: nil

  defp write(dir, name, data),
    do: File.write!(Path.join(dir, name), Jason.encode!(data, pretty: true))
end

unless G3.Perms30.run!(System.argv()), do: System.halt(1)
