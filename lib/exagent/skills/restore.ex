defmodule ExAgent.Skills.Restore do
  @moduledoc stability: :stable
  @moduledoc """
  Capability that restores loaded skills removed from the request projection.

  **Stability — Stable.**

  `ExAgent.new/1` appends it after the agent's own capabilities when `:skills` is
  set (see `ExAgent.Skills`), so it runs after compaction. When an earlier
  capability left request messages (`ExAgent.ModelRequest`) that no longer
  contain a loaded skill's `load_skill` result, it inserts those results again
  as one user-level message after any leading instructions-only messages.
  When the request messages still hold every loaded result it does nothing.
  The canonical history is never changed, and the restored text is not
  counted by a compaction threshold that ran before it.
  """

  use ExAgent.Capability

  alias ExAgent.Compaction.Projection
  alias ExAgent.Message.{Part, Request}

  @impl true
  def before_model_request(_restore, req, _ctx) do
    # Compared by returned content, so a capability that rewrites call
    # arguments in the projection does not cause repeated restores.
    present =
      for %Request{parts: parts} <- req.messages,
          %Part.ToolReturn{tool_name: "load_skill", content: content} <- parts,
          into: MapSet.new(),
          do: content

    case Enum.reject(ExAgent.Skills.loaded_returns(req.history), &(elem(&1, 1) in present)) do
      [] ->
        {:ok, req}

      missing ->
        text =
          "Skills loaded earlier in this conversation (restored after context " <>
            "compaction; their instructions still apply):\n\n" <>
            Enum.map_join(missing, "\n\n", &elem(&1, 1))

        {:ok, %{req | messages: Projection.insert_context(req.messages, text)}}
    end
  end
end
