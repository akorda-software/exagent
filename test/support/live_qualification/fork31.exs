Code.require_file("source.exs", __DIR__)
Code.require_file("media_support.exs", __DIR__)

defmodule G3.Fork31 do
  import G3.MediaSupport, only: [ok!: 2, check!: 2, key: 1, write_json: 2]
  alias ExAgent.{Conversations, Server, Store, UsageLimits}
  alias ExAgent.Message.{Part, Response, Usage}
  alias ExAgent.Models.ReqLLM

  @models [
    {:anthropic, "anthropic:claude-haiku-5-5", "ANTHROPIC_API_KEY"},
    {:openai, "openai:gpt-6-luna", "OPENAI_API_KEY"}
  ]
  @marker "LARCH-513"
  @turn "Remember the exact test tag #{@marker}. Work out 899 × 817 minus 712 × 489. Reply with just the integer."
  @follow_up "Reply with only the exact test tag from my previous message."
  @max_generated 2048

  def run(argv) do
    {opts, []} =
      OptionParser.parse!(argv,
        strict: [live: :boolean, offline_check: :boolean, artifacts: :string, budget_usd: :string]
      )

    live? = opts[:live] == true
    true = live? != (opts[:offline_check] == true)
    {cap, ""} = opts |> Keyword.fetch!(:budget_usd) |> Decimal.parse()
    true = Decimal.compare(cap, "0.08") != :lt and Decimal.compare(cap, "0.20") != :gt
    artifacts = Keyword.fetch!(opts, :artifacts)
    :ok = File.mkdir(artifacts)
    :ok = File.chmod(artifacts, 0o700)
    source = G3.Source.fingerprint()
    "1.31.0" = to_string(Application.spec(:req_llm, :vsn))

    write_json(Path.join(artifacts, "manifest.json"), %{
      source: source,
      live: live?,
      models: Enum.map(@models, &elem(&1, 1)),
      request_cap: 4,
      max_output_tokens: @max_generated,
      max_wire_bytes: 16_384,
      reserved_usd: "0.08",
      budget_usd: Decimal.to_string(cap)
    })

    if live? do
      reports =
        for {provider, spec, key_name} <- @models do
          {:ok, ledger} = Agent.start_link(fn -> %{admissions: 0, calls: []} end)

          report =
            G3.MediaSupport.run_case(spec, artifacts, fn _, _ ->
              qualify(provider, spec, key_name, ledger)
            end)

          calls = Agent.get(ledger, &Enum.reverse(&1.calls))
          Agent.stop(ledger)

          report
          |> Map.drop([:estimated_subtotal_usd, :unpriced_requests])
          |> Map.put(:calls, calls)
        end

      true = G3.Source.fingerprint() == source
      calls = Enum.flat_map(reports, & &1.calls)
      priced = for %{usd_at_published_rates: price} <- calls, is_binary(price), do: price
      total = Enum.reduce(priced, Decimal.new(0), &Decimal.add/2)

      summary = %{
        accepted: Enum.all?(reports, & &1.accepted) and length(priced) == 4,
        reports: reports,
        measured_usd_at_published_rates: Decimal.to_string(total, :normal),
        unpriced_attempts: length(calls) - length(priced),
        invoice_usd: nil
      }

      write_json(Path.join(artifacts, "summary.json"), summary)
      IO.puts(Jason.encode!(summary, pretty: true))
      if not summary.accepted, do: System.halt(1)
    else
      IO.puts("Planned four capped model requests. Provider calls: 0.")
    end
  end

  defp qualify(provider, spec, key_name, ledger) do
    model =
      ReqLLM.new(
        model: spec,
        api_key: key(key_name),
        reasoning_mode: :enabled,
        reasoning_effort: "high",
        total_timeout: 70_000,
        http_options: [
          adapter: &dispatch(&1, provider, ledger),
          receive_timeout: 60_000
        ]
      )

    agent =
      ExAgent.new(
        model: model,
        model_settings: [max_tokens: @max_generated],
        output_retries: 0,
        usage_limits: %UsageLimits{request_limit: 1, tool_calls_limit: 0}
      )

    namespace = Atom.to_string(provider)
    store = Store.scoped(:ets, namespace)
    reference = %{"id" => "g3-fork31", "version" => "1"}

    opts = [
      namespace: namespace,
      store: store,
      agent: agent,
      continuation: %{
        durability: :ephemeral,
        definition: reference,
        policy: reference,
        model_ref: reference,
        model_codec: ReqLLM.codec(),
        expires_at: nil,
        lease_ms: 90_000
      }
    ]

    source = ok!(Server.start_link([agent_id: "source"] ++ opts), :source_start)
    first = ok!(Server.chat(source, @turn, timeout: 75_000), :source_turn)
    source_blocks = reasoning(first.messages)
    check!(Enum.any?(source_blocks, &signed?/1), :source_signed_or_encrypted)
    ok!(Conversations.fork(source, "branch", at: first.run_id), :fork)
    branch = ok!(Server.start_link([agent_id: "branch", missing: :error] ++ opts), :branch_start)
    history = ok!(Server.history(branch), :branch_history)
    check!(reasoning(history) == [] and no_thinking_parts?(history), :reasoning_retired)
    check!(ok!(Server.usage(branch), :branch_usage) == Usage.sum([]), :usage_starts_at_zero)
    final = ok!(Server.chat(branch, @follow_up, timeout: 75_000), :follow_up)
    check!(String.trim(final.output) == @marker, :prefix_answer)
    [initial_wire, branch_wire] = Agent.get(ledger, &Enum.reverse(&1.calls))
    check!(initial_wire.http_status == 200 and branch_wire.http_status == 200, :provider_accepted)

    check!(
      branch_wire.history_contains_marker and branch_wire.historical_reasoning_items == 0 and
        not branch_wire.previous_response_id,
      :plain_prefix_on_wire
    )

    %{
      source_reasoning_items: length(source_blocks),
      source_witness: Enum.any?(first.messages, &bound?/1),
      branch_reasoning_items: length(reasoning(history)),
      accepted_reply: true
    }
  end

  defp reasoning(messages) do
    for %Response{continuation: %{"reasoning" => items}} <- messages, item <- items, do: item
  end

  defp signed?(%{"signature" => value}), do: is_binary(value) and value != ""
  defp signed?(%{"data" => value}), do: is_binary(value) and value != ""
  defp signed?(%{"encrypted_content" => value}), do: is_binary(value) and value != ""
  defp signed?(_), do: false

  defp bound?(%Response{continuation: %{"message_metadata" => metadata}}),
    do: Map.has_key?(metadata, "exagent_reasoning_prefix")

  defp bound?(_), do: false

  defp no_thinking_parts?(messages) do
    Enum.all?(messages, fn message ->
      Enum.all?(message.parts, &(not is_struct(&1, Part.Thinking)))
    end)
  end

  defp dispatch(request, provider, ledger) do
    body = IO.iodata_to_binary(request.body)
    true = byte_size(body) <= 16_384

    count =
      Agent.get_and_update(ledger, fn state ->
        n = state.admissions + 1
        {n, %{state | admissions: n}}
      end)

    true = count <= 2
    sent = Jason.decode!(body)
    {_, reply} = result = Req.Finch.run(request)
    {status, response} = response_data(request, reply)

    receipt = %{
      step: count,
      http_status: status,
      historical_reasoning_items: sent_reasoning(provider, sent),
      history_contains_marker: String.contains?(body, @marker),
      previous_response_id: is_binary(sent["previous_response_id"])
    }

    receipt = Map.merge(receipt, price(provider, status, response))
    Agent.update(ledger, &update_in(&1.calls, fn calls -> [receipt | calls] end))
    result
  end

  defp sent_reasoning(:anthropic, %{"messages" => messages}) do
    Enum.count(
      for(
        %{"content" => parts} <- messages,
        is_list(parts),
        %{"type" => type} <- parts,
        do: type
      ),
      &(&1 in ["thinking", "redacted_thinking"])
    )
  end

  defp sent_reasoning(:openai, %{"input" => items}) when is_list(items),
    do: Enum.count(items, &match?(%{"type" => "reasoning"}, &1))

  defp sent_reasoning(_, _), do: 0

  defp response_data(request, %Req.Response{} = reply) do
    {_, %Req.Response{body: body}} = Req.Steps.decompress_body({request, reply})
    decoded = if is_map(body), do: body, else: Jason.decode!(body)
    {reply.status, decoded}
  end

  defp response_data(_, _), do: {nil, %{}}

  defp price(:anthropic, 200, %{"usage" => usage}) do
    input = usage["input_tokens"]
    read = usage["cache_read_input_tokens"] || 0
    write = usage["cache_creation_input_tokens"] || 0
    pricing(input, usage["output_tokens"], read, write)
  end

  defp price(:openai, 200, %{"usage" => usage, "service_tier" => "default"}) do
    input = usage["input_tokens"]
    cache = usage["input_tokens_details"] || %{}
    read = cache["cached_tokens"] || 0
    write = cache["cache_write_tokens"] || 0
    pricing(input - read - write, usage["output_tokens"], read, write)
  end

  defp price(_, _, _), do: %{usd_at_published_rates: nil}

  defp pricing(input, output, read, write) do
    price =
      [input, output, read, write]
      |> Enum.zip(["0.10", "0.50", "0.01", "0.125"])
      |> Enum.reduce(Decimal.new(0), fn {tokens, rate}, sum ->
        Decimal.add(sum, Decimal.mult(tokens, rate))
      end)
      |> Decimal.div(1_000_000)

    %{
      uncached_input_tokens: input,
      output_tokens: output,
      cache_read_tokens: read,
      cache_write_tokens: write,
      usd_at_published_rates: Decimal.to_string(price, :normal)
    }
  end
end

G3.Fork31.run(System.argv())
