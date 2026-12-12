defmodule ExAgent.ModelRequest do
  @moduledoc stability: :stable
  @moduledoc """
  The model request that capability hooks see and transform.

  **Stability — Stable.**

  `c:ExAgent.Capability.before_model_request/3` receives one for every request
  the run is about to send and returns it, possibly changed. Four fields are
  writable:

    * `:messages` — the projection sent to the model. It starts as the
      canonical history with the agent's instruction functions and then the
      capabilities' `instructions/2` inserted after the first request's own
      instructions. An opt-in `ExAgent.Memory.capability/2` can add data
      to the current user turn. Changing the projection never changes the
      history, `new_messages` or a later request. Keep complete request
      and response structs and use the parts defined for each role.
    * `:tools` — the function tools selected for this request. It starts as the
      whole `:inventory`, in order, for every request: a selection never
      carries over to the next one. A hook may drop and reorder tools, but
      every tool must match the inventory struct exactly, including numeric
      types. The runtime keeps the inventory's private validator caches.
      A different tool fails before IO with
      `{:capability_failed, module, :before_model_request, {:unknown_tool, name}}`.
      A malformed list or a non-tool entry returns `{:invalid_field, :tools}`
      in the same failure.
      Only the selected tools are executable for that request. In
      `ExAgent.Tool.Search` bridge mode, the final selection can include
      deferred tools callable through the bridge. The runtime omits their
      declarations from the provider request after the hooks run.
    * `:settings` — the `ExAgent.ModelSettings` for this request. It starts
      as the run's settings for every request and must be a struct that
      `ExAgent.ModelSettings.new/1` would build; any other value fails the run
      before IO with `{:invalid_field, :settings}`.
    * `:model` — the model struct that handles this request. Unlike the other
      writable fields, a change carries over: the struct holds the model's own
      state (a scripted position, a fallback candidate, a continuation
      binding), so the next request starts from the model this one used.

  The other fields are read-only: `:history` (the canonical history),
  `:inventory` (every function tool of the agent, resolved by `ExAgent.new/1`),
  `:output` (`%{mode, tools, object}`), `:step` and `:final_step`. A hook that
  changes one fails the run with
  `{:capability_failed, module, hook, {:read_only, field}}`. Budgets, retry
  counters and other runtime state are not part of the request.
  """

  alias ExAgent.{Message, Model, ModelSettings, Tool}

  @enforce_keys [:messages, :tools, :settings, :model, :history, :inventory, :output, :step]
  defstruct [
    :messages,
    :tools,
    :settings,
    :model,
    :history,
    :inventory,
    :output,
    :step,
    final_step: false
  ]

  @typedoc """
  Structured output of the request: its mode, output tools and schema. With
  `:prompted` the schema instruction is already in `:messages`, and the model
  receives the request as `:text`.
  """
  @type output :: %{
          mode: :text | :tool | :native | :prompted,
          tools: [Tool.t()],
          object: ExAgent.ModelRequestParameters.output_object() | nil
        }

  @type t :: %__MODULE__{
          messages: [Message.t()],
          tools: [Tool.t()],
          settings: ModelSettings.t(),
          model: Model.model(),
          history: [Message.t()],
          inventory: [Tool.t()],
          output: output(),
          step: pos_integer(),
          final_step: boolean()
        }

  @doc false
  def writable, do: [:messages, :tools, :settings, :model]

  @doc false
  def read_only, do: [:history, :inventory, :output, :step, :final_step]

  @doc false
  def project(history, []), do: history

  def project(history, parts) do
    case Enum.split_while(history, &(not match?(%Message.Request{}, &1))) do
      {before, [%Message.Request{parts: request_parts} = first | rest]} ->
        {system, others} = Enum.split_while(request_parts, &match?(%Message.Part.System{}, &1))
        before ++ [%{first | parts: system ++ parts ++ others} | rest]

      _ ->
        history
    end
  end
end
