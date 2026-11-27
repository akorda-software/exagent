defmodule ExAgent.Server.Request do
  @moduledoc false

  import ExAgent.RuntimeIdentity, only: [generate_id: 1]

  alias ExAgent.{CallTimeout, Options, Retention, ServerCall}
  alias ExAgent.Message.Part.JobNotice
  alias ExAgent.Observability.OpenTelemetry, as: Observability
  alias ExAgent.Server.{Admission, Lifecycle}

  @forwarded_request_options ~w(deps model_settings stream_text tool_call_deltas child_events
                                estimate_cost deadline max_concurrent_requests max_concurrent_tools permissions
                                approve usage_limits)a

  def forwarded_options, do: @forwarded_request_options

  def submit(server, kind, prompt, opts) do
    {timeout, opts} = Keyword.pop(opts, :timeout, CallTimeout.default())
    timeout = CallTimeout.validate!(timeout)
    id = request_id(opts)

    if ExAgent.Continuation.Record.text?(id) do
      request = turn_request(kind, prompt, Keyword.put(opts, :request_id, id))
      call!(server, request, timeout, {:delivery_unconfirmed, id})
    else
      {:error, :invalid_request_id}
    end
  end

  defp turn_request(kind, prompt, opts) do
    if Keyword.has_key?(opts, :idempotency_key),
      do: {:keyed, kind, prompt, opts},
      else: {kind, prompt, opts}
  end

  def options!(opts, allowed) do
    unless Keyword.keyword?(opts), do: raise(ArgumentError, "run options must be a keyword list")

    case Keyword.validate(opts, allowed) do
      {:ok, _} ->
        :ok

      {:error, invalid} ->
        raise ArgumentError, "unknown or duplicate Server request options: #{inspect(invalid)}"
    end

    # Values follow the run boundary. :timeout and :request_id belong to the
    # call, and a nil :message_history keeps the accumulated conversation.
    if Keyword.has_key?(opts, :idempotency_key),
      do: Admission.validate_key!(opts[:idempotency_key])

    run = Keyword.drop(opts, [:timeout, :request_id, :idempotency_key, :queue])

    if Keyword.get(run, :message_history, []) == nil,
      do: ExAgent.run_options!(Keyword.delete(run, :message_history)),
      else: ExAgent.run_options!(run)

    Observability.options(opts)
  end

  # A continuation Server persists :ask decisions for decide/4, so a callback
  # is a configuration error of the call, raised in the caller like the others.
  def approve_admission(state, opts) do
    cond do
      Lifecycle.conversation_draining?(state) ->
        {:error, :unavailable}

      not is_nil(state.continuation_config) and not is_nil(opts[:approve]) ->
        {:error, :approve_with_continuation}

      true ->
        Retention.Subject.open?(state.store, state.agent_id)
    end
  end

  def call!(server, request, timeout, unconfirmed) do
    case ServerCall.call(server, request, timeout, unconfirmed) do
      {:error, :approve_with_continuation} ->
        Options.invalid!(
          "run",
          :approve,
          "no callback on a Server with :continuation, which persists :ask decisions for decide/4"
        )

      reply ->
        reply
    end
  end

  def request_id(opts) do
    opts[:request_id] ||
      if opts[:idempotency_key],
        do: Admission.request_id(opts[:idempotency_key]),
        else: generate_id("req_")
  end

  # Validated multimodal parts are flat maps. Keep their original keys and types in the queue.
  def detach_prompt(parts) when is_list(parts) do
    Enum.map(parts, fn part ->
      Map.new(part, fn {key, value} -> {key, Retention.detach_binary(value)} end)
    end)
  end

  def detach_prompt(%JobNotice{} = notice), do: Retention.detach_slices(notice)
  def detach_prompt(prompt), do: Retention.detach_binary(prompt)

  defp validate_prompt(%JobNotice{follow_up: nil} = notice),
    do: if(JobNotice.valid?(notice), do: {:ok, notice}, else: {:error, :invalid_prompt})

  defp validate_prompt(%JobNotice{}), do: {:error, :invalid_prompt}

  defp validate_prompt(prompt), do: ExAgent.Message.Part.User.normalize_content(prompt)

  def request_admission(state, {prompt, opts}, supplied_id) do
    with :ok <- approve_admission(state, opts),
         :ok <- admission(state, prompt, opts),
         {:ok, _} <- validate_prompt(prompt) do
      valid_request_id(supplied_id)
    end
  end

  def valid_request_id(id) do
    if id in [nil, false] or ExAgent.Continuation.Record.text?(id),
      do: :ok,
      else: {:error, :invalid_request_id}
  end

  def admission(state, prompt, opts) do
    history = Keyword.get(opts, :message_history) || state.history

    with :ok <- ExAgent.Retention.usage_error(state.usage),
         :ok <- size_limit({prompt, opts}, state.max_input_bytes, :input_too_large),
         do: size_limit(history, state.max_history_bytes, :history_too_large)
  end

  def size_limit(value, limit, reason) do
    bytes = :erlang.external_size(value)
    if bytes <= limit, do: :ok, else: {:error, {reason, %{bytes: bytes, limit: limit}}}
  end

  def turn_key({expires, id}), do: {expires, Retention.detach_binary(id)}
  def turn_key(nil), do: nil
end
