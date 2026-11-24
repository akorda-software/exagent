# Tools and structured output

A tool gives an agent a bounded way to invoke application code. An output schema
gives your application a validated final value. They share JSON Schema support,
but a tool return and the final agent output are different results.

This page uses the deterministic Test model throughout. To use these APIs with
a provider, configure the explicit [Chat tools profile](models-and-limits.md).

## Compose tool lists

`ExAgent.Toolset.prefix/2` prepends its literal prefix. `rename/2` takes a map
from current names to new names. Produced names match `^[A-Za-z_][A-Za-z0-9_-]{0,63}$`.
Output tools, collisions and names starting with the reserved prefix `final_result` raise
`ArgumentError`, as in `ExAgent.new/1`.
`filter/2` preserves order and takes names to keep, `{:except, names}`, or a
predicate on the tool. Explicit unknown names raise. `require_approval/2`
uses the same selection and defaults to all tools. Renaming preserves review.
Permissions, RepeatGuard, OutputLimit, Search, eval assertions and telemetry
use final names. Per-step selection still uses `before_model_request`.

## Define a tool

```elixir
defmodule DocumentationTools do
  use ExAgent.Tools

  @doc "Convert a distance in kilometres to metres."
  tool_plain to_metres(kilometres :: integer()) do
    {:ok, kilometres * 1000}
  end
end

DocumentationTools.tools()
```

`tool_plain` receives only the declared arguments. Use `deftool` when you also
need a `RunContext` as the first argument, for example to use application-owned
dependencies from `ctx.deps`. `@doc` supplies the description and type annotations
supply the input schema. For a manually built schema, use
`ExAgent.Tool.new/1`. Both `list(integer())` and `[integer()]` accept an array
of integers, including an empty array. Use `nonempty_list(integer())` or
`[integer(), ...]` to require at least one integer. For elements of any type,
use `list()` for any length or `nonempty_list()` (also written `[...]`) for
at least one element. ExAgent validates these arguments before calling the tool.
For a rating from one to five, `value :: 1..5` advertises both inclusive
bounds and lets the model correct an out-of-range value before the body runs.
For an object argument such as `order :: %{quantity: pos_integer(), sku: String.t()}`,
both fields are required and extra properties are accepted. This also works inside
lists. For optional object fields, supply the JSON Schema explicitly with
`ExAgent.Tool.new/1`.

With `cursor :: String.t() | nil`, the caller must supply `cursor` and can
send either a string or JSON `null`. To let the caller omit it, define the
tool with `ExAgent.Tool.new/1`, leave `"cursor"` out of `required`, and use
`Map.get(args, "cursor", default)` for arguments decoded from JSON.

## Exercise the whole tool loop

```elixir
alias ExAgent.Message.Part.ToolCall

model = %ExAgent.Models.Test{
  script: [
    {:tool_calls, [
      %ToolCall{tool_name: "to_metres", tool_call_id: "conversion-1",
        args: %{"kilometres" => 3}}
    ]},
    "3 kilometres is 3000 metres."
  ]
}

agent = ExAgent.new(model: model, tools: DocumentationTools.tools())
{:ok, result} = ExAgent.run(agent, "Convert 3 kilometres.")
%{output: result.output, requests: result.request_count, tools: result.tool_calls}
# => %{output: "3 kilometres is 3000 metres.", requests: 2, tools: 1}
```

The first model response requests a tool; the loop validates its arguments,
executes it and sends the result to the next model request. The second response
ends the run. Tests can inspect the actual tool-return part in `result.messages`.

## Reuse a LangChain text tool

If your application already has a `LangChain.Function` that returns text, you
can register it with ExAgent. This example was verified with the Elixir
`langchain` package 0.15.8 on 2026-11-19. Pass the function's usual context
as `:deps` to `ExAgent.run/3`. ExAgent validates the advertised schema before
LangChain runs the function's argument parser and body.

```elixir
defmodule MyApp.LangChainTools do
  def wrap(%LangChain.Function{} = function) do
    schema =
      function.parameters_schema ||
        LangChain.FunctionParam.to_parameters_schema(function.parameters)

    ExAgent.Tool.new(
      name: function.name,
      description: function.description || function.name,
      parameters_json_schema: schema,
      concurrency: if(function.async, do: :parallel, else: :exclusive),
      call: fn ctx, args ->
        case LangChain.Function.execute(function, args, ctx.deps) do
          {:ok, text} when is_binary(text) -> {:ok, text}
          {:ok, text, _processed} when is_binary(text) -> {:ok, text}
          {:error, message} when is_binary(message) -> {:tool_error, message}
          _other -> raise "LangChain tool did not return a text result"
        end
      end
    )
  end
end
```

Supply `tools: [MyApp.LangChainTools.wrap(function)]` to `ExAgent.new/1`.
The wrapper discards LangChain's optional `processed_content`. Functions that
return multimodal content or interrupt a run need their own integration.
If the original chain reviews or edits calls, configure the corresponding
permissions and approval checks in ExAgent before registering the tool.
A failure after the body starts can follow an external effect. Check its
outcome before retrying. [LangChain.Function](https://hexdocs.pm/langchain/0.15.8/LangChain.Function.html)

## Decide what a failure means

Arguments are validated **before invocation**. A tool returns one of the forms
of `t:ExAgent.Tool.result/0`. The contract is closed: any other shape fails the
run instead of reaching the model as a success. Successful values must be
JSON-portable.

| Return | Status | What the model sees | Effect on the run |
|---|---|---|---|
| `value`, `{:ok, value}`, `{:ok, value, %Usage{}}` | `:succeeded` | the value | continues; usage is added |
| `{:tool_error, message}`, `{:tool_error, message, %Usage{}}` | `:tool_error` | `message`, marked as an error | continues; spends no `max_retries` |
| `{:retry, message}`, `raise ExAgent.ModelRetry` | `:validation_error` | `message`, marked as an error | continues while the tool's `max_retries` lasts |
| `{:error, reason}` | `:failed` | "The tool failed." | fails with `{:tool_execution_failed, name, reason}` |
| `{:unknown, reason}`, an exception, throw, exit or timeout | `:unknown` | "The tool did not return a confirmed result." | fails; reconcile the effect |
| any other shape | `:unknown` | the same notice | fails with `{:invalid_tool_result, name, :unsupported_return}` |

`%Usage{}` is `ExAgent.Message.Usage`. ReqLLM sends the error mark to Anthropic
and Bedrock; on OpenAI-compatible Chat the text is the only signal, so write
messages that read as errors. Choose the form by what the model can do with the
outcome:

- `{:tool_error, message}` is a known, final result the model can act on:
  "order not found", "that slot is taken", a business rule. It is a confirmed
  result, so a resumed continuation never runs the call again, and it resets
  the tool's retry count. MCP `isError` replies, `ExAgent.Memory`,
  `ExAgent.Skills` and `ExAgent.Tool.Advisor` use it. In a background job
  function, it marks the job failed with that message.
- `{:retry, message}` asks the model to correct its input. Use it only before
  any effect, when repeating the call is safe. When a tool exceeds its
  consecutive retries, the run fails with `:tool_retries_exhausted`.
- `{:error, reason}` is a host or configuration failure the model cannot fix.
  The reason never enters the history or a provider request; read it from
  `ExAgent.RunError`.
- `{:unknown, reason}` says the effect may have happened. Check the original
  operation before retrying.

Messages are valid UTF-8 strings. A returned `%ExAgent.ModelRetry{}`, alone or
in `{:error, _}`, a bare `:error`, `{:ok, value, other}` without a `Usage` and
any other tuple are invalid results.

Arguments that fail the tool's JSON Schema reach the model as a
`:validation_error` with the schema errors, and the tool is not invoked. This
applies with every model adapter. `before_tool_call` hooks see the original
arguments and may repair them; the effective arguments are validated again.
With ReqLLM, an envelope that is not valid JSON or is not exactly
`{"arguments": {...}}` still fails the request before any hook or effect. A call
naming a tool the request did not offer is a `:validation_error` with
`{:unknown_tool, name}` and gets one correction, like the default tool budget.
In durable compositions it ends the run on the first such call. Durable workflows persist an ordered prefix of the schema errors and
a `truncated` count. The complete portable error fits in 4096 JSON bytes.
A rejected argument rewrite by a host hook gets a fixed diagnostic. Records
written by 2.x keep their original feedback.

If a tool extracts fields from a large binary, ExAgent copies the slices it
retains as text, in lists, or in plain map keys and values. Equal slices
share one copy within the result. For a custom struct, the tool controls
the binary references its fields retain. Any process that keeps the original
buffer can still keep it alive.

ExAgent rejects duplicate object keys in raw JSON arguments, including escaped
spellings of the same key. ReqLLM can collapse repeated keys when decoding and
re-encoding arguments upstream, including OpenAI Chat buffered and streaming.

When a schema regex exhausts its backtracking budget, validation rejects with
`indeterminate_pattern`, including inside `not`, `anyOf` and `patternProperties`.
The tool is not invoked. Rewrite nested quantifiers or overlapping alternatives
if legitimate input reaches that limit. This security correction is included in
ExAgent 2.2.4's JSV 0.27 dependency update; no error-shape migration is required.

If a synchronous `:approve` callback raises, throws or exits, the tool is
recorded as `:not_executed` and the run fails with `:tool_approval_failed`.
The host receives the bounded cause in `RunError`, and the history receives
a fixed notice. A timeout or forced stop of the tool task can still leave
the tool outcome unknown.
An execution exception or timeout may occur after an external effect; it does not
authorize automatic replay. Your application owns idempotency and reconciliation.
A `CheckpointError` records `:unknown`, as do unexpected exceptions and timeouts.
Returning an unconfirmed Server result or delivery, or an unconfirmed Jobs
submission, also records `:unknown`. An unconfirmed `ExAgent.Memory` write
records the same status. Check the original operation before retrying.
To show the model a diagnostic, return `{:tool_error, message}`; a fatal reason
stays in `RunError`. When a tool calls
`SharedState.propose_change/2`, return its result or handle failures explicitly.
Use [persisted approvals](durability-and-approvals.md) when a decision must survive
process loss or wait for a human.

## Control how tool calls run

When one model response requests several parallel tool calls, up to
`System.schedulers_online()` run at a time. The remaining calls start as
earlier ones finish. Each call is bounded by the agent's `:tool_timeout`
(30 seconds by default). Two optional
`ExAgent.Tool` fields refine that per tool:

```elixir
write = ExAgent.Tool.new(
  name: "write_file",
  parameters_json_schema: %{type: "object"},
  call: fn _ctx, args -> MyApp.Files.write(args) end,
  concurrency: :exclusive,
  timeout: 5_000
)

tools = [write | Enum.map(DocumentationTools.tools(), &%{&1 | timeout: 2_000})]
```

An `:exclusive` call runs alone: calls listed before it finish first, and calls
after it start only when it has finished. Consecutive `:parallel` calls (the
default) still run together, whatever their timeouts. `timeout` replaces
`:tool_timeout` for that tool's calls, may be shorter or longer, and remains
capped by the run deadline. Waiting for a parallel slot uses up time on that
deadline. The tool's own timeout starts when its task starts. A call that exceeds
its effective timeout is killed and reported with
an `:unknown` outcome, which fails the run with `{:tool_execution_failed, name,
{:exit, :timeout}}`; use `ExAgent.Jobs` for work that may outlast it. Results
keep the order the model requested.

Ordering applies to the calls executed in one attempt: a call that pauses for
[approval](durability-and-approvals.md) does not hold back later calls of the
same response. Neither field is sent to the model or included in persisted
continuation fingerprints, so a resumed run uses the current definition, even
when its timeout exceeds the persisted `:tool_timeout`.

### Confirm a background submission

`Jobs.background/2` and `Jobs.agent_tool/1` return a status in the tool
result. On `"running"`, follow the job ID. On `"not_started"`, this
submission was refused or the local destination was absent before dispatch.
On `"unknown"`, keep the supplied ID and use `job_status` to check progress.
The job can still start after the submission call times out. A missing record
can also mean the store restarted or evicted the finished job. Before
repeating a write, reconcile its effect with the system that owns it.

This ID is available when the submission tool returns a result. If the
enclosing run kills the tool first, use the run's ordinary uncertain-effect
recovery. For a job store on another node, upgrade the store and its
clients together. A network interruption can affect delivery and later status queries.

## Extend the loop with capabilities

A capability is a module or a configured struct passed in `:capabilities`. It
can contribute a package — `tools/1`, `settings/1` and `instructions/2` — and
hooks around each model request and tool call. Every callback is optional;
`use ExAgent.Capability` declares the behaviour.

```elixir
defmodule MyApp.Redact do
  use ExAgent.Capability

  @impl true
  def instructions(_cap, ctx), do: "Today is #{ctx.deps.today}."

  @impl true
  def before_model_request(_cap, req, _ctx),
    do: {:ok, %{req | messages: MyApp.redact(req.messages)}}

  @impl true
  def before_tool_call(_cap, call, _ctx), do: {:ok, call}
end
```

- **Inventory.** `ExAgent.new/1` resolves the agent's `:tools` followed by
  each capability's `tools/1` into `agent.tools`. An identical tool is kept
  once; another tool with the same name raises `ArgumentError`. Inventory
  tools are authorized, validated and resumed like your own tools.
- **Requests.** `before_model_request/3` receives an `ExAgent.ModelRequest`.
  Only `:messages`, `:tools`, `:settings` and `:model` are writable. Each
  request starts from the whole inventory and the run's settings, so a
  selection never carries over, and a hook can only offer inventory tools.
  `after_model_request/4` may change only the response parts: usage and
  finish reason stay as reported.
- **Tools.** `before_tool_call/3` may change only `args`. The effective
  arguments are validated against the schema, and permissions and approvals
  decide on the effective call after every hook, so a hook cannot widen
  authority. `after_tool_call/4` may change only the content of a
  `:succeeded`, `:tool_error` or `:validation_error` return, after the effect
  is confirmed.
- **Order.** `before_*` hooks run in list order; `after_*` and
  `on_model_request_error/4` in reverse, so the first capability wraps the
  others.
- **Settings and instructions.** Capability settings have the lowest
  precedence: then the agent's, the run's and a hook's. `instructions/2` runs
  once per run attempt and enters the request projection after the agent's
  instructions; it never enters the history or `new_messages`, so each run
  sees fresh text.
- **Errors.** `{:error, reason}`, an exception, an invalid return or a change
  to a read-only field fails the run with
  `{:capability_failed, module, hook, reason}`. A failure before the model
  sends nothing; one before a tool leaves the call `:not_executed`; one after
  a tool keeps the confirmed effect.

## Keep tool results and loops in check

A tool result stays in the conversation and is sent again on every later step.
`ExAgent.Tool.OutputLimit` shortens large successful results to their beginning
and end, with a notice of how much was omitted. To let the model recover the
rest, register a host tool such as `read_output` in `tools`. In this example,
`MyApp.Outputs.store/1` returns a fresh, short ID (for example, a UUID)
after saving each result. A provider can reuse a tool call ID in a later turn.
Keep the whole hint short. It shares `:max_bytes` with the preview. A hint
that fits exactly can take all the space available for the source text.
If the hint is too long, the model receives the ordinary preview and has
no recovery ID from that notice. Apply the host's retention policy to the
saved copy even when the model never retrieves it.

```elixir
limit = ExAgent.Tool.OutputLimit.new(
  max_bytes: 16_000,
  on_truncate: fn %{content: full} ->
    case MyApp.Outputs.store(full) do
      {:ok, id} -> "Use read_output with ID #{id} for the full result."
      {:error, _reason} -> nil
    end
  end
)

guard = ExAgent.Tool.RepeatGuard.new(warn_at: 3, tools: {:except, ["job_status"]})

ExAgent.new(model: model, tools: tools, capabilities: [limit, guard])
```

After-hooks run in reverse list order, so list `OutputLimit` **before** any
capability whose `after_tool_call/4` must see the full result; that hook runs
first and the limit shortens what remains.

Pass the options of either capability as a keyword list, each key once; a map
or stream raises `ArgumentError`. Use
`Keyword.merge/2` to override a default byte limit, repetition threshold or
tool filter. For example, the following limit applies only to reads.

```elixir
defaults = [max_bytes: 2_048, keep: :head_tail]
overrides = [max_bytes: 256, tools: ["read"]]
limit = ExAgent.Tool.OutputLimit.new(Keyword.merge(defaults, overrides))
```

`:keep` chooses `:head_tail` (default), `:head` or `:tail`. Both capabilities
match exact tool names. A name list selects its members, and `{:except, names}`
applies the capability to every other name, including tools added later.
An empty list selects zero tools, and `{:except, []}` selects all tools.
Structured results are shortened as their JSON
encoding, so the model then receives a string. Later requests, the history and
events see the shortened result; the raw outcome confirmed before hooks run, as
kept in persisted effect records, may still hold the full one.

Before dispatching a tool, ExAgent also reserves space for its return. This
requires roughly 4.5 KiB for a short tool name and call ID, even when the
tool would return only a few characters. A pre-dispatch `:tool_return`
retention error reports the bytes required and the effective per-return
limit. A `:history` error means the history cannot accommodate the whole batch.
After the tool executes, ExAgent checks the whole return against its reservation,
which can be smaller than `:max_payload_bytes` when calls share the remaining
history space. For unpredictable output sizes, save the content inside the tool
and return a short reference. If the return exceeds its reservation, the run
fails before `:on_truncate` sees it, so check the effect before repeating the call.
ExAgent applies `:max_payload_bytes` to the prepared function call before
decoding its arguments, including changes from `before_tool_call`.

`ExAgent.Tool.RepeatGuard` notices when the latest response repeats an identical
call (same tool name and equal arguments) for the `warn_at`-th time since the
latest user message, and adds a short runtime note to the model request asking
it to review the latest tool result before calling again. A read after an
update can return a different value with exactly the same arguments. The note
identifies the last matching call by position when the same response calls
one tool with different arguments. For example, two searches for Paris
interleaved with two for Lima can each reach the threshold. The positions
let the model locate the corresponding results. Numbering starts at one and
counts all tool calls in that response, including unwatched calls. The note
is not added to the canonical history or events, and is rebuilt in the same position on later
requests, so it keeps provider cache prefixes stable. It never blocks a call. List it after
compaction, and exclude tools that are expected to repeat, such as polling.
Changing the guard's filter during an active turn can change earlier notes
when it rebuilds the request prefix from history.
When equal responses occur several times, the guard matches the most recent
occurrences retained by compaction. A custom projection that adds extra copies
of a response suppresses the note for that response. A projection that keeps
an older identical exchange while dropping a newer one loses the information
needed to recover the older exchange's original count.

**Custom model adapters.** The guard compares decoded argument terms.
Whitespace and object key order in raw JSON do not affect the count. Array
order and value types do: `7` and `"7"` are distinct. If the adapter
alternates `%{id: 7}` and `%{"id" => 7}`, they also count separately in
memory. Rebuilding the same active turn from JSON turns both keys into
strings and can produce an earlier warning.

For tools that accept string keys, emit string-keyed objects at every level
or pass through the provider's raw JSON object. If the adapter starts with
a map of JSON-compatible arguments, it can encode the map once when building
the call.

```elixir
%ExAgent.Message.Part.ToolCall{
  tool_name: name,
  tool_call_id: id,
  args: Jason.encode!(arguments, maps: :strict)
}
```

Strict map encoding rejects colliding keys such as `:id` and `"id"` in the
same object. The tool receives the decoded JSON values. Update callbacks
that pattern-match atom keys before switching representations. ReqLLM
already decodes tool arguments with string keys.

## Offer a large catalogue on demand

Every tool schema is sent with every model request. When an agent has dozens of
tools, for example from several MCP servers, `ExAgent.Tool.Search` keeps the
rarely used ones out of the request until the model searches for them:

```elixir
search = ExAgent.Tool.Search.new(deferred: mcp_tools, max_results: 5)

ExAgent.new(model: model, tools: [lookup_order], capabilities: [search])
```

Search contributes `search_tools` and the deferred tools to the agent's
inventory through `tools/1`, so `agent.tools` lists them and a paused run
resumes them. Adding `Search.tools(search)` to `:tools` is no longer needed.

`Search.new/1` accepts `:deferred`, `:max_results` and `:name` once each.
Use `Keyword.merge(defaults, overrides)` when overriding a default. Unknown
and duplicate options raise `ArgumentError` at construction.

When you also use [summary compaction](models-and-limits.md#compact-long-conversations),
set `capabilities: [search, compaction]` so the default token estimate counts only the
tools Search offers and hidden definitions cannot trigger an unnecessary summary call.

The model sees `lookup_order` and `search_tools`. To load known tools, pass
their names separated by commas or whitespace, for example
`{"query": "read_text_file,write_file"}`. If any name matches exactly, Search
returns the exact matches in catalogue order up to `:max_results`. If none
matches, it uses the query as keywords. For example, `última` matches the
argument name `fechaÚltimaCompra`, and `खोज` matches that word in a
description. Accents and vowel signs are significant. Check the returned
names when your workflow requires a specific tool.

On a miss, `tools` is empty. The message suggests up to 200 names in
catalogue order and indicates when more exist. The model can search for
a suggested name or refine its keywords to find a tool outside that list.
Only matches in `tools` are loaded for the next request.

The tools found are offered from the next request on. Which tools are loaded is
read from the conversation history, so a restored conversation or a later run
offers the same tools in the same order, which keeps provider prompt caches
valid. Deferred tools keep their permissions and approvals; hiding a tool does
not restrict it. Do not gate the same tools with skills.

If no tool name or description matches, Search tries top-level argument names.
For example, `width height` can find a tool that takes both arguments. If
those names also yield no matches, Search tries their descriptions. A search
for `jpeg` can then find a screenshot tool whose filename argument mentions
JPEG. Nested schema properties and enum values are outside the search index.

If an output limit shortens a search result to text, discovery reruns the
query recorded in that turn's model call using the current catalogue, ranking
and `:max_results`. An older shortened search can therefore find a tool after
an upgrade. A structured result restores the original names still present in
the catalogue, even if its call was trimmed. A later turn can reuse the same
call ID. Search consumes a pending query at the first tool result or retry
for that ID. Other calls in the same batch can still receive their results.
Parts are read in order, so a user part clears pending queries before the
next result is read. If trimming removed a shortened result's call, run the
search again to offer its tools.

In a result hook, return plain maps such as `%{tools: [%{name: "list_logs"}]}`.
Both `tools` and `name` accept string or atom keys. Return an empty list to
load zero new tools. Use a string for the tool name, or an atom that encodes
as a JSON string. A struct's JSON encoder can expose different fields from
its Elixir struct, so project it to a plain map in the hook.

If a `before_tool_call` hook rewrites a search query, keep the returned
names structured through all result hooks. For example, if the model asks for
`read_file` and the hook changes it to `archive_file`, shortening the result
to text makes the next request offer `read_file`. To preserve the search
result and limit every other tool, exclude the search tool by name.

```elixir
limit = ExAgent.Tool.OutputLimit.new(max_bytes: 256, tools: {:except, [search.tool.name]})
ExAgent.new(model: model, tools: [lookup_order], capabilities: [limit, search])
```

The
search result now retains the matched tools' descriptions, so choose a small
`:max_results` for verbose catalogues. If your hook keeps the search query intact, the default
`tools: :all` can also shorten search results. Changing the limit affects
future results. With an already shortened history, search again to load the
intended tool. Previously loaded tools stay in the conversation.

A search capability built by 2.x cannot cross a hot code upgrade: rebuild it
with `Search.new/1` and restart the Server with the rebuilt agent.
When trimming history, keep the original call alongside a shortened result
so discovery can recover its matches.

## Check the final answer

`:output_validators` runs your checks on the final output after it passed its
schema and before the run accepts it. Return `{:retry, message}` to send
feedback to the model and let it continue:

```elixir
cites_sources = fn output, _ctx ->
  if output =~ "Source:", do: :ok, else: {:retry, "Cite the source of each figure."}
end

ExAgent.new(model: model, tools: tools, output_validators: [cites_sources], output_retries: 2)
```

`:ok` accepts, `{:ok, replaced}` replaces the output, and `{:error, reason}`
fails the run with `{:output_validation_failed, reason}`. Raising
`ExAgent.ModelRetry` is the same as `{:retry, message}`. Any other return,
including a returned `%ExAgent.ModelRetry{}`, fails the run with
`{:output_validation_failed, {:invalid_validator_result, _}}`. Retries share the
`:output_retries` budget. Checks also see Ecto structs and native JSON output.

`ExAgent.Judge.output_validator/1` lets another model do the check against
written criteria; its PASS/FAIL feedback reaches the agent the same way, and
its usage counts toward the run (with a persisted continuation it runs
separately and its usage is not added). `ExAgent.Judge.approver/1` reviews tool
calls whose permission is `:ask`; each review is a separate run inside the tool
call, so it counts toward the tool's timeout and not toward the run's usage:

```elixir
review = ExAgent.Judge.output_validator(model: reviewer, criteria: "Answers every question asked.")

approve =
  ExAgent.Judge.approver(
    model: reviewer,
    policy: "Writes only under /tmp/. Never touch system files.",
    escalate: &MyApp.ask_a_human/1
  )

agent = ExAgent.new(model: model, tools: tools, output_validators: [review])
ExAgent.run(agent, prompt, permissions: permissions, approve: approve)
```

Both constructors require valid UTF-8 text with at least one non-whitespace
character in `:criteria` or `:policy`. They raise `ArgumentError` immediately
if a configured value is blank or incorrectly encoded. Valid text reaches
the reviewer with its original indentation and line breaks.

When overriding an approval callback, pass
`Keyword.merge(defaults, escalate: callback)` to `ExAgent.Judge.approver/1`.
A misspelled or repeated option raises
`ArgumentError` during setup. Pass run options such as `:permissions` to
`ExAgent.run/3`.

For an unrecognized verdict, Judge sends the original prompt with a format
reminder and the model state returned by the first review. Each new verdict
starts from the configured reviewer. With `ExAgent.Models.Test`, give the
reviewer two script entries to exercise the reminder.

If the output reviewer fails or twice returns an unrecognized verdict, the
validator accepts the answer by default. Pass `on_error: :fail` to require a
verdict. The run fails if its deadline, usage or concurrency limits, strict
accounting, or cancellation prevent the review, even with `on_error: :accept`.

With a persisted continuation, Judge runs the review separately under the
scope's deadline. A model request, token, cost or model concurrency limit
on the run or an ancestor makes validation fail with
`{:output_validation_failed, {:judge_failed, :continuation_child_descriptor_required}}`
even if capacity remains. This happens after the executor's request and
before contacting the reviewer. A record left in flight still carries its
original limits. Cancel that record and use a separate durable review step
with an explicit verdict when review must share those limits.

The approval model sees the full JSON arguments up to 8,192 encoded bytes.
For larger objects or invalid arguments, the callback in `:escalate` receives
the original tool call. Configure it if your application needs to approve
larger requests. The default decision in that case is denial.

A reviewer is a model and can be wrong; keep hard limits in permissions and in
the tools themselves.

## Return an Ecto struct

```elixir
defmodule DocumentationDistance do
  use Ecto.Schema

  @primary_key false
  embedded_schema do
    field :metres, :integer
  end

  def changeset(struct, attrs) do
    struct
    |> Ecto.Changeset.cast(attrs, [:metres])
    |> Ecto.Changeset.validate_required([:metres])
    |> Ecto.Changeset.validate_number(:metres, greater_than_or_equal_to: 0)
  end
end

model = %ExAgent.Models.Test{
  script: [{:tool_calls, [
    %ExAgent.Message.Part.ToolCall{tool_name: "final_result",
      tool_call_id: "distance-1", args: %{"metres" => 3000}}
  ]}]
}

agent = ExAgent.new(model: model, output: DocumentationDistance)
{:ok, result} = ExAgent.run(agent, "Convert 3 kilometres.")
result.output.metres
# => 3000
```

The default output mode exposes a `final_result` tool to the model. ExAgent
derives the schema and validates the result with the changeset. Invalid output
can trigger corrective requests within the same run budget. Deliver the value
from the **successful final result**, not a provisional delta.

For an invalid embedded field, the retry includes a path such as
`["items", 1, "name"]`. This tells the model to correct the name on the
second item. The error also carries the changeset's validation message.

If you omit `changeset/2`, ExAgent requires the scalar fields and each
`embeds_one`. An omitted `embeds_many` defaults to an empty list. Each child
uses its own changeset when it defines one, or follows the same rules.

A field listed in `validate_required/2` stays required in the published schema even with a struct default.
Both output modes check that schema with JSON Schema before the changeset, so a value the changeset would cast, such as `"7"` for an integer, goes back to the model for correction.
If the model may omit `currency`, leave it out of `validate_required/2` so omission keeps the struct default.
If explicit `null` should also keep it, follow `cast` in `changeset(receipt, attrs)` with
`update_change(:currency, &if(is_nil(&1), do: receipt.currency, else: &1))`.

Use `field(:counts, {:map, :integer})` for an object with dynamic keys and
integer values. For example, `{"counts": {"north": 7, "south": null}}` is
valid. The same value rule applies to each map inside an array.

Use a descriptive atom such as `:approved_code` as the metadata for a custom
`Ecto.Changeset.validate_change/4` rule. The changeset checks the rule locally
and its error can guide a retry. A custom validator that uses a recognized
metadata shape such as `{:inclusion, ["BLUE", "RED"]}` also advertises that
restriction in the model's JSON Schema.

For repeated numeric limits, the model sees the tightest integer or float
bound for each keyword. A threshold such as `Decimal.new("0.10")` stays in
the changeset, which checks its exact value and can request a correction.

When a provider or external validator enforces string length, use
`validate_length(:label, max: 80, count: :codepoints)` if the field should
use JSON Schema's unit. For example, an `e` followed by a combining accent
counts as one grapheme under Ecto's default and two code points in JSON Schema.

`Ecto.Enum` advertises its declared storage values with their JSON type:
`values: [pending: 0, done: 1]` asks for `0` or `1`, while
`values: [pending: "P", done: "D"]` asks for `"P"` or `"D"`. Inclusion and
exclusion constraints use that same vocabulary. The validated Ecto struct still
contains the enum atom, such as `:done`.

For decimal choices, give the Ecto rule a corrective message, for example
`validate_inclusion(:amount, [Decimal.new("0.10"), Decimal.new("0.20")], message: "choose 0.10 or 0.20")`.
The model sees a numeric field and receives that message if it picks an
unlisted amount. The changeset checks the original decimal values.

For an array of strings, `validate_subset(:labels, ["ready", "later"])` puts
those choices in `items.enum`. Each item can use either value, including
repetitions. Subsets of mapped enum members use their declared storage values.

## Select among output schemas

Use `output: [MyApp.Invoice, ExAgent.Output.tool(MyApp.Refund, name: "refund"), :text]`.
A model can call `final_result_invoice` or `refund`, or reply in text. Each tool has
its own advertised schema and changeset. Match `%ExAgent.Result{output_name: "refund",
output: %MyApp.Refund{}}` to consume a refund. Text has a binary output and a nil
branch name. Omit `:text` to require a structured branch. A single schema still
uses `final_result`. Use tool mode for unions.

## Choose native output deliberately

Native JSON Schema uses `output_mode: :native` on the agent with an OpenAI Chat
or Responses model; on any other profile `ExAgent.new/1` raises. It sends a
separate, non-strict schema (`response_format` on Chat, `text.format` on
Responses) and does not create an output tool. The local changeset remains authoritative;
there is no automatic fallback to tool mode or JSON repair. `ExAgent.new/1`
raises `ArgumentError` for `output_mode: :native` with text output, or when
`:output` is neither `:text` nor a loaded Ecto schema module.

When a JSON object violates the schema, retry feedback includes the same
validation errors as tool arguments, with paths into the original JSON.
Validator messages can include rejected values. Malformed JSON and a non-object
root receive a generic request for a JSON object.
Repeated keys in the response text, including escaped equivalents and keys in
nested objects, receive a `uniqueKeys` validation error.

Read the [native-output migration contract](migration.md#4-validate-tools-and-typed-output-locally)
for qualification, refusal and streaming limits before choosing this mode.

API: `ExAgent.Tools`, `ExAgent.Tool`,
`ExAgent.OutputSchema`,
`ExAgent.ModelRetry`.
