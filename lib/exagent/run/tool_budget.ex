defmodule ExAgent.Run.ToolBudget do
  @moduledoc false

  alias ExAgent.{CallTimeout, ExecutionScope}
  alias ExAgent.Run.ToolBatch
  alias ExAgent.Tool.Identity
  alias ExAgent.UsageLimits.Budget

  def required?(tool, run) do
    tool.reservation_cents != nil and ExecutionScope.spend_budget(run.execution_scope) != nil
  end

  def reserve(tool, run, call) do
    if required?(tool, run) do
      scope = run.execution_scope

      deadline =
        min(scope.deadline || :infinity, CallTimeout.deadline(ToolBatch.remaining_tool_time()))

      id = Identity.call_ref(run.run_id, run.model_request_id, call.tool_call_id)
      labels = %{"agent" => run.agent.name, "kind" => "tool"}

      Budget.reserve(
        ExecutionScope.spend_budget(scope),
        id,
        deadline,
        tool.reservation_cents,
        labels
      )
    else
      {:ok, nil}
    end
  end

  def invoke(nil, execute), do: execute.()

  def invoke(hold, execute) do
    :ok = Budget.started(hold)
    outcome = execute.()
    part = elem(outcome, 0)
    Budget.finish(hold, part.usage, part.status in [:succeeded, :tool_error], nil)
    outcome
  end

  defdelegate release(hold), to: Budget
end
