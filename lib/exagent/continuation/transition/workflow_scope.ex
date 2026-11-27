defmodule ExAgent.Continuation.Transition.WorkflowScope do
  @moduledoc false

  alias ExAgent.Continuation.{Frame, ToolEvidence}

  def root10(r), do: r["execution"]["progress"]["runtime"]

  def put_root10(r, root) do
    root = Frame.with_scope(root, root["scope"])

    root =
      update_in(root, ["children"], fn children ->
        Map.new(children, fn {id, child} ->
          {id, put_in(child, ["snapshot", "usage"], Frame.usage10(root["scope"], id))}
        end)
      end)

    put_in(r, ["execution", "progress", "runtime"], root)
  end

  def tool_contribution10(root, p, effect, usage) do
    run = p["run_id"]

    contribution10(
      %{
        "id" => ToolEvidence.scope_usage_id(run, p["request_id"], p["call_id"], effect),
        "run_id" => run,
        "usage" => nil,
        "terminal_usage" => nil,
        "complete" => false,
        "ancestors" => Map.new(ancestors10(root["scope"], run), &{&1, nil})
      },
      usage,
      false
    )
  end

  def contribution10(operation, usage, confirmed_nil) do
    alias ExAgent.Message.Usage

    if not is_nil(usage) do
      :ok = Usage.validate(usage)
      :ok = ExAgent.Retention.usage_error(usage)
    end

    data = if is_nil(usage), do: nil, else: Usage.to_map(Usage.qualify(usage))

    %{
      operation
      | "usage" => data,
        "terminal_usage" => data,
        "complete" => if(is_nil(usage), do: confirmed_nil, else: Usage.complete?(usage)),
        "ancestors" => Map.new(operation["ancestors"], fn {id, _} -> {id, data} end)
    }
  end

  # Retrospective thresholds use the existing pure checks. Already admitted
  # requests/tools are never readmitted when confirming outcomes or wrappers.
  def resources10(root, run, admission) do
    alias ExAgent.UsageLimits

    Enum.each(ancestors10(root["scope"], run), fn id ->
      limits = ExAgent.Continuation.Authority.limits_load(limits10(root, id))
      node = root["scope"]["nodes"][id]
      {:ok, usage} = ExAgent.Continuation.ScopeLedger.usage(root["scope"], id)

      check = if admission == :request, do: limits, else: %{limits | request_limit: nil}
      :ok = UsageLimits.check_ledger_request(check, usage, node["requests"])

      case admission do
        {:batch, count} -> :ok = UsageLimits.check_tool_calls(limits, node["tools"], count)
        :reserved -> :ok = UsageLimits.check_tool_calls(limits, node["tools"], 0)
        :request -> :ok
      end

      if limits.accounting == :estimated and UsageLimits.metric_limits?(limits) do
        true =
          Enum.any?(ancestors10(root["scope"], id), fn ancestor ->
            is_integer(limits10(root, ancestor)["request_limit"])
          end)
      end
    end)

    :ok
  end

  defp limits10(root, id),
    do:
      if(id == root["run_id"],
        do: root["authority"][id]["usage"],
        else: root["children"][id]["frame"]["limits"]["usage"]
      )

  def ancestors10(scope, id) do
    case scope["nodes"][id]["parent_run_id"] do
      nil -> [id]
      parent -> ancestors10(scope, parent) ++ [id]
    end
  end

  def count10(scope, ids, field, count),
    do: Enum.reduce(ids, scope, fn id, s -> update_in(s, ["nodes", id, field], &(&1 + count)) end)
end
