defmodule ExAgent.ServerPersistence do
  @moduledoc false

  # The `:persistence` map of Server and Session health and terminal events:
  #
  #   %{mode: :disabled | :snapshot | :atomic, status: :confirmed | :unconfirmed,
  #     revision: non_neg_integer() | nil, error: map() | nil}
  #
  # `revision` refers to the state observed by health or reported by the event.
  # While `status` is `:unconfirmed`, the Store may hold an earlier revision and
  # `error` projects the CheckpointError of the failed save.
  alias ExAgent.{CheckpointError, Event, RuntimeCheckpoint}

  def snapshot(state) do
    health = RuntimeCheckpoint.health(state)

    %{
      mode: if(health.status == :disabled, do: :disabled, else: :snapshot),
      status: if(health.status == :unconfirmed, do: :unconfirmed, else: :confirmed),
      revision: health.revision,
      error: health.error
    }
  end

  def atomic(revision, nil),
    do: %{mode: :atomic, status: :confirmed, revision: revision, error: nil}

  def atomic(revision, %CheckpointError{} = error),
    do: %{mode: :atomic, status: :unconfirmed, revision: revision, error: project(error)}

  defp project(error),
    do:
      error
      |> Event.error_payload()
      |> Map.take([:type, :operation, :reason, :diagnostic, :revision])
end
