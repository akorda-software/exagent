defmodule ExAgent.Coordination.Actors.Budget do
  @moduledoc false

  # Optional per-runtime actor budgets. `:infinity` disables a check, so the
  # defaults never measure a batch or a checkpoint.

  @fields [:max_directives_per_signal, :max_resources, :max_state_bytes]

  def validate!(runtime) do
    Enum.each(@fields, fn field ->
      value = Map.fetch!(runtime, field)

      unless value == :infinity or (is_integer(value) and value >= 0) do
        raise ArgumentError, "actor #{field} must be :infinity or a non-negative integer"
      end
    end)
  end

  @doc "Checks a transition's whole batch before any of its directives runs."
  def check_batch(%{max_directives_per_signal: :infinity, max_resources: :infinity}, _, _),
    do: :ok

  def check_batch(runtime, resources, directives) do
    count = length(directives)

    if over?(count, runtime.max_directives_per_signal),
      do: {:error, {:capacity, :directives, count}},
      else: check_resources(runtime.max_resources, resources, directives)
  end

  @doc "An adoption is bounded by `:max_resources` only, not by the directive budget."
  def check_adoption(runtime, resources, tag),
    do: check_resources(runtime.max_resources, resources, [{:adopt, tag, nil, :stop}])

  # Counts tracked children and sources after each directive, as if every start
  # succeeds. Replacing a source under its tag keeps one tracked entry.
  defp check_resources(:infinity, _resources, _directives), do: :ok

  defp check_resources(limit, resources, directives) do
    held = resources |> Map.keys() |> MapSet.new()

    {_, peak} =
      Enum.reduce(directives, {held, MapSet.size(held)}, fn directive, {held, peak} ->
        held = held_after(directive, held)
        {held, max(peak, MapSet.size(held))}
      end)

    if over?(peak, limit), do: {:error, {:capacity, :resources, peak}}, else: :ok
  end

  defp held_after({:spawn, tag, _, _, _, _, _}, held), do: MapSet.put(held, {:child, tag})
  defp held_after({:spawn_process, tag, _}, held), do: MapSet.put(held, {:child, tag})
  defp held_after({:adopt, tag, _, _}, held), do: MapSet.put(held, {:child, tag})
  defp held_after({:start_source, tag, _, _, _}, held), do: MapSet.put(held, {:source, tag})
  defp held_after({:stop_child, tag}, held), do: MapSet.delete(held, {:child, tag})
  defp held_after({:stop_source, tag}, held), do: MapSet.delete(held, {:source, tag})
  defp held_after(_directive, held), do: held

  @doc "Measures the checkpoint term handed to the writer or returned by the loader."
  def check_state(%{max_state_bytes: :infinity}, _checkpoint), do: :ok

  def check_state(%{max_state_bytes: limit}, checkpoint) do
    bytes = :erlang.external_size(checkpoint)
    if over?(bytes, limit), do: {:error, {:capacity, :state_bytes, bytes}}, else: :ok
  end

  defp over?(value, limit), do: value > limit
end
