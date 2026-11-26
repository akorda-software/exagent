defmodule ExAgent.Continuation.MemoryPolicy do
  @moduledoc false

  alias ExAgent.Continuation.{Outcome, Record}
  alias ExAgent.Memory.Capability
  alias ExAgent.Run.Handoff

  @version 1
  @changed {:error, :continuation_definition_changed}

  def put(frame, %{continuation_version: version}) when version in [10, 11], do: frame

  def put(frame, %{continuation_memory_policy: :new} = state),
    do: put_policy(frame, policy(Handoff.agent(state)))

  def put(frame, state), do: put_policy(frame, state.continuation_memory_policy)

  defp put_policy(frame, nil), do: frame
  defp put_policy(frame, policy), do: Map.put(frame, "memory_preload", policy)

  def valid?(%{"memory_preload" => %{"version" => @version, "hash" => hash} = policy}),
    do: map_size(policy) == 2 and Outcome.hash?(hash)

  def valid?(frame), do: not Map.has_key?(frame, "memory_preload")

  def verify(agent, %{"memory_preload" => stored}) do
    if policy(agent) === stored, do: {:ok, stored}, else: @changed
  end

  # Prior records bound the tool and the host references only. Preserve that
  # shape for the remainder of the run, including a retry of its exact intent.
  def verify(_agent, _frame), do: {:ok, nil}

  defp policy(agent) do
    # Bind an empty policy too. An absent field is reserved for legacy frames.
    {:ok, hash} = Record.digest(descriptor(agent) || [[], []])
    %{"version" => @version, "hash" => hash}
  end

  # Include every destination under its declared route. Tool execution
  # identity, scope selectors and backend config keep their existing bindings.
  defp descriptor(agent) do
    local = for %Capability{} = cap <- agent.capabilities, do: Capability.projection_policy(cap)

    destinations =
      for target <- agent.handoffs, policies = descriptor(target.agent), not is_nil(policies) do
        [target.id, policies]
      end

    if local != [] or destinations != [], do: [local, destinations]
  end

  def preserve(_, :delete, _), do: :ok
  def preserve(_, _, "start"), do: :ok

  def preserve(previous, current, _) do
    case previous["execution"]["progress"]["runtime"] do
      %{"frame_version" => 3} = before ->
        after_frame = current["execution"]["progress"]["runtime"]

        if before["memory_preload"] === after_frame["memory_preload"] and
             Enum.all?(before["children"] || %{}, fn {id, node} ->
               node["frame"]["memory_preload"] ===
                 after_frame["children"][id]["frame"]["memory_preload"]
             end),
           do: :ok,
           else: @changed

      _ ->
        :ok
    end
  end
end
