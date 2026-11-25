defmodule ExAgent.Run.Steering do
  @moduledoc false
  alias ExAgent.{Retention, Run, Steering}
  alias ExAgent.Message.{Part, Request}
  alias ExAgent.Run.{Capabilities, Result}

  def prepare(%{steering: nil} = state, dispatch), do: dispatch.(state)

  def prepare(state, dispatch) do
    case Steering.take(state.steering) do
      [] -> dispatch.(state)
      batch -> apply_batch(state, batch, dispatch)
    end
  end

  # A single Request with one user part per correction keeps a simultaneous
  # batch together for compaction's latest-user-request protection. Each part
  # becomes a user message in the model history codec.
  defp apply_batch(state, batch, dispatch) do
    now = DateTime.utc_now()

    parts =
      for {_, text} <- batch do
        %Part.User{content: text, timestamp: now}
      end

    request = %Request{run_id: state.run_id, timestamp: now, parts: parts}

    with :ok <- check_inputs(state, batch),
         :ok <-
           Retention.check_bytes(
             Retention.appended_history_bytes(state.messages, request),
             state.max_history_bytes,
             :history
           ) do
      state = Run.append_message(state, request)

      Run.protect(state, fn ->
        state = Result.progress(state)
        for {id, _} <- batch, do: Run.emit(state, :steering_applied, %{correction_id: id})
        :ok = Steering.settle(state.steering, {:ok, state.run_step})
        dispatch.(state)
      end)
    else
      {:error, reason} = refusal ->
        :ok = Steering.settle(state.steering, refusal)
        Run.fail(state, reason)
    end
  end

  defp check_inputs(state, batch) do
    Enum.reduce_while(batch, :ok, fn {_, text}, :ok ->
      case Capabilities.check_guardrails(state, :input, text) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end
end
