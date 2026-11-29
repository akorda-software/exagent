defmodule ExAgent.RequestError do
  @moduledoc stability: :stable
  @moduledoc """
  Structured error returned by providers for transport/API failures.

  **Stability — Stable.**

  A provider model can return `{:error, %ExAgent.RequestError{}}`.
  Match a provider failure from `ExAgent.run/3` as
  `{:error, %ExAgent.RunError{reason: {:model_request_failed, %ExAgent.RequestError{}}}}`.
  `ExAgent.run!/3` raises that `ExAgent.RunError`.

  `reason: :context_overflow` means the provider explicitly rejected the
  request because the context exceeded its window. Custom adapters can return
  this reason and attach available usage in `partial_response`.

  Inside a run, every model failure has this shape, also one reported by the
  continuation preflight `validate_resume/4` of a persisted run, except a
  missing callback (`:model_continuation_preflight_required`) or one that broke
  its contract (`:invalid_model_continuation_preflight`). A reason a custom model
  returns outside this struct (`{:error, :busy}`), an exception it raises and
  the dispatcher's own failures (`{:unsupported, :streaming}`,
  `:incomplete_stream`, `:invalid_stream_event`,
  `:invalid_model_result`, `:invalid_model_identity`) arrive wrapped
  with `provider: nil`; Fallback's own failures use `provider: :fallback`. A
  continuation history that belongs to another target, routing or mode is
  `reason: {:continuation_mismatch, :target | :routing | :mode}`.

  A ReqLLM audio attachment larger than 1 MiB decoded fails before transport
  with `reason: {:attachment_limit, :audio}`. The profile, catalogue and MIME
  checks for audio use `reason: {:unsupported, :modality}`.

  A provider file reference on a model or Fallback leaf of another provider
  fails before dispatch with `reason: :file_reference_provider_mismatch`.
  An unqualified transport, profile or MIME fails with
  `reason: {:unsupported, :file_reference}`. For these admission failures,
  `details` contains the model's `:provider` string and its zero-based
  `:leaf_index` in Fallback traversal order. A single model has index 0.
  Malformed reference metadata
  in a model request projection fails with `reason: :invalid_file_reference`.

  An adapter reports a terminal response that is not `:stop` or `:tool_calls`
  as `reason: {:incomplete_response, finish_reason}` with the response in
  `partial_response`; the run turns it into
  `RunError.reason = {:incomplete_response, finish_reason}`.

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
    :details,
    :body,
    :partial_response,
    :model,
    :transport,
    :retry_after_ms
  ]

  @type t :: %__MODULE__{
          provider: atom() | nil,
          status: pos_integer() | nil,
          reason: term(),
          details: map() | nil,
          body: term() | nil,
          partial_response: ExAgent.Message.Response.t() | nil,
          model: struct() | nil,
          transport: atom() | nil,
          retry_after_ms: non_neg_integer() | nil
        }

  # The single shape of a model failure: keep a RequestError, wrap anything else.
  @doc false
  def wrap(error, provider \\ nil)
  def wrap(%__MODULE__{} = error, _provider), do: error
  def wrap(reason, provider), do: %__MODULE__{provider: provider, reason: reason}
end

defmodule ExAgent.RunPaused do
  @moduledoc stability: :stable
  @moduledoc """
  Raised by `ExAgent.run!/3` when the run paused for a persisted approval.

  **Stability — Stable.**

  A pause is not a failure: `ExAgent.run/3` returns it as
  `{:ok, %{status: :paused}}`. `run!/3` promises the output and there is none
  yet, so it raises this exception. `result` is that paused result carrying
  `result.continuation`. Record each pending approval or deferred result with
  `ExAgent.Continuation.decide/4` or `ExAgent.Continuation.supply_result/4`,
  then resume with `ExAgent.resume/3` using the **new** ready reference
  returned in that reply (not the replaced pause reference).
  """
  @enforce_keys [:result]
  defexception [:result]

  @type t :: %__MODULE__{result: map()}

  @impl true
  def message(%__MODULE__{}),
    do: "ExAgent run paused for approval; resume it with ExAgent.resume/3"
end

defmodule ExAgent.ModelRetry do
  @moduledoc stability: :stable
  @moduledoc """
  A tool or output validator can ask the model to correct its input with
  `raise ExAgent.ModelRetry, message: "Use the current code"`. A string
  argument is also accepted. Request a retry only when repeating the
  operation is safe. Raise it; returning the struct, alone or in
  `{:error, _}`, is an invalid result. A tool can also return
  `{:retry, message}`.

  **Stability — Stable.**
  """
  defexception [:message]

  @impl true
  def exception(message: text) when is_binary(text), do: exception(text)
  def exception(message) when is_binary(message), do: %__MODULE__{message: message}
end
