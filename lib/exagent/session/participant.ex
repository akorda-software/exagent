defmodule ExAgent.Session.Participant do
  @moduledoc """
  A member of an `ExAgent.Session`: either an `:agent` (typically backed by an
  `ExAgent.Server`) or a `:human` (a real person driving via LiveView/a channel).

  Participants are identified by their `id`. A session with a Store accepts
  integers and valid UTF-8 strings. A session without a Store accepts any
  non-`nil` term. The built-in turn policies compare IDs exactly, like map
  keys. For example, `1` and `1.0` can identify two different participants
  in a session without a Store.
  For agents, `ref` may hold a pid / registered name / app-defined handle so the
  host app can drive the agent when its turn comes. ExAgent itself never assumes
  a particular `ref` shape — the Session is agnostic.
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
  def new(opts) when is_list(opts) do
    id = Keyword.fetch!(opts, :id)

    %__MODULE__{
      id: id,
      kind: Keyword.get(opts, :kind, :human),
      ref: Keyword.get(opts, :ref),
      metadata: Keyword.get(opts, :metadata, %{})
    }
  end
end
