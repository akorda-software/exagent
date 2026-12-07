Code.require_file("source.exs", __DIR__)

defmodule G3.Models30 do
  alias ExAgent.{Message, Model, ModelRequestParameters, ModelSettings, RequestError, Tool}
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.{Fallback, ReqLLM}

  @luna "openai:gpt-6-luna"
  @gemini "google:gemini-3.5-flash-lite"
  @max_io %{openai: 2, google: 5}
  @max_tokens 256
  @markers %{"alpha" => "MARK-A73", "beta" => "MARK-B26"}
  @luna_rates %{
    "default" => ["0.10", "0.50", "0.01", "0.125"],
    "flex" => ["0.05", "0.25", "0.005", "0.0625"]
  }

  def run!(args) do
    {opts, []} =
      OptionParser.parse!(args,
        strict: [live: :boolean, offline_check: :boolean, artifacts: :string, budget_usd: :string]
      )

    live = opts[:live] == true
    true = live != (opts[:offline_check] == true)
    artifacts = Keyword.fetch!(opts, :artifacts)
    {cap, ""} = opts |> Keyword.fetch!(:budget_usd) |> Decimal.parse()

    # At most seven real requests with short text, no provider-side tools and
    # 256 generated tokens each. Reserve a cent for every possible attempt.
    reserved = @max_io |> Map.values() |> Enum.sum() |> Decimal.mult("0.01")
    true = Decimal.compare(cap, reserved) != :lt and Decimal.compare(cap, "0.30") != :gt
    "1.32.0" = to_string(Application.spec(:req_llm, :vsn))
    "2026.11.6" = to_string(Application.spec(:llm_db, :vsn))
    :ok = File.mkdir(artifacts)

    write(artifacts, "manifest.json", %{
      source: G3.Source.fingerprint(),
      req_llm: "1.32.0",
      llm_db: "2026.11.6",
      live: live,
      models: [@luna, @gemini],
      max_real_requests: @max_io,
      max_output_tokens: @max_tokens,
      max_google_retries: 2,
      reserved_usd: Decimal.to_string(reserved, :normal),
      budget_usd: opts[:budget_usd],
      started_at: DateTime.utc_now()
    })

    if live do
      {:ok, ledger} = Agent.start_link(fn -> %{openai: 0, google: 0, calls: []} end)
      state = %{ledger: ledger, artifacts: artifacts, retries: :atomics.new(1, [])}
      openai = luna(state)
      google = gemini(state)
      calls = calls(state)

      subtotal =
        Enum.reduce(calls, Decimal.new(0), fn
          %{usd_at_published_rates: usd}, sum when is_binary(usd) -> Decimal.add(sum, usd)
          _, sum -> sum
        end)

      write(artifacts, "summary.json", %{
        luna: openai,
        gemini: google,
        google_retries: :atomics.get(state.retries, 1),
        real_calls_without_price:
          Enum.count(calls, &(&1.live and is_nil(&1.usd_at_published_rates))),
        measured_usd_at_published_rates: Decimal.to_string(subtotal, :normal),
        invoice_usd: nil
      })
    else
      IO.puts("Planned Luna and Gemini probes with zero provider calls.")
    end
  end

  defp luna(state) do
    key = System.fetch_env!("OPENAI_API_KEY")
    standard = adapter(@luna, key, state, :openai, :standard, service_tier: :default)
    flex = adapter(@luna, key, state, :openai, :flex, service_tier: :flex)
    {:ok, binding} = Model.continuation_binding(standard)
    {:ok, ^binding} = Model.continuation_binding(flex)
    result = run_luna(flex, standard)

    case calls(state) do
      [%{step: :flex, http_status: 429}, %{step: :standard}] ->
        %{fallback: :provider_429, final_tier: result_tier(result), outcome: outcome(result)}

      [%{step: :flex, http_status: 200}] ->
        # Capacity was available. Repeat the path with only the initial 429
        # supplied locally and send the Standard request to the real API.
        inject = adapter(@luna, "fixture", state, :openai, :flex_fixture, service_tier: :flex)
        {:ok, ^binding} = Model.continuation_binding(inject)
        fallback = run_luna(inject, standard)

        %{
          fallback: :injected_429,
          initial_tier: result_tier(result),
          final_tier: result_tier(fallback),
          outcome: outcome(fallback)
        }

      _ ->
        %{fallback: :not_observed, outcome: outcome(result)}
    end
  end

  defp run_luna(flex, standard) do
    model = Fallback.new(models: [flex, standard], max_retries: 0, retry_statuses: [429])

    agent =
      ExAgent.new(
        model: model,
        model_settings: [max_tokens: @max_tokens],
        usage_limits: %ExAgent.UsageLimits{request_limit: 1},
        output_retries: 0
      )

    ExAgent.run(agent, "Reply with just OK.")
  end

  defp gemini(state) do
    key = System.fetch_env!("GOOGLE_API_KEY")

    tool =
      Tool.new(
        name: "lookup",
        description: "Look up a synthetic record by slot.",
        parameters_json_schema: %{
          "type" => "object",
          "properties" => %{"slot" => %{"type" => "string", "enum" => ["alpha", "beta"]}},
          "required" => ["slot"]
        },
        takes_ctx: false,
        call: fn %{"slot" => slot} -> Map.fetch!(@markers, slot) end
      )

    user =
      user_message("""
      Call lookup twice in parallel in one response, once with slot alpha
      and once with slot beta. Do not include text in that first response.
      After receiving both results, report alpha=<its value> beta=<its value>.
      """)

    params = %ModelRequestParameters{function_tools: [tool]}
    model = adapter(@gemini, key, state, :google, :parallel_calls)
    first = google_request(state, model, [user], params)

    with {:ok, %{parts: parts, finish_reason: :tool_calls} = response, _} <- first,
         [_first, _second] = batch <- Enum.filter(parts, &match?(%Part.ToolCall{}, &1)),
         ["alpha", "beta"] <- Enum.sort(Enum.map(batch, & &1.args["slot"])) do
      ordered = Enum.map(batch, & &1.args["slot"])

      results =
        Enum.map(Enum.reverse(batch), &tool_return(&1, :succeeded, @markers[&1.args["slot"]]))

      answer =
        google_request(
          state,
          adapter(@gemini, key, state, :google, :reverse_results),
          [user, response, Message.new_request(results)],
          params
        )

      cancelled = Enum.map(batch, &tool_return(&1, :denied, "Cancelled by the caller."))

      next =
        google_request(
          state,
          adapter(@gemini, key, state, :google, :turn_after_cancellation),
          [
            user,
            response,
            Message.new_request(cancelled),
            user_message("Ignore the old task. Reply only NEW.")
          ],
          %ModelRequestParameters{}
        )

      %{
        calls_in_model_order: ordered,
        results_supplied_in_order: Enum.reverse(ordered),
        parallel_answer: classify_pair(answer),
        parallel_outcome: outcome(answer),
        new_turn_says_new: answer_text(next) == "NEW",
        new_turn_outcome: outcome(next)
      }
    else
      _ -> %{parallel_outcome: :no_two_call_batch, first_request: outcome(first)}
    end
  end

  defp google_request(state, model, messages, params) do
    result = Model.request(model, messages, %ModelSettings{max_tokens: @max_tokens}, params)

    case result do
      {:error, %RequestError{status: 429, retry_after_ms: delay}} ->
        wait_ms = max(1_000, delay || 15_000)

        if :atomics.get(state.retries, 1) < 2 and wait_ms <= 120_000 do
          :atomics.add(state.retries, 1, 1)
          Process.sleep(wait_ms)
          google_request(state, model, messages, params)
        else
          result
        end

      _ ->
        result
    end
  end

  defp user_message(text), do: Message.new_request([%Part.User{content: text}])

  defp tool_return(call, status, content) do
    %Part.ToolReturn{
      tool_name: call.tool_name,
      tool_call_id: call.tool_call_id,
      content: content,
      status: status
    }
  end

  defp classify_pair(answer) do
    text = answer_text(answer)

    cond do
      String.contains?(text, "alpha=MARK-A73 beta=MARK-B26") -> :correct
      String.contains?(text, "alpha=MARK-B26 beta=MARK-A73") -> :swapped
      true -> :other
    end
  end

  defp answer_text({:ok, %{parts: parts}, _}) do
    for(%Part.Text{content: text} <- parts, do: text) |> Enum.join() |> String.trim()
  end

  defp answer_text(_), do: ""

  defp result_tier({:ok, %{usage: usage}}), do: Usage.service_tier(usage)
  defp result_tier(_), do: nil
  defp outcome({:ok, _, _}), do: :succeeded
  defp outcome({:ok, _}), do: :succeeded

  defp outcome({:error, %RequestError{status: status, reason: {:invalid_option, _}}}),
    do: %{http_status: status, failure: :invalid_option}

  defp outcome({:error, %RequestError{status: status}}), do: %{http_status: status}

  defp outcome({:error, %ExAgent.RunError{reason: {:model_request_failed, error}}}),
    do: outcome({:error, error})

  defp outcome(_), do: :error

  defp adapter(spec, key, state, provider, step, opts \\ []) do
    values = [
      model: spec,
      api_key: key,
      reasoning_effort: "low",
      total_timeout: 120_000,
      http_options: [adapter: &dispatch(&1, state, provider, step), receive_timeout: 90_000]
    ]

    ReqLLM.new(values ++ opts)
  end

  defp dispatch(request, state, provider, step) do
    body = IO.iodata_to_binary(request.body)
    true = byte_size(body) <= 16_384
    outgoing = Jason.decode!(body)
    live = step != :flex_fixture

    {_, reply} =
      result =
      if live do
        count =
          Agent.get_and_update(state.ledger, fn counts ->
            updated = Map.update!(counts, provider, &(&1 + 1))
            {updated[provider], updated}
          end)

        true = count <= Map.fetch!(@max_io, provider)
        Req.Finch.run(request)
      else
        {request,
         Req.Response.new(status: 429, body: %{"error" => %{"code" => "resource_unavailable"}})}
      end

    {status, response} = response_data(request, reply)
    usage = price(provider, status, response)

    receipt =
      Map.merge(usage, %{
        provider: provider,
        step: step,
        live: live,
        http_status: status,
        requested_tier: outgoing["service_tier"],
        returned_tier: response["service_tier"],
        google_wire: if(provider == :google, do: google_wire(outgoing)),
        google_ends_with_model_error:
          String.contains?(
            get_in(response, ["error", "message"]) || "",
            "Requests ending with a model turn"
          )
      })

    Agent.update(state.ledger, &update_in(&1.calls, fn calls -> [receipt | calls] end))

    File.write!(Path.join(state.artifacts, "calls.jsonl"), Jason.encode!(receipt) <> "\n", [
      :append
    ])

    result
  end

  defp response_data(req, %Req.Response{} = reply) do
    {_, %Req.Response{body: body}} = Req.Steps.decompress_body({req, reply})

    decoded =
      if is_map(body) do
        body
      else
        case Jason.decode(body) do
          {:ok, map} when is_map(map) -> map
          _ -> %{}
        end
      end

    {reply.status, decoded}
  end

  defp response_data(_, _), do: {nil, %{}}

  defp google_wire(body) do
    for %{"parts" => parts} <- body["contents"] || [] do
      for part <- parts do
        case part do
          %{"functionCall" => %{"args" => %{"arguments" => %{"slot" => slot}}}} ->
            slot

          %{"functionResponse" => %{"response" => %{"content" => text}}} ->
            if text in Map.values(@markers), do: text, else: :other_tool_result

          %{"functionResponse" => _} ->
            :other_tool_result

          %{"thought" => true} ->
            :thought

          %{"text" => _} ->
            :text

          _ ->
            :other
        end
      end
    end
  end

  defp price(:openai, 429, %{"error" => %{"code" => "resource_unavailable"}}),
    do: %{usd_at_published_rates: "0"}

  defp price(:openai, 200, %{"usage" => usage, "service_tier" => tier})
       when is_map_key(@luna_rates, tier) do
    cache = usage["input_tokens_details"] || %{}

    pricing(
      usage["input_tokens"],
      usage["output_tokens"],
      cache["cached_tokens"] || 0,
      cache["cache_write_tokens"] || 0,
      Map.fetch!(@luna_rates, tier)
    )
  end

  defp price(:google, 200, %{"usageMetadata" => usage}) do
    output = (usage["candidatesTokenCount"] || 0) + (usage["thoughtsTokenCount"] || 0)

    pricing(usage["promptTokenCount"], output, usage["cachedContentTokenCount"] || 0, 0, [
      "0.30",
      "2.50",
      "0.03",
      "0"
    ])
  end

  defp price(_, _, _), do: %{usd_at_published_rates: nil}

  defp pricing(input, output, read, write, rates) when is_integer(input) and is_integer(output) do
    amount =
      [input - read - write, output, read, write]
      |> Enum.zip(rates)
      |> Enum.reduce(Decimal.new(0), fn {tokens, price}, sum ->
        Decimal.add(sum, Decimal.mult(tokens, price))
      end)
      |> Decimal.div(1_000_000)
      |> Decimal.to_string(:normal)

    %{
      input_tokens: input,
      output_tokens: output,
      cache_read_tokens: read,
      cache_write_tokens: write,
      usd_at_published_rates: amount
    }
  end

  defp pricing(_, _, _, _, _), do: %{usd_at_published_rates: nil}
  defp calls(state), do: Agent.get(state.ledger, &Enum.reverse(&1.calls))

  defp write(dir, name, data),
    do: File.write!(Path.join(dir, name), Jason.encode!(data, pretty: true))
end

G3.Models30.run!(System.argv())
