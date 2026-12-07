defmodule ExAgent.Coordination.ToolStep do
  @moduledoc stability: :candidate
  @moduledoc """
  Turns a local function `ExAgent.Tool` into a C7 durable `ExAgent.Coordination.Composition`
  or `ExAgent.Coordination.Flow` leaf without calling a model or requiring Oban.

  **Stability — Candidate.**

      refs = %{
        definition: %{"id" => "normalize-order", "version" => "1"},
        policy: %{"id" => "normalize-policy", "version" => "1"}
      }

      step = ExAgent.Coordination.ToolStep.new("normalize", normalize_tool, refs)

  Successful executions emit the tool's content as JSON text for downstream
  steps; any non-`:succeeded` outcome fails the leaf. See
  [Compose tools without a model](tools-and-output.md#compose-tools-without-a-model)
  and [Coordination](coordination.md#add-durable-orchestration).
  """
  alias ExAgent.{Options, Tool}
  alias ExAgent.Coordination.Composition
  alias ExAgent.Jobs.Durable.ToolModel

  @doc """
  Build a step from a tool and a map with versioned `:definition` and `:policy`
  references. Supply `:output_ref` in the same map to version a custom output
  contract. The default output is the successful tool content encoded as JSON
  text. Every other status fails the leaf, including on the last step.

  Pass a JSON object encoded as text as the initial input. Composition's
  optional `:input` and `:input_version` options adapt earlier outputs.
  """
  @spec new(String.t(), Tool.t(), map(), keyword()) :: map()
  def new(id, tool, refs, opts \\ []) do
    tool = Tool.Execution.prepare!(tool)

    unless is_map(refs),
      do: raise(ArgumentError, "ToolStep expects a map of versioned references")

    Options.validate!(
      Map.to_list(refs),
      "ToolStep references",
      [:definition, :policy, :output_ref],
      [:definition, :policy]
    )

    opts = Options.validate!(opts, "ToolStep", [:input, :input_version])
    {agent, descriptor} = ToolModel.descriptor(tool, refs.definition, refs.policy, :step)

    descriptor
    |> Map.merge(%{
      id: id,
      agent: agent,
      output_ref: Map.get(refs, :output_ref, %{"id" => "exagent-tool-content", "version" => "1"})
    })
    |> Map.merge(Map.new(opts))
    |> Composition.normalize_step!(0)
  end
end
