defmodule ExAgent.RunError do
  @moduledoc """
  An operational run failure with the last confirmed execution state.

  `reason` retains the underlying error category; `partial` has the same fields
  as a successful run result, with `output: nil` and a failed/cancelled status.
  Incomplete model output is in `partial.pending_response`, never executable
  conversation history. Preserving progress does not make replay idempotent.

  After a failed model request, use `partial.model` for the live model state.
  The `RequestError` in `reason` carries the diagnostic with its `model` field nil.

  The partial model is a live runtime value and may contain credentials. Use
  the message/snapshot codecs rather than exporting this struct as JSON.
  """
  alias ExAgent.Message.{Part, Request}

  @enforce_keys [:reason, :partial]
  defstruct [:reason, :partial]

  @type t :: %__MODULE__{reason: term(), partial: map()}

  @doc false
  def unconfirmed_effect?(%__MODULE__{partial: %{new_messages: messages}})
      when is_list(messages) do
    not List.improper?(messages) and
      Enum.any?(messages, fn
        %Request{parts: parts} when is_list(parts) ->
          not List.improper?(parts) and
            Enum.any?(parts, &match?(%Part.ToolReturn{status: :unknown}, &1))

        _ ->
          false
      end)
  end

  def unconfirmed_effect?(_), do: false
end
