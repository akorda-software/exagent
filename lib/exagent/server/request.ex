defmodule ExAgent.Server.Request do
  @moduledoc false

  import ExAgent.RuntimeIdentity, only: [generate_id: 1]

  alias ExAgent.{CallTimeout, Options, Retention, ServerCall}
  alias ExAgent.Continuation.Capabilities
  alias ExAgent.Message.Part.JobNotice
  alias ExAgent.Observability.OpenTelemetry, as: Observability
  alias ExAgent.Run.Config
  alias ExAgent.Server.{AcceptedRows, Admission, Lifecycle}

  @forwarded_request_options ~w(deps model_settings stream_text tool_call_deltas child_events
                                estimate_cost deadline max_concurrent_requests max_concurrent_tools permissions
                                approve usage_limits)a
  @turn_output_options Config.output_override_options()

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

    run =
      Keyword.drop(opts, [:timeout, :request_id, :idempotency_key, :queue | @turn_output_options])

    if Keyword.get(run, :message_history, []) == nil,
      do: ExAgent.run_options!(Keyword.delete(run, :message_history)),
      else: ExAgent.run_options!(run)

    Observability.options(opts)
  end

  def output_override_available(state) do
    if state.continuation_config || state.catalog,
      do: Capabilities.reject(:output_override),
      else: :ok
  end

  def output_override_available(state, opts) do
    if Config.output_override?(opts), do: output_override_available(state), else: :ok
  end

  def turn_label(:chat), do: "Server.chat"
  def turn_label(:regenerate), do: "Server.regenerate"
  def turn_label(_), do: "Server.send_message"

  def turn_output(state, agent, opts, label) do
    if Config.output_override?(opts) do
      with :ok <- output_override_available(state) do
        {effective, _} = Config.output_override!(agent, opts, label)

        if state.output_guarded? or not AcceptedRows.guarded_definition?(effective),
          do: {:ok, effective},
          else: {:error, {:unsupported, :output_override_unguarded}}
      end
    else
      {:ok, agent}
    end
  rescue
    error in ArgumentError ->
      {:error, {:invalid_output_override, Exception.message(error)}}
  catch
    _, _ ->
      {:error, {:invalid_output_override, "#{label}: could not validate the output definition"}}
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

      {:error, {:invalid_output_override, message}} ->
        raise ArgumentError, message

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

  def request_admission(state, {prompt, opts}, supplied_id, kind) do
    with :ok <- approve_admission(state, opts),
         :ok <- admission(state, prompt, opts),
         {:ok, _agent} <-
           turn_output(state, %{state.agent | model: state.model}, opts, turn_label(kind)),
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
