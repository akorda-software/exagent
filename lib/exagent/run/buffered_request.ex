defmodule ExAgent.Run.BufferedRequest do
  @moduledoc false

  alias ExAgent.{CallTimeout, ExecutionScope, RateLimiter, RunStream}
  alias ExAgent.UsageLimits.Budget

  def execute(config, deadline, scope, request_id, agent, dispatch) do
    with :ok <- ready(scope, deadline),
         :ok <- ExecutionScope.check_normalized_tokens(scope),
         {:ok, quota} <- reserve_quota(config, deadline) do
      try do
        deadline = RateLimiter.attempt_deadline(quota, deadline)
        budget = ExecutionScope.spend_budget(scope, config.spend_budget)

        with :ok <- RateLimiter.dispatch(quota),
             :ok <- ready(scope, deadline),
             {:ok, hold} <- reserve_budget(budget, config, agent, request_id, deadline) do
          dispatch_reserved(scope, deadline, quota, hold, dispatch)
        end
      after
        RateLimiter.release(quota)
      end
    end
  end

  defp reserve_budget(nil, _config, _agent, _id, _deadline), do: {:ok, nil}

  defp reserve_budget(budget, config, agent, id, deadline) do
    labels = %{
      "agent" => agent,
      "model" => config.model.id,
      "kind" => Atom.to_string(config.operation)
    }

    Budget.reserve(budget, id, deadline, nil, labels)
  end

  def ready(scope, deadline) do
    with :ok <- RunStream.check_cancellation(),
         :ok <- ExecutionScope.check_lease(scope) do
      if CallTimeout.remaining(deadline) > 0, do: :ok, else: {:error, :deadline_exceeded}
    else
      _ -> {:error, :cancelled}
    end
  end

  defp reserve_quota(%{rate_limiter: nil}, _deadline), do: {:ok, nil}

  defp reserve_quota(config, deadline) do
    identity = {Atom.to_string(config.model.provider), config.model.id}
    RateLimiter.reserve(config.rate_limiter, identity, config.estimated_tokens, 0, deadline)
  end

  defp dispatch_reserved(scope, deadline, quota, hold, dispatch) do
    with :ok <- ready(scope, deadline),
         :ok <- RateLimiter.started(quota),
         timeout when timeout > 0 <- CallTimeout.remaining(deadline),
         :ok <- Budget.started(hold) do
      {_, %{usage: usage}} = result = dispatch.(deadline, timeout)
      Budget.finish(hold, usage, true, nil)
      # The TPM reservation and the operation's normalized observations are
      # independent. Keep the host quote for the quota window.
      RateLimiter.finish(quota, {nil, nil})
      result
    else
      0 -> {:error, :deadline_exceeded}
      {:error, _} = error -> error
    end
  after
    Budget.release(hold)
  end
end
