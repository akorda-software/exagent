---
name: exagent-tools
description: >
  Use this skill when defining ExAgent tools, host permissions, argument or
  result schemas, tool retries, typed output from static or runtime JSON
  Schema or an Ecto changeset, or running and composing function tools without
  a model (execute, execute_many, chain).
---

# Define tools and return typed output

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

## When to use

| Need | Selection |
|---|---|
| Register an explicit callback and schema | `Tool.new/1` |
| Infer the schema from annotated Elixir arguments | `Tools.tool_plain/2` or `Tools.deftool/3` |
| Access trusted dependencies and effect identity | Use `RunContext` in the contextual callback |
| Return a validated answer | Set `output:` to an object schema or supported Ecto module |
| Execute or compose local function tools without a model | `Tool.execute/3` (candidate), `Tool.execute_many/2` (candidate), `Tool.chain/3` (candidate), `Coordination.ToolStep` (candidate) |

## Exact APIs

- `Tool.new/1` takes `call:` with `fn ctx, args -> value end` by default.
  Use `takes_ctx: false` for `fn args -> value end`. Match string keys.
- `use ExAgent.Tools` exports `tools/0` on the declaring module. Put `@doc`
  before the macro and annotate every argument. `Tools.deftool/3` accepts
  `effect:`. Set the effect on a `tool_plain` declaration's returned struct.
- `Tool.validate_args/2` and `Tool.validate_result/2` enforce declared schemas.
  Object result schemas validate the tool return separately from final output.
- `ExAgent.new/1` accepts `output_mode: :tool`, `:native` or `:prompted` for
  structured output. Default `:tool` uses an output tool such as `final_result`.
  Derive an Ecto output from an `embedded_schema` with `changeset/2`.
- Model-free execution: `Tool.execute/3` (candidate) returns
  `{:ok, %ExAgent.Tool.Receipt{}}` (candidate) using ordinary admission,
  permissions, timeout (`:deps`, `:permissions`, `:approve`, `:deadline`,
  `:timeout`, and `:attempts` for reads). `Tool.execute_many/2` (candidate)
  runs up to 64 parallel non-exclusive entries (`max_concurrency: 4` 1..32,
  `failure_policy: :collect | :fail_fast`); `Tool.chain/3` (candidate) runs up
  to 32 ordered steps. Both return `{:ok | :error, report}` and run declared
  `compensate: {undo_tool, args_fun}` once per confirmed success in reverse
  confirmation order. Use `Coordination.ToolStep.new/4` (candidate) for a C7
  durable workflow leaf. Standalone telemetry tags `standalone: true`.

## Candidate strict function tools

- Set `strict_tools: true` in `ExAgent.new/1` when the model profile declares
  both `supports_tools: true` and `strict_tools: true`. OpenAI and Azure
  Responses send every function tool with wire `strict: true`. The default is
  `false`, which keeps the opportunistic Responses policy.
- Supply object properties and use explicitly closed schemas for empty objects.
  An optional property must already allow JSON null. Required and nullable typed
  `deftool` arguments work. A free object, `oneOf`, explicit open properties or
  the optional fields in the built-in Memory tool can prevent admission. Follow
  the tool name and JSON Pointer in `ArgumentError`. Late projection failure
  returns `{:unsupported, {:strict_tools, name, pointer}}` before model dispatch.
- The adapter projects the wire copy. Full local validation uses the declared
  schema and keeps decoded null values. `output_strict:` governs output tools.
- `Coordination.delegation_tool/2` with its required prompt and
  `Coordination.subagent_tool/2` (candidate) with its closed `agent` and `prompt` fields
  can be projected. The latter accepts 1–32 specialists and is volatile.

## Candidate structured output

- Set `output_schema_format: :compact` (candidate) on a `:prompted` agent to
  shorten the schema instruction. Local validation still uses the full schema.
- Set `output_strict: true` (candidate) for structured `:native` or `:tool`
  in a mode declared in the model profile's `strict_output_modes` field (candidate).
  The provider projection is available in `preview.output.wire_schema`.
- Set `output_repair: :lenient` (candidate) for structured `:tool`, `:native`
  or `:prompted`. In `:tool`, the mandatory tool-argument envelope check admits the envelope before schema alignment
  and the original arguments remain in history. Text repair on `:stop` skips
  a closed initial `<think>` block before looking for a single valid object.
  Read the accepted kinds from `result.output_repair` (candidate).
- A `:prompted` union (candidate) takes at least two structured branches. Use
  `ExAgent.Output.tool(Schema, name: "invoice")` for a short outer key. Unnamed
  modules use `final_result_<name>`. The model returns an object with one
  branch key, such as `{"invoice": {...}}`. Read that key from
  `result.output_name`. Frame 3 supports prompted unions, repair and compact
  schemas. Frame 10 Composition and Frame 11 Flow reject these options.
- Return field atoms and non-blank UTF-8 strings from
  `exagent_field_descriptions/0` (candidate). Use only fields offered by that
  Ecto schema. Each embedded module describes its own fields. A description
  change alters the durable schema fingerprint.
- Return a map such as `%{vendor: ["vendorName"]}` from
  `exagent_field_aliases/0` (candidate). Lenient repair matches UTF-8 aliases
  exactly at each object node. Multiple spellings for one field or a remap
  that fails validation preserve the strict output or error.
- Use `output_checks` (candidate) for ordered named advisory checks of the
  accepted output, after validators and guardrails. Read statuses from
  `result.output_checks` (candidate) in the live result. Use `failed_checks`
  and `error_checks` from the candidate output checks Telemetry event for names.

**Candidate API.** Build an object schema for `output:` at runtime.

```elixir
alias ExAgent.OutputSchema.Builder

schema =
  Builder.new()
  |> Builder.put_field(:vendor, :string, required: true)
  |> Builder.put_field(:summary, :string)
  |> Builder.build!()
```

To start from Ecto, pass the map from `OutputSchema.json_schema(MySchema)` to
`Builder.from_schema/1` (candidate). The built schema returns a JSON map.
Reconstruct that same map on durable resume.

## Canonical complete snippet

```elixir
defmodule Example.Distance do
  use ExAgent.Tools

  @doc "Convert whole kilometres to metres."
  tool_plain convert(kilometres :: integer()) do
    {:ok, kilometres * 1_000}
  end
end

alias ExAgent.{Message, Models.Test, Result}
alias ExAgent.Message.Part.{ToolCall, ToolReturn}

[convert] = Example.Distance.tools()

schema = %{
  type: "object",
  properties: %{metres: %{type: "integer"}},
  required: ["metres"],
  additionalProperties: false
}

convert_call = %ToolCall{tool_name: "convert", tool_call_id: "convert-1", args: %{"kilometres" => 3}}
answer_call = %ToolCall{tool_name: "final_result", tool_call_id: "answer-1", args: %{"metres" => 3_000}}

agent = ExAgent.new(
  model: %Test{script: [{:tool_calls, [convert_call]}, {:tool_calls, [answer_call]}]},
  tools: [%{convert | effect: :read}],
  output: schema,
  output_mode: :tool
)

{:ok, %Result{status: :succeeded, output: %{"metres" => 3_000}} = result} =
  ExAgent.run(agent, "Convert 3 kilometres to metres.")

true = Enum.any?(Message.parts(result.new_messages), fn
  %ToolReturn{tool_call_id: "convert-1", status: :succeeded, content: 3_000} -> true
  _ -> false
end)
```

## Hard invariants & pitfalls

- Use `call:` and never `callable:`. Default effect is `:write`. Declare pure
  reads explicitly. Use JSON-portable values for ordinary and durable effects.
- Return `{:retry, message}` for correctable failures before any effect.
  `{:error, reason}` fails the run. A write can succeed despite timeout or crash.
  Declare a read-only `reconcile:` lookup and reconcile before retrying it.
- Use host allowlists via `Permissions.new!/1` and require approval for selected
  effects. Arguments from the model carry zero authority.
- Stock wire calls use the mandatory `{"arguments": {...}}` envelope before
  validation. TestModel and callbacks see the decoded inner string-keyed map.
- An invalid declared schema fails admission. A value rejected by a valid
  result schema produces a confirmed `:tool_error`. Inspect the actual receipt.

## Verify

Execute each snippet offline. Assert missing required arguments, the tool return
and the accepted typed result separately. Read `docs/guides/tools-and-output.md`
and `docs/guides/llm/tools-and-models-contracts.md` from the dependency root.
