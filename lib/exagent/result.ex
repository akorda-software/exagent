defmodule ExAgent.Result do
  @moduledoc stability: :stable
  @moduledoc candidate_fields: [:output_checks, :output_repair]
  @moduledoc """
  Terminal result of an agent run. On success, `output_mode` records how the
  result was finalized. The modes are `:text`, `:tool`, `:native` and
  `:prompted`. A tool output or prompted union identifies its selected branch
  in `output_name`.
  With `ExAgent.Plan`, `plan` contains the current run's checklist. The live
  model can contain credentials. A handoff sets `handoff_target` to the last
  destination ID and keeps the originating model in `model` for the next turn.
  The candidate `output_repair` field records the repair kinds and version
  when the accepted output required repair.
  The candidate `output_checks` field holds named verdicts for the live
  accepted output. It is `nil` without checks and in restored results.

  `usage_status` describes the available usage measurements. `:complete`
  covers the full input and output token counts with no partial dimensions.
  `:partial` carries a known subtotal or non-token measurements without full
  token coverage. `:unknown` indicates no measured counts. `cost_cents` is the full
  estimated price when known. Read any subtotal in
  `usage.accounting["cost"]["subtotal_cents"]`.

  **Stability — Stable.**
  """
  alias ExAgent.Message.{Citation, Response}

  @enforce_keys [:status, :output, :messages, :new_messages, :usage, :run_id, :root_run_id]
  defstruct @enforce_keys ++
              [
                :output_mode,
                :output_name,
                :plan,
                :handoff_target,
                :parent_run_id,
                :attempt_id,
                :model,
                :model_request_id,
                :pending_response,
                :continuation,
                :continuation_checkpoint,
                :max_checkpoint_bytes,
                :historical_uncertainty,
                :cost_cents,
                :retention,
                output_checks: nil,
                output_repair: nil,
                run_step: 0,
                request_count: 0,
                tool_calls: 0,
                usage_status: :complete,
                cost_status: :unknown,
                effect_attempts: %{}
              ]

  @type status :: :succeeded | :paused | :failed | :cancelled
  @type output_mode :: :text | :tool | :native | :prompted
  @type t :: %__MODULE__{
          status: status(),
          output: term(),
          output_mode: output_mode() | nil,
          output_name: String.t() | nil,
          output_checks:
            %{
              optional(atom()) => %{status: :passed | :failed | :error, message: String.t() | nil}
            }
            | nil,
          output_repair: %{kinds: [atom()], repair_version: pos_integer()} | nil,
          plan: [map()] | nil,
          handoff_target: String.t() | nil,
          messages: [ExAgent.Message.t()],
          new_messages: [ExAgent.Message.t()],
          usage: ExAgent.Message.Usage.t(),
          run_id: String.t(),
          root_run_id: String.t(),
          parent_run_id: String.t() | nil,
          model: ExAgent.Model.model(),
          model_request_id: String.t() | nil,
          attempt_id: String.t() | nil,
          pending_response: ExAgent.Message.Response.t() | nil,
          continuation: map() | nil,
          continuation_checkpoint: map() | nil,
          max_checkpoint_bytes: pos_integer() | nil,
          historical_uncertainty: map() | nil,
          retention: map() | nil,
          cost_cents: number() | nil,
          run_step: non_neg_integer(),
          request_count: non_neg_integer(),
          tool_calls: non_neg_integer(),
          usage_status: :complete | :partial | :unknown,
          cost_status: :known | :unknown,
          effect_attempts: %{optional(String.t()) => non_neg_integer()}
        }

  @doc false
  def from_terminal(%__MODULE__{} = result), do: result

  def from_terminal(%{status: status} = fields)
      when status in [:succeeded, :paused, :failed, :cancelled],
      do: struct!(__MODULE__, fields)

  @doc stability: :candidate
  @doc """
  Citations from the last model response of a successful run.

  Answer ranges require a `:text` completion with the original answer bytes.
  The other output modes keep the source references and source ranges. For the
  model's original spans, read the response in `new_messages` with
  `Response.citations/1`.
  """
  @spec citations(t()) :: [Citation.t()]
  def citations(%{status: :succeeded, new_messages: messages, output: output} = result)
      when is_list(messages) do
    last_response =
      Enum.reduce(messages, nil, fn
        %Response{} = response, _ -> response
        _, last -> last
      end)

    case last_response do
      %Response{citations: [_ | _] = citations} = response ->
        if Map.get(result, :output_mode) == :text and is_binary(output) and
             is_nil(Map.get(result, :output_name)) and
             Response.tool_calls(response) == [] and Response.text(response) === output,
           do: citations,
           else: Citation.unanchor(citations)

      _ ->
        []
    end
  end

  def citations(_), do: []

  # Existing runtime consumers use bracket reads on both progress maps and results.
  @doc false
  defdelegate fetch(result, key), to: Map
end
