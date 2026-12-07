---
name: exagent-models
description: >
  Use this skill when selecting an ExAgent 3 cloud or local model,
  connecting stock ReqLLM, diagnosing tool argument rejections, or configuring
  fallback, quotas, spend budgets and context handling.
---

# Select models and bound their use

## When to use

| Need | Entry |
|---|---|
| Catalogue provider and model | `"provider:id"` as `model:`, or `Model.resolve/2` |
| Local OpenAI-compatible tool endpoint | `ollama:`, `vllm:`, or `lmstudio:` with the deployed ID |
| Instance credentials or a custom endpoint | `Models.ReqLLM.new/1` |
| Retry a transient failure or choose a backup | `Models.Fallback.new/1` |
| Bound one execution, a shared quota, or a spend account | `UsageLimits`, `RateLimiter`, or `UsageLimits.Budget` respectively |
| Reduce request context | `Compaction.capability/2` (candidate) |

## Exact APIs

- `Model.resolve(spec, opts)` returns `{:ok, model}` or `{:error, reason}`.
  Use `Model.profile/1` to read the model's declared capabilities.
- `Models.ReqLLM.new(model: spec, base_url: url, api_key: key)` returns the
  stock adapter configuration. For uncatalogued protocols, pass an explicit
  model spec with a wire surface/capabilities or a matching profile.
- `Models.Fallback.new(models: models, max_retries: retries)` accepts a list
  of resolved model instances. `Models.Fallback.codec/1` binds resumable
  state to the configured leaf codecs.
- Pass `%UsageLimits{}` as `usage_limits:` at agent construction. The
  `:usage_limits` call override is candidate. Pass `rate_limiter:` with a
  supervised `RateLimiter.start_link/1` owner.
- `UsageLimits.Budget.new(adapter: adapter, reservation_cents: cents)` returns
  a budget handle. Attach through `:spend_budget` (candidate). Read
  `UsageLimits.Budget.balance/2` and settle authorized verified billing with
  `UsageLimits.Budget.reconcile/3`.
- `Compaction.capability(compactor, opts)` (candidate) returns an agent
  capability for `capabilities:`. Preserve signed prefix and tool pairing.

## Canonical complete snippet

```elixir
alias ExAgent.{Model, Models.Fallback, Models.Test, RateLimiter, Result, UsageLimits}

{:ok, primary} = Model.resolve("test:Order 94 is packed.", [])
backup = %Test{label: "Use backup order data."}
model = Fallback.new(models: [primary, backup], max_retries: 0)

{:ok, quota} = RateLimiter.start_link(
  name: Example.ModelQuota,
  limits: %{"test" => [rpm: 30, tpm: 30_000, concurrency: 2]}
)

agent = ExAgent.new(
  model: model,
  rate_limiter: quota,
  usage_limits: %UsageLimits{request_limit: 2},
  model_settings: [max_tokens: 128]
)

{:ok, %Result{status: :succeeded, output: "Order 94 is packed.", request_count: 1}} =
  ExAgent.run(agent, "What is the status of order 94?")

:ok = GenServer.stop(quota)
```

## Hard invariants & pitfalls

- Use stock ReqLLM. Catalogue configuration resolves without provider IO.
  Provider keys resolve through host config/environment or explicit instance
  credentials. Keep keys out of persisted bindings and logs.
- Local routes use `:chat_tools_v1` and admit unlisted IDs with tools unless
  catalogue metadata opts out. They support plain thinking and `:tool` or
  `:prompted` output. Plain thinking is omitted when sending history.
  Ollama normally needs no key. LM Studio and vLLM use `LMSTUDIO_API_KEY`
  and `OPENAI_API_KEY` respectively unless supplied explicitly.
- Require `{"arguments": {...}}` before tool admission. A recoverable complete
  object with unique keys and no stock argument error consumes `max_retries`
  per function tool name or one `output_retries` for a batch with an output tool.
  Truncated, unparseable or non-object JSON, observable duplicates, exhausted
  budgets and malformed envelopes in Frame 10/11 fail at the request boundary.
  Stock paths can normalize duplicates before ExAgent sees them.
- Fallback preflights every leaf. Default transient status retries apply
  before streaming data (a usage event commits the stream). Transport retry
  requires `retry_transport: true` and can incur another charge. With stock
  ReqLLM 1.32, buffered OpenAI Chat errors populate `RequestError`'s
  `:retry_after_ms` field from valid `Retry-After` headers so Fallback skips a
  retry when the requested delay exceeds the configured budget.
- Check the profile's `forced_tool_choice` field (candidate, struct default
  `false`; ReqLLM resolves it per model) on `Model.profile/1` to see whether an
  adapter can force required or named tool calls. On direct Anthropic Messages,
  Claude Sonnet 5.5, Opus 5.5, Fable 5.1/5.2 and Mythos 5.1/5.2
  (`priv/anthropic-unforced-tools.txt`) — as well as Anthropic Messages or
  OpenRouter with `reasoning_mode: :enabled` — automatically use auto tool
  choice for `:tool` structured output and rely on `:output_retries`. Mythos
  5.1/5.2 require a catalogue with tools enabled or an inline `LLMDB.Model`
  spec declaring tools (bare string IDs in the pinned catalogue return
  `{:unsupported, :tools}` before HTTP); inline specs can also declare
  `capabilities.tools.forced_choice`. On Claude Sonnet 5.5, prefer
  `output_mode: :native, output_strict: true` (Ecto or JSON Schema) or closed
  `"additionalProperties" => false` on `:tool` schemas (open-object `:tool`
  schemas can spend a retry on nested `arguments` under auto tool choice). Stock
  ReqLLM 1.32 maps Anthropic `stop_reason: "refusal"` to `:content_filter`
  without exposing `stop_details`.
- With `output_strict: true` (candidate), each leaf must advertise the
  output mode in its `strict_output_modes` field (candidate) and represent
  the schema. Use `ExAgent.preview_request/3` (candidate) to inspect the projection.
- For agent `strict_tools: true` (candidate), require `Model.profile(model).strict_tools`
  and tool support in every Fallback leaf. The stock ReqLLM adapter exposes
  this on OpenAI and Azure Responses. Test enables it in its default profile
  and respects a custom profile. Custom adapters default to `false`. Local
  Ollama, LM Studio and vLLM profiles reject both strict policies at admission.
  Switching the strict function tool policy retires incompatible replayable
  reasoning on `:prefix` models, including on persistent agent resume.
- Quota estimate/reservation, confirmed request counts and qualified actual
  usage are separate. Partial reports can leave a quota or spend hold in
  place. Unknown cost requires reconciliation, including before settling zero.
- `Message.Usage.cache_hit_ratio/1` (candidate) returns `{:ok, ratio}` when
  the input and cache read counts are available and input semantics establish
  the denominator. Cache writes also need full coverage when the denominator
  includes their count. Incomplete evidence returns `:unknown`.

## Verify

Run `mix exagent.doctor --model PROVIDER:ID` for offline configuration.
`mix exagent.doctor --base-url URL` (candidate) is available for explicit
endpoints. Use `mix exagent.qualify --model PROVIDER:ID` (candidate) only for
authorized acceptance of the deployed tool/stream/output combination.
Use `mix exagent.qualify --model PROVIDER:ID --suite structured_output --json` (candidate)
for the schema matrix and its request ceiling.
Read `docs/guides/models-and-limits.md` and the tools/model contract page.
