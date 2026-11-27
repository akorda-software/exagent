defmodule ExAgent.RunEvent do
  @moduledoc false
  # Internal, loop-level events handed by the run (and its tool tasks) to the
  # internal `:on_event` sink of RunStream and Server. They carry live data;
  # `element/1` is the public `{type, data}` of `ExAgent.run_stream/3`, and
  # Server/Session wrap the same data in `%ExAgent.Event{}` through
  # `ExAgent.Event.payload/2`, assigning seq/id/occurred_at and correlation.
  #
  # Keeping these two concerns separate means the pure loop stays decoupled
  # from PubSub/serialization, and one-shot ExAgent.run/3 callers pay nothing.

  @enforce_keys [:type]
  defstruct [:type, :run_id, :root_run_id, :parent_run_id, :attempt_id, :step, data: %{}]

  @type t :: %__MODULE__{
          type: atom(),
          run_id: String.t() | nil,
          root_run_id: String.t() | nil,
          parent_run_id: String.t() | nil,
          attempt_id: String.t() | nil,
          step: non_neg_integer() | nil,
          data: map()
        }

  @spec new(atom(), keyword()) :: t()
  def new(type, opts \\ []) when is_atom(type) do
    opts = Keyword.put(opts, :type, type)
    struct!(__MODULE__, opts)
  end

  def as_child(%__MODULE__{type: :child} = event), do: event
  def as_child(%__MODULE__{} = event), do: %{event | type: :child, data: %{event: event}}

  @doc false
  # The stream element, with explicit keys per type. The terminal RunEvents
  # (`:run_finished`, `:run_paused`, `:run_failed`) have none: the stream ends
  # with `{:result, r}` or `{:error, %RunError{}}` instead.
  @spec element(t()) :: {atom(), map()} | {:child, map(), {atom(), map()}} | nil
  def element(%__MODULE__{type: :run_started} = event) do
    {:run_started,
     %{
       run_id: event.run_id,
       root_run_id: event.root_run_id,
       parent_run_id: event.parent_run_id,
       attempt_id: event.attempt_id
     }}
  end

  def element(%__MODULE__{type: :run_step_started, step: step}),
    do: {:run_step_started, %{step: step}}

  def element(%__MODULE__{type: :steering_applied, step: step, data: %{correction_id: id}}),
    do: {:steering_applied, %{step: step, correction_id: id}}

  def element(%__MODULE__{type: :run_handoff, step: step, data: data}),
    do: {:run_handoff, ExAgent.Event.payload(:run_handoff, Map.put(data, :step, step))}

  def element(%__MODULE__{
        type: :guardrail_tripped,
        step: step,
        data: %{name: name, stage: stage}
      }),
      do: {:guardrail_tripped, %{name: name, stage: stage, step: step}}

  def element(%__MODULE__{type: type, step: step, data: %{text: text, stream_checked?: true}})
      when type in [:text_delta, :commentary_delta],
      do: {type, %{step: step, text: text, stream_checked?: true}}

  def element(%__MODULE__{type: type, step: step, data: %{text: text}})
      when type in [:text_delta, :commentary_delta, :thinking_delta],
      do: {type, %{step: step, text: text}}

  def element(%__MODULE__{type: :tool_call_delta, step: step, data: data}),
    do:
      {:tool_call_delta,
       %{step: step, index: data.index, tool: data.tool, fragment: data.fragment}}

  def element(%__MODULE__{type: :model_response, step: step, data: %{response: response}}),
    do: {:model_response, %{step: step, response: response}}

  def element(%__MODULE__{type: :output_partial, step: step, data: %{output: output}}),
    do: {:output_partial, %{step: step, output: output}}

  def element(%__MODULE__{type: :context_compacted, step: step, data: data}),
    do: {:context_compacted, Map.put(data, :step, step)}

  def element(%__MODULE__{type: :tool_call_started, step: step, data: data}),
    do:
      {:tool_call_started,
       data
       |> Map.take([
         :call,
         :args_source,
         :tool,
         :call_ref,
         :program_call_ref,
         :program_step,
         :effect
       ])
       |> Map.put(:step, step)}

  def element(%__MODULE__{type: :tool_call_finished, step: step, data: data}) do
    {:tool_call_finished,
     data
     |> Map.take([
       :return,
       :duration_ms,
       :duration_measured,
       :tool,
       :call_ref,
       :program_call_ref,
       :program_step,
       :effect
     ])
     |> Map.put(:step, step)}
  end

  def element(%__MODULE__{type: :approval_requested, data: data}),
    do: {:approval_requested, %{continuation: data.continuation, pending: data.pending}}

  def element(%__MODULE__{type: :run_step_finished, step: step, data: %{outcome: outcome}}),
    do: {:run_step_finished, %{step: step, outcome: outcome}}

  def element(%__MODULE__{type: :tool_data, step: step, data: data}),
    do: {:tool_data, Map.put(data, :step, step)}

  # A child's element (child_events: :all), with the child's lineage.
  def element(%__MODULE__{type: :child, data: %{event: inner}}) do
    case element(inner) do
      nil ->
        nil

      element ->
        {:child,
         %{
           run_id: inner.run_id,
           parent_run_id: inner.parent_run_id,
           root_run_id: inner.root_run_id
         }, element}
    end
  end

  def element(%__MODULE__{}), do: nil
end
