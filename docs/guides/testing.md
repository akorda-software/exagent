# Test your integration

Use TestModel to test application behavior without credentials or a network.
Test a real provider, database or exporter separately when your application
depends on that system's actual behavior.

## Assert on the public result

```elixir
defmodule DocumentationAgentTest do
  use ExUnit.Case, async: true

  test "returns the validated final output" do
    agent = ExAgent.new(model: %ExAgent.Models.Test{label: "Ready"})
    assert {:ok, result} = ExAgent.run(agent, "Start")
    assert result.status == :succeeded
    assert result.output == "Ready"
    assert result.request_count == 1
  end
end
```

Put this in your application's `test/` directory and run `mix test`.
Use `script:` for sequential responses, `{:tool_calls, calls}` for tool requests
and `fn messages, params -> response end` to inspect the actual request.
The messages include the history supplied to that interaction.

## Declare a model profile

Set `:profile` on `%ExAgent.Models.Test{}` to exercise model admission or
handoff with specific capabilities. For example, enable audio input and keep
the default tool and image capabilities.

```elixir
alias ExAgent.{Model, Models.Test}

profile = %{Model.profile(%Test{}) | supports_audio_input: true}
model = %Test{label: "Audio received", profile: profile}
%{supports_audio_input: true} = Model.profile(model)
```

For a persisted test, supply the profile on the trusted model template used
when restoring the script index. TestModel implements the continuation
preflight. An adapter missing it reports
`:model_continuation_preflight_required` with a hint to implement
`validate_resume/4`.

TestModel's text and tool-call shorthand reports unknown usage by default.
Give the model a `usage: %ExAgent.Message.Usage{input_tokens: 8, output_tokens: 2}`
fixture for uniform counts, or attach usage to each scripted
`Message.Response` to exercise varying prices or partial usage.

### Settle a development Budget

With a spend budget, unpriced requests leave their reservations held. Give
TestModel a complete simulated price per response when testing settlement.
Use `:usage` for label, text and tool-call shorthand. Explicit scripted
responses, including `Test.stream/2` finishes, carry their own usage.

```elixir
alias ExAgent.{Message, Models.Test}
alias ExAgent.Message.{Part, Usage}

usage = Usage.with_estimated_cost(nil, 1)
model = %Test{label: "Ready", usage: usage}

response = Message.new_response([%Part.Text{content: "Ready"}],
  finish_reason: :stop,
  usage: usage
)
scripted_model = %Test{script: [response]}
```

Each successful response with that usage settles its hold at one cent.
The cost is qualified as estimated and the token counters are still unknown.
[Shared spend budgets](models-and-limits.md#reserve-a-shared-spend-budget)

With Ecto SQL Sandbox, the checkout's test transaction retains Budget's
advisory locks until check-in or rollback. Budget skips its local write
queues on a Sandbox Repo so a test can use the same account again. Give
unrelated concurrent tests distinct account scopes to avoid SQL lock
contention. An explicit Repo transaction still rejects Budget writes
immediately because the adapter confirms its own commit.

## Exercise separate quota buckets

Give each TestModel a `system:` and `model_name:` when you need distinct
provider or model keys. Both default to `"test"`. This example fills the
primary bucket and sends the next request to the backup.

```elixir
alias ExAgent.{Models.Fallback, Models.Test, RateLimiter}

primary = %Test{system: "primary", model_name: "small", label: "first"}
backup = %Test{system: "secondary", model_name: "large", label: "backup"}
{:ok, limiter} = RateLimiter.start_link(
  name: :review_test_quota,
  limits: %{{"primary", "small"} => [rpm: 1], {"secondary", "large"} => [rpm: 1]}
)

model = Fallback.new(models: [primary, backup], fallback_on_quota_denial: true)
agent = ExAgent.new(model: model, rate_limiter: limiter, model_settings: [max_tokens: 20])
{:ok, %{output: "first"}} = ExAgent.run(agent, "Review this.")
{:ok, %{output: "backup"}} = ExAgent.run(agent, "Review the next one.")
```

## Script every expected request

An initially empty script uses `label:` or the generic response. A nonempty
script must cover the whole loop, including the next response after a tool or an
output-validation retry. Exhaustion fails instead of inventing a final answer.

This script records one simulated effect, then fails on the next request:

```elixir
effects = :atomics.new(1, [])
tool = ExAgent.Tool.new(
  name: "record",
  parameters_json_schema: %{"type" => "object", "properties" => %{}},
  takes_ctx: false,
  call: fn _args ->
    :atomics.add(effects, 1, 1)
    {:ok, "recorded"}
  end
)
model = %ExAgent.Models.Test{script: [
  {:tool_calls, [%ExAgent.Message.Part.ToolCall{
    tool_name: "record", tool_call_id: "record-1", args: %{}}]}
]}
agent = ExAgent.new(model: model, tools: [tool])
{:error, %ExAgent.RunError{partial: partial}} = ExAgent.run(agent, "Record once.")
%{status: partial.status, requests: partial.request_count, effects: :atomics.get(effects, 1)}
# => %{status: :failed, requests: 2, effects: 1}
```

## Script explicit model finishes

Set the finish on each explicit `Message.Response`. Both `:stop` and
`:tool_calls` admit the reply for validation. The parts determine whether
the runtime dispatches tools or returns text. This script exercises both
shapes in buffered and streaming runs.

```elixir
alias ExAgent.{Message, Models.Test, Tool}
alias ExAgent.Message.Part.{Text, ToolCall}

tool = Tool.new(name: "inspect_chart", takes_ctx: false, call: fn _ -> "observed" end)
call = %ToolCall{tool_name: tool.name, tool_call_id: "inspect-1", args: %{}}
tool_reply = Message.new_response([call], finish_reason: :stop)
text_reply = Message.new_response([%Text{content: "Chart checked."}], finish_reason: :tool_calls)
model = %Test{script: [tool_reply, text_reply]}
agent = ExAgent.new(model: model, tools: [tool])

{:ok, buffered} = ExAgent.run(agent, "Inspect the chart.")
events = Enum.to_list(ExAgent.run_stream(agent, "Inspect the chart."))
{:result, streamed} = List.last(events)
{buffered, streamed}
```

## Script a streaming failure

Use `ExAgent.Models.Test.stream/2` for a single request in `script:`. Give it
an ordered list of previews and a terminal. An empty list places the terminal
before the first delta. Each string is delivered as one chunk, including spaces.

```elixir
alias ExAgent.{Message.Response, Models.Test, RequestError, RunError}

timeout = %RequestError{provider: :test, reason: :timeout, transport: :timeout}
item = Test.stream([text_delta: "half", usage: :unknown], {:error, timeout})
agent = ExAgent.new(model: %Test{script: [item]})
events = Enum.to_list(ExAgent.run_stream(agent, "Start"))
{:error, %RunError{partial: partial}} = List.last(events)
"half" = Response.text(partial.pending_response)
%{output: nil, usage_status: :partial, usage: %{output_tokens: nil}} = partial
```

For a completed reply, pass
`{:finish, ExAgent.Message.new_response(parts, finish_reason: :stop)}`
or use `finish_reason: :tool_calls`. The response parts supply the
authoritative text or tool calls. For tool arguments,
use `{:tool_call_delta, %{index: 0, name: "lookup", fragment: "{"}}` followed
by fragments with the same index. Request previews with `tool_call_deltas: true`.
The stream's `tool` field gives the declared name or the fixed `"unknown_tool"` marker.
Completed fields of structured output can also produce `:output_partial`.
Only a terminal tool call can reach an application tool or its fixture substitute.

Pass `{:usage, %ExAgent.Message.Usage{input_tokens: 8, output_tokens: nil}}` for
a cumulative snapshot. A terminal carrying its own usage supersedes earlier
snapshots. In a buffered request only the terminal is delivered.
When usage is unknown and the error carries no partial response, the terminal
keeps the shape of a bare transport error.
To inspect a live draft before an error or to cancel at a precise boundary,
put `{:await, fun}` after the relevant chunk. Have the zero-argument callback
notify the test process and wait for an explicit reply with a finite timeout.

Run `MIX_ENV=test mix run examples/stream_failure.exs` to compare fallback
before and after text delivery. Failed recordings still leave the previous
cassette intact. Use the in-memory script directly to repeat those failures.

## Make effects observable

Inject a dependency that records tool invocations or sends a message to the test
process. Assert on arguments, effect count, returned parts and terminal result.
Use an observable admission or effect boundary rather than elapsed sleeps to
prove ordering. [Tools and output](tools-and-output.md) contains a scripted tool run.

Cover invalid arguments before an effect, failure after an effect, exhausted
budgets, cancellation, failed checkpoint and duplicate approval/job wake-ups.
A failed final result must not accidentally make the application repeat a
completed tool. Verify that checkpoint retry only repeats storage.

## Replay with tool substitutes

A model cassette can request a real application tool. Supply `:tool_stubs` to
`Fixture.open/2` to require a test callback for every admitted tool name in
the run tree. Use the same map when recording and replaying so that the next
model request contains the expected tool result.

```elixir
alias ExAgent.{Fixture, Message, Models, Tool}

counter = :atomics.new(1, [])
write = Tool.new(name: "write", takes_ctx: false, call: fn _ ->
  :atomics.add(counter, 1, 1)
  "live"
end)
call = %Message.Part.ToolCall{tool_name: "write", tool_call_id: "w1", args: %{}}
agent = ExAgent.new(model: %Models.Test{script: [{:tool_calls, [call]}, "done"]}, tools: [write])
stubs = %{"write" => fn ctx, _args -> {:ok, "saved " <> ctx.tool_call_id} end}
path = Path.join(System.tmp_dir!(), "write-#{System.unique_integer([:positive])}.json")

try do
  for mode <- [:record, :replay] do
    {:ok, f} = Fixture.open(path, mode: mode, tool_stubs: stubs)
    try do
      "done" = ExAgent.run!(agent, "Save it", fixture: f)
    after
      {:ok, _stats} = Fixture.close(f)
    end
  end
  0 = :atomics.get(counter, 1)
after
  File.rm(path)
end
```

For an existing cassette handle, `ExAgent.Testing.with_tool_stubs(f, stubs)`
returns a strict view for one run. Views share the cassette cursor. Each
callback takes validated arguments or `(context, args)` and returns a normal
tool result. Permission denials, invalid arguments and required approvals
follow the application's usual path. A permitted call absent from the map
fails with `{:tool_execution_failed, name, :missing_tool_stub}`. Use `%{}`
to test that a run executes no tools. The identity is the offered name. A
context-aware stub can distinguish callers with `ctx.agent_name`.

For `Output.function("quote", schema, fun)`, register a substitute under
`"quote"`. It receives the value accepted by the output validators and
optionally the run context, in that order. For example, use
`%{"quote" => fn output, _ctx -> {:ok, output} end}`. The substitute follows
the output function's success, retry and error contract. A missing entry
fails before the application function runs. A plain schema output has no
callback and needs no substitute.

For volatile delegation, register a test delegation callback, for example
`%{"delegate" => ExAgent.Coordination.delegation_tool(test_child).call}`,
and add substitutes for the child's tools. Children started with
`ExAgent.run_child/4` inherit the parent's fixture. With durable delegation,
bind the descriptor and its loader to the test child and register
`"delegate" => :delegate` so C7 can journal its real child node.
`:delegate` on an ordinary callable, or a callback on a durable descriptor,
fails admission with `:invalid_delegate_stub`. Capability hooks, approval
callbacks, output validators, delegate loaders and evaluators execute host code.

Give each durable test its own Store namespace, continuation ID, definition
and versioned test policy. Pass the strict fixture on both the initial run
and resume, under `:root_options` for Composition and Flow. C7 derives its
persisted root policy from the host policy and stub inventory. An omitted or
changed inventory fails the binding check on resume. Version the host policy
when callback behavior changes. Supply the original test policy each time.
The persisted policy ID `exagent.strict_tools` belongs to the framework.

## Capture a persisted turn for CI

For a root C7 turn with retained model replies and tool results, add
`capture/1` to an Eval suite under `evals/`. Have the host resolve the
operator's run ID within an authorized Store scope. Keep `target/1` and
`options/0` pointed at the local test agent and its synthetic dependencies.
Use `cases/0` returning `[]` for a suite populated entirely from captures.

```elixir
def capture(run_id) do
  with {:ok, scope, record_id} <- MyApp.Incidents.authorized_source(run_id),
       {:ok, %{run_id: ^run_id} = details} <-
         ExAgent.Continuation.get(scope, record_id, diagnostics: true) do
    {:ok, details,
     name: "review-order",
     expected: "Needs review",
     redact: &MyApp.Incidents.redact_eval/2}
  else
    _ -> {:error, :unauthorized}
  end
end
```

The redactor returns `{:ok, replacement}` for the text prompt and each
replayable model text, tool name, argument map, tool result and custom denial
message present in the run. Use synthetic replacements that satisfy the
test agent's schemas. It can return `:drop` for the expected or observed
answer. Use a local evaluator such as `Eval.equals/1` and set `expected:`
to the intended result. Supply a synthetic prefix via the suite's
`run_opts: [message_history: ...]` when the test needs previous turns.

```bash
mix exagent.eval.capture --run ID --suite incident
CI=true mix exagent.eval --suite incident --only review-order
```

Review `case.json` and `fixture.json` together under the reported directory
and keep the pair in version control. The cassette stores request fingerprints
and redacted model replies. CI uses the same Model requests,
approval decisions and tool substitutes in an isolated ETS Store. A changed
validator can change the grade with the same cassette. The suite's hooks and
validators run with its test dependencies. The suite grades during replay.
Each capture records one attempt and covers root tool approvals. Use
`Eval.Capture.from_run/3` from an authorized application process.

| C7 status or trajectory | Capture |
| --- | --- |
| `:completed` | Retained prompt, model replies and dispatched tool results. |
| `:failed` | For root turns with retained evidence, including a reproduced output-guardrail verdict or a confirmed tool failure. Enable `:retain_failed_turn` on the source before its failure. |
| `:cancelled`, `:denied`, `:expired` | Only a settled attempt whose model replies and tool results still let the test agent recreate the trajectory. |
| Active, paused or uncertain | Wait for settlement and reconcile any uncertain effects. |
| Resolved deferrals, nested runs and workflows | Script these trajectories in a test harness. |

`{:capture_body_unavailable, body, cause}` identifies the missing evidence.
Earlier replies and returns can survive inside a later journaled request
and are checked against their original receipts.
Use a synthetic `:input` when only the starting prompt is missing. For a
purged, withheld, omitted or never-retained reply or return, script the
incident with synthetic data. A fatal tool receipt reproduces the failure
with `:captured_tool_failure` as its cause. The source tool's private error
details stay out of the capture.

### Reproduce a failed output guardrail

Run this example with `mix run` in your application. It writes the case and
cassette to a temporary directory, then replays the same rejection with a
redacted order ID. Eval reports the rejection as a target error in CI.

```elixir
alias ExAgent.{Continuation, Eval, Guardrail, RunError, Store}
alias ExAgent.Models.Test

{:ok, owner, table} = Store.ETS.start_isolated()

try do
  scope = Store.scoped({Store.ETS, table}, "refund-eval")
  binding = %{"id" => "refund", "version" => "1"}

  config = %{
    store: scope,
    id: "refund-failed",
    durability: :ephemeral,
    expires_at: nil,
    lease_ms: 30_000,
    definition: binding,
    policy: binding,
    model_ref: binding,
    model_codec: %{
      dump: fn model -> {:ok, %{"index" => model.index}} end,
      load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
    },
    retain_failed_turn: true
  }

  guard = Guardrail.output("refund_receipt", fn text ->
    if String.ends_with?(text, " paid"), do: {:tripwire, "missing_receipt"}, else: :ok
  end)

  verdict = {:guardrail_tripped, "refund_receipt", :output, "missing_receipt"}
  source = ExAgent.new(model: %Test{script: ["Refund ORDER-42 paid"]}, capabilities: [guard])
  {:error, %RunError{reason: ^verdict}} =
    ExAgent.run(source, "Check ORDER-42", continuation: config)

  {:ok, %{status: :failed} = details} = Continuation.get(scope, config.id, diagnostics: true)
  target = ExAgent.new(model: %Test{script: [:invalid]}, capabilities: [guard])
  suffix = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
  dir = Path.join(System.tmp_dir!(), "refund-eval-#{suffix}")

  {:ok, files} =
    Eval.Capture.from_run(details, target,
      suite: "incidents",
      name: "refund-without-receipt",
      dir: dir,
      redact: fn
        :input, _ -> {:ok, "Check EXAMPLE-1"}
        :model_text, _ -> {:ok, "Refund EXAMPLE-1 paid"}
      end
    )

  {:ok, entry} = files.case |> File.read!() |> Jason.decode!() |> Eval.Case.from_map()
  %{results: [%{error: ^verdict}]} = Eval.run(target, [entry], fixtures: [dir: dir])
  IO.puts(dir)
after
  GenServer.stop(owner)
end
```

## Turn a production failure into a CI case

Call `Eval.Case.from_run/2` in a trusted application process with an explicit
redactor. The redactor selects a replacement prompt, an expected answer and
an observed answer. Supply the expected answer from the behavior you want to
enforce. Use the observed answer to reconstruct the bug. Give the case a
stable, non-secret name.

Use the returned terminal from `ExAgent.run/3` or the last element of an agent
stream. With `Continuation.get/2`, pass a separately authorized prompt as
`input:`. A trusted read with `diagnostics: true` can recover the starting
prompt and accepted answer if the current run's history retained them.
Structured output from a guarded C7 record uses its accepted display
text. With `Eval.Online`, call
from the custom evaluator and use only the input, expected answer and output
that the host authorized in its offer. Supply a separate prompt when one is
absent.

Save a redacted case with `ExAgent.Case.to_map/1` and load it with
`ExAgent.Case.from_map/1` after JSON decoding. Both functions also live
on `ExAgent.Eval.Case`. The case document stores JSON data and capture
metadata. Supply executable run options at the test site.

Run the redacted case against a local harness. A v1 cassette matches full model
requests, so make a fresh recording with the test configuration and substitute
every admitted tool. Here the cassette keeps the same model replies while a
change to the application's output validator fixes the regression.

```elixir
defmodule DocumentationRegressionTest do
  use ExAgent.Case, async: true
  alias ExAgent.{Eval, Tool}
  alias ExAgent.Message.Part.ToolCall

  @tag :tmp_dir
  test "routes the order for review", %{tmp_dir: dir} do
    observed = ExAgent.new(model: test_model(["APPROVE incident-order-842"]))
    terminal = ExAgent.run(observed, "Check incident-order-842")

    {:ok, regression} =
      Eval.Case.from_run(terminal,
        name: "order-review",
        expected: "Needs review",
        redact: fn _, text -> {:ok, String.replace(text, "incident-order-842", "example-order")} end
      )

    lookup = Tool.new(
      name: "lookup_order", takes_ctx: false,
      call: fn _ -> flunk("use the local substitute") end
    )
    call = %ToolCall{tool_name: "lookup_order", tool_call_id: "lookup-1", args: %{}}
    model = test_model([{:tool_calls, [call]}, regression.metadata.observed_output])
    agent = ExAgent.new(model: model, tools: [lookup])
    fixtures = [dir: dir, tool_stubs: %{"lookup_order" => fn _ -> "manual review" end}]
    eval_opts = [evaluators: [Eval.equals()]]

    before_fix =
      Eval.run(agent, [regression], eval_opts ++ [fixtures: [mode: :record] ++ fixtures])

    assert %{runs: 1, passed: 0, errors: 0} = before_fix.summary

    corrected = %{agent |
      model: test_model([fn _, _ -> flunk("the cassette must answer this request") end]),
      output_validators: [fn "APPROVE example-order", _ -> {:ok, "Needs review"} end]
    }

    target = fn input, opts ->
      events = corrected |> ExAgent.run_stream(input, opts) |> Enum.to_list()
      {:result, result} = assert_event(events, :result)
      assert_event(events, :tool_call_finished, &(&1.tool == "lookup_order"))
      assert_tool_called(result, "lookup_order", times: 1, status: :succeeded)
      assert_output(result, "Needs review")
      assert_usage(result, input: {:unknown, nil}, output: {:unknown, nil})
      assert_cost(result, :unknown)
      {:ok, result}
    end

    replay = Eval.run(target, [regression], eval_opts ++ [fixtures: fixtures])
    assert %{runs: 1, passed: 1, errors: 0} = replay.summary
  end
end
```

In your suite, keep the reviewed case and cassette under its case name and use
[CI replay](#replay-an-evaluation-suite-in-ci) with the same test setup.
For a failure at model dispatch, use `ExAgent.Models.Test.stream/2` to script
the error in ExUnit. A cassette needs a complete model response for each
recorded request.

## Record and replay a stream

Use a UTF-8 string for the `:case` option of `Fixture.open/2`.
It defaults to the file's basename. The opener checks the name before
reading a cassette or starting its recording process.

Set `stream_events: :verbatim` when recording to save the exact sequence of
normalized model events in a v1 cassette. Use a path in the test's temporary
directory. This example checks that replay delivers the same split inside
the word `alpha`.

```elixir
alias ExAgent.{Fixture, Message, Models.Test}
alias ExAgent.Message.Part

terminal = Message.new_response([%Part.Text{content: "alpha beta"}], finish_reason: :stop)
chunks = [text_delta: "alp", text_delta: "ha beta"]
model = %Test{script: [Test.stream(chunks, {:finish, terminal})]}

for {mode, model} <- [{:record, model}, {:replay, %Test{script: [:invalid]}}] do
  agent = ExAgent.new(model: model)
  {:ok, fixture} = Fixture.open(path, mode: mode, stream_events: :verbatim, tool_stubs: %{})
  try do
    events = Enum.to_list(ExAgent.run_stream(agent, "Continue", fixture: fixture))
    ["alp", "ha beta"] = for {:text_delta, %{text: text}} <- events, do: text
    {:result, %{output: "alpha beta"}} = List.last(events)
  after
    {:ok, _} = Fixture.close(fixture)
  end
end
```

The sequence contains text, thinking, tool argument fragments and cumulative
usage snapshots. Use the same preview options in both runs. Request raw tool
fragments with `tool_call_deltas: true`. The structured output preview can
request its own fragments and still validates complete fields locally on
replay. The validated terminal supplies the tool calls and final output.
C7 confirms effects through its usual journal and approval checks.

Choose the capture policy for the content in the file. `:verbatim` retains
thinking, provisional text, tool argument fragments and portable usage
details. A unary `:stream_events` callback receives each normalized event.
Return a replacement of the same type or `:drop`. The recording run and
the file both receive the replacement. For example, drop thinking and
tool argument previews if those can contain private context or temporary
result references. A secret can span several fragments, so drop all
affected fragments. Keep usage snapshots when asserting on usage or budgets.

When you use `:redact_response`, provide a separate event callback as the
stream policy. Inspect both the provisional content and the terminal before
sharing the file. In `:record_missing`, the redactors apply to new
recordings. Use `:record` to replace previously saved sensitive content.

Each captured request can receive 4,096 provisional events before redaction
and retain 1 MiB of event JSON, including escaping. Limits fail the request
with `{:fixture_limit, :stream_events}` or `{:fixture_limit, :stream_bytes}`.
The file limit is 32 MiB and each attempt can contain 1,024 requests.
A failed, interrupted or incomplete recording keeps the previous file.
Replay preserves the stored order and boundaries. Use
`Models.Test.stream/2` for barriers, failures and cancellation timing.

Entries without recorded events synthesize deltas from the terminal.
An empty event capture delivers the
terminal immediately. Existing `:record_missing` hits retain their recorded
payload. Re-record the streamed cases that need exact chunks.

## Match concurrent cassette requests

Cassette v1 matches each request by path, request fingerprint and 1-based ordinal
for that fingerprint on the path. Flow and Composition use the declared
workflow ID, version and step ID. A step keeps its path on resume when
given the same open cassette. Requests on separate paths can finish in
either order.

For independent roots that can send identical requests, give each root a
stable label with `Fixture.with_label/2` in recording and replay. This
includes multiple invocations of the same workflow in one case. The views
share the same cassette and its lifetime. Labels are saved in the file.

```elixir
alias ExAgent.Fixture

left = ExAgent.run_stream(agent, prompt, fixture: Fixture.with_label(fixture, "left"))
right = ExAgent.run_stream(agent, prompt, fixture: Fixture.with_label(fixture, "right"))
```

Use a labeled view in `root_options: [fixture: view]` for a workflow.
Inside a tool, use `ExAgent.RunContext.fixture/1` to get the inherited
cassette. Give each sibling a stable label in recording and replay.
The cassette appends the labels to their inherited paths.

```elixir
alias ExAgent.{Fixture, Models.Test, RunContext, Tool}

reviewer = ExAgent.new(model: %Test{label: "Checked"})

Tool.new(
  name: "review_twice",
  call: fn ctx, _args ->
    for label <- ["left", "right"], into: %{} do
      opts =
        case RunContext.fixture(ctx) do
          nil -> []
          fixture -> [fixture: Fixture.with_label(fixture, label)]
        end

      {:ok, result} = ExAgent.run_child(ctx, reviewer, "Review the draft.", opts)
      {label, result.output}
    end
  end
)
```

A path shared by independent runs with the same fingerprint fails with
`:fixture_ambiguous`. Overlapping captures of the same request on one path
also fail. Re-record cases that gain child labels using
`:record` or `mix exagent.eval --record`. A failed `:record_missing`
keeps the previous file.

## Test the external boundary separately

| Your application uses | Verify |
|---|---|
| A real model | Exact endpoint/model, tool envelope, reasoning settings, streaming and output schema. |
| PostgreSQL | Confirmed saves, restart/restore, competing decisions and uncertain-effect recovery. |
| MCP | Your server's protocol, identity, timeout behavior and remote outcome. |
| LiveView or jobs | Scoped event correlation, reconnect, duplicate deliveries and authenticated approval. |
| OpenTelemetry | Parentage, status, usage quality, permitted content and destination ingestion. |

Tag tests that call real services with `@tag :integration` and add `:integration` to the exclusions in your application's `test/test_helper.exs`, for example `ExUnit.start(exclude: [:integration])`.
Run those tests alone with `mix test --only integration`, or alongside the rest with `mix test --include integration`.

A skipped or excluded case never ran. A selected case that times out fails.
TestModel covers local execution contracts; it cannot prove a provider's wire
compatibility, database durability or successful trace ingestion.

## Replay an evaluation suite in CI

Create `evals/support_eval.exs` in your application:

```elixir
defmodule SupportEval do
  use ExAgent.Eval.Suite, name: "support"
  def target(_opts), do: ExAgent.new(model: %ExAgent.Models.Test{label: "refund"})
  def cases, do: [ExAgent.Eval.Case.new("refund", "Return my order", expected: "refund")]
  def evaluators, do: [ExAgent.Eval.equals()]
end
```

Configure Mix `preferred_envs: ["exagent.eval": :test]`. Create the baseline
with `mix exagent.eval --record --save evals/baseline.json`. Supply each switch once.
Repeated switches exit with code 2 before suite discovery. In CI run
`mix exagent.eval --baseline evals/baseline.json --min-pass-rate 0.9 --format junit`.
The task discovers `evals/**/*_eval.exs`; `--suite` and `--only` select suites
and cases, `--repeat N` records several attempts and `--fixtures DIR` overrides
`evals/fixtures`.

| Exit | Meaning |
|---|---|
| 0 | Every enabled gate passed. |
| 1 | The candidate fell below an enabled pass-rate or pass^k threshold, or the baseline gate found a regression on comparable cases. |
| 2 | The suite had no emitted grades or target errors, an enabled baseline gate had no comparable pairs with evidence, the configuration was invalid, a cassette was missing, unreadable or unwritten, replay matching failed, or the guard denied a live request. |

`--no-fail-on-regression` disables the baseline gate. `--min-pass-rate`
measures the fraction of attempts with a documented pass. With neither
threshold supplied, the task requires a pass rate of 1.0. Use
`--min-pass-all 0.8` alone to require pass^k of at least 0.8 at the largest
`k` shared by every case. Pass both switches to require both thresholds.
`CI=true` requires replay for this gate and for simulated suites.
JUnit marks attempts with only abstentions or without evaluators as skipped.
It reports grading errors as
failures. The baseline gate can run on a comparable subset. Record
`--repeat 3` or more for a gate that can detect a regression on a single case.

JUnit describes individual attempts. The XML can report `failures="0"`
when all attempts pass and an enabled baseline gate has no comparable cases.
Use the Mix command's exit status for the CI result. Publish the report and
stderr as artifacts even on failure so the attempt report and gate diagnostics
are both available.

```sh
mix exagent.eval --baseline evals/baseline.json --min-pass-rate 0.9 --format junit \
  --output eval-junit.xml 2> eval-gate.log
```

With no `--output`, stdout carries the JSON or JUnit report. Mix sends host
startup output, evaluation diagnostics and console logs to stderr.
`--save` can also write a JSON baseline to a separate path. Choose
distinct files for `--baseline`, `--output` and `--save`. The task rejects
an output or save path that resolves to the baseline, including symlinks
and hard links.

Replay answers each model request from the recorded cassette and blocks live
model dispatch across the VM. It checks the model, its static configuration,
the messages, instructions, tool definitions, output configuration and model
settings except `:timeout`, so a changed request needs a new recording. Tools
run their application callbacks by default. Put `tool_stubs: stubs` under
`:fixtures` in the suite options for strict recording and replay. Keep the
substitutes and evaluators deterministic. A case is recorded
when every model request succeeded, even if it fails deterministically; the
pass-rate gate then decides on replay.

Cassette v1 stores phased assistant text in the response. Exact stream capture
also retains `:commentary_delta`.
[Assistant narration](models-and-limits.md#read-assistant-narration)

An unmatched model request reports `fixture_miss`. Ambiguous matches report
`fixture_ambiguous`, even when a target or evaluator handles the request
error. Both report the case and attempt in text, JUnit and stderr. JSON puts
the type in the attempt's `error` for a target request or in the score's
`diagnostic` for a grader request. Use `mix exagent.eval --record-missing`
for new requests. For ambiguity, assign independent roots stable labels
and use `mix exagent.eval --record`.

For offloaded tool results, the cassette numbers distinct references in order
of first appearance in each request's tool-return headers. The fingerprint
keeps each preview, byte count and reader argument, replacing only the
opaque reference with its index. Recorded `read_result` and `grep_result`
calls resolve that index to the live preview's reference during replay.
Tools still read the current run's store. Arbitrary prose, custom tools and
references absent from the request keep their literal values. Re-record
older cassettes whose requests included offloaded results.

Recording with a real model can incur costs. `--record-missing` records
unmatched requests and prunes unused entries; CI requires `--allow-ci-record`
to record and `--live` for an explicitly live run. Cassettes omit request bodies
by default. Under `fixtures:` in the suite's `options/0`, `redact_request:`
filters canonical requests before hashing. `store_requests: true` also saves
the filtered request. `redact_response:` filters recorded responses before
the run receives them. The model's finish stays attached to the response.
An incomplete finish aborts recording. For older cassettes with missing
finishes, record the interactions again with explicit finish evidence.
The response redactor receives citations with inherited excerpts and ranges
cleared. Return any safe excerpts and verified ranges explicitly on the
citations in the redacted response. Re-record any existing cassettes that
could contain inherited private excerpts.

`ExAgent.Fixture` covers programmatic suites, function and workflow targets,
and the runs that inherit the fixture. Put `:stream_events` in the suite's
`:fixtures` options and use a streamed target to
[capture the sequence](#record-and-replay-a-stream).

`--save` and `--format json` omit output previews and set evaluator reasons
to JSON `null`. The default text report omits reasons and shows portable
error diagnostics. Add `--include-content` when you need previews or reasons.
Use safe case and evaluator names, which appear in reports. A detailed report
can include whatever content remains after cassette redaction.

The v1 JSON written by `--save`, `--format json` and `to_map/1` stores
per-attempt `results`, comparison provenance and suite and case reliability.
Load the report to reconstruct `summary` from the
scores. The reader accepts detailed and content-free reports before the
application starts and rejects repeated `{case, attempt}` keys with
`{:error, {:duplicate_attempt, {case, attempt}}}`.

```elixir
map = report_path |> File.read!() |> Jason.decode!()
{:ok, report} = ExAgent.Eval.Report.from_map(map)
Map.take(report.summary, [:runs, :pass_rate])
```

For programmatic export, match the map from the successful return before
encoding it with Jason.

```elixir
{:ok, current} = ExAgent.Eval.Report.to_map(report)
File.write!("report.json", Jason.encode!(current))
```

Pass `include_content: true` to opt in to previews and reasons.
Use `:output_preview` and `:reasons` to restrict those fields further.

## Measure quality with evals

### Script a conversation

Pass an `Eval.Scenario` as the input to an agent case. This example checks that
a correction reaches the second request and that the agent answers it.

```elixir
alias ExAgent.Eval
alias ExAgent.Message.Part.User

model = %ExAgent.Models.Test{script: [
  "I will use red.",
  fn messages, _ ->
    ["Use red.", "Correction: use blue."] =
      for %User{content: text} <- ExAgent.Message.parts(messages), do: text
    "blue"
  end
]}
script = Eval.Scenario.new(["Use red.", "Correction: use blue."], max_turns: 2)
entry = Eval.Case.new("correct the color", script, expected: "blue")
report = Eval.run(ExAgent.new(model: model), [entry], evaluators: [Eval.equals()], repeat: 3)
true = report.summary.reliability[3].pass_all_k == 1.0
```

A turn can also be `{prompt, actions}`. For example,
`{"Correction: publish Blue.", [{:approve, "publish"}, :resume]}` first runs
the prompt, approves the pending root call, then resumes from the decision's
ready reference. Use `{:deny, name}` to deny one call or
`{:edit, name, replacement_args}` to approve validated replacement arguments.
If two calls have the same name, select one with `{name, call_id}`. Configure
the actor and authorization callback on the scenario and pass the C7 config
without an ID in `:run_opts`. Each user turn opens its own scoped record. The
test host controls the store's lifetime. A script can end at an unresolved
pause. After the last approval makes a record ready, include `:resume`.
The first decision reads the exact paused revision. Later decisions use
the identities from that batch until the script resumes. If another reviewer
has already advanced to another pause, the selector fails.

`outcome.trajectory` gives custom evaluators each turn's new messages, actions,
qualified accounting, tool reservations, runtime effect attempts and final
status. Check an actual write by looking up the turn's `run_id` in a test
counter or table. The built-in tool evaluator and judge see messages across
the script. Reports count resumed usage once and expose the number of user
turns attempted. One repeat, one timeout and one paired comparison observation
each cover an entire conversation. A timeout during a turn preserves finished
turns' subtotals and marks the row `incomplete_turn`. Token, request and tool
coverage reflect the missing turn. The total cost is unknown. Replay runs tools
and authorization against fresh records.

Report JSON v1 retains turn metadata, qualified subtotals and comparison
provenance.

Run the reference case with `EXAGENT_OFFLINE=1 MIX_ENV=test mix run
examples/conversation_eval.exs`. It checks the corrected title, the authorized
tool call, the completed ETS continuation and a single observed write per
attempt.

### Simulate the user

Use `Eval.Scenario.simulated/1` when the user's next message depends on the
agent's answer. The simulator generates the first message, sees recent
exchanges and can signal that its stop condition has been met. The scenario
also ends at the turn cap or an unresolved target pause. It has no reviewer
actions. Pass usage limits for the simulator separately from the target's
limits. Token and cost limits use observed usage before the next request.

```elixir
alias ExAgent.Eval

user =
  Eval.Simulator.new(
    model: %ExAgent.Models.Test{script: ["When is pickup?", "[STOP]"]},
    persona: "A customer collecting an order",
    objective: "Find out when the order is ready",
    stop_when: "The assistant has given the pickup time",
    max_turns: 3,
    usage_limits: %ExAgent.UsageLimits{request_limit: 3}
  )

entry = Eval.Case.new("pickup", Eval.Scenario.simulated(user), expected: "At 3 PM.")
target = ExAgent.new(model: %ExAgent.Models.Test{label: "At 3 PM."})
Eval.run(target, [entry], evaluators: [Eval.equals()],
  fixtures: [dir: "evals/fixtures", mode: :record]
)
```

Use the same case with `mode: :replay` in CI. Each cassette stores requests
for both roles. Keep tool effects deterministic with the suite's tool
substitutes. A run without a fixture requires `allow_live: true` on the
simulator. Inspect `outcome.simulation.stop` in an evaluator if reaching the
stop condition is part of the rubric. The report carries simulated-user
usage alongside target and grading totals.

### Score a set of cases

Deterministic tests prove your integration; they cannot tell whether a new
prompt, model or tool makes the agent answer better. `ExAgent.Eval` runs the
agent on a set of cases with a real model, scores each run and summarizes pass
rate, latency, tokens and cost:

```elixir
alias ExAgent.Eval

cases = [
  Eval.Case.new("total", "What is the total of order 7?", expected: "120"),
  Eval.Case.new("status", "Has order 9 shipped?", expected: "pending")
]

report =
  Eval.run(agent, cases,
    evaluators: [
      Eval.contains(),
      Eval.tool_called("lookup_order"),
      Eval.judge(model: reviewer_model, criteria: "Accurate, concise, no invented data.")
    ],
    repeat: 3,
    concurrency: 4
  )

IO.puts(Eval.Report.format(report))
```

The text summary shows failure names and portable error diagnostics.
Pass `include_content: true` to `Eval.Report.format/2` to print evaluator
reasons and detailed target errors.

An evaluator is a named function of the run's outcome that returns `true`,
`false`, a score from 0 to 1 or `:skip` (`Eval.evaluator/3`). The built-ins check the
text, the tools called, or ask a reviewer model, which sees the run's tool
results and treats `:expected` as key content rather than exact wording.
`repeat` shows how stable the agent is. Evals call real models and cost money;
keep them out of the default `mix test` run, for example behind a tag.

Give each evaluator a distinct `:name`; `Eval.run/3` raises `ArgumentError` for
repeated names before any target runs. Pass run options such as `deps:` inside
`:run_opts`, per case or for the suite, and set `:usage_limits` on the agent.
Eval checks every case and its effective run options before starting a target
or grader. A function target receives its own merged options and can return
`{:ok, %{output: answer}}`, plus `new_messages:` when tools must be graded.

For a CI gate, combine the pass-rate threshold with these summary checks:

- `report.summary.errors == 0`: every target run succeeded.
- `report.summary.grading_error_runs == 0`: every grader finished.
- `report.summary.grading_coverage.scored == report.summary.grading_coverage.total`
  checks whether every attempt without a target error received at least one
  emitted grade. A grading error's synthetic zero adds no coverage.
- `report.summary.paused_runs == 0`: no workflow stopped for approval.

For one required criterion, check that it produced a grade for every attempt:

```elixir
assert %{scored: scored, errors: 0} = report.summary.evaluators["capital"]
assert scored == report.summary.runs
```

A wrong answer counts as scored. An unavailable grader contributes a
synthetic zero to its per-evaluator summary and increments `errors`.
`ExAgent.Eval` documents each built-in, including
Unicode case folding in `equals/1` and `contains/1`, and the `{:error, reason}`
and `{:skip, reason}` returns of custom evaluators.

An attempt passes when at least one criterion emits a grade and every
criterion passes or abstains. If all criteria abstain or none is configured, the
attempt has `passed: false` and no numeric scores. `all_skipped_runs` counts
abstentions when the attempt had evaluators.

### Repeat a case that pauses for approval

Give each attempt its own continuation ID in a Store namespace reserved for
the experiment; with a fixed ID, one attempt can pause and the others encounter
its pending record. Generate the ID inside the target, which Eval invokes once
per attempt. Here `agent` uses a test model that requests a tool and `config`
is its trusted continuation configuration:

```elixir
alias ExAgent.Eval

target = fn prompt, opts ->
  id = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
  ExAgent.run(agent, prompt, Keyword.update!(opts, :continuation, &Map.put(&1, :id, id)))
end

report =
  Eval.run(target, [Eval.Case.new("approval", "review")],
    repeat: 3,
    evaluators: [Eval.evaluator("paused for review", &(&1.result.status == :paused))],
    run_opts: [continuation: config, permissions: ExAgent.Permissions.new!(default: :ask)]
  )
```

Each paused row in `report.results` carries `row.continuation_id`. To act on
it, query `ExAgent.Continuation.pending/2` in the trusted Store and
[handle the approval](durability-and-approvals.md#use-persisted-approval) with
the host's normal authorization. Resuming later leaves the report's score intact.

### Check that a tool completed

`Eval.tool_called/2` counts calls the model requested, even with malformed
arguments. If the model requests orders 7 and 9 in one batch, checking for a
request of order 9 and one successful lookup can pass when only order 7
succeeded. To require a successful lookup of order 9, add this evaluator:

```elixir
ExAgent.Eval.tool_called("lookup_order",
  args: &(&1["id"] == 9),
  status: :succeeded,
  times: 1,
  name: "order 9 looked up"
)
```

The filter receives the requested arguments before hooks change them, and Eval
pairs each call with its first matching reply in the batch. With a status
filter, `times: 0` means zero matching returns were observed. When retention
omitted response parts, visible matches are a lower bound. If a test requires a
business effect, such as a saved order, also check your application's test store.

### Grade tool use by workflow step

Composition and Flow keep each direct step's messages in `result.steps`; their
root `new_messages` is empty, so a root-level `times: 0` can pass even when a
branch called the tool. Select the step in each criterion:

```elixir
checks = [
  ExAgent.Eval.tool_called("lookup_order",
    step: "lookup",
    status: :succeeded,
    times: 1,
    name: "lookup retrieved the order"
  ),
  ExAgent.Eval.tool_called("lookup_order",
    step: "summarize",
    times: 0,
    name: "summarize used the existing result"
  )
]
```

Pass `evaluators: checks` to `Eval.run/3`. A declared branch that never started
has zero calls; an unknown or duplicate step ID records a grading error. Calls
inside a delegated agent have their own history. To grade the final answer
against one step's evidence, pass the step ID to `Eval.judge/1`:

```elixir
ExAgent.Eval.judge(
  model: reviewer_model,
  criteria: "Does the lookup receipt support the delivery date in the final answer?",
  step: "lookup",
  name: "delivery date supported by lookup"
)
```

### Read usage and cost in CI

Token, request and tool-call subtotals each carry a coverage status:
`report.summary.token_coverage` (input and output separately),
`request_coverage` and `tool_call_coverage`. `:complete` means every attempt
reported a count, zero included; `:partial` means the number is the known
subtotal; `:unknown` means no count was available, even though the numeric
field then reads zero.
`report.summary.cost_cents` is set only when every run reported a cost;
`known_cost_cents` holds the priced subtotal. Reviewer calls are outside these
figures. Apply budgets with those limits in mind; `ExAgent.Eval.Report`
describes every field.

### Compare runs when the suite changes

Reports pair cases by name and a verified digest. The digest binds
the case input, expected answer, metadata, run options, timeouts and evaluator
definitions. A scenario binds its script, turn limit and reviewer settings.
You can compare different target definitions under the same case and rubric.
Repeats can differ between reports.

```elixir
evaluator = ExAgent.Eval.evaluator("final status", &(&1.result.status == :succeeded),
  version: "final-status-v1"
)
```

Change a custom evaluator's `:version` whenever its scoring code or
configuration changes. Built-ins derive versions from their configuration.
Pass `:version` to identify a tool argument callback or an opaque judge
configuration. Use `Eval.Case.new/3`'s `:version` for opaque case data such as
callbacks or process references. Change it when that setup changes.
Use non-secret identifiers. Unversioned callbacks can still score attempts.

`compare/2` returns `comparable_case_count` and the excluded names.
`changed_cases` lists shared cases with different verified digests.
`unverified_cases` lists shared cases with incomplete provenance, including
cases from legacy reports. `ungraded_cases` lists shared cases with matching
digests and no eligible attempts in one or both reports. Use `added` and
`removed` to track changes in
suite membership. The whole-suite `pass_rate_delta` and the equally weighted
`common_case_pass_rate_delta` describe the observed rates. The common delta
includes all shared case names and is `nil` when there are none.

### Tell a regression from noise

`regressed` and `improved` list point changes on comparable cases.
`compare/2` also judges the change (`method: "beta_paired_v1"`). For each
comparable case, the passes `c` in `n` eligible attempts give the posterior
`Beta(1 + c, 1 + n - c)` in each report:

- `pass_rate_delta_interval` is the 95% interval of the mean change over the
  comparable cases. The verdict is `:regressed` when the whole interval
  is below zero, `:improved` when it is above and `:inconclusive` when it
  contains zero. The interval is `nil` for `:no_common_cases` (no shared
  names) and `:no_comparable_cases` (no verified pairs among shared names).
- `significant_regressions` lists `{name, before, after, probability}` for each
  comparable case whose candidate is worse with probability at least 0.95.
  The calculation is exact. One pass that becomes a failure gives 5/6.
  Three passes that become three failures give 69/70.

```elixir
comparison = ExAgent.Eval.Report.compare(baseline, candidate)
assert comparison.verdict in [:improved, :inconclusive]
assert comparison.significant_regressions == []
```

Target errors count as failures in the pair. Any grading error excludes
the entire attempt from the pair, even when another evaluator emitted
a grade. Attempts that only abstain or run without evaluators supply no
paired evidence. The interval treats cases as independent and applies to
this fixed suite.

With `repeat: n`, `report.summary.reliability[k]` holds the mean over cases of
`pass_at_k` (at least one of `k` attempts passes) and `pass_all_k` (all `k`
pass, pass^k) for `k` from 1 to `n`. Both describe draws without replacement.
`report.summary.case_reliability[name][k]` gives each case's own rates.
`ExAgent.Eval.Report.format/1` prints the suite rates at the largest shared
`k` for repeated attempts.

### Score tool arguments

Declare the expected calls on each case and set the evaluator threshold to
the fraction of argument credit the case needs.

```elixir
entry =
  Eval.Case.new("tracking", "Where is order 42?",
    metadata: %{
      "expected_tool_calls" => [%{"tool" => "lookup_order", "args" => %{"id" => 42}}]
    }
  )

report = Eval.run(agent, [entry], evaluators: [Eval.tool_arguments(threshold: 0.75)])
```

The evaluator pairs calls by tool name and occurrence. Exact fields earn
full credit. Values equal after case folding, trimming and Unicode
normalization earn half credit, as do equivalent JSON numbers. Missing,
extra or wrong fields earn zero. The score reason names each field and
its outcome. An empty expectation asserts that there should be no tool calls.

### Count and trust the judge

A reviewer model costs tokens too. `Eval.judge/1` reports its reviews, so each
attempt's `grading` and `report.summary.grading` hold the grading usage apart
from the target's: tokens and requests with their coverage, `cost_cents` when
every review was priced and `known_cost_cents` for what was. `:unknown`
coverage means the count is missing, never zero. A custom evaluator that calls
a model returns its run as a third element and declares the model:

```elixir
faithful =
  Eval.evaluator(
    "faithful",
    fn outcome ->
      case ExAgent.run(grader, "Is this answer supported? #{outcome.output}",
             fixture: outcome[:fixture]
           ) do
        {:ok, result} -> {result.output =~ "yes", nil, result}
        {:error, error} -> {:error, "grader failed", error}
      end
    end,
    model: grader.model
  )
```

With `:model`, a grade without usage, an exception or a timeout leaves that
attempt's grading unknown. `report.summary.warnings` holds
`{:judge_same_model, name}` when a grader uses the target agent's model:
models tend to favour their own answers, so grade with another model when
you can.

Before a judge gates CI, measure it against people. Label the outputs a report
graded, by case or by `{case, attempt}` (`true` when it should pass), and
compare:

```elixir
{:ok, c} = Eval.calibration(report, "judge", %{"refund" => true, "rude" => false})
c.tpr          # passes it gave to good answers
c.tnr          # failures it gave to bad ones
c.tpr_interval # 95% interval of tpr
c.disagreements
```

Each rate carries the 95% interval of `Beta(1 + hits, 1 + misses)`, so a judge
that agreed on 9 of 10 labels does not look as reliable as one that agreed on
90 of 100. Label outputs that stay fixed: record the suite with `:fixtures`,
or label each attempt of a live run. Keep the labels you tuned the criteria on
apart from the ones you calibrate on.

## Sample confirmed terminals

Use `ExAgent.Eval.Online` to grade an outcome your application already
received. Supervise one queue per trusted scope and evaluator version. Resolve
its local handle at startup and again after a restart. The default sample
rate is 1%. The queue includes the active sample in its capacity. An offer
returns immediately with its admission decision. A full queue returns
`{:error, :full}`. Keep the original terminal as the response to the caller.

An offer validates the sample and checks a free-slot index in ETS on the
calling process. In three offline pairs with 10,000 rejections per case,
median p95 fell from 151 µs, 5.93 ms and 26.53 ms to 2 µs at capacities
16, 64 and 256. [Workload and export timings](observability.md#online-evaluation-under-load)

This offline example grades a terminal with a deterministic evaluator and reads
the result event. The host configures 100% sampling for this example.

```elixir
alias ExAgent.Eval
alias ExAgent.Eval.Online

owner = self()
event = [:exagent, :eval, :online, :result]
handler = make_ref()

:ok = :telemetry.attach(handler, event, fn _, _, metadata, pid ->
  send(pid, {handler, metadata})
end, owner)

evaluator = Eval.evaluator("finished", &(&1.result.status == :succeeded), version: "1")
{:ok, pid} = Online.start_link(
  scope: "support", evaluator: evaluator, sample_rate: 1.0
)

try do
  agent = ExAgent.new(model: %ExAgent.Models.Test{label: "Ready"})
  {:ok, result} = terminal = ExAgent.run(agent, "Start")
  queue = Online.handle(pid)
  {:ok, :enqueued} = Online.offer(queue, {:run, terminal})
  {:ok, :duplicate} = Online.offer(queue, {:run, terminal})

  receive do
    {^handler, %{run_id: id, projection_version: 1, label: label, score: score}}
    when id == result.run_id ->
      {label, score}
  after
    2_000 -> raise "evaluation did not finish"
  end
after
  :telemetry.detach(handler)
  GenServer.stop(pid)
end
# => {"pass", 1.0}
```

Use the acknowledgement from the layer that owns the outcome.

| Layer | Offer |
|---|---|
| Run | `{:run, terminal}` after `ExAgent.run/3`. Convert a stream's `{:result, result}` to `{:ok, result}`. |
| Server | `{:server, reply}` after a confirmed chat reply or a `Server.receipt/3` lookup of `:cancelled_before_start`. You can also offer `{:server, event}` with confirmed persistence. |
| Session | `{:session, reply}` with the native result of `Session.chat/4`. Use `{:session, reply, terminal}` when `Session.take_turn/4` separately confirms the host's turn. For `Session.complete_turn/5`, use `{:continuation, reference}` as the terminal. |
| C7 | Set `store: scoped_store` on the queue and pass `{:continuation, reference}`. The worker reads the exact ID, run and revision and requires a terminal with settled effects. |

Use the same value for the queue's `:scope` and Server's `:namespace` when
passing a Server terminal Event. For C7, the queue's `:store` specifies the
authorized source partition. A namespace supplied on the receipt and any
tool Events must match the Store's namespace. The host binds native replies
and unscoped telemetry to the authorized origin.
A confirmed queued cancellation with a reserved run ID has status
`:cancelled_before_start`. The receipt from a scoped C7 Server carries
its own confirmed atomic revision. Offer the lookup reply after reconnecting
with the original key. The queue deduplicates the receipt and event by run ID.
For an active or paused cancellation, offer the `:server_request_cancelled`
event with `payload.status: :cancelled` and confirmed persistence. A C7
cancellation carries the atomic revision. The active caller's partial
tracks accounting and can accompany an unsettled cancellation. A pause,
an `:uncertain` cancellation or an unconfirmed write needs a confirmed
terminal before grading.
After a successful snapshot checkpoint retry, the host can offer the original
terminal held in `CheckpointError.result`. The C7 worker never invokes resume.
It emits `[:exagent, :eval, :online, :discard]` if it cannot confirm a receipt.

For a text evaluator or `Eval.judge/1`, set `content: true` and pass
`content: %{input: approved_task, output: approved_answer}` to `offer/3`.
Supply only text that the host has approved for this evaluator. The optional
`:expected` and `:transcript` fields also require explicit authorization.
The built-in judge skips when there is no approved output. Its single reviewer
attempt has its own deadline and output-token limit. A grading error has a
fixed error label and no numeric score. The event's `grading` field reports
judge usage with coverage and quality. Unknown quantities are nil. Cost is
an estimate. A fallback adapter can make multiple provider attempts within
the reviewer's single admitted request and deadline.

`Eval.tool_called/2` can grade the declared tool names, opaque call references
and statuses in `:tools`. Pass `tools: {:complete, events}` for a complete set
of the run's `:tool_call_finished` Events. Pass `:partial` when events were
missed. An exact count needs sufficient evidence. The C7 journal supplies
confirmed effects as partial evidence. Each effect uses the same invocation
reference as the corresponding tool events. Argument predicates and workflow
steps are available in the offline evaluator.

### Export evaluation logs

To export the event as an OTLP log, configure the queue's `:otel` callback.
It receives an OTLP/HTTP JSON request body containing `gen_ai.evaluation.result`.
Use your Collector's logs endpoint as `url`.

```elixir
alias ExAgent.Observability.OpenTelemetry

export_logs = fn request ->
  case Req.post(url, json: request, retry: false, redirect: false, receive_timeout: 1_000) do
    {:ok, %{status: status}} when status in 200..299 -> :ok
    {:ok, %{status: status}} -> {:error, {:collector_http_status, status}}
    {:error, _} = error -> error
  end
end

trace_context = OpenTelemetry.capture_context()
```

Start the queue with `otel: export_logs`. Capture the context inside the
evaluated operation and pass `trace_context: trace_context` to `offer/3`
when the consumer runs in a different process. The body includes trace and
span IDs when available.

The body carries no OTLP `resource`, so it has no `service.name`. Add the
resource in the callback, or with a `resource` processor in your Collector.

For a Server turn, subscribe before submitting it. Capture the context in
the root run's successful stop handler. Join it by `run_id` to the Server's
persistence-confirmed event. Use a short-lived consumer for a selected turn.
Here `agent_name` is the agent's configured name, and `scope` is both the
Server namespace and the queue scope. Configure tracing on the agent or Server.

```elixir
alias ExAgent.{Eval.Online, Event, PubSub, Server}
alias ExAgent.Observability.OpenTelemetry

topic = Event.agent_topic(conversation_id, scope)
handler = make_ref()
:ok = PubSub.subscribe(pubsub, topic)

try do
  :ok = :telemetry.attach(handler, [:exagent, :run, :stop], fn
    _, _, %{agent: ^agent_name, parent_run_id: nil, status: :succeeded, run_id: id}, {pid, tag} ->
      send(pid, {tag, id, OpenTelemetry.capture_context()})

    _, _, _, _ ->
      :ok
  end, {self(), handler})

  with {:ok, %{run_id: run_id}} <- Server.send_message(server, prompt) do
    receive do
      {:exagent_event, %Event{
        type: :run_finished, namespace: ^scope, agent_id: ^conversation_id, run_id: ^run_id,
        payload: %{persistence: %{status: :confirmed}}
      } = terminal} ->
        receive do
          {^handler, ^run_id, context} ->
            Online.offer(queue, {:server, terminal}, trace_context: context)
        after
          2_000 -> {:error, :trace_context_not_observed}
        end
    after
      2_000 -> {:error, :confirmed_terminal_not_observed}
    end
  end
after
  :telemetry.detach(handler)
  PubSub.unsubscribe(pubsub, topic)
end
```

For a provider completion ID the host has authorized for export, pass
`:response_id`. The result contains
the evaluator and version, score or error, safe tool evidence and grading usage.

Adapt the transport's reply to `:ok` when dispatch is confirmed. The queue
emits `[:exagent, :eval, :online, :delivery]` with the same evaluation `:id`
as the result. Its status is `:dispatched` after acknowledgement, or
`:delivery_unconfirmed` on an error, timeout or other callback return.
One task publishes the result, calls the exporter and publishes delivery
telemetry under the export deadline. If the task exits before delivery starts,
a fallback has up to `:timeout_ms` to report `:delivery_unconfirmed`.
`:dispatched` records the receiver's acknowledgement, not backend ingestion.
A Collector that receives an OTLP partial success still answers 200 and only
logs the dropped records. When you post directly to a backend, treat a
non-empty `partialSuccess` in its reply as an error.
`:discard` counts admitted samples that yield no published grade. Queues
without an OTLP callback produce no delivery event.

Telemetry uses `projection_version: 1` and the LogRecord uses the integer
attribute `exagent.evaluation.projection_version`. The separate
`evaluator_version` identifies the host's evaluator. Delivery and discard
have a `count: 1` measurement. Results also include grading duration and
system time in native units. See `ExAgent.Telemetry` for metadata fields.
[GenAI event specification](https://github.com/open-telemetry/semantic-conventions-genai/blob/371eb36a5258cfef7d80328755d5ef65251c2145/docs/gen-ai/gen-ai-events.md#event-gen_aievaluationresult)

### Deliver grading with Jobs.Durable

Use the [Durable Jobs migrations](recipes/continuation-jobs.md) and a dedicated
Oban worker. Run `Jobs.Durable.migration_sql/0` in a new host migration if
the admission table already exists. It adds the export marker and indexes
existing reservations by identity. In the worker's `resolve/2`, match the exact evaluator name
and version and return
`Online.Durable.resolve(namespace, reference, evaluator, policy, scoring_opts)`.
Supply the same scoring configuration as the queue. Both calls use
`evaluator.version` by default. If the queue sets `:version` explicitly,
give the resolver the same configured version. Enable `content: true` on
both sides if the worker may review approved text.

Set `grading_backend: {:durable, jobs, expires_at_ms}` with an absolute Unix
millisecond expiry. The first committed reservation fixes the job ID and
deadline for the scope, run and evaluator name and version. Later offers use
that reservation. A refreshed deadline applies to new evaluation IDs.
An expired reservation or its tombstone prevents another job for the same
evaluation. Keep the Repo and grading worker identity fixed. The worker
grades the portable sample and the confirmed result is the source for export.
Admission allows one outstanding Oban job per worker and namespace, including
after a restart of the local queue. Use PostgreSQL's default READ COMMITTED
isolation. A full job queue emits an evaluation discard with reason `:full`.

Jobs in the same tenant can use different worker modules. Use the tenant as
`:scope` and the Jobs namespace for the grading worker. Configure one
collector per authorized source Store. For example, given an authorized
source worker and evaluation worker in `tenant`:

```elixir
alias ExAgent.Eval.Online
alias ExAgent.Jobs.Durable

source = Durable.new(MyApp.SourceWorker, tenant)
grader = Durable.new(MyApp.GradingWorker, tenant)

{:ok, collector} =
  Online.start_link(
    scope: tenant,
    store: Durable.store(source),
    evaluator: evaluator,
    grading_backend: {:durable, grader, expires_at_ms}
  )

Online.offer(Online.handle(collector), {:continuation, reference})
```

Local pending samples can be lost at restart. To recover an already admitted
sample, offer the same receipt again. The first admission supplies the text
and trace correlation. The export uses a stable evaluation ID in telemetry
and the OTLP attribute `exagent.evaluation.id`. A committed claim in the job
row gives one queue permission to emit both signals. Later offers skip the
export even across restarts or competing queues. When older collectors
admitted several jobs for the same identity, any existing export mark
prevents another export. With no mark the collector follows the earliest
reserved deadline.

The job records `result_export = 'dispatched'` after telemetry and an
optional exporter acknowledgement of `:ok`. A failure or interruption can
leave the job in `sending` with telemetry or OTLP incomplete. The durable claim
prevents automatic replay. The host's exporter owns Collector acceptance.
A job whose grade cannot be confirmed can emit a discard such as `:job_failed`.
If the collector cannot confirm the export claim, it emits a discard with
`reason: :delivery_unconfirmed`. The queue remembers the identity for its
bounded duplicate window. An unconfirmed dispatch after a confirmed claim
emits a delivery event and keeps the durable claim.

See [Supported features and limits](support.md) for the supported configurations.

API: `ExAgent.Models.Test`, `ExAgent.RunError`, `ExAgent.Eval`,
`ExAgent.Eval.Report`, `ExAgent.Eval.Online`, `ExAgent.Fixture`.
