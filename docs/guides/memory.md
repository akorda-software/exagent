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

## Start with the memory already loaded

Viewing memory costs one or two model round trips per session. To skip them,
use the capability instead of the bare tool. It contributes the same tool and
renders the scope into the instructions at the start of every run:

```elixir
memory = ExAgent.Memory.capability(:ets,
  scope: fn ctx -> "user:" <> ctx.deps.user_id end,
  preload: [max_bytes: 8_000]
)

agent = ExAgent.new(model: model, instructions: base_instructions, capabilities: [memory])
```

It takes every option of `Memory.tool/2`, plus `:preload`: `true` (the
default), `false` for the tool alone, or the options of `Memory.preload/3`
below. Do not also list the memory tool in `:tools`. Another tool with the
same name raises `ArgumentError`.

The text is rendered again for each run attempt and never enters the
history. Each `ExAgent.Server` turn therefore starts with the edits of the
earlier turns. Edits during a run reach the model through their tool results,
not through the preload. If the scope function fails, the run stops before
its first model request with
`{:capability_failed, ExAgent.Memory.Capability, :instructions, {:throw, {:memory_scope_failed, kind}}}`.
If the backend cannot load the scope, the run continues. The instructions
say that memory could not be loaded, and telemetry reports
`command: :preload, status: :unavailable`.

To place the text yourself, render it with `Memory.preload/3`. That text is
fixed when you build the agent:

```elixir
{:ok, notes} = ExAgent.Memory.preload(:ets, "user:42", max_bytes: 8_000)
agent = ExAgent.new(model: model, instructions: base_instructions <> "\n\n" <> notes, tools: [tool])
```

By default, preload visits files in path order. If a short note should reach
the agent even when an archive comes first alphabetically, name it in
`:priority_paths`.

```elixir
{:ok, notes} =
  ExAgent.Memory.preload(:ets, "user:42",
    max_bytes: 160,
    priority_paths: ["/memories/preferences.md"]
  )
```

Preload visits those exact files in the supplied order, then the remaining
files in path order. A missing file or a directory in the list is skipped.
Paths follow the memory tool's normalization rules. Duplicate paths after
normalization raise `ArgumentError`.

Whole files are included while their escaped text and per-file markup fit
in `:max_bytes`. At the first file that exceeds the remaining budget,
preload switches to listing paths, including when that file has priority.
The enclosing instructions and separators add bytes to the returned string.
Unknown or duplicate options raise `ArgumentError` before loading memory.
File text is escaped inside the `<memory>` frame. Preload only scopes whose
writers you trust as much as the agent itself, because the text reaches the
system prompt.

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
invalid write reply as `{:error, {:invalid_memory_backend_result, reply}}`.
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
