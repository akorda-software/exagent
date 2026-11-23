defmodule ExAgent.RequestError do
  @moduledoc """
  Structured error returned by providers for transport/API failures.

  A provider model can return `{:error, %ExAgent.RequestError{}}`.
  Match a provider failure from `ExAgent.run/3` as
  `{:error, %ExAgent.RunError{reason: {:model_request_failed, %ExAgent.RequestError{}}}}`.
  `ExAgent.run!/3` raises `ExAgent.UnexpectedModelBehavior` with that run error
  in its `:error` field.

  `transport` identifies a connection failure such as `:econnrefused` or
  `:closed`. In streaming, `:timeout` can also mean the wait for the next
  event expired. A stream can report a transport failure after emitting text.
  `retry_after_ms` is the provider's minimum delay before another attempt, in
  milliseconds, when available on an HTTP error. ReqLLM saturates oversized
  delays at the maximum signed 64-bit integer. Fallback skips that wait.

  `model` carries optional updated live model state from a dispatched request.
  When the request used a Fallback group, that field carries the updated group
  if any candidate reported state. In a RunError's model-request failure,
  `RequestError.model` is nil and the live state is in `RunError.partial.model`.
  The run treats values outside the types of `model` and `partial_response`
  as absent and keeps the provider failure details.
  """
  @enforce_keys [:provider, :reason]
  defstruct [
    :provider,
    :status,
    :reason,
    :body,
    :partial_response,
    :model,
    :transport,
    :retry_after_ms
  ]

  @type t :: %__MODULE__{
          provider: atom(),
          status: pos_integer() | nil,
          reason: atom() | tuple(),
          body: term() | nil,
          partial_response: ExAgent.Message.Response.t() | nil,
          model: struct() | nil,
          transport: atom() | nil,
          retry_after_ms: non_neg_integer() | nil
        }
end

defmodule ExAgent.UnexpectedModelBehavior do
  @moduledoc """
  Raised/returned when the model behaves in a way the loop cannot recover from
  (retries exhausted, no progress, usage limits hit).
  """
  defexception [:message, :error]

  @impl true
  def exception(message) when is_binary(message), do: %__MODULE__{message: message}

  def exception(%ExAgent.RunError{} = error),
    do: %__MODULE__{message: ExAgent.ErrorProjection.message(error.reason), error: error}

  def exception(reason), do: %__MODULE__{message: ExAgent.ErrorProjection.message(reason)}
end

defmodule ExAgent.ModelRetry do
  @moduledoc """
  A tool or output validator can ask the model to correct its input with
  `raise ExAgent.ModelRetry, message: "Use the current code"`. A string
  argument is also accepted. Request a retry only when repeating the
  operation is safe.
  """
  defexception [:message]

  @impl true
  def exception(message: text) when is_binary(text), do: exception(text)
  def exception(message) when is_binary(message), do: %__MODULE__{message: message}
end
