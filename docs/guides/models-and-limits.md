# Models, budgets and limits

ExAgent uses stock [ReqLLM](https://hex.pm/packages/req_llm) to connect to
OpenAI, Anthropic, Google Gemini, OpenRouter, Azure, Vertex, Amazon Bedrock and
local OpenAI-compatible servers (Ollama, vLLM, LM Studio, llama.cpp) through
one consistent Elixir contract.

**What ExAgent simplifies:**

- **One-line model selection:** Pass `"anthropic:claude-sonnet-5-5"` or
  `"ollama:llama3.3"` — ExAgent resolves the wire profile automatically without
  hand-wiring HTTP clients.
- **Explicit credential ownership:** Use environment keys for quick scripts or
  pass per-tenant `api_key:` / `auth_token:` on the model struct without ever
  leaking keys into snapshots or logs.
- **Safe tool calls & local thinking models:** ExAgent validates complete tool
  envelopes before running any tool, automatically asks models to fix malformed
  envelopes when retry budget allows, and streams thinking tokens from local
  reasoning models cleanly.
- **Hard production guardrails on cost and scale:** Enforce request/tool caps
  (`UsageLimits`), shared RPM/TPM/concurrency queues (`RateLimiter`),
  PostgreSQL spend budgets (`UsageLimits.Budget`), automatic context compaction
  and model fallbacks.

> #### How to read this guide {: .tip}
>
> Start with **Part 1** to connect your model, then jump straight to the
> production controls you need:
>
> | Part | What you will learn | Start at |
> |---|---|---|
> | **1. Connect a model (start here)** | Task selector, one-line cloud models, local Ollama/vLLM, per-tenant keys & custom endpoints | [Choose by task](#choose-by-task) |
> | **2. Reasoning, caching & media** | Profiles, Claude 5.x tool choice, thinking modes, prompt caching, images/PDFs/audio, Media, Embeddings & Citations | [Profiles](#profiles) |
> | **3. Context & failover** | Compaction, overflow recovery, retries & multi-provider `Fallback` | [Compact long conversations](#compact-long-conversations) |
> | **4. Production quotas & budgets** | `RateLimiter`, `UsageLimits`, `WrapUp`, spend `Budget` & error catalog | [Share a provider quota across runs](#share-a-provider-quota-across-runs) |
>
> For exhaustive provider wire rules, accounting fields and quota specs, see
> [Tools & models contracts](llm/tools-and-models-contracts.md).

## Choose by task

Pick the simplest model configuration that matches what your feature needs:

| Task | Recommended setup |
|---|---|
| Local development & offline tests | `model: "test"` or `%ExAgent.Models.Test{script: [...]}` |
| General cloud assistant with tools & Ecto output | `"anthropic:claude-sonnet-5-5"`, `"openai:gpt-5.5"`, or `"google:gemini-3.5-flash"` |
| Local / self-hosted inference (0 € cost) | `"ollama:llama3.3"`, `"vllm:my-model"`, or `"lmstudio:my-model"` |
| Multi-tenant SaaS with per-customer keys | `ExAgent.Models.ReqLLM.new(model: ..., api_key: tenant_key)` |
| Multi-provider routing or gateway (OpenRouter) | Explicit model map + `ExAgent.Models.Fallback` |
| Long conversations approaching context limit | Add `ExAgent.Compaction.capability/2` + `context_overflow:` |

### Image results from tools

If your tools return images (`result_mode: :multimodal`), use a model profile
that accepts image tool returns: Anthropic Messages, OpenAI Responses, Gemini,
or a Chat endpoint whose capabilities declare `:image` input.

## Connect a catalogue model in one line

For standard cloud providers, pass `"provider:model_id"` directly:

```elixir
agent = ExAgent.new(model: "anthropic:claude-sonnet-5-5", tools: tools)
```

ExAgent resolves the profile from the local catalogue without IO and reads the
provider's API key at request time via `ReqLLM.Keys` (checking `config :req_llm`
then environment variables like `ANTHROPIC_API_KEY` or `OPENAI_API_KEY`). The
key is never stored on the `%ExAgent{}` struct or persisted in snapshots.

### Local models

Point ExAgent directly at **Ollama**, **vLLM** or **LM Studio** using the
`"ollama:..."`, `"vllm:..."` or `"lmstudio:..."` prefixes (for **llama.cpp**
OpenAI-compatible servers, use `"vllm:<model_id>"` with `base_url:`):

```elixir
agent = ExAgent.new(model: "ollama:llama3.3", tools: tools)
```

- **Zero warning noise on custom local IDs:** ExAgent retains catalogue metadata
  for known IDs and builds an inline stock model spec for unlisted local model
  names automatically.
- **Custom host or port (`vllm:` / `llama.cpp`):**
  `ExAgent.Models.ReqLLM.new(model: "vllm:my-model", base_url: "http://127.0.0.1:8035/v1", api_key: key)`.
- **Local thinking models & structured output:** `:chat_tools_v1` preserves
  plain unsigned thinking blocks (`reasoning_content` / `<think>`) and streams
  `:thinking_delta` events while omitting plain thinking on replay. For Ecto or
  JSON Schema output on local routes, use `output_mode: :tool` (default) or
  `output_mode: :prompted` (`:native` is rejected on `:chat_tools_v1`):

```elixir
local_model =
  ExAgent.Models.ReqLLM.new(
    model: "vllm:my-local-model",
    base_url: "http://127.0.0.1:8035/v1",
    api_key: System.fetch_env!("OPENAI_API_KEY")
  )

agent =
  ExAgent.new(
    model: local_model,
    tools: MyApp.BillingTools.tools(),
    output: MyApp.RefundSummary,
    output_mode: :tool,
    output_retries: 2
  )
```

- **Verify your local server:** Run `mix exagent.doctor --model ollama:llama3.3`
  and `mix exagent.qualify --model ollama:llama3.3` to verify your server's
  tool parser before relying on it in production.

## Resolve a model with instance credentials

When your application owns credentials explicitly (for instance, per-tenant
BYOK keys), resolve the model once with `api_key:` (or `auth_token:` for
Anthropic / Vertex OAuth bearers). ExAgent will never fall back to global
environment variables:

```elixir
{:ok, model} = ExAgent.Model.resolve({:openai, id: "gpt-4o-mini"},
  api_key: System.fetch_env!("OPENAI_API_KEY")
)
agent = ExAgent.new(model: model, instructions: "Be concise.")
```

Keep credential-bearing model structs out of logs and persisted snapshots.

## Configure an explicit endpoint

For private gateways, fine-tunes or models absent from the local catalogue,
declare the wire protocol and capabilities explicitly as a map:

```elixir
model = ExAgent.Models.ReqLLM.new(
  model: %{
    provider: :openai,
    id: "gpt-4o-mini",
    capabilities: %{tools: %{enabled: true}, reasoning: %{enabled: false}},
    extra: %{wire: %{protocol: "openai_chat"}}
  },
  api_key: System.fetch_env!("OPENAI_API_KEY")
)
```

### Copy a tested gateway configuration

Here is a complete, explicit gateway configuration reaching a model through
OpenRouter's OpenAI Chat endpoint with reasoning disabled:

```elixir
model = ExAgent.Models.ReqLLM.new(
  model: %{
    provider: :openai, id: "openai/gpt-6-luna",
    capabilities: %{
      tools: %{enabled: true},
      reasoning: %{enabled: true, effort: %{supported: true, values: ["none"]},
        thinking: %{supported: true, disable_supported: true}}
    },
    modalities: %{input: [:text, :image], output: [:text]},
    extra: %{wire: %{protocol: "openai_chat"}}
  },
  base_url: "https://openrouter.ai/api/v1",
  api_key: System.fetch_env!("OPENROUTER_API_KEY"),
  profile: :chat_tools_v1, reasoning_mode: :disabled, total_timeout: 45_000
)
```

Verify any new gateway/model pairing with `mix exagent.qualify` before shipping
to production (see [Supported features and limits](support.md)).

### Azure, Vertex, Bedrock

Cloud enterprise hosts work through stock ReqLLM with explicit `base_url:` or
provider options:

```elixir
model = ExAgent.Models.ReqLLM.new(
  model: "azure:gpt-4o-mini",
  base_url: "https://my-resource.openai.azure.com/openai/v1",
  api_key: System.fetch_env!("AZURE_OPENAI_API_KEY"),
  provider_options: [deployment: "support-assistant"]
)
agent = ExAgent.new(model: model, tools: tools)
```

For Vertex and Bedrock, configure credentials/region in ReqLLM and omit
`base_url:` so stock ReqLLM derives the regional endpoint automatically.

### Amazon Bedrock InvokeModel

Use Bedrock's `InvokeModel` route when targeting a model configured for direct
invocation via ReqLLM's Bedrock provider options. Verify tool and streaming
support with `mix exagent.qualify`.

### Amazon Bedrock Converse

Use Bedrock's `Converse` wire route for unified multi-model chat and tool
calling across Bedrock models; check [Supported features and limits](support.md)
for verified modality boundaries.

> #### Part 2 — Reasoning, caching, multimodal & media {: .info}
>
> Once your model is connected, use these sections to inspect wire profiles,
> configure thinking modes, enable prompt caching, attach images/PDFs/audio,
> or run media, embeddings and classifiers.

## Profiles

ExAgent maps every ReqLLM model to a concrete wire profile (`:openai_responses_v1`,
`:anthropic_messages_v1`, `:gemini_v1`, `:chat_tools_v1`, `:text_v1`, etc.) so
incompatible combinations fail eagerly before wasting money or mis-parsing a
stream. Inspect any model's resolved profile with `ExAgent.Model.profile/1` or
`mix exagent.doctor --model <id>`.

### Tool argument envelope

At the stock ReqLLM wire boundary, every ExAgent tool call validates that the
model returned a complete, well-formed JSON argument envelope
(`{"arguments": {...}}`) *before* any tool executes.

- **What happens if a model flattens or mis-shapes a complete JSON object?**
  In live runs and persisted single-agent (Frame 3) continuations, ExAgent
  invalidates the entire batch (zero side effects), appends a clear correction
  notice, and asks the model to try again — spending each distinct function
  tool's `:max_retries` (or `:output_retries` once if the batch includes an
  output tool).
- **What stays immediately fatal (`:invalid_tool_arguments`)?** Truncated or
  unparseable JSON, non-object payloads, observable duplicate keys, stock
  argument errors, zero or exhausted retry budget, or malformed envelopes in
  durable workflow steps (Frame 10/11) — guaranteeing a cut-off stream never
  executes a half-parsed tool call.

### Forced tool choice on Claude 5.x models

Added in 3.2.0, the candidate `ExAgent.ModelProfile.forced_tool_choice` field
reports whether the configured adapter can request a required (`any`) or named
tool call on the wire. The struct default is `false` for custom adapters; the
ReqLLM adapter resolves it per model.

On direct Anthropic Messages, **Claude Sonnet 5.5, Opus 5.5, Fable 5.1/5.2 and
Mythos 5.1/5.2** (the list in `priv/anthropic-unforced-tools.txt`) reject forced
tool choice (`tool_choice: type "tool"` or `"any"`) with HTTP 400, even with
reasoning disabled. Enabled reasoning (`reasoning_mode: :enabled`) on Anthropic
Messages or OpenRouter also disables forced choice. For these models ExAgent
sends automatic tool choice for tool-based structured output
(`output_mode: :tool`) and relies on local validation and `:output_retries`
(`:output_retries_exhausted` if the model keeps answering in plain text). A
catalogue entry or an inline `LLMDB.Model` that declares
`capabilities: %{tools: %{forced_choice: true | false}}` takes precedence.
Inspect the resolved flag with `ExAgent.Model.profile(model).forced_tool_choice`.

> **Tip for Claude Sonnet 5.5 structured output:** prefer `output_mode: :native`
> with `output_strict: true` (works for both JSON Schemas and Ecto schemas in a
> single turn, sync or streaming). If you use `output_mode: :tool`, closed JSON
> Schemas with `"additionalProperties" => false` also succeed on the first turn;
> open-object schemas (including Ecto-derived schemas) can occasionally spend a
> retry when the model nests `arguments` twice under automatic tool choice, so
> set `output_retries: 2` or switch to `output_mode: :native, output_strict: true`.

> **Note on Claude Mythos 5.1/5.2:** in the pinned `llm_db` catalogue,
> `anthropic:claude-mythos-5-1` and `anthropic:claude-mythos-5-2` do not yet
> advertise tool support, so calling them by bare string ID with tools or
> `output_mode: :tool` fails before the first HTTP request with
> `{:unsupported, :tools}`. To use tool-based structured output with Mythos
> 5.1/5.2, wait for a catalogue update that enables tools or pass an inline
> `LLMDB.Model` map that declares tool capabilities (wire support in the
> adapter is separate from whether your Anthropic account has access to a live
> Mythos endpoint):
>
> ```elixir
> model =
>   ExAgent.Models.ReqLLM.new(
>     model: %{
>       provider: :anthropic,
>       id: "claude-mythos-5-1",
>       capabilities: %{tools: %{enabled: true}, reasoning: %{enabled: false}}
>     },
>     api_key: key
>   )
>
> ExAgent.Model.profile(model).forced_tool_choice
> # => false
> ```

## Choose the reasoning mode

Turn reasoning on or off explicitly per model instance so fast extraction jobs
don't pay reasoning latency while complex planning agents do:

```elixir
model = ExAgent.Models.ReqLLM.new(
  model: "openai:gpt-5.5",
  api_key: key,
  reasoning_mode: :enabled,
  reasoning_effort: "medium"
)
```

Supported modes are `:disabled`, `:enabled`, and `:omit` (leave provider
default untouched).

## Preserve prefix-bound reasoning

Providers like Anthropic (signed thinking blocks) and OpenAI Responses
(encrypted reasoning items) tie opaque reasoning tokens to the exact message
prefix. ExAgent preserves those native blocks across tool rounds automatically
within the same provider, and rejects unsafe cross-provider replay unless you
explicitly opt into `foreign_history: :portable`.

## Model terminals

ExAgent normalizes provider finish reasons (`:stop`, `:tool_calls`, `:length`,
`:content_filter`, `:error`, etc.). Any non-`:stop` / non-`:tool_calls`
terminal fails the run cleanly with `{:incomplete_response, finish_reason}` in
`%ExAgent.RunError{}` so truncated outputs (`:length`) and refusals are never
mistaken for a complete answer. Note that stock ReqLLM 1.32 maps Anthropic
`stop_reason: "refusal"` to `:content_filter` and omits `stop_details`, so
provider refusal categories (such as `reasoning_extraction`) are not exposed to
the host.

Custom adapters must return complete `Message.Response` structs containing
valid `Part.Text`, `Part.Thinking` and `Part.ToolCall` structs, using UTF-8
strings and placing custom extensions in each part's `metadata` map. If any
part of a completed response is malformed, ExAgent rejects the entire batch
before dispatching any tool: live runs fail with `:invalid_model_result` in
`%ExAgent.RequestError{}`, while persisted runs record
`:invalid_checkpoint_response` alongside the omission marker. Malformed tool
arguments continue through the normal correction path.

## Route OpenRouter Chat tools explicitly

Pin a specific upstream provider on OpenRouter with `openrouter_provider:` when
you need deterministic tool-calling compliance:

```elixir
model = ExAgent.Models.ReqLLM.new(
  model: %{
    provider: :openrouter,
    id: qualified_model_id,
    capabilities: %{tools: %{enabled: true}, reasoning: %{enabled: false}},
    extra: %{wire: %{protocol: "openai_chat"}}
  },
  api_key: System.fetch_env!("OPENROUTER_API_KEY"),
  provider_options: [
    openrouter_provider: %{only: [qualified_provider_id], allow_fallbacks: false}
  ]
)
```

## Keep reasoning on with OpenRouter tools

Combine explicit OpenRouter routing with `reasoning_mode: :enabled` and
`reasoning_effort: "medium"` on reasoning-capable models that preserve tool
calling cleanly.

## Cache stable prompt prefixes

Enable prompt caching on long static system prompts or large reference blocks
to cut latency and input token costs:

```elixir
model = ExAgent.Models.ReqLLM.new(
  model: openrouter_spec,
  api_key: System.fetch_env!("OPENROUTER_API_KEY"),
  prompt_cache: [ttl: "5m"]
)
```

### Flex with fallback to Standard

Save money on batch jobs by trying OpenAI's `:flex` tier first and falling
back seamlessly to `:default` on `429` capacity limits:

```elixir
alias ExAgent.Models.{Fallback, ReqLLM}

opts = [model: "openai:gpt-6-luna", api_key: System.fetch_env!("OPENAI_API_KEY")]
flex = ReqLLM.new([service_tier: :flex] ++ opts)
standard = ReqLLM.new([service_tier: :default] ++ opts)

model = Fallback.new(models: [flex, standard], max_retries: 0, retry_statuses: [429])
agent = ExAgent.new(model: model)
```

## Send images and documents

Pass a list of content parts instead of a plain string to send images, PDFs or
provider-hosted files alongside text:

```elixir
ExAgent.run(agent, [
  %{type: "text", text: "Summarize the report and describe the chart."},
  %{type: "image", data: Base.encode64(png), media_type: "image/png"},
  %{type: "file", data: Base.encode64(pdf), media_type: "application/pdf",
    filename: "report.pdf"}
])
```

ExAgent validates UTF-8, Base64, URL schemes, model modality support and
`:max_history_bytes` *before* making any HTTP request (oversized prompts fail
cleanly with `{:retention_limit_exceeded, %{boundary: :input, ...}}`).
Remember that Base64 adds ~33% to raw file size.

### Attach a provider-hosted PDF to a Gemini turn

Avoid re-uploading large PDFs by passing a Gemini Files API reference:

```elixir
alias ExAgent.Message.Part.User

agent = ExAgent.new(model: "google:gemini-3.5-flash-lite")
reference = User.file_reference(:google, pdf_uri, "application/pdf", pdf_size_bytes)
ExAgent.run(agent, [%{type: :text, text: "Summarize the report."}, reference])
```

### Attach audio to a Gemini turn

Send inline audio clips to audio-capable Gemini models (works with streaming
replies too):

```elixir
agent = ExAgent.new(model: "google:gemini-3.5-flash-lite")

ExAgent.run(agent, [
  %{type: "text", text: "Summarize this recording."},
  %{type: "file", data: Base.encode64(wav), media_type: "audio/wav", filename: "clip.wav"}
], stream_text: true)
```

### Attach an Anthropic-hosted file

Pass an Anthropic Files API ID the same way:

```elixir
reference = ExAgent.Message.Part.User.file_reference(:anthropic, uploaded_id, "application/pdf", size_bytes)
ExAgent.run(agent, [reference])
```

## Run bounded media operations

`ExAgent.Media` provides bounded transcription (`transcribe/3`), speech
synthesis (`speak/3`) and image generation (`generate_image/3`) — sharing the
same `rate_limiter:`, `spend_budget:` and byte/timeout guards as chat runs:

```elixir
alias ExAgent.Media

defmodule MyApp.Voice do
  def transcript(bytes, quota) do
    Media.transcribe("openai:whisper-1", {:binary, bytes, "audio/wav"},
      rate_limiter: quota,
      max_input_bytes: 500_000,
      timeout: 10_000
    )
  end
end
```

Expose media operations directly to an agent with `ExAgent.Media.tools/1`
(backed by a `ResultStore` so large binary outputs stay out of chat history).

### Qualify media providers

Check [Supported features and limits](support.md) and test your exact media
model with small synthetic fixtures before enabling it for end users.

## Embed text and rerank documents

`ExAgent.Embeddings` exposes bounded vector embeddings and document reranking
with the same quota and spend-budget controls — usable directly from Elixir or
wrapped as agent tools via `Embeddings.tools/1`:

```elixir
alias ExAgent.Embeddings

{:ok, %{vectors: [vector], usage: usage}} =
  Embeddings.embed("openai:text-embedding-3-small", "a green lantern",
    rate_limiter: quota,
    spend_budget: budget,
    estimated_tokens: 32,
    req_llm: [dimensions: 128]
  )

{:ok, %{results: ranks}} =
  Embeddings.rerank("cohere:rerank-v3.5", query, documents,
    rate_limiter: quota,
    spend_budget: budget,
    estimated_tokens: 512,
    req_llm: [top_n: 3]
  )
```

## Classify with a decision model

`ExAgent.Classifier` gives you fast, closed-set classification backed by either
an LLM (`Classifier.ReqLLM`) or an in-BEAM `Nx.Serving` (`Classifier.NxServing`
with Bumblebee) — reusable for routing, [guardrails](tools-and-output.md#check-a-value-with-a-classifier)
and [evaluations](testing.md):

```elixir
alias ExAgent.Classifier

classifier =
  Classifier.new(
    adapter: Classifier.ReqLLM.new("openai:gpt-6-luna"),
    instructions: "Which team should handle this request?",
    labels: %{"billing" => "Payments or refunds", "support" => "Other requests"}
  )

{:ok, decision} = Classifier.classify(classifier, "Can you refund my last payment?")
decision.label
```

Act only on an `{:ok, decision}` result: a reply arriving after the deadline
returns `:deadline_exceeded` (preserving any measured usage), while a worker
timeout with no reply returns `:result_unconfirmed` to signal that the provider
may still have processed the input.

## Read citations from a response

When a provider returns grounded source citations, read them with
`ExAgent.Result.citations/1` and slice the exact UTF-8 answer span:

```elixir
alias ExAgent.Message.{Citation, Part}

citation =
  Citation.new(:document, "2026-report",
    quote: "42 units",
    source_range: %Citation.Range{unit: :page, start: 2, end: 3},
    answer_range: %Citation.Range{unit: :byte, start: 0, end: 10}
  )

response =
  ExAgent.Message.new_response([%Part.Text{content: "The report states 42."}],
    citations: [citation],
    finish_reason: :stop
  )

agent = ExAgent.new(model: %ExAgent.Models.Test{script: [response]})
{:ok, result} = ExAgent.run(agent, "What does the report say?")
[%Citation{answer_range: %Citation.Range{start: first, end: last}}] =
  ExAgent.Result.citations(result)

binary_part(result.output, first, last - first)
# => "The report"
```

## Read assistant narration

Models often emit short status text ("Let me check order #42…") in the same
turn as a tool call. ExAgent keeps that narration separate from the final
answer — stream it as `:commentary_delta` for responsive UIs while delivering
only the validated terminal answer as `result.output`.

> #### Part 3 — Context management & failover {: .info}
>
> Keep long conversations within the context window and survive transient
> provider outages with automatic retries and model fallbacks.

## Compact long conversations

Long tool-heavy threads hit context windows quickly. `ExAgent.Compaction`
projects a smaller next model request while keeping canonical conversation
history untouched:

```elixir
alias ExAgent.Compaction

edit = Compaction.capability(Compaction.ClearToolResults,
  threshold_tokens: 12_000,
  keep_recent: 3,
  exclude_tools: ["decisions"],
  keep_call_ids: ["baseline"]
)

agent = ExAgent.new(model: %ExAgent.Models.Test{}, capabilities: [edit])
{:ok, %{status: :succeeded}} = ExAgent.run(agent, "Start")
```

For older dialogue turns, use `ExAgent.Compaction.Summary` with an
`ExAgent.Compaction.Memo` cache so summaries are not recomputed on every turn.

### Recovering from a provider context overflow

Add `:context_overflow` *(candidate)* on `ExAgent.new/1` to compact and retry
automatically if a provider still rejects a request for exceeding its context
window:

```elixir
agent = ExAgent.new(
  model: %ExAgent.Models.Test{},
  context_overflow: {ExAgent.Compaction.ClearToolResults, [threshold_tokens: 0, keep_recent: 0]}
)
```

## Retry and fall back to another model

Wrap primary and backup models in `ExAgent.Models.Fallback` so transient `429`
or `5xx` outages fail over transparently (set `foreign_history: :portable` on
cross-provider routes). With stock **ReqLLM 1.32** (required in 3.2.0), buffered
OpenAI Chat errors now populate `RequestError.retry_after_ms` from valid
`Retry-After` headers, allowing `Fallback` to honor the server's delay or skip
a retry immediately when the requested delay exceeds your backoff or deadline
budget:

```elixir
primary = ExAgent.Models.ReqLLM.new(Keyword.put(primary_options, :foreign_history, :portable))
backup = ExAgent.Models.ReqLLM.new(Keyword.put(backup_options, :foreign_history, :portable))

model = ExAgent.Models.Fallback.new(models: [primary, backup], max_retries: 2)
agent = ExAgent.new(model: model, tools: tools)
```

### Report the answering route

Inspect `response.model_name` across `result.new_messages` to report which
unique route answered each turn (keeping shared model names explicitly
`:unknown` until paired with transport-level receipts):

```elixir
alias ExAgent.{Message.Response, Model}

routes = [{"primary", primary}, {"backup", backup}]
by_name = Enum.group_by(routes, fn {_, model} -> Model.model_name(model) end)

answers =
  for %Response{model_name: name} <- result.new_messages do
    case by_name[name] do
      [{route, model}] -> %{route: route, provider: Model.system(model), model: name}
      _ -> %{route: :unknown, model: name}
    end
  end

%{
  answers: answers,
  total_cents: result.cost_cents,
  known_subtotal_cents: result.usage.accounting["cost"]["subtotal_cents"]
}
```

> #### Part 4 — Production quotas, usage limits & spend budgets {: .info}
>
> Enforce shared RPM/TPM/concurrency limits, per-run caps, graceful wrap-up
> turns and PostgreSQL spend ledgers across agents and sub-agents.

## Share a provider quota across runs

Supervise an `ExAgent.RateLimiter` to coordinate RPM, TPM and in-flight
concurrency across every agent sharing a provider account — preventing
thundering-herd `429` storms:

```elixir
children = [
  {ExAgent.RateLimiter,
   name: MyApp.ModelQuota,
   limits: %{"test" => [rpm: 60, tpm: 100_000, concurrency: 4]}}
]
{:ok, _supervisor} = Supervisor.start_link(children, strategy: :one_for_one)

agent = ExAgent.new(model: "test", rate_limiter: MyApp.ModelQuota,
                    model_settings: [max_tokens: 512])
{:ok, result} = ExAgent.run(agent, "Hello")
```

### Fall back after a confirmed quota refusal

Set `fallback_on_quota_denial: true` on `ExAgent.Models.Fallback` so a
confirmed local quota refusal routes immediately to a backup model instead of
waiting out a cooldown.

### Share a provider quota across replicas

Back `RateLimiter` with `ExAgent.RateLimiter.Postgres` so multiple Phoenix or
Oban nodes enforce one shared provider quota across your cluster:

```elixir
handle = ExAgent.RateLimiter.Postgres.new(MyApp.Repo, scope: "provider-account-1")

{ExAgent.RateLimiter,
 name: MyApp.SharedQuota,
 limits: %{"openai:gpt-4o-mini" => [rpm: 60, tpm: 100_000, concurrency: 4]},
 shared: [adapter: {ExAgent.RateLimiter.Postgres, handle}, lease_ms: 120_000, timeout: 5_000]}
```

### Allocate a limiter per tenant

Register one `ExAgent.RateLimiter` per tenant under a `DynamicSupervisor` and
`Registry` (`{:via, Registry, {MyApp.TenantQuotas, tenant_id}}`) so one busy
customer never starves another.

## Bound requests and tool calls

`ExAgent.UsageLimits` puts hard ceilings on requests, tool calls, tokens and
estimated spend for a run and all of its delegated children:

```elixir
agent = ExAgent.new(
  model: "test",
  usage_limits: %ExAgent.UsageLimits{request_limit: 3, tool_calls_limit: 2}
)
{:ok, result} = ExAgent.run(agent, "Hello!")
result.request_count
# => 1
```

## Close before a run limit

Add `ExAgent.UsageLimits.WrapUp` so an agent approaching its request, token or
deadline cap gets one graceful final turn to synthesize what it already knows
instead of abruptly failing:

```elixir
alias ExAgent.{UsageLimits, Models.Test}
alias ExAgent.UsageLimits.WrapUp

agent =
  ExAgent.new(
    model: %Test{label: "Here is what I found."},
    usage_limits: %UsageLimits{request_limit: 1},
    capabilities: [WrapUp.new(remaining_requests: 1)]
  )

{:ok, result} = ExAgent.run(agent, "Summarize what you know.")
:request_limit = WrapUp.reason(result)
```

For delegated multi-agent runs where a parent and child share the same
`request_limit`, pass `WrapUp.new(remaining_requests: 2)` so the parent keeps
enough room to summarize after its last child finishes.

## Finish at the step limit

By default (`on_max_steps: :error`), hitting `max_steps:` fails cleanly and
retains every completed tool return in `partial`:

```elixir
alias ExAgent.Message.Part.ToolCall

lookup = ExAgent.Tool.new(name: "lookup", call: fn _, _ -> "Found." end)
call = %ToolCall{tool_name: "lookup", tool_call_id: "lookup-1", args: %{}}
model = %ExAgent.Models.Test{script: [{:tool_calls, [call]}]}
agent = ExAgent.new(model: model, tools: [lookup], max_steps: 1)

{:error, %ExAgent.RunError{reason: {:max_steps_exceeded, 1}, partial: partial}} =
  ExAgent.run(agent, "Look up the answer.")

partial
```

Set `on_max_steps: :final` if you want the final step to disable function tools
and ask the model for a best-effort final answer instead.

## Reserve a shared spend budget

For multi-tenant SaaS billing ceilings across runs and nodes, attach a
`spend_budget:` *(candidate)* backed by PostgreSQL (`ExAgent.UsageLimits.Budget.Postgres`)
or ETS. ExAgent reserves cents before requests and settles actual or estimated
spend automatically:

```elixir
alias ExAgent.UsageLimits.Budget
alias ExAgent.UsageLimits.Budget.Postgres

account =
  Postgres.new(MyApp.BudgetRepo,
    scope: tenant_id,
    limit_cents: 250,
    window_ms: 86_400_000
  )

budget = Budget.new(adapter: {Postgres, account}, reservation_cents: 2)
agent = ExAgent.new(model: model, spend_budget: budget)
```

### Price media and tools

Paid external tools (like search APIs or image generation) can declare
`reservation_cents:` and return `{:ok, value, Usage.with_estimated_cost(nil, billed_cents)}`
so tool charges settle against the same tenant spend budget.

## Read the spend ledger

Inspect current held balance, settled spend and remaining window allowance from
your budget adapter (`ExAgent.UsageLimits.Budget.balance/2`) to power tenant
dashboards, quota alerts or approval review cards.

## Track spend by tenant

Pass per-turn `usage_limits:` *(candidate)* (with `accounting: :estimated` and
`max_budget_cents:`) and an `estimate_cost:` function to
`ExAgent.Server.send_message/3` to cap individual user turns inside a tenant's
overall budget.

### Qualify usage in an adapter

ExAgent never pretends an unknown token count is `0`. Custom model adapters
report exact or normalized usage with explicit availability and cost
provenance:

```elixir
alias ExAgent.Message
alias ExAgent.Message.{Part, Usage}

usage = %Usage{
  input_tokens: 120,
  output_tokens: nil,
  accounting: %{
    "version" => 1,
    "source" => "model",
    "quality" => "normalized",
    "provider_presence" => "unknown",
    "input_semantics" => "unknown",
    "reasoning_semantics" => "unknown",
    "availability" => %{
      "input" => "available",
      "output" => "unavailable",
      "cache_read" => "unavailable",
      "cache_write" => "unavailable",
      "reasoning" => "unavailable"
    },
    "cost" => %{
      "source" => "estimator",
      "quality" => "estimated",
      "availability" => "partial",
      "cents" => nil,
      "subtotal_cents" => 0.25
    }
  }
}

reply = Message.new_response([%Part.Text{content: "Answer."}],
  usage: usage,
  finish_reason: :stop
)
agent = ExAgent.new(model: %ExAgent.Models.Test{script: [reply]})
{:ok, result} = ExAgent.run(agent, "Read the source.")
%{"availability" => coverage, "quality" => quality, "cost" => cost} = result.usage.accounting

%{
  requests: result.request_count,
  tokens: %{
    quality: quality,
    input: {result.usage.input_tokens, coverage["input"]},
    output: {result.usage.output_tokens, coverage["output"]}
  },
  cost_cents: result.cost_cents,
  known_subtotal_cents: cost["subtotal_cents"]
}
```

Keep `details` as a plain map. During streaming, each usage update carries
cumulative totals for that request and reconciles aliased counter names — for
example, `%{"cached_tokens" => 5}` followed by `%{"cache_read_input_tokens" => 11}`
records `11` cache reads, a later measured `0` replaces the count, and a
missing measurement preserves the previous subtotal as partial. When both input
and output are marked `"unavailable"`, numeric placeholders will not re-invoke
your cost estimator (the existing estimate stays intact for budget checks),
whereas an explicitly measured zero can update it.

## Configuration errors and run failures

Invalid construction options (unknown keys, bad limits, invalid profiles) raise
`ArgumentError` eagerly before IO. Operational failures during a run — missing
credentials, HTTP errors, quota denials, step/usage exhaustion — return
`{:error, %ExAgent.RunError{reason: reason, partial: partial}}` so you can
inspect partial progress and handle retries explicitly. See
[Diagnose an integration](troubleshooting.md) for a symptom lookup table.

API: `ExAgent.Model`, `ExAgent.Models.ReqLLM`, `ExAgent.Models.Fallback`,
`ExAgent.UsageLimits`, `ExAgent.UsageLimits.Budget`, `ExAgent.RateLimiter`,
`ExAgent.Compaction`, `ExAgent.Media`, `ExAgent.Embeddings`, `ExAgent.Classifier`.
