defmodule ExAgent.FlowRuntimeFixture do
  alias ExAgent.Coordination.Flow
  alias ExAgent.DelegationRuntimeFixture

  defmodule FatalAfter do
    use ExAgent.Capability
    defstruct []
    def after_tool_call(_, _, _, _), do: raise("confirmed A wrapper failure")
  end

  def host(path, fresh? \\ false) do
    {sequence, catalog} = DelegationRuntimeFixture.host(path, fresh?)
    [a | rest] = sequence.steps
    # First in the list, so its after hook runs last (after hooks run in reverse).
    a = %{a | agent: %{a.agent | capabilities: [%FatalAfter{} | a.agent.capabilities]}}

    {:ok, flow} =
      Flow.new(
        id: "flow-vm",
        version: "1",
        kind: :parallel,
        max_concurrency: 3,
        failure_policy: :collect,
        branches: [a | rest]
      )

    {flow, catalog}
  end
end
