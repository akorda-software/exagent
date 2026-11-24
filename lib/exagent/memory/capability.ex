defmodule ExAgent.Memory.Capability do
  @moduledoc false
  # Built only by ExAgent.Memory.capability/2: the memory tool and, when
  # enabled, the scope's memory rendered as instructions once per run attempt.

  use ExAgent.Capability

  @enforce_keys [:memory, :scope, :tool, :preload]
  defstruct @enforce_keys

  @impl true
  def tools(%__MODULE__{tool: tool}), do: [tool]

  @impl true
  def instructions(%__MODULE__{preload: nil}, _ctx), do: nil

  def instructions(%__MODULE__{memory: memory, scope: scope, preload: preload}, ctx),
    do: ExAgent.Memory.preload_instructions(memory, scope, preload, ctx)
end
