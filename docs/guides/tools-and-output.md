# Tools and structured output

A tool gives an agent a bounded way to invoke application code. An output schema
gives your application a validated final value. They share JSON Schema support,
but a tool return and the final agent output are different results.

This page uses the deterministic Test model throughout. With a provider, a
catalogue model such as `"anthropic:claude-sonnet-5-5"` already supports tools and
typed output; see [Models and limits](models-and-limits.md) for other endpoints.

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

## Declare a tool's effect

Declare `effect: :read` for a query. An authorized C7 operator can repeat it
if the original outcome was lost. All other tools default to `:write`.

```elixir
# In a module that uses ExAgent.Tools
deftool order_status(ctx, id :: String.t()), effect: :read do
  Map.fetch!(ctx.deps.orders, id)
end
```

The candidate `deftool/3` options also let you declare
`requires_deferral: true` when the tool needs a durable inbox.
[Deferral requirements](durability-and-approvals.md#defer-a-tool-call)

For a tool with a manually defined schema, supply the same option to
`Tool.new/1`.

```elixir
ExAgent.Tool.new(
  name: "order_status",
  effect: :read,
  parameters_json_schema: %{type: "object"},
  call: fn ctx, args -> Map.fetch!(ctx.deps.orders, args["id"]) end
)
```

A context-aware write can declare `reconcile: fn key -> … end`. The callback
queries the service for the result recorded under `ctx.idempotency_key`. The
same key is available before the first dispatch. The framework preserves the
key across attempts. The service controls whether it deduplicates requests.
[Recovery guide](durability-and-approvals.md#recover-a-declared-tool-effect)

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

## Validate a tool's result

Declare `result_schema` to check a successful JSON value with JSV. Local tools
accept JSON Schema maps and boolean schemas. JSON encoding determines the value
checked, including the fields exposed by a struct's Jason encoder.

```elixir
ExAgent.Tool.new(
  name: "order_total",
  result_schema: %{
    "type" => "object",
    "properties" => %{"total_cents" => %{"type" => "integer"}},
    "required" => ["total_cents"]
  },
  call: fn _ctx, _args -> {:ok, %{"total_cents" => 1250}} end
)
```

Result hooks may repair or replace a portable value. The final value must
match before `Tool.OutputLimit` can shorten it or write it to a ResultStore.
A mismatch sends a fixed `:tool_error` with no payload or JSV diagnostic.
The run continues and a continuation keeps the effect confirmed. The host
can call `Tool.validate_result/2` directly to inspect validation diagnostics.
An invalid schema definition fails before dispatch with `:invalid_tool_schema`.
Domain errors pass through result hooks and tool-output guardrails even when
their messages match an internal notice. If a durable workflow fails before
validation, the journal keeps the effect receipt and progress withholds the
unchecked value.

When a continuation recovers a confirmed raw result, it checks the saved
value against the schema and applies `OutputLimit`, including ResultStore
offload. Recovery skips the host's result hooks and `on_truncate` callback.

## Return an image to the model

Declare `result_mode: :multimodal` and leave `result_schema` nil on a tool
that returns images.
For example, this tool supplies a one-pixel PNG together with a caption.

```elixir
pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGP4DwABAQEAsTj2FAAAAABJRU5ErkJggg=="

ExAgent.Tool.new(
  name: "sample_image",
  description: "Show a sample white pixel.",
  parameters_json_schema: %{"type" => "object", "properties" => %{}},
  result_mode: :multimodal,
  call: fn _ctx, _args ->
    {:content, [
      %{"type" => "text", "text" => "White calibration pixel"},
      %{"type" => "image", "media_type" => "image/png", "data" => pixel}
    ]}
  end
)
```

Use PNG, JPEG or WebP and padded base64. The decoded bytes must carry the
signature of the declared MIME type. Include at least one image. An
ordinary list or map returned with `{:ok, value}` still travels as JSON text.
The tagged content must fit within 1 MiB as an Erlang external term, including
base64 expansion and part overhead. ExAgent checks this before decoding any
image. The run's payload and history reservations also cover the whole return.
For an opted-in MCP tool, the client detaches the accepted image and caption
from the JSON-RPC body so keeping them lets discarded metadata be collected.

`Guardrail.tool_output/2` receives a `ToolReturn` whose `content` is
`%ExAgent.Tool.Content{parts: parts}` while media is retained. A trip withholds
the next model request. As with JSON, this hook sees the effective output after
the result hooks. `Tool.OutputLimit` replaces a multimodal value over its
`:max_bytes` with an image-count notice. It skips the text ResultStore and
`:on_truncate` for that value. Return a smaller image when the model needs
its pixels. ExAgent events, text transcripts and OpenTelemetry use the notice
even for images kept in history. The host's actual run result and C7 record
contain the accepted media. See [qualified transports](models-and-limits.md#image-results-from-tools).

## Chain tools in a program

Add `ExAgent.Tool.CodeMode.new(tools: names)` to a live agent's capabilities.
The model can call `run_tool_program` to run several offered JSON function
tools in order, using accepted values from one as arguments to another.
Use it when later calls can take values directly from earlier results. Choose
an ordinary parallel batch when all arguments are already known. Use ordinary
tool rounds when the model needs to interpret a result or the host needs to
pause the run between calls.

The wave 26 offline probe timed 20 sequential tool steps. The program
took 50.2 ms at p95 and an ordinary batch with known arguments took 48.5 ms.
Both used two model requests. Running the steps across ordinary tool rounds
took 106.5 ms at p95 and 21 model requests. Each simulated model request
waited 2 ms and each tool step waited 1 ms.

```elixir
lookup = ExAgent.Tool.new(
  name: "lookup",
  effect: :read,
  call: fn _ctx, _args -> %{"id" => 7} end
)

describe = ExAgent.Tool.new(
  name: "describe",
  effect: :read,
  call: fn _ctx, %{"input" => %{"id" => id}} -> "Record #{id}" end
)

program = %ExAgent.Message.Part.ToolCall{
  tool_name: "run_tool_program",
  tool_call_id: "example-program",
  args: %{"calls" => [
    %{"tool" => "lookup", "args" => %{}},
    %{"tool" => "describe", "args" => %{}, "bindings" => %{"input" => %{"id" => [0, "id"]}}}
  ]}
}

agent = ExAgent.new(
  model: %ExAgent.Models.Test{script: [{:tool_calls, [program]}, "Done"]},
  tools: [lookup, describe],
  capabilities: [ExAgent.Tool.CodeMode.new(tools: ["lookup", "describe"])]
)

{:ok, %{tool_calls: 3}} = ExAgent.run(agent, "Describe the matching record")
```

A binding fills an unset argument in `args`, including under a nested object
such as `"input"`. Its first number selects an earlier call by zero-based
index. The optional path uses string keys and zero-based array indices.
Before dispatching any step, ExAgent checks all binding syntax and requires
every step's tool to be both enrolled by the host and offered directly on
this request. A conflicting binding, a deferred Search Bridge tool or the
`call_tool` dispatcher fails this check. A missing path at execution, denial
or retryable nested rejection stops the sequence with a tool error naming
the step and tool.
Only the final accepted value reaches the model as the program result.
If Jason was built before Decimal, compile Decimal and run
`mix deps.compile jason --force` in the affected Mix environment.
`mix exagent.doctor` checks this installation requirement.

### Authorize and bound each step

Each bound call goes through the ordinary tool hooks, schema checks,
guardrails, permissions and reservations. A permission rule can match the
bound arguments. `:ask` and `requires_approval: true` use the run's
synchronous `:approve` callback for the specific step. Without a callback
the request is denied. A reviewer's edit is revalidated against the same
tool and policy. `Tool.effect` classifies each step separately. Declare
`:read` for a read-only tool. The default is `:write`.

A tool with `requires_deferral: true` fails the whole preflight. A live MCP
input callback can still resolve an exchange within a step. A deferral
that reaches the runtime after dispatch fails the run and marks that
step's outcome `:unknown`. Completed earlier calls keep their effects.
The runtime stops at the first rejected or failed step. Submitting a
program again starts a new invocation subject to the same controls.

The exclusive wrapper allows 8 steps by default and accepts `:max_calls`
from 1 to 32. It uses one tool-budget slot, and each admitted step uses one
more. `:timeout` defaults to 5,000 ms at each of wrapper admission and
execution. Its execution deadline also bounds nested calls, which retain
their own timeouts within the enclosing run deadline. `:max_heap_bytes`
defaults to 8 MiB for the program task. The BEAM checks this threshold at GC.

The ordinary `:max_payload_bytes` check applies to expanded arguments, and
each step's return must fit the effective return slot for the request.
That slot also caps the combined accepted values needed by future bindings,
measured as external Erlang term bytes. Each result is released after its
last binding. Exceeding the cap fails the run with
`{:retention_limit_exceeded, %{boundary: :tool_program, bytes: bytes, limit: limit}}`
and prevents later steps. Pass smaller values or references in the tool
results to keep binding data within the slot.

### Follow the step receipts

The stream, Server events and tool-stop telemetry identify a nested call
by its own `call_ref`, enclosing `program_call_ref`, one-based
`program_step` and declared `effect`. A denial can have a finished event
without a start. OpenTelemetry records nested tool spans under the
program span. A failed batch exposes observed confirmations in the
`RunError.confirmed_program_steps` list. Each entry gives the same
references, one-based `step`, effect and observed status. An output veto
or byte limit can withhold a payload while retaining its confirmation.
The conversation history carries the program call and its return.
[Tool events and traces](observability.md#opentelemetry-spans)

### Run a tool chain with persisted approval

C7 rejects a definition with CodeMode at admission with
`{:unsupported, {:code_mode, :continuation}}`. The journal binds an effect
to a call in the model response. A CodeMode step's arguments and result
exist inside the live program task. Resuming that task would require a
persisted program position, arguments, accepted values and a separate
intent and receipt for every dispatched step.

For a durable `lookup` → `update` chain, expose both as ordinary tools on
the root continuation agent. Let the first model request call `lookup`
and the next use the returned ID in an `update` call with
`requires_approval: true`. The inbox shows the write's specific arguments
for review. Each call has a durable intent and receipt. Provide any
deferred result through the root agent's inbox. If the write's outcome is
unknown, reconcile it using authoritative evidence before resuming.
[Approvals and recovery](durability-and-approvals.md#reconcile-an-effect)

## Run code in an isolated sandbox

`ExAgent.Sandbox` generates ordinary tools over an adapter selected by your
application. Supervise the adapter and bind its handle to an authenticated
scope. For Docker, choose an installed Linux image with
`/usr/local/bin/python3` and no declared volumes.

```elixir
# In the host supervisor's children
{ExAgent.Sandbox.Docker, name: MyApp.Executor, image: "python:3.13-alpine"}

# After authenticating the scope and selecting a resolved ExAgent model
sandbox = ExAgent.Sandbox.new(
  backend: {ExAgent.Sandbox.Docker, MyApp.Executor},
  scope: authenticated_scope,
  identity: %{"id" => "python-executor", "version" => "1"},
  mounts: [{"/srv/project/dataset.txt", "/inputs/dataset"}],
  limits: [time_ms: 10_000, output_bytes: 16_384]
)

agent = ExAgent.new(model: model, tools: ExAgent.Sandbox.tools(sandbox, model: model))
```

The host selects every mount and resource limit. The model supplies only the
program or an operation ID. `sandbox_execute` requires approval even under
an allow rule. A deny rule still blocks execution. `sandbox_read` returns
bounded UTF-8 text. `sandbox_capture` is included when the supplied model
profile accepts image tool results. The Docker runner takes a PNG written
by the program to `/tmp/capture.png`. Captures travel as `ExAgent.Tool.Content`
and use the ordinary run retention limits. Grant both query tools only to
agents allowed to send that scope's data to their model.

A confirmation carries `operation_id`, `status`, `exit_code` and
`truncated`. An exited program reports its exit code even when nonzero.
Confirmed wall-time and output stops report `"timed_out"` or
`"output_limit"` with a null exit code. Use `sandbox_read` for the bounded
merged stdout and stderr. The local adapter defaults retain up to 64
completed operations for ten minutes. The host can retire a completed
operation with `ExAgent.Sandbox.destroy/2`.

### Check a Docker mount

The Docker guest runs as UID/GID 65534. It needs read permission on the file
and search permission on directories it traverses inside a directory mount.
Check the permissions as seen by the guest, including any UID/GID mapping.
For a disposable fixture, a file mode of `0644` allows the guest to read it.
For private inputs, grant read access to the guest's effective identity.

The host can test the mount with a fixed program. This example opens the
mounted file without printing its contents. Use `Sandbox.read/2` with the
same operation ID to retrieve the bounded diagnostic. A `PermissionError`
in the text identifies an access failure inside the guest.

```elixir
alias ExAgent.Sandbox

id = Sandbox.new_id()
program = """
with open('/inputs/dataset', 'rb') as source:
    source.read(1)
"""

with {:ok, %{"status" => "exited", "exit_code" => code}} <- Sandbox.execute(sandbox, id, program),
     {:ok, %{"text" => text}} <- Sandbox.read(sandbox, id) do
  {code, text}
end
```

### Run longer programs with Jobs

Pass `jobs: project_jobs` to `Sandbox.tools/2` to add `sandbox_start`.
Supervise a Jobs process for this same scope. Add `ExAgent.Jobs.tools(project_jobs)`
to let the model check status. Submission requires approval and returns
`"submitted"` with an `operation_id`. Pass that ID as `job_id` to
`job_status` or `wait_job`. Once the job finishes, use the same
`operation_id` with `sandbox_read` or `sandbox_capture`. The Job keeps
the small execution receipt. The sandbox adapter keeps the output.
Cancellation can end the Job while the adapter finishes or stops the
container under its own time limit.

Run the [sandbox example](https://github.com/akorda-software/exagent/blob/main/examples/sandbox.exs)
with `EXAGENT_OFFLINE=1 mix run examples/sandbox.exs`. Pass `--docker`
to exercise the same program with an installed image and local daemon.
`EXAGENT_SANDBOX_IMAGE` and `EXAGENT_SANDBOX_SOCKET` select the example's
image and socket. The default in-memory adapter returns a fixture through a
trusted host function.

The local qualification suite is tagged `:docker`. Run it explicitly with
`EXAGENT_OFFLINE=1 MIX_ENV=test mix test --include docker test/exagent/sandbox_docker_test.exs`.

### Reconcile a lost result

A C7 tool intent uses the same ID as the backend operation. For
`sandbox_start`, C7 confirms only submission to Jobs. Check the original
Job ID for admission or consult the backend for evidence of execution.
The binding covers the host's executor identity and version, scope, mounts
and limits. Advance the identity version if the adapter's image, target or
trusted configuration changes.

An uncertain operation is unavailable to `Continuation.retry_effect/4`.
An existing reservation returns `{:error, {:operation_exists, id}}`.
A read without a usable response returns `{:error, {:unavailable, id}}`.
An unconfirmed mutation or retained uncertain result returns
`{:error, {:result_unconfirmed, id}}`. The mutation tools report an existing
reservation or lost acknowledgement as `{:unknown, reason}`.

`sandbox_read` and `sandbox_capture` return a fixed `:tool_error` message for
an unavailable backend or an unconfirmed execution. Each lookup has up to
5,000 ms or half the remaining tool budget, whichever is shorter. A timeout
also records a confirmed query error in C7 so the model can continue. The
original execution remains open for reconciliation.

For an uncertain `sandbox_execute` in a Frame 3 run, obtain its
`effect_id` from `Continuation.get/2` and look up
`Sandbox.read(sandbox, effect_id)` in the original scope. Remove the
`"text"` field from a confirmed result to obtain the receipt for
`Continuation.reconcile/5`. The receipt must carry that same ID. For
`sandbox_start`, use a verified admission to attest the original
`"submitted"` receipt. If the record is missing, keep the effect uncertain.
The local receipt store and Jobs are volatile. Durable Jobs can use
`Jobs.Durable.tool/4` with `sandbox_execute` and a host-owned C7 Store.
Composition and Flow stop on uncertain tool effects under their existing
workflow rules.

### Isolation and threat model

The model-authored program, stdout, stderr and capture are untrusted. ExAgent
checks arguments, permissions, approval, scope, result shape and retained
bytes. A custom `ExAgent.Sandbox.Backend` runs the program in its own
isolated environment and reserves each operation before dispatch. The
reservation allows one execution while the backend retains the record.
The local adapter can accept an ID again after destruction, eviction,
expiry or restart. Use `Sandbox.new_id/0` to allocate a fresh ID for each
host call to `Sandbox.execute/3`. Generated tools assign operation IDs.

Docker runs the program under a non-root UID with dropped capabilities,
`no-new-privileges`, `--network none`, a read-only root and explicit
read-only binds. Docker cgroups limit CPU rate (`:cpu_millicores`),
combined memory and swap, and processes. Scratch space is a sized tmpfs.
The guest runner limits wall
time and output. A separate host byte cap and deadline cover the Docker CLI
including diagnostics. Container logs are disabled. The runner uses a
fixed regular-file capture path and checks its byte length. The tool checks
the image signature before returning media.
[Docker run options](https://docs.docker.com/reference/cli/docker/container/run/)
[Docker resource constraints](https://docs.docker.com/engine/containers/resource_constraints/)

Use a trusted local Docker daemon, image, kernel and host filesystem.
Docker shares the host kernel. Mount only curated inputs without host
sockets, devices or secrets. Read-only inputs can still be printed. The
Docker socket stays on the host and access to it is privileged. The host
owns deployment-level isolation and aggregate limits across adapters.

The Docker adapter removes each container on exit. On lost CLI
acknowledgement it attempts cleanup and returns uncertainty. If the daemon
or VM dies, operators can inspect residual containers by the
`io.exagent.sandbox.operation` label and clean the adapter's private
`exagent-sandbox-*` temporary directories. Tool identity and default trace
exports carry no program, transcript, image or mount path. Authorize access
to history, approval data and any explicitly exported content separately.

### Diagnose Docker startup

`Sandbox.Docker.start_link/1` returns `{:error, :docker_unavailable}`
when its startup checks fail. Run these checks as the application user.
Set `EXAGENT_SANDBOX_SOCKET` and `EXAGENT_SANDBOX_IMAGE` to the values
configured for your adapter.

```bash
set -eu
socket=${EXAGENT_SANDBOX_SOCKET:-/var/run/docker.sock}
image=${EXAGENT_SANDBOX_IMAGE:-python:3.13-alpine}

for executable in docker bash head timeout; do
  command -v "$executable"
done
test -S "$socket"
timeout 5s docker --host "unix://$socket" info \
  --format '{{.OSType}} {{.CPUCfsQuota}} {{.MemoryLimit}} {{.SwapLimit}} {{.PidsLimit}}'
timeout 5s docker --host "unix://$socket" image inspect \
  --format '{{.Id}} {{json (index .Config "Volumes")}}' "$image"
```

If the socket check fails, verify the configured path and the daemon.
If `docker info` fails, check that the application user can connect there.
Its expected output is `linux true true true true` for the required CPU,
memory, swap and PID controllers. If image inspection fails, check that
the image is installed on that daemon. A suitable image has a `sha256:` ID,
no declared volumes (`null` or `{}`) and `/usr/local/bin/python3`.

## Decide what a failure means

Arguments are validated **before invocation**. A tool returns one of the forms
of `t:ExAgent.Tool.result/0`. The contract is closed: any other shape fails the
run instead of reaching the model as a success. Ordinary success values must
be JSON-portable.

| Return | Status | What the model sees | Effect on the run |
|---|---|---|---|
| `value`, `{:ok, value}`, `{:ok, value, %Usage{}}` | `:succeeded` | the value | continues; usage is added |
| `{:content, parts}`, `{:content, parts, %Usage{}}` | `:succeeded` | text and inline images | continues on a model supporting image tool results |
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
Durable compositions and flows persist that budget with the tool batch; a batch
opened by 2.x keeps its budget of zero when it resumes. Durable workflows
persist an ordered prefix of the schema errors and a `truncated` count. The complete portable error fits in 4096 JSON bytes.
A rejected argument rewrite by a host hook gets a fixed diagnostic.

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
if legitimate input reaches that limit.

If a synchronous `:approve` callback raises, throws or exits, the tool is
recorded as `:not_executed` and the run fails with `:tool_approval_failed`.
The host receives the bounded cause in `RunError`, and the history receives
a fixed notice. The admission (preparation hooks, argument validation,
permissions and `:approve`) has its own budget equal to the tool's timeout,
and the timeout of the effect counts from its dispatch. A call stopped during
admission is `:not_executed` with `{:tool_admission_timeout, name}`; a call
stopped after its dispatch is `:unknown`, because the effect may have started.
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

## Match permissions against tool arguments

Add `args:` to a permission rule to match validated arguments as well as the
tool name. Use `default: :deny` with `:command`, `:url` and `:path` predicates
to grant access to specific commands and destinations.

```elixir
permissions =
  ExAgent.Permissions.new!(
    rules: [
      {"shell", :ask, args: %{"command" => {:command, ["git", "status"]}}},
      {"sql", :ask, args: %{"query" => "SELECT *"}},
      {"http", :allow,
       args: %{
         ["request", "method"] => "GET",
         "url" => {:url, "https://api.example.test/v1"}
       }},
      {"read_files", :allow, args: %{"paths" => {:path, "/srv/reports"}}}
    ],
    default: :deny
  )

ExAgent.Permissions.decide(permissions, "shell", %{"command" => ["git", "status", "--short"]})
#=> :ask

ExAgent.Permissions.decide(permissions, "shell", %{"command" => "git status; printf sample"})
#=> :deny

ExAgent.Permissions.decide(permissions, "read_files", %{"paths" => ["/srv/reports/today.csv"]})
#=> :allow
```

All predicates in an argument rule must match. A string key selects an
argument by its JSON name. A list of keys follows nested objects.
A missing value makes the rule inapplicable. The last matching rule wins.
A supplied malformed comparator value denies the call. A text glob
covers the entire string, with `*` for zero or more bytes and `?` for one byte.

- `{:command, prefix}` matches complete argv words. A list is one command,
  including its executable. A string uses ASCII spaces or tabs between
  literal words. Shell syntax, non-ASCII whitespace, zero-width space and
  a byte order mark are rejected. Prefer an argv list in the tool schema.
  Validate allowed options in the tool and pass the same argv directly to
  the executable. `String.split/1` interprets Unicode whitespace and
  uses a different grammar. Matching uses the literal executable word.
  An absolute path or a launcher such as `env`, `nice` or `busybox` has
  its own prefix. Use an allowlist with `default: :deny`.
- `{:url, prefix}` matches an absolute HTTP(S) origin and path segments.
  DNS and IPv4 hosts are normalized with `{:idna, "~> 8.0"}`. The origin
  includes the port. Omitted ports mean 80 for HTTP and 443 for HTTPS. Path matching
  collapses repeated slashes and resolves dot segments, including
  percent-encoded dots. Credentials, encoded separators and other ambiguous
  path syntax are rejected. The prefix takes just the origin and path.
  The HTTP callable owns query validation, DNS and redirect checks.
- `{:path, directory}` expands the configured directory at construction.
  Supply absolute paths in the call. Resolve any relative inputs against
  a fixed directory during argument preparation. Comparison is lexical and
  case-sensitive, with dot segments normalized. The file callable owns
  containment when opening files through symlinks or filesystem aliases.

URL and path arguments accept nonempty lists. Every member must match an
`:allow` or `:ask` rule. A `:deny` rule matches when any member does. The
callable receives the validated arguments. Apply the same interpretation
when opening a path, requesting a URL or passing argv to an executable.

Pass `permissions: permissions` to `ExAgent.run/3` or `ExAgent.run_stream/3`.
Permissions see the arguments after the preparation hooks and schema
validation. Reviewer edits need to pass schema validation and permissions
again. An edit must keep the winning rule of every applicable policy and
satisfy each policy. Use [persisted approval](durability-and-approvals.md#use-persisted-approval)
when the review must outlive the current process.
Argument globs and structured comparators use permission policy version 2 in C7.

For a refund tool with an amount threshold, declare a named tier such as
`tier :: :standard | :review`. Match the validated strings with
`{"refund", :allow, args: %{"tier" => "standard"}}` and
`{"refund", :ask, args: %{"tier" => "review"}}` under `default: :deny`.
Before applying a refund, the callable must check the amount against the
trusted threshold and reject a tier that disagrees. The tier supplied by
the model is a request and carries no approval by itself.

## Control how tool calls run

When one model response requests several parallel tool calls, the number of
active calls per group defaults to `System.schedulers_online()`. Set
`max_concurrent_tools: 4` on the agent for a fixed limit. A positive value
provided to the run overrides the agent default. Waiting calls start when a
slot opens within the run deadline. Each call is bounded by the agent's `:tool_timeout`
(30 seconds by default). Configure individual calls through `ExAgent.Tool`.

```elixir
write = ExAgent.Tool.new(
  name: "write_file",
  parameters_json_schema: %{type: "object"},
  call: fn _ctx, args -> MyApp.Files.write(args) end,
  concurrency: :exclusive,
  timeout: 5_000,
  max_heap_bytes: 8_388_608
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

Set `max_heap_bytes` to a threshold applied by the BEAM task at garbage
collection. ExAgent rounds the threshold down to whole words and asks the
VM to count shared binaries. A terminated task reports `{:exit, :killed}`
when the timer has no expiry evidence. Before dispatch the call is
`:not_executed` in a live batch. After dispatch an unconfirmed result is
`:unknown`. A recorded receipt survives termination during a result hook.
The default is `nil`, which inherits the VM policy. [OTP heap accounting](https://www.erlang.org/doc/apps/erts/erlang.html)

Ordering applies to the calls executed in one attempt: a call that pauses for
[approval](durability-and-approvals.md) does not hold back later calls of the
same response. The controls are local to the executing definition. A
resumed run uses the current tool controls, even
when its timeout exceeds the persisted `:tool_timeout`.
A continuation stores an explicit run-level `:max_concurrent_tools` override.
The resume attempt can supply a fresh value.

### Confirm a background submission

For a tool whose result arrives through the continuation inbox, declare that
requirement before handing the work to an external service:

```elixir
render = ExAgent.Tool.new(
  name: "render",
  requires_deferral: true,
  call: fn _ctx, args ->
    {:ok, id} = MyApp.RenderQueue.submit(args)
    {:defer, %{"job_id" => id}}
  end
)
```

The runtime checks this flag when the model calls the tool. A tool that
returns a job ID as its final result can run without a continuation.
An MCP server reports a declared rejection as a tool error before invoking
the callback. [Receiving the result](durability-and-approvals.md#defer-a-tool-call)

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
- **Answering for the model.** `before_model_request/3` may return
  `{:skip, response}` (a cache, a canned reply) and
  `on_model_request_error/4` `{:recover, response}` (a fallback answer). The
  response must contain text parts only, `finish_reason: :stop` and
  `continuation: nil`. A missing finish fails the capability with
  `{:invalid_field, :finish_reason}`. A skip makes no request and reports an
  explicit zero usage; a recovered request keeps the usage it recorded and its
  accounting checks, and the run reports `usage_status: :partial`. Both then
  run `after_model_request/4`, which cannot add tool calls or thinking to
  them, and output validation like a model answer, and both fail a durable
  run with
  `{:unsupported, {:capability_skip, :continuation}}` or
  `{:unsupported, {:capability_recover, :continuation}}`.
- **Tools.** `before_tool_call/3` may change only `args`. The effective
  arguments are validated against the schema, and permissions and approvals
  decide on the effective call after every hook, so a hook cannot widen
  authority. `before_tool_call/3` may instead return
  `{:skip, {:deny, message}}` (1 to 4096 bytes): the call is `:denied` with
  that message, no approver or permission is consulted and nothing runs.
  An agent run that resumes after an approval runs the hooks again. A durable
  Composition or Flow records the effective arguments when it prepares the
  call, so a resumed call that was already prepared or awaiting approval runs
  with those arguments and its hooks do not run again; to stop it, reject the
  approval.
  `after_tool_call/4` may change only the content of a
  `:succeeded`, `:tool_error` or `:validation_error` return, after the effect
  is confirmed.
- **Observe a closed attempt.** Implement `after_run(cap, terminal)` to receive
  the final `%ExAgent.Result{}` or `%ExAgent.RunError{}` once, in reverse
  capability order. A durable pause has `status: :paused`. An admitted resume
  invokes observers again with the new attempt's terminal. A stale reference
  rejected before admission invokes none. Delegation and workflow steps invoke
  the leaf agent's own observers. In a lazy stream the consumer starts them
  after worker cleanup, including when the worker died during run-start telemetry.
  Each callback gets a fresh monitored process and up to 250 ms. Its
  `:"$callers"` list starts with the terminal owner and continues with that
  owner's callers. Pass dependencies and trace handles explicitly in the
  capability. The observer starts with a fresh process dictionary and receives
  the terminal as its second argument. On timeout ExAgent kills the observer.
  A timeout, exception, throw or exit logs the module and failure category,
  then the next observer runs. Return values have no effect on the terminal.
  An observer that writes externally owns its delivery guarantees. For slow
  work (database writes, HTTP), hand the terminal to a process you own, such
  as a `GenServer.cast/2` or a `Task.Supervisor` child, and return.
- **Order.** `before_*` hooks run in list order; `after_*` and
  `on_model_request_error/4` in reverse, so the first capability wraps the
  others.
- **Settings and instructions.** Capability settings have the lowest
  precedence: then the agent's, the run's and a hook's. `instructions/2` runs
  once per run attempt and enters the request projection after the agent's
  instructions; it never enters the history or `new_messages`, so each run
  sees fresh text. For computed text without a capability, put
  `fn ctx -> ... end` in the agent's `:instructions`: it runs the same way,
  before capability instructions, and fails the run with
  `{:capability_failed, ExAgent, :instructions, reason}`.
- **Request and tool hook errors.** `{:error, reason}`, an exception, an invalid return or a change
  to a read-only field fails the run with
  `{:capability_failed, module, hook, reason}`. A failure before the model
  sends nothing; one before a tool leaves the call `:not_executed`; one after
  a tool keeps the confirmed effect.

Instructions computed per run need no capability. Mix strings and functions of
the `ExAgent.RunContext`; each function returns a string, a list of strings or
`nil` and runs once per attempt, in list order:

```elixir
ExAgent.new(model: model, instructions: ["Be brief.", fn ctx -> "User: #{ctx.deps.user}" end])
```

The text is recorded in a persisted request, never in the history. Durable
Composition and Flow steps reject instruction functions.

## Stop a run with a guardrail

Register decision functions in the agent's capability list. This example
rejects a payment above the host's limit before asking for approval.

```elixir
alias ExAgent.{Guardrail, Tool}

pay = Tool.new(
  name: "pay",
  takes_ctx: false,
  parameters_json_schema: %{
    "type" => "object",
    "properties" => %{"amount" => %{"type" => "integer"}},
    "required" => ["amount"]
  },
  call: fn _ -> {:ok, "paid"} end
)

limit = Guardrail.tool_input("payment_limit", fn
  %{tool_name: "pay", args: %{"amount" => n}} when n > 100 -> {:tripwire, "above_limit"}
  _ -> :ok
end)

call = %ExAgent.Message.Part.ToolCall{tool_name: "pay", tool_call_id: "p1", args: %{"amount" => 120}}
model = %ExAgent.Models.Test{script: [{:tool_calls, [call]}]}
agent = ExAgent.new(model: model, tools: [pay], capabilities: [limit])

{:error, %ExAgent.RunError{reason: {:guardrail_tripped, "payment_limit", :tool_input, "above_limit"}}} =
  ExAgent.run(agent, "Pay the invoice")
```

| Constructor | Value passed to the check | When it runs |
|---|---|---|
| `Guardrail.input/2` | New user's normalized text or multipart content | Once per logical run, before the first model request. An input trip spends zero model requests. |
| `Guardrail.stream/3` | A window with `text` and `commentary` strings | During each model request, before publishing either channel. Buffered and terminal-only text uses the same byte limit. |
| `Guardrail.output/2` | Final text, struct or output-function value | After schema checks, output validators and the output function have accepted the candidate. A trip fails delivery without a retry. |
| `Guardrail.tool_input/2` | Function `ToolCall` with decoded arguments | After preparation and schema checks. Live runs check before approval and again after an edit. Root C7 runs check the approved arguments, including any edit, before the dispatch intent. |
| `Guardrail.tool_output/2` | Confirmed `ToolReturn` | After the tool and its after-hooks, before another model request. The effect stays confirmed. |

Each stage runs in declaration order, including rules returned by a capability's
`guardrails/1` callback. The first decision other than `:ok` stops that chain.
A check can allow or trip. An explicit `{:error, reason}`, exception, throw,
exit or invalid result fails with `{:capability_failed, ExAgent.Guardrail,
stage, reason}`. Returning replacement content or approval is invalid.
Use a static name and `nil` or a diagnostic code for tripwire info. Names and
codes accept 1–64 ASCII letters, digits, dots, underscores and hyphens.

For a tool with `result_schema`, a `tool_output` check sees the checked
business result before `Tool.OutputLimit` can project a preview. For a
schema-free tool using offload, it sees the preview and reference. Each
`read_result` or `grep_result` page passes the same check as its own tool return.

Tool input checks receive JSON string keys recursively, including arguments
edited by an approver or a preparation hook. Host tool callbacks keep their
original key representation. When a tool asks for a retry and its after-hook
fails, the hook failure ends the run.

On a live `ExAgent.Server` with guardrails, only successful turns advance
conversation history. A failed or cancelled turn leaves the previously accepted
messages available to queued turns and in the next snapshot. The caller can
inspect the failed turn's messages and confirmed effects in `RunError.partial`.
The server still accounts for its usage. Passing `:message_history` supplies
host-selected context, so pass accepted messages there.

A stream emits `{:guardrail_tripped, %{step: step, name: name, stage: stage}}`
and ends with `{:error, %ExAgent.RunError{}}`. The corresponding Event v2
payload and `[:exagent, :guardrail, :tripped]` telemetry omit input, output and
the diagnostic code. Tool-output checks withhold the return in progress
snapshots until a verdict. A veto or unconfirmed verdict leaves the receipt
with `content_withheld: true` in the partial and finish event. The receipt
keeps the call's status and any usage it reported. Publish the accepted
terminal result when final output requires screening before display.
Already-dispatched parallel calls
can complete. A dispatch still waiting for the batch owner's grant when the
trip closes admission receives a `:not_executed` return. A trip suppresses
subsequent model requests.

Root agent continuations support all five stages. The input check runs before
the record opens, once per logical run. The binding uses the configured
`:policy` reference, the ordered stages and names, and each stream rule's limits.
The host versions the policy when its code or settings change.
Tool output refusals retain the effect receipt and deliver only a fixed notice.
A rejected final value has no accepted chat row.
[C7 policy binding](durability-and-approvals.md#bind-guardrails-to-a-continuation)

Persisted handoffs certify the destination's input decision and continue
applying the earlier stream, tool and output checks. Frame3 delegated agents refuse
guardrails with boundary `:agent_continuation_delegate`. Tool guardrails
with durable delegation or custom rehydration use the boundaries
`:agent_continuation_delegation` and `:agent_continuation_rehydrate_tools`.
Composition and Flow certify both tool stages through the call journal.
Their input, stream and final output policies return the same tuple with boundary
`:composition`.

### Review stream windows before publication

```elixir
alias ExAgent.Guardrail

review = Guardrail.stream("preview", fn %{text: text, commentary: commentary} ->
  if String.contains?(text, "[internal]") or String.contains?(commentary, "[internal]") do
    {:tripwire, "internal_marker"}
  else
    :ok
  end
end, max_bytes: 1024, max_ms: 50)

agent = ExAgent.new(model: %ExAgent.Models.Test{label: "Ready"}, capabilities: [review])
{:result, %{output: "Ready"}} =
  agent |> ExAgent.run_stream("Continue") |> Enum.at(-1)
```

The window holds both UTF-8 channels in their original phases. Limits default
to 1024 bytes combined and 50 milliseconds from the first retained text.
Set `:max_bytes` within 4–65,536 or `:max_ms` within 1–1000.
The smallest configured limits apply to all stream checks in declaration
order. The runtime also reviews the final short window. It splits oversized
deltas at codepoint boundaries and checks different terminal text before
publishing it. Buffered requests apply byte windows to the response in
memory. Reasoning and tool arguments use their own channels and controls.

Keep callbacks prompt and side-effect free. Time covers accumulation before
review. Check execution, scheduling and consumer demand affect delivery
time. Windows are disjoint, so a match rule sees only text within its
window. Use `Guardrail.output/2` for policy on the whole delivered value.

In the offline 1,000-chat probe with 32 concurrent turns, the default
1,024 B window delivered deltas 9.7–9.9 ms after model emission at p95
in the original wave 27 sample. A 32 B window delivered deltas in
0.31–0.34 ms at p95 in the same sample. After reducing guard allocations,
the ranges were 9.5–9.7 ms and 0.28–0.29 ms. The provider cadence and
window size determine how long the draft accumulates.
[Full timing and memory sample](observability.md#reviewed-stream-load)

A tripwire stops the model stream and discards the current window.
Previously released text remains provisional. Error and progress responses
can retain that reviewed prefix. A missing provider terminal leaves cost
unknown and preserves any observed usage as partial. Stream check failures
use the fixed `:guardrail_check_failed` diagnostic.

### Check a value with a classifier

Use `Classifier.guardrail/4` with a classifier whose labels express your
policy. The `:input` option projects the value sent to that classifier.
The `:tool_input` and `:tool_output` stages require a projector. It receives
the tool call or return respectively. Return text or JSON data selected
for the classifier. Keep the projection limited to content it can receive.

```elixir
guard = ExAgent.Classifier.guardrail(classifier, :input, "intake", allow: ["support"])
agent = ExAgent.new(model: "test", capabilities: [guard])
```

The first label outside `:allow` trips the guard with a content-free
diagnostic. A backend error fails the run with `:capability_failed`.
Live run and stream classifiers use the run's request budget, provider
quota and deadline. Final output requires the normal guardrail delivery
checks. For C7, use a classifier tool to record the external call or
classify before admitting the run with an application-controlled decision.
[Decision models and usage](models-and-limits.md#classify-with-a-decision-model)

A live `:stream` classifier guard receives the same reviewed windows as
`Guardrail.stream/3`. Provide an `:input` projector and choose `:max_bytes`
and `:max_ms` with the same defaults and ranges. Every nonempty window can
consume a classifier request. The main streaming request can still be in
flight. An admission or classifier failure withholds the window.

```elixir
guard =
  ExAgent.Classifier.guardrail(classifier, :stream, "preview",
    allow: ["support"],
    input: fn %{text: text, commentary: commentary} -> text <> commentary end
  )
```

Use the generated chat's admission hook for C7.
[Phoenix chat integration](recipes/framework-integrations.md#generate-a-phoenix-chat)

## Keep tool results and loops in check

A tool result stays in the conversation and is sent again on every later step.
`ExAgent.Tool.OutputLimit` can keep the full UTF-8 text (or JSON encoding) in a
run-scoped store and send a preview with the reference and original byte count.
For example, this agent offers the two reader tools along with its application tools.

```elixir
alias ExAgent.Tool.{OutputLimit, ResultStore}

{:ok, cache} = ResultStore.ETS.start_link(max_bytes: 8_388_608, max_entries: 256, ttl_ms: 300_000)
limit = OutputLimit.new(max_bytes: 16_000, offload: {ResultStore.ETS, cache})
agent = ExAgent.new(model: %ExAgent.Models.Test{}, capabilities: [limit])
["read_result", "grep_result"] = Enum.map(agent.tools, & &1.name)
```

Supervise one named cache to share its total byte and entry budgets across runs.
Every lookup uses the executing run ID. Sibling runs, children and subsequent
turns started as new runs cannot retrieve another run's data. A resumed run
can use its reference while the entry is live. Expiry, FIFO eviction and ETS
owner restart all produce the same recoverable `:tool_error` as a foreign ref.
The model can request the source again when appropriate. If a write fails or
exceeds the store's budget, the preview says the full result is unavailable.

* `read_result(ref, offset, limit)` returns `text` and `next_offset` (null at
  EOF). Offsets count bytes starting at zero. Each page ends on a UTF-8
  boundary and contains at most 4096 bytes. Use the returned cursor to continue.
* `grep_result(ref, pattern, offset, limit, mode)` searches a literal UTF-8 string
  of 1–256 bytes. Each call examines at most 65,536 starting byte positions
  and returns up to 64 non-overlapping match offsets. Continue with
  `next_offset` even when the current page has no matches. Optional `mode: "regex"`
  supports up to 16 nonempty literal alternatives, for example `WARN|ERROR`.
  It chooses the longest match at the first matching offset. Other regex
  operators return a correctable tool error.

Both tools use ordinary model-tool permissions and enforce their own page limits.
For ordinary callables the reservation applies to the original result first.
Offload then produces the raw return used by progress, after-hooks and
continuation evidence. If the preview grows beyond the slot during conversion
to text or durable JSON, the runtime keeps just the reference header. If even
the header exceeds the slot, the ordinary retention failure applies.
Independently journaled delegated outputs and
host-supplied deferrals keep their source records. Filter sensitive data
inside the producing callable before storage. A host may implement
`ExAgent.Tool.ResultStore` to choose a different storage lifetime.

### Keep references readable after an application restart

Add `:ecto_sql` and `:postgrex` to the host and apply the unified ExAgent
migration on its Repo. It creates `exagent_tool_results` with a unique
scope/run/reference key and an expiry index.
[Migration](migration.md#upgrade-postgresql-and-roll-out-a-store-format-level)

Build the handle from a trusted tenant or application ID and reconstruct it with the same
scope when resuming on another process or node.

```elixir
alias ExAgent.Tool.{OutputLimit, ResultStore.Postgres}

handle = Postgres.new(MyApp.Repo, scope: "tenant-42", max_bytes: 8_388_608,
  max_entries: 256, ttl_ms: 300_000)
limit = OutputLimit.new(max_bytes: 16_000, offload: {Postgres, handle})
ExAgent.new(model: %ExAgent.Models.Test{}, capabilities: [limit])
```

Writers for the same scope share the byte and entry budgets across runs. Give
them identical limits. Admission uses a transaction at READ COMMITTED and
evicts the oldest writes first. Expiry uses the database clock. Once expired
or evicted, the reader returns the same recoverable “Result expired” error as
ETS. A database error reports “Result store unavailable”. Neither read calls the
producing tool again.

A duplicate reference returns `{:error, :unavailable}` and preserves the
original value. A host transaction that handles this rejection can commit
its other writes. If quota trimming fails after insertion, the adapter
rolls back the write.

Schedule `Postgres.cleanup_expired(MyApp.Repo, 100)` periodically. Each call
removes up to the requested number of expired rows across scopes, including
scopes that have stopped writing. TTL also covers writes left behind before a
continuation checkpoint. When the host knows a run is abandoned and its writers
have stopped, `Postgres.delete_run(handle, run_id, 100)` can reclaim it early.
Both return `{:ok, deleted_count}` or `{:error, :unavailable}` and accept batch
sizes from 1 to 1000. Cleanup skips locked rows, which a later sweep can reclaim.
Size the sweep frequency and batch for the host's write rate.

### Host-managed truncation

`ExAgent.Tool.OutputLimit` shortens large successful results to their beginning
and end, with a notice of how much was omitted. To let the model recover the
rest, register a host tool such as `read_output` in `tools` and return a fresh,
short storage ID from `:on_truncate`. Apply the host's retention policy to the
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

For schema-free tools, after-hooks run in reverse list order. Place
`OutputLimit` before capabilities whose hooks need the full result.
Schema-bound successes run `OutputLimit` after the other hooks and validation.
Both capabilities select tools by exact name with a list, `{:except, names}` or
`:all`. Later requests, the history and events see the preview. A continuation
can still hold the full raw result.

Before dispatching a tool, ExAgent reserves history space for its return,
roughly 4.5 KiB for a short tool name and call ID. A pre-dispatch `:tool_return`
retention error reports the bytes required and the effective limit; a `:history`
error means the history cannot hold the whole batch. If a return exceeds its
reservation, the run fails after the tool executed and before `:on_truncate`
sees it, so check the effect before repeating the call. For unpredictable sizes,
save the content inside the tool and return a short reference.
`:max_payload_bytes` also bounds the prepared function call before its
arguments are decoded, including changes from `before_tool_call`.

`ExAgent.Tool.RepeatGuard` adds a short note to the next model request when the
latest response repeats an identical call (same tool and equal arguments) for
the `warn_at`-th time since the latest user message. The note never blocks a
call and never enters the history or events, so provider cache prefixes stay
stable. List it after compaction and exclude tools that are expected to repeat,
such as polling. The module docs of `ExAgent.Tool.OutputLimit` and
`ExAgent.Tool.RepeatGuard` describe every option, the matching rules and the
argument encoding custom model adapters should use.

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
resumes them. `Search.new/1` accepts `:deferred`, `:max_results` and `:name`.
With [summary compaction](models-and-limits.md#compact-long-conversations), set
`capabilities: [search, compaction]` so the token estimate counts only the
tools Search offers.

The model sees `lookup_order` and `search_tools`. A query of exact names
separated by commas or whitespace, such as `{"query": "read_text_file,write_file"}`,
loads those tools; otherwise Search ranks tools by keywords in their names,
descriptions and top-level argument names. A miss suggests up to 200 names.
Tools found are offered from the next request on, in an order read from the
conversation history, so a restored conversation offers the same tools and
provider prompt caches stay valid. Hiding a tool does not restrict it: deferred
tools keep their permissions and approvals. Do not gate the same tools with skills.

If `OutputLimit` shortens a search result to text, Search reruns the recorded
query against the current catalogue. To keep the structured result, exclude the
search tool from the limit:

```elixir
limit = ExAgent.Tool.OutputLimit.new(max_bytes: 256, tools: {:except, [search.tool.name]})
ExAgent.new(model: model, tools: [lookup_order], capabilities: [limit, search])
```

Search results include the matched tools' descriptions, so choose a small
`:max_results` for verbose catalogues. `ExAgent.Tool.Search` documents the
ranking, result hooks, rewritten queries and trimmed histories.

### Keep tool declarations fixed with bridge mode

Use candidate `mode: :bridge` when discovering tools would change a cached
prompt prefix or retire prefix-bound reasoning, such as Claude adaptive
thinking on a large MCP catalogue.

    search = ExAgent.Tool.Search.new(deferred: mcp_tools, mode: :bridge)
    ExAgent.new(model: model, capabilities: [search])

The model uses `search_tools` with a query, `describe_tool` with a matching
name, then `call_tool` with `{"name": "read_text_file", "arguments": {"path": "notes.txt"}}`.
The description gives the tool's name, description and `parameters` schema.
Search keeps these declarations fixed while results arrive. The selected tool's
own schema, permissions and `args:` rules apply to the nested `arguments`.
To filter deferred tools per request in either mode, place the capability
after Search and remove those definitions from `req.tools`.
Approvals, deferred results and Chat use the selected tool's name. Reserve
`describe_tool` and `call_tool` in the agent inventory and allow search and
describe in policies that deny by default. Start with bridge mode on the
first request when the conversation needs a stable prefix.

## Check the final answer

Use `output: :text` or omit the option for plain text with the default
`output_mode: :tool`.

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

Use `{:pure, validator}` for a deterministic, side-effect-free validator that
takes only the validated output. It can return `:ok`, `{:ok, replaced}`,
`{:retry, message}` to ask for a correction or `{:error, reason}` to veto
the output. The following check uses a schema with a required integer `"value"`.

```elixir
non_negative = fn %{"value" => value} ->
  if value >= 0, do: :ok, else: {:error, :negative_value}
end

ExAgent.new(model: model, output: schema, output_validators: [{:pure, non_negative}])
```

Use this declaration on every validator of a direct durable Flow branch to
certify a returned veto on the output-tool path. Update the branch's
`:output_ref` when the chain's behavior changes. Raising, returning an invalid
value, or using a context-aware validator anywhere in the chain leaves a
failure outside this certificate. See [Flow's failure policies](coordination.md#add-durable-orchestration).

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

Pass run options such as `:permissions` to `ExAgent.run/3`, not to the Judge
constructors.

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

### Verify a document citation

Use nested JSON Schema fields for document identity, page and half-open
UTF-8 byte offsets. The validator reads the trusted text from `ctx.deps`.

```elixir
object = fn properties ->
  %{type: "object", properties: properties, required: Map.keys(properties),
    additionalProperties: false}
end

schema = object.(%{
  "claim" => %{type: "string", minLength: 1},
  "citation" => object.(%{
    "document_id" => %{type: "string", minLength: 1},
    "page" => %{type: "integer", minimum: 1},
    "start_byte" => %{type: "integer", minimum: 0},
    "end_byte" => %{type: "integer", minimum: 1},
    "quote" => %{type: "string", minLength: 1}
  })
})

verify = fn %{"citation" => citation}, ctx ->
  %{"document_id" => id, "page" => page, "start_byte" => first,
    "end_byte" => last, "quote" => quote} = citation

  with {:ok, text} <- Map.fetch(ctx.deps.pages, {id, page}),
       true <- first < last and last <= byte_size(text),
       ^quote <- binary_part(text, first, last - first) do
    :ok
  else
    _ -> {:retry, "Use a verbatim source quote and half-open UTF-8 byte offsets."}
  end
end

prefix = "Página 2. "
quote = "The permit expires in June."
first = byte_size(prefix)
page = prefix <> quote
cited = %{"claim" => quote, "citation" => %{
  "document_id" => "permit", "page" => 2, "start_byte" => first,
  "end_byte" => byte_size(page), "quote" => quote
}}

wrong = put_in(cited["citation"]["start_byte"], first - 1)
model = %ExAgent.Models.Test{script: [Jason.encode!(wrong), Jason.encode!(cited)]}
agent = ExAgent.new(model: model, output: schema, output_mode: :prompted,
  output_validators: [verify])

{:ok, result} = ExAgent.run(agent, "Cite permit page 2 with byte offsets. " <> page,
  deps: %{pages: %{{"permit", 2} => page}})
result
```

This verifies the cited excerpt's identity and bytes. Add a domain check
if the claim must follow from the excerpt. An application citation lives in
`result.output`. [Provider citations](models-and-limits.md#read-citations-from-a-response)
come from the adapter and can be absent.

## Return a JSON object without Ecto

Pass an object JSON Schema map directly to `:output`. JSV checks the schema at
construction and validates each answer before output validators run. Map keys
in the result are strings at every depth. Numbers and booleans retain their
JSON types. A missing optional property stays absent.

```elixir
schema = %{
  type: "object",
  properties: %{metres: %{type: "integer", minimum: 0}},
  required: ["metres"],
  additionalProperties: false
}

model = %ExAgent.Models.Test{script: [~s({"metres":12})]}
agent = ExAgent.new(model: model, output: schema, output_mode: :prompted)
{:ok, %ExAgent.Result{output: %{"metres" => 12}}} = ExAgent.run(agent, "Distance?")
```

The root must declare `type: "object"` and the result must be an object, including
when a draft 7 root reference resolves to another type. Each output branch can
contain up to 65,536 compact JSON bytes, including escapes. This limit also applies
to workflow steps and loaded delegates. Atom and string keys are accepted in the definition. Keys
that collide when normalized raise `ArgumentError`. Local validation supports
draft 2020-12 (default) and draft 7, including local references. External
schema fetching and executable casts are disabled. ReqLLM tool and native
requests use the adapter's reference-free subset. Use prompted mode when the
schema depends on local references. Failed validations return JSON-pointer
diagnostics to the model and spend the agent's output retry budget.

Draft 2020-12 `minContains` and `maxContains` count array elements matching
`contains` in tools, previews and final answers. For textual JSON, ExAgent
checks decimal and exponent tokens before delivering a float. A token such as
`1.0000000000000001` fails validation even if the machine float would satisfy
`type: "integer"`. Use a JSON string when the application needs arbitrary
decimal precision. Integer tokens retain integer precision.

The default output tool is `final_result`. In a union the default map branch is
`final_result_json`. Use `ExAgent.Output.tool(schema, name: "distance")` to
give map branches distinct names. `ExAgent.Output.function("quote", schema, fun)`
passes the validated map to the function after host validators. Guardrails
and evaluators receive the final value. `MCP.Server.agent_tool/2` infers the MCP
`outputSchema` for a single map branch without validators or an output function.
Supply `:result_schema` explicitly for transformed or union results.

During streaming, `{:output_partial, %{output: draft}}` carries completed
members that validate against the schema with `required` disabled, including
in nested schemas. All other constraints still apply, so a prefix can produce
no preview. Event v2 treats the preview as content. The complete answer must
satisfy the original schema. Durable runs bind the schema, branch kind and
mode. Changing the schema or switching between map and Ecto results requires a
new definition for new runs. Resume in-flight runs with their original definition.
Frame 3 approvals can resume in all three modes. A durable composition, flow
or delegated leaf (Frame 10/11) requires an output tool to certify a map
result. Native map output and map unions permitting text fail before model IO
with `{:unsupported, :composition_json_output_without_tool}`. A direct prompted
map step returns `{:unsupported, :composition_request_projection}` before the
workflow opens or claims its record. For a dynamically loaded delegate, ExAgent
checks the mode as soon as the loader returns the child's definition.

## Return an Ecto struct

Add `{:ecto, "~> 3.14 and >= 3.14.3"}` to your application's dependencies
before compiling ExAgent. Pass the schema module as `:output`. The changeset
decides whether the model's final value is valid in tool, prompted and native modes.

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
can trigger corrective requests within the same run budget. The default
`output_retries: 1` allows one correction after the first invalid output.
Use `output_retries: 0` to fail on the first invalid output. When the
correction budget runs out, the run error names the schema, the number of
output attempts and up to five validation paths. Deliver the value
from the **successful final result**, not a provisional delta.

`Server.chat/3` returns the accepted struct. A `:run_finished` event carries
its JSON projection in `payload.output`. The terminal and visible history use
declared Jason encoders on the value and its embeds, with the Ecto embedded
dump as the fallback. Both use the run's `max_payload_bytes` for encoded JSON.
The successful result records the effective completion path in `output_mode`.
[Event content and export](runtime-and-events.md#event-envelope-content-and-replay)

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

Event v2 delivers the selected tool name as `payload.output_name` on
`:run_finished`. Use this optional field to select the output renderer.
[Terminal events](runtime-and-events.md#event-envelope-content-and-replay)

## Turn the output into a value

`ExAgent.Output.function(name, schema, fun)` keeps the schema the model fills
and makes the run's output what `fun.(struct, ctx)` returns:

```elixir
price = fn %MyApp.Order{} = order, ctx ->
  case MyApp.Prices.quote(order, ctx.deps.catalog) do
    {:ok, total} -> {:ok, %{"sku" => order.sku, "total_cents" => total}}
    {:error, :unknown_sku} -> {:retry, "That SKU does not exist; pick one from the catalog."}
  end
end

agent = ExAgent.new(model: model, output: ExAgent.Output.function("quote", MyApp.Order, price))
{:ok, %ExAgent.Result{output: %{"total_cents" => _}, output_name: "quote"}} = ExAgent.run(agent, prompt)
```

The model sees a `quote` tool with the `MyApp.Order` schema. The run calls the
function once, after the schema and the `:output_validators` accepted the
struct, so a validator that replaces the output hands the replacement to the
function. `{:retry, message}` (or `raise ExAgent.ModelRetry`) asks the model
again and spends `:output_retries`. `{:error, reason}`, an exception or another
return fails the run with `{:output_function_failed, "quote", reason}`.

A function may also be one branch of a union, such as
`[MyApp.Invoice, ExAgent.Output.function("quote", MyApp.Order, price), :text]`,
and its name is free also for a single output. The function must be pure or
idempotent: a crash before the run persists its result calls it again, so put
effects in tools with approval. With a continuation, or inside a durable
composition or delegation, the value must be exact JSON (string keys, no
structs or other atoms), or the run fails with `{:output_not_persistable,
"quote"}`. The continuation records which branches are functions; resuming
with a plain output in place of a function, or the reverse, fails with
`:continuation_output_changed`. Native and prompted modes take a single
schema map or Ecto module.

## Choose native output deliberately

Native JSON Schema uses `output_mode: :native` on the agent with an OpenAI Chat
or Responses model, or with an Anthropic model whose catalogue declares
`json.schema`; on any other profile `ExAgent.new/1` raises. It does not create
an output tool. OpenAI receives a separate, non-strict schema
(`response_format` on Chat, `text.format` on Responses). Anthropic receives
`output_config.format` and constrains its decoding to a reduced copy of the
schema: every object with properties is closed and the constraints it cannot
express (numeric bounds, lengths, `pattern`, `maxItems`, `minItems` above 1)
are left out of that copy. A schema with dynamic map keys or a free-form
`:map` field has no such form, so `ExAgent.new/1` raises; use `:tool` there.
Gemini has no native mode: use `:tool` or `:prompted`.

JSV checks the full schema locally. An Ecto module also applies its changeset.
Native mode requires a single structured output. Construction rejects profiles
without native support and keywords outside the adapter's qualified schema
subset, including `$ref`, `$defs`, schema identifiers and dialect declarations.
For Anthropic, enumerate object properties and array item schemas. ExAgent
accepts scalar `enum` and `const`, and conservatively rejects multi-branch
`allOf`. A projected schema can have up to 24 optional properties and 16
union nodes. The service also applies its own grammar compilation limits.
[Anthropic structured output limits](https://platform.claude.com/docs/en/build-with-claude/structured-outputs#schema-complexity-limits)

When a JSON object violates the schema, retry feedback includes the same
validation errors as tool arguments, with paths into the original JSON.
Validator messages can include rejected values. Malformed JSON and a non-object
root receive a generic request for a JSON object.
Repeated keys in the response text, including escaped equivalents and keys in
nested objects, receive a `uniqueKeys` validation error.

Corrective retries spend the same request budget as tool mode. Stock Chat may
discard a wire refusal beside otherwise valid JSON; ExAgent validates the
exposed response, not the original wire representation. Verify native output
against the deployed model before relying on it.

## Ask for JSON in text with `:prompted`

`output_mode: :prompted` needs neither tools nor native support, so it also
works on Gemini, OpenRouter and the `:text_v1` profile:

```elixir
agent =
  ExAgent.new(
    model: "google:gemini-3.5-flash-lite",
    output: MyApp.Invoice,
    output_mode: :prompted
  )

{:ok, %ExAgent.Result{output: %MyApp.Invoice{}}} = ExAgent.run(agent, ticket)
```

Each request carries a System instruction with the output schema in
canonical JSON, after the agent's instruction functions and capability
instructions. The instruction enters only the request: `Result.messages`
and later conversations never contain it. The model receives a text request
(`output_mode: :text` in its `ModelRequestParameters`). Its whole answer, or
one Markdown fence around it, must be the JSON object. Text around the object
is not repaired and receives a correction, like a schema or changeset error.
Corrections share `:output_retries`, and `:output_validators` run as in the
other modes.

Nothing constrains the model's decoding, so prefer `:native` or `:tool` where
the model supports them. A continuation records the mode, so resuming with
another mode fails with `:continuation_output_changed`. A durable composition
step refuses the request-only instruction with
`{:unsupported, :composition_request_projection}`.

API: `ExAgent.Tools`, `ExAgent.Tool`, `ExAgent.Output`,
`ExAgent.OutputSchema`,
`ExAgent.ModelRetry`.
