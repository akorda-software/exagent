# Long-term memory

A run only knows its conversation history. `ExAgent.Memory` gives an agent a
small set of text files that survives across runs and sessions (and restarts and
nodes, with the Postgres backend): the agent reads it when it starts and records
preferences, decisions and progress for the next session.

## Give an agent memory

Memory belongs to a **scope** that your application chooses, usually one per
user, team or project. Never derive the scope from model input.

```elixir
tool = ExAgent.Memory.tool(:ets, scope: fn ctx -> "user:" <> ctx.deps.user_id end)

agent = ExAgent.new(model: model, tools: [tool])
ExAgent.run(agent, "I'm vegetarian. Suggest a dinner.", deps: %{user_id: "42"})
```

Keep the scope function free of side effects. If it raises, throws or exits,
the run stops before loading the scope. The tool result is `:failed` and the
`RunError` reason identifies the exception module, `:throw` or `:exit`. This lets the
host distinguish a failed scope lookup from a write that needs reconciliation.

The tool keeps files under `/memories` and uses the commands of Anthropic's
memory tool: `view`, `create`, `str_replace`, `insert`, `delete` and `rename`.
It is an ordinary function tool, so it works with any provider. Its description
tells the agent to view its memory first, record durable facts, keep the files
concise and treat them as notes rather than instructions.

A command the agent gets wrong, such as a missing file or an ambiguous
`str_replace`, returns `{:tool_error, "Error: ..."}`, so the agent sees an error
it can correct without spending the tool's retries. A backend load failure lets the agent continue without memory and
telemetry reports it. Edits from one model
response run one at a time, in order. If `str_replace` finds multiple
non-overlapping occurrences, it reports their count and first ten locations.
Overlapping matches are also ambiguous. For example, `---` can start in two
places in `----`. The tool keeps the file intact and asks for a longer excerpt.

You can also install the tool through `Memory.capability/2`. With the default
`preload: false`, the first request carries the tool definition. A successful
`view` puts the note in a tool return in the conversation history. Each view
spends a tool call, and the model needs another request to use the result.

Script a memory read with `Models.Test` and check the tool return.

```elixir
alias ExAgent.{Memory, Models.Test}
alias ExAgent.Message.Part.{ToolCall, ToolReturn}

scope = "delivery-test-#{System.unique_integer([:positive])}"
{:ok, _} =
  Memory.update(:ets, scope, fn _files ->
    {:ok, %{"/memories/delivery.md" => "Delivery moved to Friday."}}
  end)

memory = Memory.tool(:ets, scope: scope, read_only: true)
read = %ToolCall{
  tool_name: "memory",
  tool_call_id: "delivery-note",
  args: %{"command" => "view", "path" => "/memories/delivery.md"}
}

model = %Test{script: [{:tool_calls, [read]}, "I'll check on Friday."]}
agent = ExAgent.new(model: model, tools: [memory])
{:ok, %{status: :succeeded, new_messages: messages}} = ExAgent.run(agent, "Read the delivery note.")

[note] = for message <- messages,
  %ToolReturn{tool_name: "memory", status: :succeeded, content: content} <- message.parts,
  do: content

true = note =~ "Delivery moved to Friday."
:ok = Memory.clear(:ets, scope)
```

## Start with the memory already loaded

Use `preload: true` to include stored notes as background data on the active
user turn. The block identifies `exagent.memory` as its source. The capability
takes every option of `Memory.tool/2`. Register the tool once.

```elixir
memory = ExAgent.Memory.capability(:ets,
  scope: fn ctx -> "user:" <> ctx.deps.user_id end,
  preload: [max_bytes: 8_000]
)

agent = ExAgent.new(model: model, instructions: base_instructions, capabilities: [memory])
```

One read supplies the projection for each attempt, including each
`ExAgent.Server` turn. Resuming a persisted approval starts a new attempt and
reads the latest notes. A note edited during the pause can therefore differ
from what the reviewer saw. Edits during an attempt reach the model through
tool results. A handoff starts a projection with the destination's own scope.
The block stays outside canonical history. A C7 model intent records its
exact request, and a fixture with request capture enabled can contain the block.

The full block fits in `:max_bytes` (default `8_000`). The limit covers
framing, escaped text, path listings and notices. Whole files are included
until the first that exceeds the remaining space. The remaining files can be
read with the tool. `:priority_paths` lists exact files to visit first. If the
framing or a notice cannot fit, the projection omits that block.

A failed scope function stops the run before dispatch with
`{:capability_failed, ExAgent.Memory.Capability, :preload, {:throw, {:memory_scope_failed, kind}}}`.
If the backend cannot load the scope, the run continues with a notice when
it fits. Telemetry reports `command: :preload, status: :unavailable`.
Use tool-only memory in durable Composition and Flow. Both preload modes
return `{:unsupported, :composition_request_projection}` there.

### Load operator guidance

Use `preload: [mode: :system]` with `read_only: true` for an operator-managed
scope. Keep it separate from scopes populated by agents, imports or end users.
The block is identified as operator guidance and appears alongside the host's
system instructions. A scope resolution failure uses the `:instructions` hook
in the error.

```elixir
guidance = ExAgent.Memory.capability(:ets,
  scope: "operator:policy",
  read_only: true,
  preload: [mode: :system]
)

agent = ExAgent.new(model: model, instructions: base_instructions, capabilities: [guidance])
```

### Render a fixed block

`Memory.preload/3` renders text for placement by the host. This example
fixes operator guidance when building the agent.

```elixir
{:ok, guidance} = ExAgent.Memory.preload(:ets, "operator:policy", max_bytes: 8_000)
agent = ExAgent.new(model: model, instructions: base_instructions <> "\n\n" <> guidance)
```

To keep a reviewed operator note fixed across a durable approval, put its
text in the versioned agent definition.

```elixir
defmodule MyApp.Review.V1 do
  def definition, do: %{"id" => "contract-review", "version" => "1"}

  def agent(model) do
    ExAgent.new(model: model, instructions: "Flag clauses above the reviewed 2× cap.")
  end
end
```

Set `:definition` in the continuation configuration to
`MyApp.Review.V1.definition()`. Use the same definition and agent when
resuming its approvals. Publish a new version to change the note for new
runs and keep the old definition available for outstanding approvals.

By default, preload visits files in path order. If a short note should reach
the agent even when an archive comes first alphabetically, name it in
`:priority_paths`.

```elixir
{:ok, notes} =
  ExAgent.Memory.preload(:ets, "user:42",
    max_bytes: 512,
    priority_paths: ["/memories/preferences.md"]
  )
```

Preload visits those exact files in the supplied order, then the remaining
files in path order. A missing file or a directory in the list is skipped.
Paths follow the memory tool's normalization rules. Duplicate paths after
normalization raise `ArgumentError`.

The entire returned block fits in `:max_bytes`, including instructions,
separators and escapes. At the first file that exceeds the remaining budget,
preload switches to listing paths, including when that file has priority.
It returns `{:ok, ""}` if the framing or the empty-memory notice cannot fit.
Unknown or duplicate options raise `ArgumentError` before loading memory.
Use operator-controlled scopes when placing the text in system instructions.

## Store memory durably

`:ets` (the default `ExAgent.Memory.ETS` table) lives in the node's memory.
If its owner restarts and a scope is recreated, an update based on the old
record retries against the new files. A `Memory.update/3` callback may
therefore run more than once. Keep external effects outside the callback. For
memory that survives restarts and is shared between nodes, use PostgreSQL through
your application's repo. Create the schema in a versioned Ecto migration with
migration locking enabled, or in a single release task before starting the
replicas. Concurrent first calls can return `unique_violation`. Once creation
has committed, repeating the call is safe.

```elixir
:ok = ExAgent.Memory.Postgres.migrate(MyApp.Repo)
```

Then build the tool in your application.

```elixir
tool = ExAgent.Memory.tool({ExAgent.Memory.Postgres, MyApp.Repo}, scope: "team:7")
```

Reads and writes suppress Ecto query events and query logs, which can carry
scope identifiers, note parameters and returned files. For command counts,
subscribe to `[:exagent, :memory, :command]`. Its measurements contain
`count: 1`, and its metadata contains only the command name and status.

Each edit is atomic. If another writer changes the scope before the edit is
stored, the command retries against the latest files. Two agents can still
`view` the same file and each use `create` to write a revised copy. Both writes
can succeed, and the last copy replaces the entire file. For a targeted edit,
use `str_replace` with a unique excerpt. If the excerpt has changed, read the
file again before choosing the replacement.

When agents share a scope and should claim new file names only once, build
the tool with `Memory.tool(memory, scope: scope, overwrite_on_create: false)`.
If another writer creates the same path first, `create` reports that the
file exists and preserves its contents, even after a concurrent-write retry.
An empty file also counts as existing. Agents can still edit files with
`str_replace` or `insert`, and delete or rename them. Enabling this option
changes the writable tool's definition. Keep the same setting when resuming
a persisted continuation that expects that definition.

An unconfirmed write stops the run with a `:memory_write_unconfirmed` reason
inside `:tool_execution_failed`. The tool return is `:unknown` and a persisted
continuation waits for reconciliation. An immediate `Memory.files/2` read can
show the previous content while the write is pending. Even after it settles,
overwriting a file with identical text returns the same map on reads before
and after the write. When the contents leave the outcome ambiguous, use
evidence tied to that edit, such as an application receipt committed with
the write, before reporting success through `ExAgent.Continuation.reconcile/5`.
[Reconcile an effect](durability-and-approvals.md#reconcile-an-effect)

To use another store, implement the two callbacks of
`ExAgent.Memory` (`load/2` and `store/4`, plus an optional `validate/1` that
checks the config when the tool is built). A stored scope gets a fresh positive
version on every successful write, including writes of identical files. Version
`0` represents an absent scope with an empty file map. If you manually seeded
PostgreSQL rows with version `0`, assign them fresh versions from the backend's
sequence before reading them through `Memory`. `Memory.update/3` reports an
invalid write reply as `{:error, :invalid_memory_backend_result}`.
When either backend callback throws, host functions return
`{:error, {:memory_backend_throw, term}}`. The tool gives the model the
usual unavailable message on a read and stops on an unconfirmed write.
Only a returned `{:error, :conflict}` triggers a retry.

When calling a memory backend directly, take the expected version from
that backend's `load/2`. PostgreSQL checks its config first, then rejects
an expected version larger than its `bigint` maximum as `:conflict` before
encoding files or contacting the Repo. Read the destination scope again
before deciding whether to retry.

## Save a reviewed edit

When a host form replaces the whole file tree, another writer can change
the scope between opening the form and submitting it. When opening the
form, compute a digest of the files shown to the reviewer. Keep the digest
with the scope in the host's trusted form state.

```elixir
digest = fn files ->
  entries = Enum.sort(files)
  :crypto.hash(:sha256, :erlang.term_to_binary(entries, minor_version: 1))
end

{:ok, files} = ExAgent.Memory.files(memory, scope)
reviewed_digest = digest.(files)
```

When the authorized reviewer submits the replacement tree as `edited_files`,
check the digest inside the update callback.

```elixir
ExAgent.Memory.update(memory, scope, fn current ->
  if digest.(current) == reviewed_digest do
    {:ok, edited_files}
  else
    {:error, :stale}
  end
end)
```

On `{:error, :stale}`, keep the draft and show the latest files for review.
If another writer wins the race after the digest check, `update/3` retries
the callback with the latest files, up to its conflict retry limit. Two
trees with identical paths and contents have the same digest, including
when a note was deleted and recreated with its original text.

## Keep memory safe and small

- Limits apply per scope: by default 32 KB per file and 128 KB in at most 100
  files. A write past a limit asks the agent to condense or delete content.
  Memory checks the size of an insertion or replacement before assembling
  the edited file. An existing file above quota can still be shortened or
  rewritten at the same byte size.
- Read large files in pages with `view_range`. For a 32-line file,
  `[26, 50]` returns lines 26–32. The first line of the range must exist.
  Once the scope has been loaded and validated, rendering a bounded page
  stops at its last requested line. Use `[26, -1]` to read to the end.
- `insert_line: 0` inserts at the top. To insert after a line shown by
  `view`, pass its line number. Insertion locates the position directly in
  the file bytes and preserves existing line endings. The updated file
  still has to fit the scope's write limits.
- `read_only: true` offers only `view`, for agents that must not write.
- Memory persists what the model wrote, possibly after reading untrusted tool
  output. Keep scopes narrow and inspect or reset them with `files/2`,
  `update/3` and `clear/2`.
- Memory edits happen outside the run: a failed run does not undo them.

## Give a run a plan and a workspace

Use `ExAgent.Plan.capability/1` when the model should maintain a checklist.
The host reads the latest accepted list from `result.plan`. This offline example
also gives the model a private scratch directory and read-only access to a
host-selected memory scope.

```elixir
alias ExAgent.{Plan, Workspace}
alias ExAgent.Message.Part.ToolCall

item = %{"id" => "verify", "content" => "Check the receipt", "status" => "pending"}
call = %ToolCall{tool_name: "write_todos", tool_call_id: "plan-1", args: %{"items" => [item]}}
model = %ExAgent.Models.Test{script: [{:tool_calls, [call]}, "Ready."]}

workspace = Workspace.capability(mounts: [
  {"/scratch", :scratch, :read_write},
  {"/notes", Workspace.memory(:ets, fn ctx -> ctx.deps.scope end), :read_only}
])
agent = ExAgent.new(model: model, capabilities: [Plan.capability(), workspace])
{:ok, result} = ExAgent.run(agent, "Make a plan.", deps: %{scope: "project:42"})
[^item] = result.plan
```

`write_todos` replaces the entire list. Keep IDs stable and unique. An empty
list clears it. The statuses are `pending`, `in_progress` and `completed`. The
default limits are 32 items and 8192 JSON-encoded bytes. Set `:max_items` and
`:max_bytes` to adjust them. A request gets one bounded reminder containing
the current plan as a separate final user message, after the tool returns.
The reminder keeps earlier requests and signed reasoning exchanges intact.
The canonical history retains the model's original tool call
and a short acknowledgement. Passing that history into a new run starts a new
checklist. Plan works with synchronous runs, streams, agent continuations and
durable Composition and Flow steps. Each workflow node has its own checklist.
On resume, ExAgent verifies each recorded model request against the history
prefix and the latest successful `write_todos` dispatch available at that step.
An approved edit supplies the reminder's items. A denied write keeps the
previous checklist, and an approved empty list projects `[]`.

For a paused checklist call, inspect `request.decisions`. When it includes
`:edit`, pass `{:approve, args: %{"items" => items}}` and the offered
`write_todos` tool to `ExAgent.Continuation.decide/4`. A workflow node with a
`:tool_input` guardrail or a `before_tool_call/3` hook offers plain approval
or denial of the arguments that passed preparation before the pause. Hooks that
change the request messages, including active `ClearToolResults` edits, still
return `{:unsupported, :composition_request_projection}`.

### Mounted text files

Workspace alone defaults to a writable `/scratch`. Use `ls` on `/` to discover
mounts. Paths start at one configured mount, for example `/notes/receipt.txt`.
Use single slashes and omit trailing slashes, dot segments and hidden names.

| Tool | Arguments and result |
|---|---|
| `ls` | `path` names a directory. Returns sorted direct child paths. |
| `read_file` | `path`, optional byte `offset` and page `limit` (4–4096). Returns UTF-8 `text` and `next_offset`. Continue at that boundary until it is nil. |
| `write_file` | `path`, `text`. Creates or overwrites the whole file. |
| `edit_file` | `path`, `old`, `new`. Requires one exact occurrence, including overlapping matches. A concurrent change to the read text gives a conflict. |
| `glob` | Directory `path`, basename `pattern` with at most one `*`. Returns matching descendant file paths. |
| `grep` | Directory `path`, literal `pattern`. Returns the paths of matching files. |

Listings and searches return `paths` and `truncated`. Narrow the directory
or pattern when truncated. A scan above `:max_entries` fails explicitly.
Defaults are 128 scanned entries, 32 results, 32 KiB per file and 128 KiB
per mount and grep scan. Before reading each file, grep limits the backend
read to the remaining bytes. A further file after exhaustion returns
`:scan_limit`. Directory quotas include hidden subtrees and unlisted entries.
Configure `:max_entries`, `:max_results`,
`:max_file_bytes` and `:max_total_bytes` on the capability. Memory loads
the backend's existing scope before applying workspace bounds.

Each mount takes `:read_only` or `:read_write`. Use `Permissions.new!(rules:
[{"write_file", :ask}, {"edit_file", :ask}])` as the run's `:permissions`
to require review. Reads and writes are ordinary tools with the same
authorization and continuation rules as host tools. An unacknowledged write
leaves an uncertain result. Inspect the external resource and reconcile the
effect before resuming. Keep mounted targets and scope selectors bound to
the host's versioned durable definition and policy.

Scratch files belong to one run node. Closing the execution scope releases the
private ETS table. On durable resume ExAgent reconstructs the plan and scratch
from confirmed effective arguments in model-call order. A pending earlier
update returning after a later one on the same checklist or scratch mount
gets a conflict. External writes are never invoked by reconstruction.

For a real directory, mount `Workspace.directory("/srv/agent-notes")`.
This optional backend runs directly on the BEAM. The host supplies existing
POSIX directories. The mount records the root's device and inode and rechecks
them on each operation. `File.lstat/2` checks every path component. Reads and
writes accept singly linked regular files. Keep the root, its ancestors and
its contents under host control. POSIX pathname operations have a
time-of-check/time-of-use (TOCTOU) window when an uncooperative process can
swap a directory or link between the check and the following operation.

Writers atomically create `.exagent-write-lock` in the root. A competing writer
gets a conflict. While holding the lock, a writer checks the expected text and
quotas, closes a private, exclusively created temporary file in the destination
directory and replaces the target by atomic rename. All writers sharing the
root must honor this lock. If a writer dies abruptly, verify it has stopped,
inspect the destination and remove any stale lock directory or temporary file
before the next write. Directory scans cap the number of entries examined;
the underlying directory listing materializes one directory's names before
checking its count. Scratch and Memory create implicit directories.

The directory backend uses the filesystem's resolved destination and its size
when accounting for a replacement under the write lock. Names inherit the
filesystem's case rules. Testing covers case-sensitive POSIX filesystems and,
with `bin/check-casefold`, a Linux casefold tmpfs. On case-insensitive mounts,
spellings alias one file and count against the quota once. A host policy that
requires distinct names must enforce that requirement when selecting a mount.

For offloaded tool returns, mount the same store passed to `Tool.OutputLimit` as
`{"/results", Workspace.results(store), :read_only}`. Read a known reference
at `/results/<ref>` within its originating run and within the file-size limit.
The store owns expiry. Its contract provides lookup by reference only.
Use the PostgreSQL result handle with the same host scope after a restart to
read the original run's live references from the mount.
[PostgreSQL result storage](tools-and-output.md#keep-references-readable-after-an-application-restart)

Custom backends implement `ExAgent.Workspace.Backend`.
