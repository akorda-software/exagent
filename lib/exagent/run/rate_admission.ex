defmodule ExAgent.Run.RateAdmission do
  @moduledoc false
  alias ExAgent.{ExecutionScope, Model, RateLimiter, RequestError}
  alias ExAgent.Compaction.Estimate
  alias ExAgent.Message.{Response, Usage}
  alias ExAgent.Models.Fallback
  require Model

  # Reserve the first actual leaf before the scope ledger and durable intent.
  # Fallback consumes the selected path once, then reserves every later leaf.
  def prepare(_, _, nil), do: {:ok, nil}

  def prepare(state, id, name) do
    messages = state.request_messages || state.messages
    scope = state.execution_scope
    params = ExAgent.Run.Output.model_params(%{state.params | deadline: scope.deadline})

    gate = %{
      name: name,
      scope: scope,
      id: id,
      input: Estimate.messages(messages) + Estimate.request_parameters(params),
      output: state.settings.max_tokens,
      permit: nil,
      path: nil
    }

    with {:ok, leaf, path} <- first(state.model, messages, state.settings, params, scope.deadline),
         {:ok, permit} <- authorize(gate, leaf) do
      {:ok, %{gate | path: path, permit: permit}}
    end
  end

  defp first(%Fallback{} = model, messages, settings, params, deadline) do
    case Fallback.first_candidate(model, messages, settings, params, deadline) do
      :expired -> {:error, :deadline_exceeded}
      {:error, reason} -> {:selection_error, RequestError.wrap(reason)}
      selected -> selected
    end
  end

  defp first(model, _, _, _, _), do: {:ok, model, []}

  defp reserve(gate, model) do
    identity = {Model.system(model), Model.model_name(model)}
    RateLimiter.reserve(gate.name, identity, gate.input, gate.output, gate.scope.deadline)
  catch
    _, _ -> {:error, {:model_request_failed, RequestError.wrap(:invalid_model_identity)}}
  end

  def discard(nil), do: :ok
  def discard(gate), do: RateLimiter.release(gate.permit)

  # The quota ACK can block or the limiter can restart. Finish this handshake
  # before the first durable intent; a granted first permit survives a restart.
  defp authorize(gate, model) do
    with {:ok, permit} <- reserve(gate, model) do
      with :ok <- ExAgent.RunStream.check_cancellation(),
           :ok <- RateLimiter.dispatch(permit),
           :ok <- check_deadline(gate.scope.deadline) do
        {:ok, permit}
      else
        error ->
          RateLimiter.release(permit)
          error
      end
    end
  end

  defp start_attempt(model, gate) do
    reservation = if gate.path == [], do: {:ok, gate.permit}, else: authorize(gate, model)

    with {:ok, permit} <- reservation do
      with :ok <- ExAgent.RunStream.check_cancellation(),
           :ok <- ExecutionScope.check_reserved_request(gate.scope, gate.id),
           :ok <- check_deadline(gate.scope.deadline),
           :ok <- RateLimiter.started(permit) do
        {:ok, permit}
      else
        error ->
          RateLimiter.release(permit)
          error
      end
    end
  end

  defp check_deadline(nil), do: :ok

  defp check_deadline(deadline) do
    if System.monotonic_time(:millisecond) >= deadline,
      do: {:error, :deadline_exceeded},
      else: :ok
  end

  def sync(model, settings, gate, dispatch) do
    case start_attempt(model, gate) do
      {:ok, permit} ->
        try do
          deadline = RateLimiter.attempt_deadline(permit, gate.scope.deadline)
          result = dispatch.(Model.attempt_settings(model, settings, deadline), deadline)
          settle(permit, result)
        after
          RateLimiter.release(permit)
        end

      {:error, reason} ->
        {:error, RequestError.wrap(reason, :rate_limiter)}
    end
  end

  def stream(model, settings, gate, dispatch) do
    Stream.flat_map([:open], fn _ ->
      case start_attempt(model, gate) do
        {:ok, permit} ->
          deadline = RateLimiter.attempt_deadline(permit, gate.scope.deadline)

          dispatch.(Model.attempt_settings(model, settings, deadline), deadline)
          |> Stream.transform(
            fn -> permit end,
            fn event, permit ->
              {[settle(permit, event)], permit}
            end,
            &RateLimiter.release/1
          )

        {:error, reason} ->
          [{:error, RequestError.wrap(reason, :rate_limiter)}]
      end
    end)
  end

  defp settle(permit, {ok, %Response{} = response, model} = terminal)
       when ok in [:ok, :response] do
    case RateLimiter.finish(permit, {tokens(response.usage), nil}, response.usage) do
      {:error, :deadline_exceeded} when Model.complete_finish?(response.finish_reason) ->
        {:error,
         %RequestError{
           provider: :rate_limiter,
           reason: :deadline_exceeded,
           partial_response: response,
           model: model
         }}

      _ ->
        terminal
    end
  end

  defp settle(
         permit,
         {:error, %RequestError{status: status, retry_after_ms: ms} = error} = terminal
       ) do
    hint = if status in [429, 503] and is_integer(ms) and ms >= 0, do: ms

    {total, usage} =
      case {error.reason, error.partial_response} do
        {:context_overflow, %Response{usage: usage}} ->
          {rejection_tokens(usage), usage}

        {{:incomplete_response, _}, %Response{usage: usage}} ->
          {tokens(usage), usage}

        _ ->
          {nil, nil}
      end

    RateLimiter.finish(permit, {total, hint}, usage)
    terminal
  end

  defp settle(_, event), do: event

  defp rejection_tokens(%Usage{accounting: %{"source" => "req_llm"}} = usage) do
    if Usage.validate(usage) == :ok do
      case Usage.detail(usage, "total_tokens") do
        total when is_integer(total) and total >= 0 ->
          total

        _ ->
          rejection_dimensions(
            usage.accounting["input_semantics"],
            Usage.available_measurements(usage)
          )
      end
    end
  end

  defp rejection_tokens(usage), do: tokens(usage)

  defp rejection_dimensions("exclusive_cache", %{
         input_tokens: input,
         output_tokens: output,
         cache_read_tokens: read,
         cache_write_tokens: write
       }) do
    input + output + read + write
  end

  defp rejection_dimensions("inclusive", %{input_tokens: input, output_tokens: output}),
    do: input + output

  defp rejection_dimensions(_, _), do: nil

  defp tokens(%Usage{} = usage) do
    with :ok <- Usage.validate(usage),
         %{input_tokens: input, output_tokens: output} <- Usage.available_measurements(usage) do
      input + output
    else
      _ -> nil
    end
  end

  defp tokens(_), do: nil
end
