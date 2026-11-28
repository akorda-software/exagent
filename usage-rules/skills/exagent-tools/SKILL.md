---
name: exagent-tools
description: >
  Use this skill to write an ExAgent 3.0 tool in Elixir with tool_plain,
  deftool, RunContext or Tool.new, validate arguments, or combine a tool call
  with typed output from a JSON Schema or Ecto changeset.
---

# Define tools and return typed output

From the ExAgent dependency root, read `docs/guides/tools-and-output.md`.
Use `tool_plain` for pure functions. Use `deftool name(ctx, argument :: type())`
when the callback needs `ctx.deps` from the trusted host. Put `@doc` before the
macro and annotate every argument. `ExAgent.Tool.new/1` and tools generated
by `tool_plain` default to `effect: :write`. Declare `effect: :read` for a
pure calculation or a query that only reads state. Set it in `Tool.new/1`
or on the generated tool before passing it to the agent. For `Tool.new/1`,
the default callback takes `ctx, args`. Pass `takes_ctx: false` for a
one-argument callback. Set `parameters_json_schema:` to the JSON Schema
for the arguments. Match JSON argument names as string keys in the callback.

```elixir
ExAgent.Tool.new(
  name: "normalize_sku",
  description: "Convert a stock-keeping unit to uppercase.",
  effect: :read,
  takes_ctx: false,
  parameters_json_schema: %{
    "type" => "object",
    "properties" => %{"sku" => %{"type" => "string"}},
    "required" => ["sku"],
    "additionalProperties" => false
  },
  call: fn %{"sku" => sku} -> String.upcase(sku) end
)
```

## Combine a typed tool with a validated answer

Set `output:` to an object schema for a string-keyed map. Use
`output_mode: :prompted` to validate a textual JSON answer from TestModel. The
tool result and typed final answer are two separate values.

```elixir
defmodule Example.Distance do
  use ExAgent.Tools

  @doc "Convert an integer number of kilometres to metres."
  tool_plain convert(kilometres :: integer()) do
    {:ok, kilometres * 1_000}
  end

  def agent(model) do
    schema = %{
      type: "object",
      properties: %{metres: %{type: "integer"}},
      required: ["metres"],
      additionalProperties: false
    }

    [convert] = tools()
    tool = %{convert | effect: :read}
    ExAgent.new(model: model, tools: [tool], output: schema, output_mode: :prompted)
  end
end
```

In a test, script a `%ExAgent.Message.Part.ToolCall{}` for `"convert"`
with `tool_call_id: "convert-1"` and `args: %{"kilometres" => 3}`, followed
by the text `~s({"metres":3000})`. Verify the successful tool return in
`result.new_messages` and the final `%{"metres" => 3000}` in `result.output`.

For an Ecto struct, add Ecto in the host and pass an `embedded_schema`
module with `changeset/2` as `output:`. With the default tool output mode,
script the output tool call, typically `final_result`, as the last response.
Read the guide's output mode and schema section before switching to a native
provider response format.

## Handle failures at the tool boundary

- Return `{:retry, message}` when the model can correct the request before
  an effect. `{:error, reason}` fails the run. A raised exception or timeout
  can leave an uncertain effect.
- Grant permissions in the host. Use an explicit allowlist and review side
  effects. For a persisted write, follow the effect and reconciliation
  contract in `docs/guides/durability-and-approvals.md`.
- To attach runtime procedures to a model, follow
  `docs/guides/skills.md` for `ExAgent.Skills.from_dir!/2`.
  These authoring skills are for the coding agent. Use `exagent-mcp` for
  remote tools.
