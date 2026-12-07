# Reasoning recipes

Choose a recipe by the evidence available for an answer. A deterministic checker can evaluate alternatives, a reviewer can give actionable feedback, and a model with native reasoning can spend more computation on a single request.

## Choosing a reasoning recipe

| Pattern | When to use it | Trade-off (measured 2026-12-06 on Haiku 5.5 & Sonnet 5.5) |
|---|---|---|
| **Plain run** (`ExAgent.run/3`) | Straightforward tasks, extraction, or tool lookups where one pass is already reliable. | Lowest latency and cost: 20/20 on multi-tool tasks on both models; 36/60 ($0.025) on Haiku 5.5 and 43/60 ($0.521) on Sonnet 5.5 on the 60-task suite. |
| **Native reasoning** (`reasoning_mode: :enabled`) | Single-shot reasoning tasks where the model can spend internal thinking tokens without an external verifier. | Strongest cost-adjusted recipe on Haiku 5.5 (73/120 for $0.094 on 120 tasks). On Sonnet 5.5, scored 72/120 ($0.814) due to Anthropic `reasoning_extraction` refusals on Game of 24 hands (see [by-model comparison](#compare-reasoning-recipes-by-model)). |
| **Best of N with verifier** (`Task.async_stream` / `Flow`) | You have a fast, deterministic `valid?/1` checker (math, constraints, schemas, route feasibility). | Highest verified accuracy on Sonnet 5.5 (47/60 on 60 tasks, 79/120 on 120 tasks) and strong gains on Haiku 5.5 (43/60), at ~3× single-call cost. |
| **Judge refinement** (`Judge.output_validator/1`) | You have one concrete, text-checkable criterion (policy, required disclosure, tone) and no deterministic solver. | Matches plain when the criterion is narrow (36/60 on Haiku 5.5, 39/60 on Sonnet 5.5); avoid broad criteria the reviewer cannot verify (e.g. route optimality). |
| **Task router** (cheap model or `Classifier`) | Mixed workloads where simple lookups should skip expensive reasoning or multi-candidate runs. | Saves tokens on easy tasks; misclassifications add one small call and can route a hard task to a weaker agent. |
| **Observed-code selector** (`Capability` + child run) | A tool returns allowed values and the next answer must pick strictly from that observed enum. | 10/10 on both models with native JSON Schema output on the child; the selection request shrank from 638 to 243 input tokens versus a typed output tool. |

## Select the best of N candidates

Use a small nonempty list of agents and a deterministic `valid?` function. For example, a scheduling checker can check precedence, recompute travel time and verify a minimum cost. The first valid candidate in input order wins. Every admitted candidate can incur cost, including candidates that finish after the winner. Run read-only or simulated tools when evaluating alternatives.

```elixir
attempts =
  agents
  |> Task.async_stream(&ExAgent.run(&1, prompt), max_concurrency: 3, timeout: :infinity)
  |> Enum.to_list()

winner =
  Enum.find_value(attempts, fn
    {:ok, {:ok, %{status: :succeeded, output: candidate}}} ->
      if valid?.(candidate), do: {:ok, candidate}

    _ ->
      nil
  end)

# A failed run may carry a partial result. An exited worker has no receipt.
receipts =
  Enum.map(attempts, fn
    {:ok, {:ok, result}} -> result
    {:ok, {:error, %ExAgent.RunError{partial: result}}} -> result
    _ -> nil
  end)

total = fn values ->
  if Enum.all?(values, &is_number/1), do: Enum.sum(values)
end

tokens = fn field, dimension ->
  total.(for receipt <- receipts do
    with %ExAgent.Result{usage: usage} <- receipt,
         "available" <- get_in(usage.accounting, ["availability", dimension]) do
      Map.fetch!(usage, field)
    else
      _ -> nil
    end
  end)
end

%{
  winner: winner || :no_valid_candidate,
  input_tokens: tokens.(:input_tokens, "input"),
  output_tokens: tokens.(:output_tokens, "output"),
  estimated_cents: total.(Enum.map(receipts, fn r -> r && r.cost_cents end))
}
```

A missing total is `nil`. Keep each receipt for its qualified measurements, known cost subtotal and failure reason. Set a run timeout for each worker. For a checkpointed fan-out with versioned merge and recovery, use `ExAgent.Coordination.Flow`.

## Refine an answer with a Judge

Give the reviewer one criterion it can check directly in the text. In this example a customer needs to know when their replacement will ship. A failed review supplies feedback to the writer. Two retries allow at most three drafts. Each review consumes a model request and a malformed verdict can trigger a format reminder.

```elixir
alias ExAgent.Message.Response
check = ExAgent.Judge.output_validator(model: reviewer, on_error: :fail,
  criteria: "The answer tells the customer that their replacement ships within two business days.")

agent = ExAgent.new(model: writer, output_validators: [check], output_retries: 2)
case ExAgent.run(agent, prompt) do
  {:error, %ExAgent.RunError{reason: {:output_retries_exhausted, _}, partial: partial} = error} ->
    last = partial.messages |> Enum.reverse() |> Enum.find(&is_struct(&1, Response))
    {:unverified, Response.text(last), error}
  result -> result
end
```

For an ordinary run, the result accounts for writer and reviewer calls together. Persisted continuation has separate restrictions documented in `ExAgent.Judge`. Score the final answer independently of the reviewer when comparing strategies.

On exhaustion, `partial.output` is `nil`. For this text writer, the last assistant response in `partial.messages` contains the last draft. The example returns it with the error so the host can verify it before use. For properties such as route optimality, use the deterministic verifier in [best of N](#select-the-best-of-n-candidates) to enumerate feasible routes or check an optimality certificate. See [Measurements](#measurements) for Haiku 5.5 and Sonnet 5.5 pass rates with broad vs. single-criterion reviewers.

## Route by task

Give a low-cost model two labels with operational meanings. Bind each to a configured agent in a host-owned map. Keeping the router's result also preserves its usage. The prompt may be in any language the router understands.

```elixir
router = ExAgent.new(
  model: router_model,
  instructions: "Return only SEARCH for constraint solving or optimization, LOOKUP for external records."
)

with {:ok, decision} <- ExAgent.run(router, prompt),
     {:ok, agent} <- Map.fetch(routes, String.trim(decision.output)),
     {:ok, answer} <- ExAgent.run(agent, prompt) do
  {:ok, decision, answer}
end
```

Configure `routes["SEARCH"]` with native reasoning or a verifier and `routes["LOOKUP"]` with the required tools. An unknown label returns `:error` before dispatch. If your backend serves classifiers, `ExAgent.Classifier.classify/2` returns a declared label with qualified usage. Its selector can map a recorded label to a Flow step.

## Use native reasoning

For a single answer with no external state, start with one run. Enable reasoning on a model whose profile can encode it and replay its reasoning across tool calls. The transport options in this example can be an empty keyword list on the direct provider.

```elixir
adapter = ExAgent.Models.ReqLLM.new(
  [model: "anthropic:claude-haiku-5-5", reasoning_mode: :enabled] ++ transport_options
)

ExAgent.new(model: adapter, model_settings: [max_tokens: 4096])
|> ExAgent.run(prompt)
```

Allow enough output tokens for both computation and the visible answer. Compare verifier success, latency and the price of all reported output tokens against a plain run on your own workload. Keep reasoning tokens unknown when the provider supplies only a combined output count. See [Measurements](#measurements) for the Haiku 5.5 and Sonnet 5.5 comparisons.

## Search a small tree with a Flow

For two levels of search, let a versioned map Flow generate one proposal for each branch. The host scores valid proposals, drops duplicates and retains the best two for the next level. Each level has its own continuation ID. Supply a branch template, scoped continuation, initial state and deterministic evaluator. For instance, a route evaluator can reject repeated stops and rank feasible prefixes by a lower bound on remaining cost. Give each independent search its own continuation namespace or ID.

```elixir
alias ExAgent.Coordination.Flow

flow = Flow.new(id: "expand", version: "1", kind: :map, template: template,
                max_items: 4, max_concurrency: 2)

Enum.reduce_while(1..2, {:ok, [root], []}, fn depth, {:ok, frontier, levels} ->
  items = for {parent, i} <- Enum.with_index(frontier), branch <- ["direct", "alternative"] do
    %{id: "#{i}-#{branch}", input: %{state: parent, branch: branch}}
  end

  level = %{continuation | id: "#{continuation.id}-#{depth}"}
  case Flow.run(flow, items, continuation: level) do
    {:ok, result} ->
      scored = for %{status: :succeeded, output: candidate} <- result.steps,
                   {:ok, score} <- [evaluate.(candidate)], do: {score, candidate}
      next = scored |> Enum.uniq() |> Enum.sort() |> Enum.take(2) |> Enum.map(&elem(&1, 1))
      if next == [],
        do: {:halt, {:error, :empty_frontier, levels ++ [result]}},
        else: {:cont, {:ok, next, levels ++ [result]}}

    {:error, error} ->
      {:halt, {:error, error, levels}}
  end
end)
```

Scores increase with cost. The returned level receipts include every admitted branch. This bounded beam may prune the globally optimal path. See the [map Flow setup](../coordination.md#run-a-flow-over-a-manifest) for the template, store and continuation.

## Restrict the next answer to observed tool values

A lookup tool returns the permitted codes. Here the task is to choose the alphabetically first code in that set. A capability reads the most recent lookup in the canonical history, builds a child agent with that enum and returns the child's checked answer to the same root run. Scope the history to the current task.

```elixir
defmodule MyApp.ObservedCodes do
  use ExAgent.Capability
  alias ExAgent.Message
  alias ExAgent.Message.Part
  defstruct [:selector]

  def new(model, opts \\ []) do
    mode = if ExAgent.Model.profile(model).supports_json_schema_output, do: :native, else: :tool

    %__MODULE__{selector: fn schema ->
      ExAgent.new(Keyword.merge(opts, model: model, output: schema, output_mode: mode))
    end}
  end

  @impl true
  def before_model_request(cap, req, ctx) do
    receipt = req.history |> Message.parts() |> Enum.reverse()
              |> Enum.find(&match?(%Part.ToolReturn{tool_name: "seen_codes"}, &1))

    case receipt do
      nil -> {:ok, req}
      %Part.ToolReturn{status: :succeeded, content: %{"codes" => [_ | _] = codes}} ->
        if Enum.all?(codes, &is_binary/1) do
          schema = %{type: "object", properties: %{code: %{type: "string", enum: Enum.uniq(codes)}},
                     required: ["code"], additionalProperties: false}
          case ExAgent.run_child(ctx, cap.selector.(schema), "Choose the alphabetically first code.") do
            {:ok, child} ->
              answer = %Part.Text{content: Jason.encode!(child.output)}
              {:skip, Message.new_response([answer], finish_reason: :stop)}
            {:error, error} -> {:error, error.reason}
          end
        else
          {:error, :missing_confirmed_codes}
        end
      _ -> {:error, :missing_confirmed_codes}
    end
  end
end
```

Install `MyApp.ObservedCodes.new(selector_model)` on the lookup agent. Pass the configured model struct for the child. If its profile supports JSON Schema output, the provider receives the enum as a native response schema. Other tool-capable models receive the enum on a typed output tool. The child receives only the selection rule and the enum. The parent's canonical history supplies the values even when compaction clears the receipt in the parent's model projection. The volatile child shares its parent's limits and accounting. The hook's own `:output` field is read-only. Persisted children require their own continuation contract.

## Compare reasoning recipes by model

### Measurements

All measurements below were recorded on **2026-12-06** on direct Anthropic Messages (**Claude Haiku 5.5** and **Claude Sonnet 5.5**) using provider-reported token counts at list prices. Each figure describes one pass on these workloads; measure on your own tasks before choosing a recipe.

#### 60-task suite and Judge refinement

The 60-task suite covered 20 Game of 24 hands, 20 optimal-route problems and 20 verified multi-tool receipt tasks.

- **Broad vs. narrow Judge criteria (Haiku 5.5):** in two initial passes on the 20 route tasks with Haiku 5.5, a reviewer asked to check every constraint, the arithmetic and the final JSON scored 0/20 in both passes (versus 4/20 and 6/20 for plain runs), exhausting retries on 15 and 11 routes. On the 20 Game of 24 hands it scored 15 then 10 (versus 10 in both plain passes), and both approaches solved 20/20 multi-tool tasks; the second pass also recorded provider content filters on 13/32 second writer requests across the two tool-free categories.
- **Single visible criterion per task (Haiku 5.5 and Sonnet 5.5):** narrowing the reviewer to one visible check (number multiplicity in the final expression, stop coverage in the route, or the presence of two receipt IDs) while keeping the full independent verifier yielded the following Haiku 5.5 results:

| Recipe | Game of 24 | Optimal routes | Tool receipts | Requests | Total list cost |
| --- | ---: | ---: | ---: | ---: | ---: |
| Plain | 11/20 | 5/20 | 20/20 | 100 | $0.0249171 |
| Refine | 11/20 | 5/20 | 20/20 | 160 | $0.0343805 |
| Best of three | 14/20 | 9/20 | 20/20 | 300 | $0.0805155 |

Refine and plain each solved 36/60 on Haiku 5.5 (seven solved only by refine and seven only by plain; paired difference 0 points, 95% interval −11.7 to +11.7) without exhausting retries; on the 40 tool-free tasks, Anthropic returned a content filter on 8/40 first writer calls and 2/5 second writer calls. On the same 60 tasks with Sonnet 5.5, refinement solved 39 ($0.673654; 10/20 hands, 9/20 routes, 20/20 tools), plain solved 43 ($0.521406) and best of three solved 47 ($1.515030). In a paired follow-up on the five revised Game of 24 drafts comparing original vs. paraphrased feedback framing, both wordings triggered filters on the same 3/5 hands.

- **Native reasoning on the 60-task suite (Haiku 5.5):** on the 20 Game of 24 hands, native reasoning solved 18 in the first pass and 19 in the second using 20 calls each time (~$0.0132 and $0.0100), versus 17 and 16 for best of three with 60 calls ($0.0195 and $0.0166); both plain and native runs scored 20/20 on the multi-tool tasks.

#### Observed-code selector (10 cases)

On ten Haiku 5.5 cases, the native JSON Schema selector chose the alphabetically first observed code 10/10 times. Each case took two requests; all ten selection requests carried the four confirmed codes in the provider's JSON schema with an empty tool inventory:

| Request across ten cases | Input / output tokens | List cost |
| --- | ---: | ---: |
| Lookup | 5,010 / 520 | $0.0007610 |
| Choose a code | 2,430 / 110 | $0.0002980 |
| Total | 7,440 / 630 | $0.0010590 |

Switching the child selector from a typed output tool to native JSON Schema reduced each selection request from 638 input and 48 output tokens to 243 input and 11 output tokens. On the same ten cases with Sonnet 5.5, the selector again chose the first confirmed code 10/10 times across two requests per case, for $0.021180 in total.

#### 120-task comparison

A separate 120-task set used 60 new Game of 24 hands and 60 new routes for each model.

| Model | Recipe | Solved | Total list cost |
| --- | --- | ---: | ---: |
| Haiku 5.5 | Native reasoning | 73/120 | $0.094118 |
| Sonnet 5.5 | Native reasoning | 72/120 | $0.813682 |
| Sonnet 5.5 | Best of three | 79/120 | $2.410426 |

On Sonnet 5.5, native reasoning lost 18 of the 60 Game of 24 hands to `stop_reason: "refusal"`. Replaying the native request body directly, Anthropic refused 20 of 36 sends, all with the `reasoning_extraction` category in `stop_details`. These are provider safeguard decisions on HTTP 200 responses, not malformed requests, so ExAgent keeps its defaults. Stock ReqLLM 1.32 reports them as `:content_filter` without the category. If an Anthropic workload shows `:content_filter` finishes on benign tasks, record the failing call and report the examples to the provider.

For reviewer or tree prompts, record which call received the provider's refusal. On five Game of 24 hands, the full draft and feedback produced refusals on the same three hands with both models. Removing both pieces of history still produced 4/10 refusals on Haiku and 2/5 on Sonnet. Two identical Haiku task-only requests gave different outcomes on two of the five hands. These observations leave the cause open and provide no specific reviewer wording to avoid. When comparing models, apply each model's supported reasoning settings: Sonnet 5.5 rejects Haiku's `thinking.type=disabled` with HTTP 400 before inference.
