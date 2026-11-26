defmodule ExAgent.Memory.Capability do
  @moduledoc false
  # Built only by ExAgent.Memory.capability/2. Preload is attempt-local.

  use ExAgent.Capability

  alias ExAgent.Memory
  alias ExAgent.Message.{Part, Request}

  @enforce_keys [:memory, :scope, :tool, :preload]
  defstruct @enforce_keys

  @impl true
  def tools(%__MODULE__{tool: tool}), do: [tool]

  @impl true
  def instructions(%__MODULE__{preload: {:system, _}} = cap, ctx), do: preload(cap, ctx)
  def instructions(%__MODULE__{}, _ctx), do: nil

  def preload(%__MODULE__{memory: memory, scope: scope, preload: preload}, ctx),
    do: Memory.preload_attempt(memory, scope, preload, ctx)

  def preloads?(%__MODULE__{preload: {_, _}}), do: true
  def preloads?(_), do: false

  def projection_policy(%__MODULE__{tool: tool, preload: nil}), do: [tool.name, "off"]

  def projection_policy(%__MODULE__{tool: tool, preload: {mode, {bytes, ranks}}}) do
    paths = ranks |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&elem(&1, 0))
    [tool.name, Atom.to_string(mode), bytes, paths]
  end

  def project(messages, []), do: messages

  def project(messages, data) do
    # Keep the last input and its memory in the same exchange for compactors.
    # Never insert a user part into a tool return or edit an earlier turn.
    {later, active} =
      messages
      |> Enum.reverse()
      |> Enum.split_while(fn
        %Request{parts: parts} -> not Enum.any?(parts, &Part.turn_input?/1)
        _ -> true
      end)

    case active do
      [%Request{parts: parts} = request | earlier] ->
        {leading, input} = Enum.split_while(parts, &(not Part.turn_input?(&1)))
        request = %{request | parts: leading ++ data ++ input}
        Enum.reverse(earlier, [request | Enum.reverse(later)])

      [] ->
        messages
    end
  end
end
