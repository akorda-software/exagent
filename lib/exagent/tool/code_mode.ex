defmodule ExAgent.Tool.CodeMode do
  @moduledoc stability: :candidate
  @moduledoc """
  Capability that lets the model chain tool calls in one turn.

  **Stability — Candidate.**

  Give `new/1` the names of tools already in the agent's inventory. Each step
  must name a configured ordinary JSON function tool offered on the current
  request. The runtime checks tool eligibility and binding syntax for the
  whole program before any step dispatches. Steps that declare
  `requires_deferral: true` require a durable run. A tool that requests a
  durable wait after dispatch leaves the effect unconfirmed and fails the run.

  Each step uses its tool's declared `:effect` and its ordinary validation,
  hooks, permissions, guardrails and usage reservations. A live `:ask`
  requires the synchronous `:approve` callback for that step. The wrapper and
  each admitted step use one call from the run's tool budget.

  The model supplies a JSON object with a `calls` array. A call has a `tool`
  name, an `args` object and optional `bindings`. A binding supplies an unset
  field in `args`. Nest objects in `bindings` to fill fields under arguments
  such as `"input"`. A binding cannot replace a supplied value. Its array
  starts with a zero-based earlier call index
  followed by object keys or zero-based array indices. An index on its own
  takes the entire result. This program binds the second call's `id` to the
  first result under `"input"`.

      %{"calls" => [
        %{"tool" => "lookup", "args" => %{"query" => "spring"}},
        %{"tool" => "describe", "args" => %{}, "bindings" => %{"input" => %{"id" => [0, "id"]}}}
      ]}

  The program returns the last accepted result. A failed step stops the
  remaining calls. Notices identify the step and tool when the runtime
  observes the stop. A failed batch reports confirmed nested outcomes in
  `ExAgent.RunError.confirmed_program_steps`. This host evidence includes
  references and effect types. The program's call and return are the only
  entries added to the model history.

  Nested tool events include `:program_call_ref`, the one-based
  `:program_step` and `:effect`. Arguments and returns use the run's ordinary
  byte limits. The effective tool return limit also bounds the combined
  results retained for future bindings. A result is released after its last use.

  Use the finite sequence for dependent calls in live sync or streaming runs.
  Persisted continuations reject the definition with
  `{:unsupported, {:code_mode, :continuation}}`. Use ordinary tool calls
  across model requests in a persisted agent to journal each step.
  """

  use ExAgent.Capability

  alias ExAgent.{Options, Tool}
  alias ExAgent.Continuation.Delegation

  defstruct tools: [],
            name: "run_tool_program",
            max_calls: 8,
            timeout: 5_000,
            max_heap_bytes: 8_388_608

  @type t :: %__MODULE__{
          tools: [String.t()],
          name: String.t(),
          max_calls: pos_integer(),
          timeout: pos_integer(),
          max_heap_bytes: pos_integer()
        }

  @doc """
  Build the capability. `:tools` is a required list of distinct tool names.
  `:name` defaults to `"run_tool_program"`, `:max_calls` to 8 (range 1–32),
  `:timeout` to 5,000 milliseconds for each of admission and execution, and
  `:max_heap_bytes` to 8 MiB for the program task. Nested calls use their own
  task controls within the program's execution deadline and the run deadline.
  Invalid or duplicate options raise `ArgumentError`.
  """
  @spec new(keyword()) :: t()
  def new(opts), do: __MODULE__ |> Options.struct!(opts, "Tool.CodeMode", [:tools]) |> validate!()

  @doc "Return the program entry point contributed to the agent inventory."
  @impl true
  @spec tools(t()) :: [Tool.t()]
  def tools(%__MODULE__{} = config) do
    config = validate!(config)

    tool =
      Tool.new(
        name: config.name,
        description:
          "Run a sequence of tools and return its last result. Each call has a tool name, args, " <>
            "and optional bindings. Bindings can nest objects to fill unset fields. " <>
            "Each leaf takes a prior result via " <>
            "[zero-based call index, optional object keys or zero-based array indices].",
        parameters_json_schema: %{
          type: "object",
          required: ["calls"],
          additionalProperties: false,
          properties: %{
            calls: %{
              type: "array",
              minItems: 1,
              maxItems: config.max_calls,
              items: %{
                type: "object",
                required: ["tool", "args"],
                additionalProperties: false,
                properties: %{
                  tool: %{type: "string", enum: config.tools},
                  args: %{type: "object"},
                  bindings: %{
                    type: "object",
                    additionalProperties: %{
                      anyOf: [%{type: "array", minItems: 1}, %{type: "object"}]
                    }
                  }
                }
              }
            }
          }
        },
        call: &unsupported_invocation/2,
        max_retries: 0,
        timeout: config.timeout,
        max_heap_bytes: config.max_heap_bytes,
        concurrency: :exclusive
      )

    [%{tool | code_mode: config}]
  end

  @doc false
  def check_durable(agent, frame) do
    if uses_code_mode?(agent),
      do: ExAgent.Continuation.Capabilities.check(:code_mode, frame),
      else: :ok
  end

  defp uses_code_mode?(%{tools: tools, handoffs: handoffs}) do
    Enum.any?(tools, fn
      %Tool{code_mode: %__MODULE__{}} -> true
      %Tool{delegation: %Delegation{delegate: %ExAgent{} = agent}} -> uses_code_mode?(agent)
      _ -> false
    end) or Enum.any?(handoffs, &uses_code_mode?(&1.agent))
  end

  # Only the agent runtime has the authorized request's tool definitions.
  defp unsupported_invocation(_ctx, _args), do: {:error, {:unsupported, :code_mode_runtime}}

  defp validate!(%__MODULE__{} = config) do
    label = "Tool.CodeMode"

    Options.check!(
      name?(config.name) and not ExAgent.Output.reserved?(config.name),
      label,
      :name,
      "a non-reserved tool name"
    )

    Options.check!(
      is_list(config.tools) and not List.improper?(config.tools) and config.tools != [] and
        Enum.all?(config.tools, &(name?(&1) and &1 != config.name)) and
        Enum.uniq(config.tools) == config.tools,
      label,
      :tools,
      "a non-empty list of distinct tool names other than the program entry point"
    )

    Options.check!(config.max_calls in 1..32, label, :max_calls, "an integer from 1 to 32")

    Options.check!(
      is_integer(config.timeout) and config.timeout > 0,
      label,
      :timeout,
      "a positive integer"
    )

    Options.check!(
      Tool.valid_heap_limit?(config.max_heap_bytes),
      label,
      :max_heap_bytes,
      "a byte count in the VM's allowed heap range"
    )

    config
  end

  defp name?(name), do: is_binary(name) and name != "" and String.valid?(name)
end
