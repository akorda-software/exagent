defmodule G3.Stress32.Cases do
  alias G3.Stress32.Transport, as: T
  alias ExAgent.{Message, RunError, Tool, UsageLimits}
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.Server.Snapshot

  @names ~w(calculate lookup increment search)
  @instructions "This is a sequential archive retrieval. Follow each CALL instruction exactly once, using the named tool with its cursor. Each result reveals the next instruction. Do not invent cursors or call ahead. At DONE reply only with the value following DONE."
  @string %{"type" => "string"}
  def object(fields, required),
    do: %{
      "type" => "object",
      "properties" => fields,
      "required" => required,
      "additionalProperties" => false
    }

  def agent(ctx, tag, model_opts, opts) do
    ExAgent.new(
      Keyword.merge(
        [
          model: T.build(ctx, tag, model_opts),
          model_settings: [max_tokens: 512],
          output_retries: 0,
          on_max_steps: :error
        ],
        opts
      )
    )
  end

  def run(a, p, opts \\ []), do: ExAgent.run(a, p, [stream_text: false] ++ opts)

  def short({:error, %RunError{reason: {:model_request_failed, %ExAgent.RequestError{} = e}}}),
    do: %{type: "RunError/RequestError", status: e.status, reason: category(e.reason)}

  def short({:error, %RunError{reason: r}}), do: %{type: "RunError", reason: category(r)}
  def short({:ok, _}), do: %{type: "success"}
  defp category(a) when is_atom(a), do: a
  defp category(tuple) when is_tuple(tuple) and is_atom(elem(tuple, 0)), do: elem(tuple, 0)
  defp category(_), do: :other

  # Each capability is revealed by the preceding result. Calling the same
  # valid cursor twice is recorded twice, including duplicate counter effects.
  @values %{0 => 5, 1 => 13, 2 => 29, 3 => 41}
  @corpus ["violet", "red", "turquoise", "amber", "green"]
  defp instruction(name, cursor), do: "CALL #{name} #{cursor}"
  defp token(seed, n, v), do: T.digest("#{seed}/#{n}/#{v}") |> binary_part(0, 18)
  defp operation("calculate", v, n), do: rem(v * 7 + n, 9871)
  defp operation("lookup", v, _n), do: v + Map.fetch!(@values, rem(v, 4))
  defp operation("increment", v, _n), do: v + 1
  defp operation("search", v, n), do: v + String.length(Enum.at(@corpus, rem(n, 5)))

  # Adaptive thinking can skip a copied cursor. Make the first archived
  # call, and every reasoning call, depend on a new arithmetic proof.
  defp challenge(seed, n, v) do
    tool = Enum.at(@names, rem(n - 1, 4))
    prefix = token(seed, n, v)

    if seed == "think" or (seed == "archive" and n == 1) do
      a = 499 + rem(v + n * 79, 401)
      b = 437 + rem(n * 41, 301)
      c = 208 + rem(n * 17, 137)
      d = 316 + rem(v, 103)
      answer = a * b - c * d

      {prefix <> "-" <> Integer.to_string(answer),
       "PROOF #{a} * #{b} - #{c} * #{d}. Think carefully and compute the exact integer. " <>
         "CALL #{tool} #{prefix} but append a hyphen and the decimal answer to the cursor before sending it. Do not send an unmodified prefix."}
    else
      {prefix, instruction(tool, prefix)}
    end
  end

  defp task(seed, count) do
    {rows, final} =
      Enum.map_reduce(1..count, 17, fn n, v ->
        name = Enum.at(@names, rem(n - 1, 4))
        next = operation(name, v, n)

        {{elem(challenge(seed, n, v), 0), {name, n, v}}, next}
      end)

    {:ok, effects} = Agent.start_link(fn -> [] end)
    table = Map.new(rows)

    tools =
      for name <- @names do
        Tool.new(
          name: name,
          description: "Perform the #{name} archive step for the cursor from the latest CALL.",
          parameters_json_schema: object(%{"cursor" => @string}, ["cursor"]),
          takes_ctx: false,
          max_retries: 0,
          call: fn %{"cursor" => cursor} ->
            case table[cursor] do
              {^name, n, value} ->
                Agent.update(effects, &[{name, n} | &1])
                next = operation(name, value, n)

                reply =
                  if n == count,
                    do: "DONE ARCH-#{next}",
                    else: elem(challenge(seed, n + 1, next), 1)

                {:ok, reply}

              _ ->
                {:error, "Invalid cursor for this operation"}
            end
          end
        )
      end

    {tools, elem(challenge(seed, 1, 17), 1), "ARCH-#{final}", effects}
  end

  defp chain(ctx, tag, count, history \\ [], opts \\ []) do
    {tools, first, final, effects} = task(tag, count)

    a =
      agent(
        ctx,
        tag,
        [thinking: true],
        Keyword.merge(
          [
            tools: tools,
            instructions: @instructions,
            max_steps: count + 1,
            model_settings: [max_tokens: 1536]
          ],
          opts
        )
      )

    result = run(a, first, message_history: history)
    seen = Agent.get(effects, &Enum.reverse/1)
    Agent.stop(effects)
    calls = T.calls(ctx, tag)

    checks = %{
      final_answer:
        match?({:ok, %{status: :succeeded}}, result) and
          String.trim(elem(result, 1).output) == final,
      sequential_tool_turns:
        length(calls) == count + 1 and
          Enum.all?(Enum.take(calls, count), &(length(&1.tool_ids) == 1)),
      effects_once: Enum.map(seen, &elem(&1, 1)) == Enum.to_list(1..count),
      exact_aggregate_and_coverage: match?({:ok, _}, result) and exact?(elem(result, 1), calls)
    }

    {result, checks,
     %{
       outcome: short(result),
       expected_answer: final,
       tool_steps: seen |> Enum.map(&elem(&1, 1)),
       counter_effects: Enum.count(seen, &(elem(&1, 0) == "increment"))
     }}
  end

  defp exact?(r, calls) do
    responses = for %Response{usage: u} <- r.new_messages, do: u

    r.usage_status == :complete and r.request_count == length(calls) and
      length(responses) == length(calls) and
      Enum.all?(Enum.zip(responses, calls), fn {u, c} ->
        c.status == 200 and is_integer(c.input) and is_integer(c.output) and
          u.input_tokens == c.input and u.output_tokens == c.output
      end) and r.usage.input_tokens == Enum.sum(Enum.map(calls, & &1.input)) and
      r.usage.output_tokens == Enum.sum(Enum.map(calls, & &1.output)) and
      Message.Usage.available_measurements(r.usage) ==
        Message.Usage.available_measurements(Message.Usage.sum(responses))
  end

  def long_agent(ctx) do
    {result, checks, evidence} = chain(ctx, "archive", 30)
    if match?({:ok, _}, result), do: Process.put(:stress_history, elem(result, 1))

    {limits, observations} =
      Enum.map_reduce([:steps, :requests, :tools], %{}, fn kind, acc ->
        tag = Atom.to_string(kind)
        {tools, first, _, effects} = task(tag, 4)

        opts =
          case kind do
            :steps -> [max_steps: 2]
            :requests -> [usage_limits: %UsageLimits{request_limit: 2}]
            :tools -> [usage_limits: %UsageLimits{tool_calls_limit: 1}]
          end

        a = agent(ctx, tag, [], [tools: tools, instructions: @instructions] ++ opts)
        result = run(a, first)
        seen = Agent.get(effects, &length/1)
        Agent.stop(effects)
        calls = T.calls(ctx, tag)

        valid =
          case {kind, result} do
            {:steps, {:error, %RunError{reason: {:max_steps_exceeded, 2}}}} ->
              seen == 2

            {:requests, {:error, %RunError{reason: {:usage_limit_exceeded, :requests, 2}}}} ->
              seen == 2

            {:tools, {:error, %RunError{reason: {:usage_limit_exceeded, :tool_calls, 2}}}} ->
              seen == 1

            _ ->
              false
          end

        {{kind, valid and length(calls) == 2},
         Map.put(acc, kind, %{outcome: short(result), executed: seen, admissions: length(calls)})}
      end)

    {Map.merge(checks, Map.new(limits)), Map.put(evidence, :limits, observations)}
  end

  defp signatures(history) do
    for %Response{continuation: %{"reasoning" => items}} <- history,
        i <- items,
        s = i["signature"] || i["data"],
        is_binary(s) and byte_size(s) > 0,
        do: T.digest(s)
  end

  defp versions(history), do: for(%Response{continuation: c} <- history, do: c && c["version"])

  def history_roundtrip(ctx) do
    case Process.get(:stress_history) do
      nil ->
        {%{source_history_available: false}, %{dependency: :long_agent}}

      r ->
        json = Message.to_json(r.messages)
        {:ok, restored} = Message.from_json(json)
        store = ExAgent.Store.scoped(:ets, "stress32")
        snapshot = Snapshot.new(agent_id: "archive", history: restored, usage: r.usage)
        :ok = ExAgent.Store.save_agent_snapshot(store, snapshot)
        {:ok, saved} = ExAgent.Store.load_agent_snapshot(store, "archive")
        {:ok, history} = Snapshot.messages(saved)
        Process.put(:stress_saved_signatures, {signatures(r.messages), signatures(history)})
        {result, checks, evidence} = chain(ctx, "extension", 10, history)
        final = if match?({:ok, _}, result), do: elem(result, 1)
        calls = T.calls(ctx, "extension")

        extra = %{
          exact_json_store_roundtrip:
            Message.to_json(history) == json and Snapshot.usage_struct(saved) == r.usage,
          exact_message_prefix_and_suffix:
            !!final and final.messages == history ++ final.new_messages and
              length(final.new_messages) == 22,
          continuation_v5:
            versions(history) == List.duplicate(5, 31) and !!final and
              versions(final.new_messages) == List.duplicate(5, 11),
          provider_accepted_restored_history:
            length(calls) == 11 and Enum.all?(calls, &(&1.status == 200)) and
              hd(calls).messages >= 63
        }

        {Map.merge(checks, extra),
         Map.merge(evidence, %{
           json_sha256: T.digest(json),
           json_bytes: byte_size(json),
           original_messages: length(history)
         })}
    end
  end

  def reasoning_multiturn(ctx) do
    {_r, checks, ev} = chain(ctx, "think", 10)
    calls = T.calls(ctx, "think")

    {replays, _} =
      Enum.map_reduce(calls, [], fn c, prior ->
        {c.status == 200 and c.adaptive_high and c.sent_signatures == prior,
         prior ++ c.received_signatures}
      end)

    restored =
      case Process.get(:stress_saved_signatures) do
        {[_ | _] = original, copy} -> original == copy
        _ -> false
      end

    {Map.merge(checks, %{
       all_signatures_forwarded:
         length(calls) == 11 and Enum.all?(replays) and
           Enum.all?(tl(calls), &(&1.sent_signatures != [])),
       signed_case2_history: restored
     }),
     Map.put(ev, :turns_emitting_signatures, Enum.count(calls, &(&1.received_signatures != [])))}
  end

  def prompt_cache(ctx) do
    nonce = T.digest(ctx.dir)

    system =
      "Archive edition #{nonce}. " <> String.duplicate(" ox", 26_250)

    rows =
      for i <- 1..5 do
        tag = "cache#{i}"

        result =
          run(
            agent(ctx, tag, [cache: true], instructions: system),
            "Return only OK. Request #{i}"
          )

        c = List.first(T.calls(ctx, tag))

        case result do
          {:ok, r} when not is_nil(c) ->
            %{
              outcome: short(result),
              cost_cents: r.cost_cents,
              expected_nano_usd: c.nano_usd,
              # Stock rounds each non-zero price line to the microdollar.
              price_matches:
                is_number(r.cost_cents) and is_integer(c.nano_usd) and
                  abs(r.cost_cents * 10_000_000 - c.nano_usd) <=
                    500 * Enum.count([c.input, c.output, c.read, c.write], &(&1 > 0)) + 0.001,
              unknown_honest:
                Enum.all?(
                  [
                    {"reasoning", "reasoning_tokens"},
                    {"cache_read", "cached_tokens"},
                    {"cache_write", "cache_creation_input_tokens"}
                  ],
                  fn {dim, key} ->
                    if r.usage.accounting["availability"][dim] == "unavailable",
                      do: is_nil(r.usage.details[key]),
                      else: true
                  end
                )
            }

          _ ->
            %{outcome: short(result), price_matches: false, unknown_honest: false}
        end
      end

    calls = T.calls(ctx)

    {%{
       cold_write: match?([%{write: w} | _] when is_integer(w) and w >= 20_000, calls),
       four_cache_hits:
         length(calls) == 5 and Enum.all?(tl(calls), &(is_integer(&1.read) and &1.read >= 20_000)),
       cache_price: Enum.all?(rows, & &1.price_matches),
       unknown_stays_unknown:
         Enum.all?(rows, & &1.unknown_honest) and
           T.price(%{input: 1, output: 1, read: nil, write: 0}) == nil
     }, %{requests: rows}}
  end

  def needles, do: ~w(KESTREL-8192 INDIGO-4761 MAPLE-2057 AMBER-6134)

  def large_context(ctx) do
    filler = String.duplicate(" north east south west", 19_500)

    prompt =
      Enum.join(["Archive begins" | Enum.map(needles(), &"\nRECORD secret=#{&1}\n")], filler) <>
        filler <>
        "\nList the four RECORD secret values from start to finish, separated only by spaces."

    a = agent(ctx, "needles", [], max_payload_bytes: 2_500_000, max_history_bytes: 2_650_000)
    guard = run(a, prompt, max_history_bytes: 8192)
    before = length(T.calls(ctx))
    result = run(a, prompt)
    c = List.first(T.calls(ctx))
    r = if match?({:ok, _}, result), do: elem(result, 1)

    found =
      if r,
        do:
          Regex.scan(~r/(?:KESTREL-8192|INDIGO-4761|MAPLE-2057|AMBER-6134)/, r.output)
          |> List.flatten(),
        else: []

    {%{
       needles_in_order: !!r and String.split(String.trim(r.output)) == needles(),
       recovered_values: Enum.uniq(found) == needles(),
       measured_input_size: !!c and c.input in 300_000..500_000,
       exact_usage: !!r and exact?(r, T.calls(ctx)),
       byte_guard_before_io:
         before == 0 and
           match?({:error, %RunError{reason: {:retention_limit_exceeded, %{limit: 8192}}}}, guard),
       bounded_retention:
         !!r and r.retention.history_bytes == :erlang.external_size(r.messages) and
           r.retention.history_bytes <= 2_650_000 and byte_size(prompt) <= 2_500_000,
       elapsed_recorded: !!c and is_integer(c.elapsed_ms) and c.elapsed_ms >= 0
     },
     %{
       input_bytes: byte_size(prompt),
       found: found,
       output_bytes: r && byte_size(r.output),
       offsets: Enum.map(needles(), fn n -> elem(:binary.match(prompt, n), 0) end),
       retention: r && r.retention,
       outcome: short(result),
       rejected: short(guard)
     }}
  end

  def schema do
    row =
      object(
        %{
          "quantity" => %{"type" => "integer"},
          "shade" => %{"type" => "string", "enum" => ~w(red green blue)}
        },
        ~w(quantity shade)
      )

    object(%{"rows" => %{"type" => "array", "items" => row}, "note" => @string}, ["rows"])
  end

  def record(n) do
    rows =
      for j <- 1..2,
          do: %{"quantity" => 13 * n + j, "shade" => Enum.at(~w(red green blue), rem(n + j, 3))}

    if rem(n, 2) == 0, do: %{"rows" => rows, "note" => "card-#{n}"}, else: %{"rows" => rows}
  end

  defp strict_tool_guard(ctx) do
    try do
      agent(ctx, "strict_tool", [], output: schema(), output_mode: :tool, output_strict: true)
      false
    rescue
      e in ArgumentError -> String.contains?(Exception.message(e), "output_strict")
    end
  end

  def structured_bulk(ctx) do
    guard = strict_tool_guard(ctx)

    rows =
      for n <- 1..100 do
        # 100 tool extractions, alternating default and lenient validation.
        opts = [
          output: schema(),
          output_mode: :tool,
          output_repair: if(rem(n, 2) == 0, do: :lenient, else: :none)
        ]

        extract(ctx, "card#{n}", n, opts)
      end

    strict =
      extract(ctx, "native", 2, output: schema(), output_mode: :native, output_strict: true)

    valid = Enum.count(rows, & &1.correct)
    malformed = put_in(record(2), ["rows", Access.at(0), "shade"], "purple")
    invalid = %Part.ToolCall{tool_name: "final_result", tool_call_id: "control", args: malformed}

    controls =
      for repair <- [:none, :lenient] do
        model = %ExAgent.Models.Test{script: [{:tool_calls, [invalid]}]}

        definition =
          ExAgent.new(
            model: model,
            output: schema(),
            output_mode: :tool,
            output_repair: repair,
            output_retries: 0
          )

        run(definition, "Extract the card") |> short()
      end

    {%{
       all_records_valid: valid == 100,
       invalid_enum_rejected_in_both_controls:
         Enum.all?(controls, &(&1.type == "RunError" and &1.reason == :output_retries_exhausted)),
       zero_invalid_acceptances: Enum.all?(rows, &(!&1.accepted or &1.correct)),
       failures_typed:
         Enum.all?(
           rows,
           &(&1.accepted or &1.outcome.type in ["RunError", "RunError/RequestError"])
         ),
       strict_tool_closed_before_io: guard and T.calls(ctx, "strict_tool") == [],
       strict_native_valid: strict.correct
     },
     %{
       valid: valid,
       denominator: 100,
       synthetic_invalid_controls: controls,
       repaired: Enum.count(rows, & &1.repaired),
       native: strict,
       rows: rows
     }}
  end

  defp extract(ctx, tag, n, opts) do
    expected = record(n)
    a = agent(ctx, tag, [], opts)

    rows =
      Enum.map_join(expected["rows"], "; ", fn row ->
        "#{row["quantity"]} units #{row["shade"]}"
      end)

    note =
      if expected["note"],
        do: "Note: #{expected["note"]}.",
        else: "No note: omit that optional key."

    result =
      run(a, "Card #{n}. Extract these ordered rows: #{rows}. #{note} Preserve values exactly.")

    case result do
      {:ok, r} ->
        %{
          card: n,
          accepted: true,
          correct: r.output == expected,
          repaired: r.output_repair != nil,
          repair: r.output_repair
        }

      _ ->
        %{card: n, accepted: false, correct: false, repaired: false, outcome: short(result)}
    end
  end

  def parallel_tool_calls(ctx) do
    {:ok, track} = Agent.start_link(fn -> %{seen: [], active: 0, peak: 0} end)

    tool =
      Tool.new(
        name: "stamp",
        description: "Record one independent integer ticket.",
        takes_ctx: false,
        max_retries: 0,
        concurrency: :exclusive,
        parameters_json_schema: object(%{"ticket" => %{"type" => "integer"}}, ["ticket"]),
        call: fn %{"ticket" => n} ->
          Agent.update(track, fn s ->
            %{active: s.active + 1, peak: max(s.peak, s.active + 1), seen: [n | s.seen]}
          end)

          Process.sleep(40)
          Agent.update(track, &%{&1 | active: &1.active - 1})
          {:ok, n}
        end
      )

    a = agent(ctx, "batch", [], tools: [tool], max_steps: 2, max_concurrent_tools: 6)

    result =
      run(
        a,
        "In ONE assistant message invoke stamp six times in parallel, once per ticket 1,2,3,4,5,6. The tickets are independent. After all results reply only DONE."
      )

    seen = Agent.get(track, & &1)
    Agent.stop(track)
    calls = T.calls(ctx)
    ids = if calls != [], do: hd(calls).tool_ids, else: []

    receipts =
      case result do
        {:ok, r} ->
          for %Part.ToolReturn{status: :succeeded, tool_call_id: id} <- Message.parts(r.messages),
              do: id

        _ ->
          []
      end

    {%{
       parallel_response: length(ids) == 6 and length(Enum.uniq(ids)) == 6,
       ordered_results_accepted:
         length(calls) == 2 and List.last(calls).result_ids == ids and
           List.last(calls).status == 200 and length(ids) == 6,
       exclusive_serialized: seen.peak == 1 and length(seen.seen) == 6,
       each_effect_and_receipt_once:
         Enum.sort(seen.seen) == Enum.to_list(1..6) and receipts == ids and length(receipts) == 6
     },
     %{
       executions: Enum.reverse(seen.seen),
       peak: seen.peak,
       receipt_ids: receipts,
       outcome: short(result)
     }}
  end

  def error_surface(ctx) do
    rows =
      for {tag, status} <- [
            {"missing", 404},
            {"oversize", 400},
            {"malformed", 400},
            {"invalid_key", 401}
          ] do
        {model, settings} =
          case tag do
            "missing" ->
              base = ReqLLM.model!(T.spec())

              {[model: %{base | id: T.missing(), provider_model_id: T.missing()}],
               [max_tokens: 32]}

            "oversize" ->
              {[], [max_tokens: 128_001]}

            "malformed" ->
              {[], [max_tokens: 32]}

            "invalid_key" ->
              {[key: "synthetic-stress32-invalid"], [max_tokens: 32]}
          end

        opts =
          if tag == "malformed" do
            # A tool result with no preceding assistant tool_use is valid portable
            # message data but violates the provider's Messages protocol.
            orphan = %Part.ToolReturn{
              tool_call_id: "toolu_orphan",
              tool_name: "stamp",
              content: "ok"
            }

            [message_history: [Message.new_request([orphan])]]
          else
            []
          end

        res = run(agent(ctx, tag, model, model_settings: settings), "Return OK", opts)
        calls = T.calls(ctx, tag)
        info = short(res)

        safe =
          case res do
            {:error, %RunError{reason: {:model_request_failed, %ExAgent.RequestError{} = e}}} ->
              safe_diagnostic?(Exception.message(elem(res, 1)) <> inspect(%{e | model: nil}))

            _ ->
              false
          end

        {tag,
         %{
           expected: status,
           outcome: info,
           typed_status: info.type == "RunError/RequestError" and info.status == status,
           one_request: match?([%{status: ^status}], calls),
           safe: safe
         }}
      end

    {Map.new(rows, fn {tag, r} -> {tag, r.typed_status and r.one_request and r.safe} end),
     Map.new(rows)}
  end

  def safe_diagnostic?(s),
    do: not Regex.match?(~r/x-api-key|authorization:|sk-ant-|synthetic-stress32-invalid/i, s)
end
