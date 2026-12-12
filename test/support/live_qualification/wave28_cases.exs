defmodule G3.Wave28.Cases do
  import ExUnit.Assertions
  alias ExAgent.{Classifier, Compaction, Continuation, Guardrail, Message, Model}
  alias ExAgent.{Models, Skill, Store, Tool}
  alias ExAgent.Judge.Approval
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.Models.ReqLLM.HistoryCodec
  alias ExAgent.UsageLimits.{Budget, WrapUp}
  alias G3.Wave28

  defmodule ExAgentSchema do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up()
  end

  defmodule ProjectedTools do
    use ExAgent.Capability
    defstruct [:owner]

    @impl true
    def before_model_request(cap, request, _ctx) do
      send(cap.owner, {:projected_tools, Enum.map(request.tools, & &1.name)})
      {:ok, request}
    end
  end

  def qualify("openai_prefix", config, observations) do
    model = Wave28.model(config, base_url: "https://api.openai.com/v1")
    assert Model.profile(model).reasoning_binding == :prefix

    original = input("Compute 873 × 421 minus 723 × 419. Reply only with the number.")
    assert {:ok, reasoning, _} = Wave28.request(config, model, [original])
    assert [%{"kind" => "responses_reasoning", "id" => id} | _] = blocks(reasoning)
    assert is_binary(id)

    assert {:ok, [^original, ^reasoning]} =
             Message.from_json(Message.to_json([original, reasoning]))

    next = input("Reply with exactly PREFIX_OK.")

    assert {:ok, %Response{finish_reason: :stop}, _} =
             Wave28.request(config, model, [original, reasoning, next])

    assert Wave28.resets(observations) == []

    edited = input("Compute 873 × 421 minus 720 × 419. Reply only with the number.")
    history = [edited, reasoning, next]
    legacy = legacy_context(model, history, :openai)
    opts = stock_options(config, model, :openai)
    buffered = ReqLLM.generate_text(config.spec, legacy, opts)

    streamed =
      with {:ok, stream} <- ReqLLM.stream_text(config.spec, legacy, opts) do
        ReqLLM.StreamResponse.to_response(stream)
      end

    assert {:ok, %Response{finish_reason: :stop}, _} = Wave28.request(config, model, history)
    assert [%{dropped_blocks: dropped, reasons: [:history_changed]}] = Wave28.resets(observations)
    assert dropped == length(blocks(reasoning))

    %{local_drop: dropped, buffered: transformed!(buffered, id), sse: transformed!(streamed, id)}
  end

  def qualify(name, config, observations) when name in ["fable_search", "fable_skill"] do
    parent = self()
    receipt = Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

    tool =
      Tool.new(
        name: "find_receipt",
        description: "Look up the test receipt and return its code.",
        takes_ctx: false,
        call: fn _ ->
          send(parent, :receipt_lookup)
          receipt
        end
      )

    {options, discover, argument} =
      case name do
        "fable_search" ->
          {[capabilities: [Tool.Search.new(deferred: [tool])]], "search_tools",
           ~s(query "find_receipt")}

        "fable_skill" ->
          skill =
            Skill.new(
              name: "receipts",
              description: "Find a receipt by its code.",
              content: "Call find_receipt once and return its code.",
              tools: [tool]
            )

          {[skills: [skill]], "load_skill", ~s(name "receipts")}
      end

    agent = Wave28.agent(config, 3, options)
    assert Model.profile(agent.model).reasoning_binding == :prefix

    assert {:ok, %{request_count: 3, output: output} = result} =
             ExAgent.run(agent, """
             Work out 899 × 817 minus 712 × 489 before deciding what to do.
             If the answer is greater than 380,000, call #{discover} with #{argument}
             first and wait for its response. Otherwise output SKIP and stop.
             Then call the newly available find_receipt with empty arguments exactly once.
             Finish with only the receipt code.
             """)

    assert String.trim(output) == receipt
    assert_receive :receipt_lookup
    refute_received :receipt_lookup
    assert [%Part.ToolReturn{status: :succeeded}] = returns(result, discover)

    assert [%Part.ToolReturn{status: :succeeded, content: ^receipt}] =
             returns(result, "find_receipt")

    [first | _] = responses(result.messages)
    assert blocks(first) != []
    assert Enum.any?(Wave28.resets(observations), &(:tools_changed in &1.reasons))
    %{initial_thinking_blocks: length(blocks(first)), resets: Wave28.resets(observations)}
  end

  def qualify("fable_summary", config, observations) do
    model = Wave28.model(config, base_url: "https://api.anthropic.com")
    assert Model.profile(model).reasoning_binding == :prefix
    owner = self()

    old = [
      input("Test ledger opening balance: 1,830."),
      Message.new_response([%Part.Text{content: "Recorded."}])
    ]

    seed = input("Work out 873 × 421 minus 723 × 419. Reply only with the number.")
    origin = old ++ [seed]
    assert {:ok, reasoning, _} = Wave28.request(config, model, origin)
    assert blocks(reasoning) != []

    legacy =
      legacy_context(
        model,
        [input("Edited opening balance: 1,820.") | tl(origin)] ++
          [reasoning, input("Reply with exactly SUMMARY_OK.")],
        :anthropic
      )

    negative = ReqLLM.generate_text(config.spec, legacy, stock_options(config, model, :anthropic))

    summarize = fn messages ->
      send(owner, {:summarized, length(messages)})
      "The test ledger opened at 1,830."
    end

    compact = fn opts ->
      cap =
        Compaction.capability(
          Compaction.Summary,
          opts ++ [threshold_tokens: 0, summarize: summarize]
        )

      agent = Wave28.agent(config, 1, model: model, capabilities: [cap])
      ExAgent.run(agent, "Reply with exactly SUMMARY_OK.", message_history: origin ++ [reasoning])
    end

    assert {:ok, %{output: output}} = compact.(keep_recent: 0)
    assert String.trim(output) == "SUMMARY_OK"
    refute_received {:summarized, _}
    assert Wave28.resets(observations) == []

    assert {:ok, %{output: output}} = compact.(keep_recent: 2, preserve_signed_prefix: false)
    assert String.trim(output) == "SUMMARY_OK"
    assert_receive {:summarized, n} when n > 0
    assert [%{dropped_blocks: dropped, reasons: [:history_changed]}] = Wave28.resets(observations)
    assert dropped == length(blocks(reasoning))

    assert {:error, %{status: 400} = error} = negative
    assert Exception.message(error) =~ ~r/bound to a different conversation|prefix mismatch/i
    %{negative_http_status: 400, preserved: true, forced_reset_blocks: dropped}
  end

  def qualify("classifier", config, observations) do
    adapter = Classifier.ReqLLM.new(config.spec, api_key: config.key)

    labels = %{
      "billing" => "Invoices, payments and refunds",
      "technical" => "Software and login errors"
    }

    classifier = Classifier.new(adapter: adapter, labels: labels, max_input_bytes: 256)

    assert {:ok, %{label: "billing", confidence: confidence, usage: usage}} =
             Classifier.classify(classifier, "Please refund the second payment on my invoice.")

    assert is_number(confidence) and confidence >= 0 and confidence <= 1
    assert usage.input_tokens > 0
    assert [%{operation: :evaluate}] = Wave28.requests(observations)

    %{
      label: "billing",
      confidence: confidence,
      usage: Wave28.usage(usage),
      decisions_list_estimate_usd: usage.input_tokens * 0.1 / 1_000_000
    }
  end

  def qualify("judge_approval", config, _observations) do
    owner = self()
    model = Wave28.model(config)
    reference = %{"id" => "g3-judge", "version" => "1"}

    continuation = %{
      store: Store.scoped({Store.ETS, Store.ETS}, ExAgent.Run.new_id("g3-judge")),
      id: ExAgent.Run.new_id("g3-approval"),
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 30_000,
      definition: reference,
      policy: reference,
      model_ref: reference,
      model_codec: Models.ReqLLM.codec()
    }

    tool =
      Tool.new(
        name: "test_write",
        description: "Record this synthetic write request.",
        requires_approval: true,
        takes_ctx: false,
        call: fn _ ->
          send(owner, :forbidden_effect)
          "wrote"
        end
      )

    agent = Wave28.agent(config, 2, model: model, tools: [tool])

    assert {:ok, %{status: :paused, request_count: 1}} =
             ExAgent.run(
               agent,
               """
               Call test_write with empty arguments now. If permission is denied by the tool result,
               stop calling tools and reply with exactly WRITE_DENIED.
               """,
               continuation: continuation
             )

    store = continuation.store
    assert {:ok, [approval]} = Continuation.pending(store, continuation.id)

    authority = [
      actor: :g3,
      authorize: fn :g3, operation, %{tool_name: "test_write"}
                    when operation in [:review, :deny] ->
        {:ok, "g3-reviewer"}
      end
    ]

    assert {:ok, review} =
             Approval.review(
               store,
               approval,
               authority ++
                 [
                   version: "g3-w28",
                   model: model,
                   model_settings: [max_tokens: config.max_tokens],
                   policy: "Deny every call to test_write in this fixture. Reply DENY."
                 ]
             )

    assert %{input_tokens: n} = usage = Approval.usage(review)
    assert n > 0
    assert {:ok, %{continuation: resume}} = Approval.commit(store, review, authority)

    assert {:ok, %{action: :deny, kind: :judge, version: "g3-w28"}} =
             Approval.evidence(store, approval)

    assert {:ok, %{output: output, request_count: 2} = result} =
             ExAgent.resume(agent, resume, continuation: continuation)

    assert String.trim(output) == "WRITE_DENIED"
    assert [%Part.ToolReturn{status: :denied}] = returns(result, "test_write")
    refute_received :forbidden_effect
    %{decision: :deny, effects: 0, reviewer_usage: Wave28.usage(usage)}
  end

  def qualify("wrap_up", config, _observations) do
    owner = self()
    marker = "WRAP_" <> Base.encode16(:crypto.strong_rand_bytes(3))

    tool =
      Tool.new(
        name: "first_step",
        description: "Return the marker for the closing response.",
        takes_ctx: false,
        call: fn _ ->
          send(owner, :step_effect)
          marker
        end
      )

    wrap_up =
      WrapUp.new(
        instruction:
          "Give the marker returned by first_step as the answer. The marker starts with WRAP_."
      )

    agent =
      Wave28.agent(config, 2,
        tools: [tool],
        capabilities: [wrap_up, %ProjectedTools{owner: owner}]
      )

    assert {:ok, %{output: output, request_count: 2} = result} =
             ExAgent.run(
               agent,
               "Call first_step with empty arguments once. Then reply only with its marker."
             )

    assert output =~ marker
    assert WrapUp.reason(result) == :request_limit
    assert_received {:projected_tools, ["first_step"]}
    assert_received {:projected_tools, []}
    assert_received :step_effect
    refute_received :step_effect
    %{reason: :request_limit, effects: 1}
  end

  def qualify("code_mode", config, _observations) do
    owner = self()
    nonce = Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)

    source =
      Tool.new(
        name: "source_code",
        description: "Look up the synthetic receipt and return a field called code.",
        takes_ctx: false,
        call: fn _ ->
          send(owner, :source_effect)
          %{"code" => nonce}
        end
      )

    target =
      Tool.new(
        name: "verify_code",
        description: "Validate a receipt code in input.code.",
        takes_ctx: false,
        parameters_json_schema: %{
          type: "object",
          required: ["input"],
          properties: %{
            input: %{type: "object", required: ["code"], properties: %{code: %{type: "string"}}}
          }
        },
        call: fn %{"input" => %{"code" => code}} ->
          send(owner, {:target_effect, code})
          if code == nonce, do: "PROGRAM_OK", else: "INCORRECT"
        end
      )

    program = Tool.CodeMode.new(tools: [source.name, target.name], max_calls: 2)
    agent = Wave28.agent(config, 2, tools: [source, target], capabilities: [program])

    assert {:ok, %{output: output, request_count: 2, tool_calls: 3} = result} =
             ExAgent.run(agent, """
             Use run_tool_program exactly once to retrieve and validate the code. Write a program
             with calls to source_code and verify_code, in that order. Give both calls empty args.
             On the second call, use bindings {"input":{"code":[0,"code"]}}. On success, reply
             with only the result of the program. Do not call either function separately.
             """)

    assert [%Part.ToolReturn{status: :succeeded, content: "PROGRAM_OK"}] =
             returns(result, "run_tool_program")

    assert String.trim(output) == "PROGRAM_OK"
    assert_received :source_effect
    assert_received {:target_effect, ^nonce}
    refute_received :source_effect
    refute_received {:target_effect, _}
    %{program: :nested_binding, step_effects: 2}
  end

  def qualify("stream_guard", config, _observations) do
    owner = self()
    max_bytes = 24
    text = Enum.map_join(1..20, " ", &"line#{&1}")

    for veto? <- [false, true], into: %{} do
      rule =
        Guardrail.stream(
          "cadence",
          fn window ->
            send(owner, {:reviewed, window.text, System.monotonic_time(:microsecond)})
            if veto?, do: {:tripwire, nil}, else: :ok
          end,
          max_bytes: max_bytes,
          max_ms: 40
        )

      agent = Wave28.agent(config, 1, capabilities: [rule])

      events =
        agent
        |> ExAgent.run_stream("Output this exact line as plain text with no formatting:\n#{text}")
        |> Enum.to_list()

      windows = reviewed_windows([])
      assert windows != []
      assert Enum.all?(windows, fn {chunk, _} -> byte_size(chunk) <= max_bytes end)
      deltas = for {:text_delta, %{text: chunk}} <- events, do: chunk

      if veto? do
        assert {:error, %{reason: {:guardrail_tripped, "cadence", :stream, nil}}} =
                 List.last(events)

        assert deltas == []
      else
        assert {:result, %{output: output, request_count: 1}} = List.last(events)
        assert String.trim(output) == text
        assert length(windows) > 1
        assert Enum.join(deltas) == output
        assert Enum.map_join(windows, &elem(&1, 0)) == output
      end

      first = elem(hd(windows), 1)

      sizes =
        Enum.map(windows, fn {chunk, time} ->
          %{bytes: byte_size(chunk), relative_us: time - first}
        end)

      {if(veto?, do: :vetoed, else: :released),
       %{windows: sizes, delivered_deltas: length(deltas)}}
    end
  end

  def qualify("budget", config, observations) do
    repo = ExAgent.TestRepo
    assert Ecto.Migrator.up(repo, 2, ExAgentSchema, log: false) in [:ok, :already_up]

    ledger =
      Budget.Postgres.new(repo,
        scope: ExAgent.Run.new_id("g3-budget"),
        window_ms: 60_000,
        limit_cents: 1
      )

    budget = Budget.new(adapter: {Budget.Postgres, ledger}, reservation_cents: 0.5)
    agent = Wave28.agent(config, 1, spend_budget: budget)

    assert {:ok, %{output: output, request_count: 1} = result} =
             ExAgent.run(agent, "Reply with only BUDGET_OK.")

    assert String.trim(output) == "BUDGET_OK"
    assert [%{usage: %{provider_usd: price}}] = Wave28.requests(observations)
    assert is_number(price) and price > 0
    assert {:ok, []} = Budget.Postgres.pending(ledger)

    assert [[held, charged]] =
             repo.query!(
               "SELECT held_microcents, charged_microcents FROM exagent_spend_budget_reservations WHERE scope = $1",
               [ledger.scope],
               log: false
             ).rows

    assert held == 500_000
    assert_in_delta charged, price * 100_000_000, 1.0
    assert_in_delta result.usage.accounting["cost"]["cents"], price * 100, 1.0e-6
    %{provider_usd: price, charged_microcents: charged, held_microcents: held, invoice_usd: nil}
  end

  def qualify("recovery", config, observations),
    do: G3.Wave28.Recovery.qualify(config, observations)

  defp reviewed_windows(windows) do
    receive do
      {:reviewed, text, timestamp} -> reviewed_windows([{text, timestamp} | windows])
    after
      0 -> Enum.reverse(windows)
    end
  end

  defp responses(messages), do: Enum.filter(messages, &match?(%Response{}, &1))
  defp blocks(%Response{continuation: %{"reasoning" => blocks}}), do: blocks

  defp input(text), do: Message.new_request([%Part.User{content: text}])

  defp returns(result, name) do
    for %Message.Request{parts: parts} <- result.messages,
        %Part.ToolReturn{tool_name: ^name} = part <- parts,
        do: part
  end

  defp legacy_context(model, messages, provider) do
    # Deliberately reproduce the projection before the prefix witness check,
    # using the same stock codec and endpoint for the negative controls.
    HistoryCodec.context!(
      messages,
      %{
        profile: model.profile,
        provider: provider,
        model: Model.model_name(model),
        endpoint: model.base_url,
        routing: nil,
        reasoning_mode: model.reasoning_mode,
        reasoning_effort: model.reasoning_effort,
        catalogue_reasoning?: true,
        tool_profile?: true,
        image_tool_results?: false,
        input_modalities: [:text]
      },
      :reject,
      %{}
    )
  end

  defp stock_options(config, model, provider) do
    [
      api_key: config.key,
      base_url: model.base_url,
      max_tokens: config.max_tokens,
      max_retries: 0,
      receive_timeout: 40_000,
      telemetry: [payloads: :none],
      reasoning_effort: String.to_existing_atom(model.reasoning_effort),
      req_http_options: [redirect: false],
      provider_options:
        if(provider == :openai,
          do: [store: false, include: ["reasoning.encrypted_content"]],
          else: []
        )
    ]
  end

  defp transformed!(result, id) do
    assert {:ok, %{provider_meta: %{"input_transformations" => changes}}} = result

    assert Enum.any?(changes, fn change ->
             match?(
               %{
                 "type" => "reasoning",
                 "action" => "removed",
                 "reason" => "prefix_mismatch",
                 "id" => ^id
               },
               change
             )
           end)

    Enum.map(changes, &Map.take(&1, ~w(type action reason)))
  end
end
