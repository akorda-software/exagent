defmodule ExAgent.Coordination.Result do
  @moduledoc "Confirmed workflow result. Per-agent messages and errors belong to the declared steps."
  alias ExAgent.Continuation.{ScopeLedger, ToolEvidence}
  alias ExAgent.Message.Usage

  defstruct [
    :status,
    :output,
    :output_omitted,
    :steps,
    :run_id,
    :root_run_id,
    :usage,
    :usage_status,
    :request_count,
    :tool_calls,
    :cost_cents,
    :cost_status,
    :continuation,
    :continuation_checkpoint,
    :attempt_id,
    :error_step_id,
    :error_phase
  ]

  @type t :: %__MODULE__{
          status: :succeeded | :failed | :paused | :cancelled,
          output: term(),
          output_omitted: map() | nil,
          steps: [ExAgent.Coordination.step_result()],
          run_id: String.t() | nil,
          root_run_id: String.t() | nil,
          usage: Usage.t(),
          usage_status: :complete | :partial,
          request_count: non_neg_integer(),
          tool_calls: non_neg_integer(),
          cost_cents: number() | nil,
          cost_status: :known | :unknown,
          continuation: ExAgent.Continuation.continuation_reference() | nil,
          continuation_checkpoint: map() | nil,
          attempt_id: String.t() | nil,
          error_step_id: String.t() | nil,
          error_phase: ExAgent.Coordination.phase() | nil
        }
  @doc false
  defdelegate fetch(result, key), to: Map

  @doc false
  def project(definition, record, config, pending \\ nil) do
    state = record && record["execution"]["state"]
    frame = if record, do: record["execution"]["progress"]["runtime"]
    children = if frame, do: frame["children"], else: %{}

    steps =
      Enum.with_index(definition.steps, fn step, index ->
        found =
          Enum.find(children, fn {_, child} ->
            child["link"]["kind"] == "step" and child["link"]["step_id"] == step.id
          end)

        {id, child} = found || {nil, nil}

        messages =
          if child do
            {:ok, snapshot} =
              ExAgent.Server.Snapshot.deserialize(Jason.encode!(child["snapshot"]))

            {:ok, messages} = ExAgent.Server.Snapshot.messages(snapshot)
            messages
          else
            []
          end

        %{
          id: step.id,
          index: index,
          run_id: id,
          status:
            cond do
              is_nil(child) -> :not_started
              child["status"] == "completed" -> :succeeded
              child["status"] == "failed" -> :failed
              child["status"] == "cancelled" -> :cancelled
              child["status"] == "suspended" and state == "pending" -> :paused
              true -> :running
            end,
          input: if(child, do: child["link"]["input"]),
          output: if(child, do: child["result"]),
          output_omitted: child["result_omitted"] || child["error"]["omitted"],
          error: child["error"],
          messages: messages
        }
      end)

    root = if frame, do: frame["run_id"]

    usage =
      if frame do
        {:ok, usage} = ScopeLedger.usage(frame["scope"], root)
        usage
      else
        Usage.sum([])
      end

    complete =
      frame && frame["cursor"] == "completed" &&
        (not is_nil(frame["flow"]) or Enum.all?(steps, &is_nil(&1.output_omitted)))

    # Scope v2 already qualifies each ancestor's token counts and price per operation.
    completed_ledger? =
      complete && record["execution"]["state"] == "completed" &&
        frame["scope"]["scope_version"] == 2

    counts = if frame, do: frame["scope"]["nodes"][root], else: %{}
    attempt = confirmed_attempt(record)

    reference =
      if record do
        %{
          version: 1,
          id: config.id,
          record_id: record["record_id"],
          revision: record["revision"],
          run_id: root,
          attempt_id: attempt
        }
      end

    cost = Usage.estimated_cost(usage)

    failed = Enum.find(steps, &(&1.status == :failed))

    failed_id =
      if failed,
        do: failed.id,
        else: ExAgent.Continuation.Frame.branch_id11(frame, frame["frontier"]["fatal"]["run_id"])

    flow = frame["flow"]

    phase =
      case {state, flow["host_error"]["phase"]} do
        {"failed", "selecting"} -> :select
        {"failed", "merging"} -> if flow["result_omitted"], do: :checkpoint, else: :merge
        {"failed", _} -> :execute
        {state, _} when state in ~w(cancelled expired) -> :open
        _ -> nil
      end

    result = %__MODULE__{
      status:
        cond do
          state in ~w(expired cancelled) -> :cancelled
          complete -> :succeeded
          record && record["execution"]["state"] == "pending" -> :paused
          true -> :failed
        end,
      output: if(complete, do: if(flow, do: flow["result"], else: List.last(steps).output)),
      output_omitted:
        if(flow,
          do: flow["result_omitted"],
          else: (Enum.find(steps, & &1.output_omitted) || %{})[:output_omitted]
        ),
      run_id: root,
      root_run_id: root,
      steps: steps,
      usage: usage,
      usage_status: if(Usage.complete?(usage), do: :complete, else: :partial),
      request_count: counts["requests"] || 0,
      tool_calls: counts["tools"] || 0,
      cost_cents: cost,
      cost_status: if(is_number(cost), do: :known, else: :unknown),
      continuation: reference,
      continuation_checkpoint: if(is_map(pending), do: pending[:token]),
      attempt_id: attempt,
      error_step_id: if(phase == :execute, do: failed_id),
      error_phase: phase
    }

    result =
      if phase == :execute ||
           (frame &&
              ((not completed_ledger? and
                  Enum.any?(frame["scope"]["operations"], &(not &1["complete"]))) or
                 Enum.any?(Map.keys(children), &ToolEvidence.rejected?(frame, &1)))),
         do: partial_usage(result),
         else: result

    if is_map(pending) and not is_nil(pending[:token]) do
      result
      |> Map.put(:max_checkpoint_bytes, pending.max_bytes)
      |> Map.put(:continuation_retention, %{
        record_bytes: pending.record_bytes,
        record_json_bytes: pending.record_json_bytes
      })
      |> Map.put(:effect_attempts, pending.effect_attempts)
      |> Map.put(:historical_uncertainty, pending.historical_uncertainty)
    else
      result
    end
  end

  @doc false
  def terminal(d, record, config) do
    result = project(d, record, config)
    frame = record["execution"]["progress"]["runtime"]

    reason =
      case record["execution"]["state"] do
        "failed" ->
          {:workflow_failed, frame["frontier"]["fatal"]["error"]}

        "expired" ->
          :expired

        "cancelled" ->
          :cancelled
      end

    {:error, %ExAgent.RunError{reason: reason, partial: result}}
  end

  @doc false
  def partial_usage(result),
    do: %{
      result
      | usage: Usage.partial(result.usage),
        usage_status: :partial,
        cost_cents: nil,
        cost_status: :unknown
    }

  defp confirmed_attempt(nil), do: nil

  defp confirmed_attempt(record) do
    record["execution"]["attempt_id"] ||
      record["receipts"]
      |> Map.values()
      |> Enum.filter(&(&1["operation"] == "claim"))
      |> Enum.max_by(& &1["revision"], fn -> %{} end)
      |> Map.get("attempt_id")
  end
end

defimpl Jason.Encoder, for: ExAgent.Coordination.Result do
  def encode(result, opts), do: Jason.Encode.map(Map.from_struct(result), opts)
end
