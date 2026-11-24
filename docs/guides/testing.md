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

## Make effects observable

Inject a dependency that records tool invocations or sends a message to the test
process. Assert on arguments, effect count, returned parts and terminal result.
Use an observable admission or effect boundary rather than elapsed sleeps to
prove ordering. [Tools and output](tools-and-output.md) contains a scripted tool run.

Cover invalid arguments before an effect, failure after an effect, exhausted
budgets, cancellation, failed checkpoint and duplicate approval/job wake-ups.
A failed final result must not accidentally make the application repeat a
completed tool. Verify that checkpoint retry only repeats storage.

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
with `mix exagent.eval --record --save evals/baseline.json`. In CI run
`mix exagent.eval --baseline evals/baseline.json --min-pass-rate 0.9 --format junit`.
The task discovers `evals/**/*_eval.exs`. Select by suite or case name with
`--suite` and `--only`. Use `--repeat N` to record multiple attempts, and
`--fixtures DIR` to override `evals/fixtures`. The pass-rate gate defaults
to 1.0. Exit 1 indicates a failed gate. Baseline comparison also rejects point
regressions on shared cases unless you pass `--no-fail-on-regression`.
Exit 2 indicates a configuration error, a missing, unreadable or unwritten
cassette, a replay miss, including one inside an approval, output or grading
review, or a live model request that the replay guard denied, even when an
evaluator or tool handled the error. These exit 2 at any threshold.

A case that fails deterministically is still recorded, for example when an
output validator exhausts its retries or a grader cannot read the answer, as
long as every model request succeeded. On replay, the pass-rate gate decides
whether such a case is acceptable. A case is not written when a model request
failed, an attempt or its scoring timed out, or the run made model requests
that bypassed the fixture. The report marks that case `fixture: :not_written`.

Replay blocks live Model dispatch across the VM, including separately started
jobs. The default allowlist includes the scripted Test model and Fallback,
whose children pass through the same guard. For a programmatic suite call
`ExAgent.Fixture.deny_live_models()` before starting workers and
`Eval.run(target, cases, fixtures: [dir: dir])`. `ExAgent.Fixture.denials/0`
counts the requests the guard rejected. A function target must forward
the supplied `fixture:` option. A workflow target passes it as
`root_options: [fixture: fixture]` to `Composition.run/3`, `Flow.run/3` or
`resume/3`. Otherwise the recording fails with `:fixture_bypassed`. Delegated
children, Judge output validators and Advisor use the run's fixture. So do runs
that an `:approve` callback such as `Judge.approver/1` or a compaction
summarizer starts with `ExAgent.run/3`. Pass `fixture: nil` there to opt out.
A custom evaluator that calls a model passes `fixture: outcome.fixture`.
A replay miss in an approval or output review fails the run instead of being
escalated or accepted. The first miss of an attempt becomes its error even
when a tool absorbs it. Each case stores its attempts and grading calls
together. Tools and evaluators actually run, so use deterministic tools.

Replay checks the model and its static configuration, such as endpoint,
profile, reasoning effort and provider routing. It also checks the messages,
instructions, tool definitions, output configuration and every model setting
except `:timeout`. A changed request requires a new recording. Replayed token
and cost values come from the recorded response.

Recording with a real model can incur costs. Use `--record-missing` to record
unmatched requests and prune unused entries. Each attempt allows 1,024 entries
across target and grading, counting reused and newly recorded responses.
An overflow preserves the previous file. CI requires `--allow-ci-record`
to record. Use `--live` for an explicitly live run. Requests are omitted from
disk by default. For real data, supply `redact_request:` and `redact_response:`
under `fixtures:` in the suite's `options/0`. Redact before enabling
`store_requests: true`, which allows misses to report a differing JSON Pointer.
Response redaction also applies to the response returned during recording.

Use `--format json` or `Report.to_json(report, output_preview: 0)` to export
the versioned report. The latter omits output previews. Grading reasons are
limited to 2 KiB and can quote the answer. `reasons: false` omits them.
The reader recomputes the summary and the report identifies cases by name and
digest. `Report.from_json/1` also reads a baseline before the application starts.

## Measure quality with evals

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

Pass run options such as `deps:` inside `:run_opts`. For an `ExAgent` target,
configure `:usage_limits` when building the agent. Unknown or duplicate suite
options raise before the first case runs.
`Eval.Case.new/3` also rejects unknown or duplicate options. Put custom case
attributes in `:metadata` and per-case target options in `:run_opts`.
If you assemble or update case structs yourself, supply a binary name,
a metadata map and a keyword list of options. Eval checks every case before
starting a target or grader. A bad name is reported by its one-based position
in the list. For function targets, pass application-specific options with
atom keys, for example `run_opts: [region: :local]`.

With an agent target, Eval checks each case's effective run options after
applying its overrides, before starting any runs or graders. If a key is
unknown or duplicated, or `:message_history` has the wrong structure,
the exception names the case to correct. A deadline that expires during
execution still counts as a failed attempt. To evaluate how an application
handles a configuration error, supply a function target that implements
that behavior. Function targets receive their own merged options.

An evaluator is a named function of the run's outcome that returns `true`,
`false` or a score from 0 to 1 (`Eval.evaluator/3`); built-ins check the text,
the tools called, or ask a reviewer model, which sees the run's tool results
and treats `:expected` as key content rather than exact wording. `repeat`
shows how stable the agent is. `Eval.Report.compare(baseline, candidate)` lists
the cases that regressed, so a prompt or model change can be gated in CI on a
pass rate. Evals call real models and cost money; keep them out of the default
`mix test` run, for example behind a tag.

Give each evaluator a distinct name. For example,
`[Eval.matches(~r/Paris/, name: "city"), Eval.matches(~r/France/, name: "country")]`
reports two pass rates. For the answer `"Paris"`, they are 100% and 0%.
Omitting both names repeats `"matches"`, and `Eval.run/3` raises
`ArgumentError` naming the repeated names before any target runs. Two calls to
`Eval.judge/1` with different criteria also need distinct names.

`Eval.equals(case_sensitive: false)` and the default `Eval.contains()` use
Unicode case folding. For example, the expected term `"Straße"` matches
`"Auf der STRASSE."`. A substring may match part of an expansion such as
`ß` becoming `ss`. Accents remain significant. If your dataset treats
composed and decomposed accents as equivalent, normalize the answer and
reference to the same Unicode form before grading. Regrade both sides with
the same evaluator version when comparing historical results.

If you update an evaluator struct, keep its name binary, its function of
arity one and its threshold between 0 and 1 inclusive. Eval checks these
fields before starting the first case. At a threshold of zero, a valid
score of zero passes. An evaluator that fails to grade still records a
grading error. Keep thresholds consistent across reports when comparing
the performance of two agents. If an older baseline used an out-of-range
threshold, regenerate it with the intended threshold before comparing.

`Eval.judge/1` requires valid UTF-8 criteria with at least one non-whitespace
character. A blank or incorrectly encoded rubric raises `ArgumentError`
when you build the evaluator, before any cases run.

When overriding reviewer settings, use `Keyword.merge(defaults, overrides)`
so each option appears once. For example, `max_transcript_bytes: 1_024`
bounds the transcript section sent to the reviewer. The task, reference,
answer and review instructions also contribute to the prompt size.
`Eval.judge/1` checks option names and duplicates before reading their
values. For a regex check, `Eval.matches/2` accepts only `:name`;
put matching flags on the regex itself.

If a required reviewer option is missing, `Eval.judge/1`,
`Judge.output_validator/1` and `Judge.approver/1` raise `ArgumentError`
naming it, for example `missing required Eval.judge options: [:model]`. The
message omits the configuration.

If CI requires a score for each successful target run, configure at least one
evaluator and check `report.summary.all_skipped_runs == 0` alongside your
pass-rate threshold. For example, removing a case's expected answer makes
`Eval.equals()` skip. If it was the only evaluator, the run can still pass
and the skipped count increases by one for each attempt.
The same check catches an empty reference when `Eval.contains/1` is the only
evaluator. In a mixed list such as `[" ", "Paris"]`, only `"Paris"` contributes
to the score with the default trimming.
An explicit `expected: nil` counts as a missing reference. See
`ExAgent.Eval.equals/1` for how to require a nil output.

For a required criterion with a unique name, check that it produced a grade
for every attempt. For example, with `Eval.equals(name: "capital")`:

```elixir
assert %{scored: scored, errors: 0} = report.summary.evaluators["capital"]
assert scored == report.summary.runs
```

A wrong answer counts as scored. An unavailable grader also counts as scored
with a zero and increments `errors`. If the expected answer is missing, the
criterion skips and the coverage check fails even when another evaluator passes.
`Eval.Report.format/1` lists skipped evaluations by name and count.

For a suite-wide CI check, use `report.summary.errors == 0` to require
successful targets and `report.summary.grading_error_runs == 0` to require
grading without errors. Apply the pass-rate threshold separately. If a
scoring batch times out after the first of two criteria returns, Eval
discards both scores. That is one attempt with grading errors. Each
repetition counts as its own attempt.

A custom evaluator can return `{:error, "reviewer unavailable"}` when it
cannot grade the answer. This always fails the check. The score carries
`error: true` and the supplied reason. For an actual negative grade, return
`false` or `{false, reason}` and the configured threshold applies. Reports
created before grading errors were recorded cannot distinguish these cases
from their score and reason alone.

When one evaluator calls another, its result may already include a reason.
For example, `Eval.contains/1` can return `{0.5, "missing: Paris"}`. To add
context, return a single pair such as `{0.5, "address check: missing: Paris"}`.
A nested pair records a grading error. A skip can carry an explanation as
`{:skip, reason}`.

If a workflow must produce a final answer, check `report.summary.paused_runs == 0`
alongside the required pass rate. Each result records its `run_status`, so you
can find the case and attempt waiting for approval. When the pause itself is
the expected behavior, score it with
`Eval.evaluator("asks for approval", fn outcome -> outcome.result.status == :paused end)`.
For a suite that requires every target to finish and pass grading, check
`row.passed and row.run_status == :succeeded` for each row. A finished agent,
Composition or Flow reports `:succeeded`. Custom targets that omit the status
or supply an unrecognized one, such as `:completed`, report `nil` for that field.

A function target can return `{:ok, %{output: answer}}` to grade just the
answer. A configured `Eval.judge/1` still calls its reviewer and explicitly
marks the transcript as unavailable. To check tool use, return
`new_messages: messages_from_this_attempt`. An empty list is evidence of
zero calls. A missing list makes `Eval.tool_called/2` fail even with
`times: 0`.

Both history fields take lists of ExAgent request and response structs. If
your target loads history saved with `ExAgent.Message.to_json/1`, restore it
with `ExAgent.Message.from_json/1` before returning it to the evaluator.
If retention removed parts of a model response, the reviewer sees
`[Model response parts omitted by the runtime]` at that turn. The notice
shares the transcript budget with the other entries. A response with only
usage details omitted still shows its original text and tool calls.

When a judge's transcript budget cuts through a long tool result, the
reviewer can still see its beginning and end if at least 256 bytes remain
for that entry. The omission notice identifies missing bytes. Evidence in
the omitted middle remains unavailable to the reviewer.
When a long user message competes with subsequent tool results, its middle
can also be shortened to leave room for recent evidence.

### Repeat a case that pauses for approval

Give each attempt its own continuation ID in a Store namespace reserved for
the experiment. Eval passes the same case options to each repetition. If
they all use a fixed ID, one attempt can pause and the others can encounter
its pending record, even with `concurrency: 1`.

Suppose `agent` uses a test model that requests a tool and `config` is
its trusted continuation configuration. Generate the ID inside the target,
which Eval invokes once per attempt. Each paused result carries that ID
alongside its case and attempt number, even when scoring fails.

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

For each paused entry in `report.results`, read `row.continuation_id`.
Use opaque IDs if these reports will be shared. Keep each ID exclusive to its
attempt. To act on it, query `ExAgent.Continuation.pending/2`
in the trusted Store and use the returned request with the host's normal
authorization policy. Resuming the run later leaves the report's score for
the original pause intact. [Handle a persisted approval](durability-and-approvals.md#use-persisted-approval)

### Check that a tool completed

`Eval.tool_called/2` counts calls the model requested, even with malformed
JSON arguments. Suppose the model requests orders 7 and 9 in one batch.
Checking that it requested order 9 and that one lookup succeeded can pass
when only order 7 succeeded. To require a successful lookup of order 9,
add this evaluator to `:evaluators`.

```elixir
ExAgent.Eval.tool_called("lookup_order",
  args: &(&1["id"] == 9),
  status: :succeeded,
  times: 1,
  name: "order 9 looked up"
)
```

The filter receives the requested arguments before hooks can change them.
Eval pairs each call with its first matching reply by name and ID within
the batch. A user part closes the batch at its position, even in an imported
request containing both a user part and tool returns. Preserve each call and
its reply when trimming evidence. A retry prompt has no return status.
With a status filter,
`times: 0` means zero matching returns were observed. For imported
histories, verify that the original producer recorded explicit tool statuses
or check an independent application receipt for the call. If a test requires
a business effect, such as a saved order, also check the record in your
application's test store.

A stored tool return with a payload omission marker must include its explicit
status, even when only usage details were omitted. If an export dropped the
status, recover it from the original record before grading that outcome.
Unmarked legacy returns can still load with the default `:succeeded` status.

If a model response lost its parts to a retention limit, the count of
visible matches is a lower bound. For example, one visible call and one
omitted response establish that the tool was called, rule out zero calls
and leave `times: 1` undecidable. The last case records a grading error even
at a threshold of zero. Use the complete response history to grade the exact
count. Omitting usage details or tool result content alone preserves the
call and reply identities used for this check.

### Grade tool use by workflow step

Composition and Flow keep each direct step's messages in `result.steps`.
Their root `new_messages` list is empty, so a root-level `times: 0` can
pass even when a branch called the tool. Selecting the step in each
criterion lets one execution check both branches.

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

Pass `evaluators: checks` to `Eval.run/3`. Distinct names keep the two
criteria separate in `report.summary.evaluators`. A terminal resume can
score earlier calls from the step's retained history. The history includes
calls to a delegation tool at that step. Calls made inside the delegated
agent have their own history.

A declared branch that never started has zero calls. An unknown step ID,
a duplicate ID, or a missing or invalid history yields a grading error.
Function targets can supply the same shape with a `:steps` list of maps
containing `:id` and `:messages`.

To grade the workflow's final answer against evidence from one step, pass
the step ID to `Eval.judge/1`. For example, an order lookup can supply the
receipt that supports the final answer.

```elixir
ExAgent.Eval.judge(
  model: reviewer_model,
  criteria: "Does the lookup receipt support the delivery date in the final answer?",
  step: "lookup",
  name: "delivery date supported by lookup"
)
```

The reviewer receives the case input, any expected answer, the selected
step's retained transcript and the workflow output. The transcript budget
and omission notices also apply when reading a completed workflow. An empty
step history gets an explicit notice. If Eval cannot identify one valid
history for the selected ID, the score records a grading error before any
reviewer request. Give each judge a distinct name to see its score separately
in the report.

### Read token usage in CI

For token comparisons, inspect `report.summary.token_coverage`. Input and
output each have a status. A complete zero means the target reported zero;
unknown means no count was available. With partial coverage the numeric
field is the known subtotal, including usage preserved from failed runs.
For example, when one case reports 30 input tokens and another times out
before returning usage, the console shows `30 (partial) in`. Apply token
budgets or efficiency comparisons with those limits in mind.

Within a successful agent run, coverage can also differ by direction. If
the first response reports three input tokens and omits output, and the
second reports zero input and two output tokens, Eval shows
`3 in / 2 (partial) out tokens`. A response that omits both counts leaves a
gap in both directions. An interrupted target with partial usage retains
its partial or unknown labels.

An imported history can retain token counts even when its accounting metadata
is missing. For example, a case with eight measured input tokens and another
with 400 input tokens marked unavailable give a suite subtotal of
`8 (partial) in`. The second result still contains 400 for inspection.
When all rows have unknown coverage, the numeric subtotal is zero and the
console shows `unknown`. Formatting a previously saved summary uses the
subtotals recorded at the time. `Eval.Report` does not read results or
summaries saved by 2.x, which predate `token_coverage`.

Coverage is evaluated once per run. If the same run combines the eight
reported tokens and the 400 from the old history, it supplies one partial
count of 408. Eval carries that number into the summary. Recovering the
measured eight requires the individual usage reports.

For function targets, supply non-negative integers for token, request and
tool-call counts, and a non-negative number for `cost_cents`. An invalid
metric is treated as missing. Evaluators still receive the original result.

For a CI check on model requests, read `report.summary.requests` alongside
`request_coverage`. For example, if one attempt reports two requests and
another times out without returning a count, the subtotal is two with
`:partial` coverage. A count from every attempt gives `:complete`, including
explicit zeros. An empty suite or a suite with no counts gives zero and
`:unknown`. ExAgent counts admitted model requests. For a function target,
coverage describes the counts the function supplied. Older saved summaries
lack this field.

Use `summary.tool_calls` with `summary.tool_call_coverage` for tool budgets.
The same coverage rules apply independently. ExAgent's execution scope
counts calls reserved in admitted tool batches, including reservations in
child scopes. A denied call can count even though its function never ran.
For example, a run reporting one reservation, a failed run reporting two
and a timeout without a counter give a subtotal of three with `:partial`
coverage. When reading older saved summaries, `Map.get(summary, :tool_calls)`
returns `nil` if the subtotal was never recorded.

`report.summary.cost_cents` is available when every target run reported a
total. If only some operations could be priced, `known_cost_cents` shows their
combined subtotal, including reported costs from failed runs. It is `nil`
when no amount is known. Reviewer model calls are outside these figures.
For example, two input tokens priced at one cent per thousand give a total
of `0.002 cents` in the console report. Use the numeric fields for cost
comparisons in CI.

### Compare runs when the suite changes

Suppose the baseline passes one of two cases. Removing the failing case gives
the same agent a 100% pass rate on the smaller suite. In the current source
checkout, `Eval.Report.compare/2` returns `pass_rate_delta: 0.5`,
`common_case_count: 1` and `common_case_pass_rate_delta: 0.0` for that change.
It also names the removed case. Inspect removals separately when coverage
matters to a release.

The common-case delta is the mean change in pass rate across shared case
names. Each case has equal weight after averaging its attempts. With no
shared names, the delta is `nil`. Keep the inputs, expectations and scoring
rules for a name comparable across runs. The delta describes the observed
attempts; small differences can vary across repetitions.

If the baseline passes one of three shared cases and the candidate passes
one of three attempts on each of them, their shared averages are equal.
The delta is exactly `0.0`, even if the suites also contain different cases.

In an ExUnit test, require a numeric delta before checking the average.

```elixir
comparison = ExAgent.Eval.Report.compare(baseline, candidate)
delta = comparison.common_case_pass_rate_delta
assert is_number(delta) and delta >= 0.0
```

The type check catches disjoint suites because Elixir evaluates `nil >= 0.0`
as `true`. One case can regress while another improves by the same amount.
To require every shared case to hold its pass rate, also assert `comparison.regressed == []`.

See [Supported features and limits](support.md) for the supported configurations.

API: `ExAgent.Models.Test`, `ExAgent.RunError`, `ExAgent.Eval`.
