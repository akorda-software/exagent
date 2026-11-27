---
name: exagent-tools
description: >
  Use this skill when the user wants to define or wire agent tools with the
  `exagent` Hex package: the `use ExAgent.Tools` macro, `deftool`/`tool_plain`
  with `name :: Type` annotations for auto-derived JSON Schema, tools that need
  the `RunContext` (dependency injection / `ctx`), or building a single tool by
  hand with `ExAgent.Tool.new/1`, or giving the agent on-demand skills
  (`SKILL.md`) with `ExAgent.new(skills:)`. Triggers: exagent tools, deftool,
  tool_plain, crear herramienta/tool de agente, RunContext, tool schema,
  ExAgent.Tools, tools/0, inyectar dependencias en tool, skills del agente,
  load_skill, ExAgent.Skills.
---

# exagent-tools — define tools as plain Elixir functions

Tools are plain functions whose **JSON Schema is derived from `::` type
annotations** and `@doc` strings — no hand-written schemas. Define them in a
module, then pass `Modulo.tools()` to `ExAgent.new/1`.

## Prerequisites

Use the dependency in [Install ExAgent](../../docs/guides/getting-started.md#install-exagent).

## Workflow

### 1. Define a tools module

```elixir
defmodule MyApp.Tools do
  use ExAgent.Tools

  @doc "Get the weather for a city."
  deftool get_weather(ctx, city :: String.t(), days :: integer()) do
    {:ok, "#{city}: sunny (#{days}d)"}
  end

  @doc "Add two numbers."
  tool_plain add(a :: integer(), b :: integer()) do
    {:ok, a + b}
  end
end
```

### 2. Wire it into an agent

Build `chat_model` with explicit credentials and the
qualified profile from `exagent-run-agent`/README; a catalogue string alone does
not configure auth or enable tools. Reuse that instance in the examples below.

```elixir
agent = ExAgent.new(model: chat_model, tools: MyApp.Tools.tools())
```

`use ExAgent.Tools` generates `tools/0` (list of `ExAgent.Tool.t()`),
`tool/1` (lookup by string/atom name) and `__exagent_tool_names__/0`.

## The two macros

| macro | first arg | when to use |
|---|---|---|
| `deftool name(ctx, params...)` | **`RunContext`** (named `ctx` by convention) | the tool needs injected deps, the user, a DB record, a `SharedState` handle, etc. |
| `tool_plain name(params...)` | none (just params) | pure/stateless tools. |

Rules:
- Every parameter is written `name :: Type`; supported types live in
  `ExAgent.Schema` (`String.t`, `integer`, `float`, `boolean`, …). **Untyped
  params collapse to an unconstrained schema** — annotate for better model output.
- A tool may return `value`, `{:ok, value}`, or `{:error, reason}`.
- `@doc` **above** the tool becomes its description sent to the model — write it.
- An explicit `{:error, reason}` or an unexpected exception ends the run with
  `%ExAgent.RunError{reason: {:tool_execution_failed, name, reason}}`. The
  `ToolReturn` status is `:failed` for an explicit error and `:unknown` for an
  unexpected exception. Inspect `RunError.partial` and reconcile any external
  effect before repeating the operation.

### Reading injected deps via `ctx`

`RunContext.deps` holds whatever you passed as `deps:` to `run/3`:

```elixir
deftool get_balance(ctx) do
  %ExAgent.RunContext{deps: %{customer_id: id}} = ctx
  {:ok, MyApp.Balance.for(id)}
end

ExAgent.run(agent, "what's my balance?", deps: %{customer_id: 42})
```

### Building a single tool by hand

When you can't use the macro (dynamic tools, MCP, closures), build a struct
directly:

```elixir
alias ExAgent.{Tool, RunContext}

balance_tool =
  Tool.new(
    name: "get_balance",
    description: "Return the account balance for the current customer.",
    parameters_json_schema: %{type: "object", properties: %{}},
    takes_ctx: true,
    call: fn %RunContext{deps: %{customer_id: id}}, _args -> {:ok, 123.45 * id} end
  )

agent = ExAgent.new(model: "test", tools: [balance_tool])
```

`takes_ctx: true` → `call` is `fn ctx, args -> ...`; `false` → `fn args -> ...`.

## Consuming external tools (MCP)

Any Model Context Protocol server's tools become plain `ExAgent.Tool`s:

```elixir
{:ok, fs} = ExAgent.MCP.Client.start_link(command: System.find_executable("npx") || raise("npx not found on PATH"),
  args: ["-y", "@modelcontextprotocol/server-filesystem", "./data"])
{:ok, tools} = ExAgent.MCP.Client.tools(fs)
agent = ExAgent.new(model: chat_model, tools: tools)
```

A missing client returns `{:error, :unavailable}`. Direct tool calls that lose a
reply return `{:error, :result_unconfirmed}` or `{:error, {:result_unconfirmed,
cause}}`. Direct `{:error, {:jsonrpc_error, -32004}}` also records an unknown
effect when forwarded by a host tool. Invalid stdio/HTTP replies and unknown
HTTP 5xx responses after upload require reconciliation. Discovered tools record the outcome as `:unknown`. Reconcile the
remote effect before calling the tool again.

## Skills loaded on demand (2.1+)

For many task-specific procedures, give the agent skills instead of putting
everything in `:instructions`. The model sees only names and descriptions and
calls `load_skill` when a task matches:

```elixir
dir = Application.app_dir(:my_app, "priv/skills")
skills = ExAgent.Skills.from_dir!(dir, tools: %{"deploy" => DeployTools.tools()})
agent = ExAgent.new(model: model, skills: skills)
```

Each skill is a directory with a `SKILL.md` (frontmatter `name` and
`description`, then Markdown instructions). The same format is used by Claude
Code, OpenCode and Codex. Tools listed under `tools:` stay hidden until their
skill is loaded. Directory skills also get `read_skill_file`, confined to that
directory. Skills never grant permissions or run scripts. Read the
[Skills guide](../../docs/guides/skills.md).

## Gotchas

- `deftool name/0` with **no `ctx`** raises `ArgumentError` at compile time —
  `deftool` always needs the context arg as first param. Use `tool_plain` if you
  want no context at all.
- The `@doc` is pulled at compile time via `Code.fetch_docs/1`. If you skip
  `@doc`, the model gets a tool with no description (worse tool selection).
- Schema is derived from `::` — **a bare `param` (no `::`) yields an unconstrained
  param**, so annotate everything you want validated/typed.
- Tool args arrive as a map keyed by **string** names; the macro maps them to the
  function's positional args. You just read the named function args, not the map.
- Tools run in the supervised task pool. For retrying jobs, bind effects to
  persisted continuations and reconcile uncertainty before retrying.
  [Continuation jobs](../../docs/guides/recipes/continuation-jobs.md)
- Don't mutate global state from a tool and expect the run to observe it — return
  data, or (in a Session) propose changes via the `SharedState` handle (see
  `exagent-session`).

## Validation

- Inspect generated tools in `iex -S mix`: `MyApp.Tools.tools() |> Enum.map(& &1.name)`.
- Test the loop offline without a key by scripting a tool call with the TestModel:

```elixir
alias ExAgent.Message.Part
model = %ExAgent.Models.Test{script: [
  {:tool_calls, [%Part.ToolCall{tool_name: "get_weather", args: %{"city" => "Madrid", "days" => 3}}]},
  "Done."
]}
agent = ExAgent.new(model: model, tools: MyApp.Tools.tools())
{:ok, %{output: _}} = ExAgent.run(agent, "weather?")
```

## Troubleshooting

- Tool never called → its `@doc`/name is unclear, or a param is untyped so the
  model is unsure what to send. Annotate types and write a precise `@doc`.
- When the model can correct its arguments before any effect, return
  `{:retry, message}` or raise `ExAgent.ModelRetry`. The tool's `:max_retries`
  bounds these corrections. [Decide what a failure means](../../docs/guides/tools-and-output.md#decide-what-a-failure-means)
- Wrong arg types from the model → tighten the `::` annotation (e.g.
  `integer()` not bare) so the JSON Schema constrains the model.
