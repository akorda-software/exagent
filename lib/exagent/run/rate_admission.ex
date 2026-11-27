defmodule ExAgent.Run.RateAdmission do
  @moduledoc false
  alias ExAgent.{ExecutionScope, Model, RateLimiter, RequestError}
  alias ExAgent.Compaction.Estimate
  alias ExAgent.Message.{Response, Usage}
  alias ExAgent.Models.Fallback
  alias ExAgent.UsageLimits.Budget
  require Model

  # Reserve the first actual leaf before the scope ledger and durable intent.
  # Fallback consumes the selected path once, then reserves every later leaf.
  def prepare(_, _, nil, nil), do: {:ok, nil}

  def prepare(state, id, name, budget) do
    messages = state.request_messages || state.messages
    scope = state.execution_scope
    params = ExAgent.Run.Output.model_params(%{state.params | deadline: scope.deadline})

    gate = %{
      name: name,
      budget: budget,
      agent: state.agent.name,
      scope: scope,
      id: id,
      input: if(name, do: Estimate.messages(messages) + Estimate.request_parameters(params)),
      output: state.settings.max_tokens,
      permit: nil,
      path: nil,
      fallback?: false
    }

    prepare_first(state.model, messages, state.settings, params, gate)
  end

  defp prepare_first(%Fallback{} = model, messages, settings, params, gate),
    do: Fallback.authorize_first(model, messages, settings, params, gate)

  defp prepare_first(model, _, _, _, gate) do
    with {:ok, permit} <- authorize(gate, model), do: {:ok, %{gate | path: [], permit: permit}}
  end

  defp reserve(%{name: nil}, _model), do: {:ok, nil}

  defp reserve(gate, model) do
    identity = {Model.system(model), Model.model_name(model)}
    mode = if gate.fallback?, do: :immediate, else: :wait
    RateLimiter.reserve(gate.name, identity, gate.input, gate.output, gate.scope.deadline, mode)
  catch
    _, _ -> {:error, {:model_request_failed, RequestError.wrap(:invalid_model_identity)}}
  end

  def discard(nil), do: :ok
  def discard(gate), do: release(gate.permit)

  # Confirm both reservations before the first durable intent.
  def authorize(gate, model) do
    with :ok <- ExAgent.RunStream.check_cancellation(),
         {:ok, quota} <- reserve(gate, model) do
      with :ok <- ExAgent.RunStream.check_cancellation(),
           :ok <- RateLimiter.dispatch(quota),
           :ok <- check_deadline(gate.scope.deadline),
           {:ok, budget} <- reserve_budget(gate, model) do
        permit = {quota, budget}

        case ExAgent.RunStream.check_cancellation() do
          :ok ->
            {:ok, permit}

          error ->
            release(permit)
            error
        end
      else
        error ->
          RateLimiter.release(quota)
          error
      end
    end
  end

  defp reserve_budget(gate, model) do
    labels = Budget.model_labels(gate.budget, model, gate.agent)
    Budget.reserve(gate.budget, gate.id, gate.scope.deadline, nil, labels)
  end

  defp start_attempt(%{permit: {quota, budget} = permit} = gate) do
    with :ok <- ExAgent.RunStream.check_cancellation(),
         :ok <- ExecutionScope.check_reserved_request(gate.scope, gate.id),
         :ok <- check_deadline(gate.scope.deadline),
         :ok <- RateLimiter.started(quota),
         :ok <- Budget.started(budget) do
      {:ok, permit}
    else
      error ->
        release(permit)
        error
    end
  end

  defp check_deadline(nil), do: :ok

  defp check_deadline(deadline) do
    if System.monotonic_time(:millisecond) >= deadline,
      do: {:error, :deadline_exceeded},
      else: :ok
  end

  def sync(model, settings, gate, dispatch) do
    case start_attempt(gate) do
      {:ok, {quota, _} = permit} ->
        try do
          deadline = RateLimiter.attempt_deadline(quota, gate.scope.deadline)
          result = dispatch.(Model.attempt_settings(model, settings, deadline), deadline)
          settle(permit, result)
        after
          release(permit)
        end

      {:error, reason} ->
        {:error, request_error(reason)}
    end
  end

  def stream(model, settings, gate, dispatch) do
    Stream.flat_map([:open], fn _ ->
      case start_attempt(gate) do
        {:ok, {quota, budget} = permit} ->
          deadline = RateLimiter.attempt_deadline(quota, gate.scope.deadline)

          dispatch.(Model.attempt_settings(model, settings, deadline), deadline)
          |> Stream.transform(
            fn -> nil end,
            fn
              {:usage, usage} = event, subtotal when not is_nil(budget) ->
                {[event], Budget.carry_subtotal(usage, subtotal)}

              event, subtotal ->
                {[settle(permit, event, subtotal)], subtotal}
            end,
            fn subtotal ->
              Budget.finish(budget, nil, false, subtotal)
              release(permit)
            end
          )

        {:error, reason} ->
          [{:error, request_error(reason)}]
      end
    end)
  end

  def request_error({:usage_limit_exceeded, :budget_cents, {:retry_after_ms, _}} = reason),
    do: RequestError.wrap(reason, :spend_budget)

  def request_error({:accounting_unavailable, "cost", :budget_unavailable} = reason),
    do: RequestError.wrap(reason, :spend_budget)

  def request_error(reason), do: RequestError.wrap(reason, :rate_limiter)

  defp release(nil), do: :ok

  defp release({quota, budget}) do
    RateLimiter.release(quota)
    Budget.release(budget)
  end

  defp settle(permit, event, subtotal \\ nil)

  defp settle({quota, budget}, {ok, %Response{} = response, model} = terminal, subtotal)
       when ok in [:ok, :response] do
    quota_receipt = RateLimiter.finish(quota, {tokens(response.usage), nil}, response.usage)
    Budget.finish(budget, response.usage, true, subtotal)

    case quota_receipt do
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
         {quota, budget},
         {:error, %RequestError{status: status, retry_after_ms: ms} = error} = terminal,
         subtotal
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

    RateLimiter.finish(quota, {total, hint}, usage)

    case error.partial_response do
      %Response{usage: usage} -> Budget.finish(budget, usage, false, subtotal)
      _ -> Budget.finish(budget, nil, false, subtotal)
    end

    terminal
  end

  defp settle(_, event, _), do: event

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
