defmodule ExAgent.Session.Participant do
  @moduledoc stability: :stable
  @moduledoc """
  A member of an `ExAgent.Session`: either an `:agent` (typically backed by an
  `ExAgent.Server`) or a `:human` (a real person driving via LiveView/a channel).

  **Stability — Stable.**

  Participants are identified by their `id`. A session with a Store accepts
  integers and valid UTF-8 strings. A session without a Store accepts any
  non-`nil` term. The built-in turn policies compare IDs exactly, like map
  keys. For example, `1` and `1.0` can identify two different participants
  in a session without a Store.
  For agents, `ref` may hold a pid / registered name / app-defined handle so the
  host app can drive the agent when its turn comes. For `ExAgent.Session.chat/4`,
  set `ref` to the agent definition.
  """

  @type kind :: :agent | :human

  defstruct [:id, :kind, :ref, metadata: %{}]

  @type t :: %__MODULE__{
          id: term(),
          kind: kind(),
          ref: term(),
          metadata: map()
        }

  @doc "Build a participant from opts (`:id` required, `:kind` defaults to `:human`)."
  @spec new(keyword()) :: t()
  def new(opts) do
    opts =
      ExAgent.Options.validate!(
        opts,
        "Session.Participant",
        [:id, :ref, :metadata, kind: :human],
        [:id]
      )

    struct!(__MODULE__, opts)
  end
end
