defmodule ExAgent.Skills.Gate do
  @moduledoc stability: :stable
  @moduledoc """
  Capability that contributes the skills' tools and offers a skill's own tools
  only after the skill is loaded.

  **Stability — Stable.**

  `ExAgent.new/1` places it before the agent's own capabilities when `:skills`
  is set (see `ExAgent.Skills`). Its `c:ExAgent.Capability.tools/1` adds
  `load_skill`, `read_skill_file` (when a skill has files) and the skills'
  tools to the agent's inventory. Before each model request it omits every
  gated tool from the offered tools until one of its skills has been loaded
  successfully in the conversation.

  Unlocking a tool changes the prefix of a ReqLLM model with
  `reasoning_binding: :prefix`. The adapter retires affected reasoning and
  emits `[:exagent, :model, :reasoning_prefix, :reset]`.

  Its `c:ExAgent.Capability.instructions/2` adds one constant line pointing at
  `load_skill`. The catalog stays in the tool description, but an agent
  instruction that restrains tool use can otherwise outweigh it (GPT-6 Luna
  answered a matching request without loading the skill).

  Omitted tools are not executable for that request. Capabilities that run later
  can still remove tools, so the gate is a disclosure mechanism, not a security
  boundary; use `ExAgent.Permissions` for authority.
  """

  use ExAgent.Capability

  @enforce_keys [:gates]
  defstruct [:gates, tools: []]

  @typedoc "Gated tool name => names of the skills that unlock it, plus the tools it contributes."
  @type t :: %__MODULE__{gates: %{String.t() => [String.t()]}, tools: [ExAgent.Tool.t()]}

  @instruction "Skills are available through the load_skill tool: when a request matches " <>
                 "a skill's description, load that skill before answering."

  @doc false
  def instruction, do: @instruction

  @impl true
  def tools(%__MODULE__{tools: tools}), do: tools

  @impl true
  def instructions(%__MODULE__{}, _ctx), do: @instruction

  @impl true
  def before_model_request(%__MODULE__{gates: gates}, req, _ctx) when map_size(gates) > 0 do
    loaded = ExAgent.Skills.loaded(req.history)
    open? = fn name -> Enum.any?(Map.fetch!(gates, name), &(&1 in loaded)) end

    {:ok,
     %{
       req
       | tools: Enum.reject(req.tools, &(Map.has_key?(gates, &1.name) and not open?.(&1.name)))
     }}
  end

  def before_model_request(_gate, req, _ctx), do: {:ok, req}
end
