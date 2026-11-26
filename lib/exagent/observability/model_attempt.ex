defmodule ExAgent.Observability.ModelAttempt do
  @moduledoc false
  alias ExAgent.{Model, RequestError}
  alias ExAgent.Message.{Response, Usage}
  alias ExAgent.Observability.OpenTelemetry, as: OTel
  require Model

  def buffered(nil, _model, _messages, dispatch), do: dispatch.(nil)

  def buffered({parent, attrs}, model, messages, dispatch) do
    OTel.around(parent.config, :model, attributes(parent, attrs, model), parent, fn attempt ->
      OTel.messages(attempt, messages)
      result = dispatch.(attempt)
      OTel.attempt_result(attempt, model, response(result), nil)
      result
    end)
  end

  def stream(nil, _model, _messages, dispatch), do: dispatch.(nil)

  def stream({parent, attrs}, model, messages, dispatch) do
    attrs = Map.put(attributes(parent, attrs, model), "gen_ai.request.stream", true)

    Stream.resource(
      fn ->
        attempt = OTel.start(parent.config, :model, attrs, parent)
        OTel.within(attempt, fn -> OTel.messages(attempt, messages) end)

        %{
          attempt: attempt,
          model: model,
          pull: fn cmd ->
            Enumerable.reduce(dispatch.(attempt), cmd, fn event, _ -> {:suspend, event} end)
          end,
          usage: nil
        }
      end,
      &next/1,
      &close/1
    )
  end

  def dispatched(attempt),
    do: OTel.attributes(attempt, %{"exagent.attempt.dispatched" => true})

  defp attributes(parent, attrs, model) do
    attrs
    |> Map.merge(OTel.model_attributes(parent.config, model))
    |> Map.put("exagent.attempt.dispatched", false)
  end

  # Attach for each pull and cleanup so suspension leaves the caller's
  # logical request context intact. ReqLLM's producer inherits the child.
  defp next(:done), do: {:halt, :done}

  defp next(state) do
    OTel.within(state.attempt, fn ->
      case state.pull.({:cont, nil}) do
        {:suspended, event, continuation} ->
          {[event], observe(event, %{state | pull: continuation})}

        _ ->
          {:halt, finish(%{state | pull: nil}, {:error, :incomplete_stream})}
      end
    end)
  rescue
    error -> failed(state, error)
  catch
    kind, reason -> failed(state, {kind, reason})
  end

  defp observe({:usage, %Usage{} = report}, state),
    do: %{state | usage: OTel.attempt_snapshot(state.usage, report)}

  defp observe({:response, %Response{} = response, %_{}}, state),
    do: finish(state, {:ok, response, nil})

  defp observe({:error, _} = error, state), do: finish(state, error)

  defp observe({kind, text}, state)
       when kind in [:text_delta, :thinking_delta] and is_binary(text),
       do: state

  defp observe({:tool_call_delta, %{index: i, fragment: f}}, state)
       when is_integer(i) and is_binary(f),
       do: state

  defp observe(_, state), do: finish(state, {:error, :invalid_stream_event})

  # An exception consumes its pull. Sending the old continuation a halt can
  # repeat cleanup or run provider code a second time.
  defp failed(state, reason) do
    error = {:error, reason}
    state = %{state | pull: nil}
    {[error], OTel.within(state.attempt, fn -> finish(state, error) end)}
  end

  defp finish(state, result) do
    # The terminal always closes the model's enumerable. Close it before
    # quota settlement while the stock bridge still owns this client span.
    halt(state.pull)
    OTel.attempt_result(state.attempt, state.model, response(result), state.usage)
    OTel.finish(state.attempt, outcome(result))
    :done
  end

  defp close(:done), do: :ok

  defp close(state),
    do: OTel.within(state.attempt, fn -> finish(state, {:error, :cancelled}) end)

  defp halt(nil), do: :ok

  defp halt(pull) do
    pull.({:halt, nil})
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp response({:ok, %Response{} = response, _}), do: response
  defp response({:error, %RequestError{partial_response: %Response{} = response}}), do: response
  defp response(_), do: nil

  defp outcome({:ok, %Response{finish_reason: finish}, _}) when Model.complete_finish?(finish),
    do: :ok

  defp outcome({:ok, %Response{finish_reason: finish}, _}),
    do: {:error, {:incomplete_response, finish}}

  defp outcome({:error, {:throw, :exagent_stream_cancelled}}), do: {:error, :cancelled}
  defp outcome(error), do: error
end
