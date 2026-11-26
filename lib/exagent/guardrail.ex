defmodule ExAgent.Guardrail do
  @moduledoc stability: :candidate
  @moduledoc """
  A blocking, decision-only capability. Put guards directly in the agent's
  `:capabilities` list. Within each stage the first tripwire or error wins.

  **Stability — Candidate.**

      policy = ExAgent.Guardrail.input("size", fn
        text when is_binary(text) and byte_size(text) > 512 -> {:tripwire, "too_long"}
        _ -> :ok
      end)

      ExAgent.new(model: %ExAgent.Models.Test{}, capabilities: [policy])

  A check receives one value and returns `:ok`, `{:tripwire, info}` or
  `{:error, reason}`. Use a stable policy name and an optional diagnostic
  code for `info`. Both identifiers accept 1–64 ASCII letters, digits, dots,
  underscores and hyphens. Tripwire events and telemetry omit `info`.
  An exception, throw, exit or invalid return is a capability failure.

  Checks are trusted host functions. Keep them side-effect free. The final
  output guard gates delivery. Stream previews can already contain the final
  output candidate. The tool-output guard runs after a confirmed effect.
  Progress can show its receipt while the guard checks the return. A veto
  leaves the effect status and usage with `content_withheld: true`.

  In a root agent continuation, checks for tool arguments, tool returns and
  final output are bound to the continuation's versioned `:policy` and to
  the ordered rule names and stages. Bump that version when changing a
  check's code or captured configuration. A resumed run requires its original
  policy. An argument guard checks the effective approved arguments before
  dispatch, including any review edit.

  A persisted handoff also binds the destination's rules. Set its
  `:policy` with `ExAgent.Handoff.new/1` to version those rules separately.
  A destination's input check receives the bounded handoff view. Earlier
  tool and output checks continue to apply.
  """
  use ExAgent.Capability
  alias ExAgent.Options

  @enforce_keys [:stage, :name, :check]
  defstruct [:stage, :name, :check]

  @type stage :: :input | :output | :tool_input | :tool_output
  @type decision :: :ok | {:tripwire, String.t() | nil} | {:error, term()}
  @type t :: %__MODULE__{stage: stage(), name: String.t(), check: (term() -> decision())}

  @doc "Check the new user's normalized prompt before the first model request."
  @spec input(String.t(), (term() -> decision())) :: t()
  def input(name, check), do: new(:input, name, check)

  @doc "Check the final value after output validation and any output function."
  @spec output(String.t(), (term() -> decision())) :: t()
  def output(name, check), do: new(:output, name, check)

  @doc "Check a function ToolCall with decoded, schema-validated args before authorization."
  @spec tool_input(String.t(), (ExAgent.Message.Part.ToolCall.t() -> decision())) :: t()
  def tool_input(name, check), do: new(:tool_input, name, check)

  @doc "Check the confirmed ToolReturn after the after-tool hooks, before the next request."
  @spec tool_output(String.t(), (ExAgent.Message.Part.ToolReturn.t() -> decision())) :: t()
  def tool_output(name, check), do: new(:tool_output, name, check)

  defp new(stage, name, check) do
    label = "ExAgent.Guardrail.#{stage}"
    Options.check!(identifier?(name), label, :name, "a policy identifier of 1 to 64 bytes")
    Options.check!(is_function(check, 1), label, :check, "a function of arity one")
    %__MODULE__{stage: stage, name: name, check: check}
  end

  @impl true
  def guardrails(guardrail), do: [guardrail]

  @doc false
  def valid?(%__MODULE__{stage: stage, name: name, check: check}),
    do:
      stage in [:input, :output, :tool_input, :tool_output] and identifier?(name) and
        is_function(check, 1)

  def valid?(_), do: false

  @doc false
  def identifier?(s),
    do: is_binary(s) and byte_size(s) in 1..64 and Regex.match?(~r/\A[a-zA-Z0-9_.-]+\z/, s)
end
