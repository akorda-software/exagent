defmodule ExAgent.Observability.ModelAttempt do
  @moduledoc false
  alias ExAgent.{Model, RequestError, Retention, Run}
  alias ExAgent.Message.{Response, Usage}
  alias ExAgent.Observability.OpenTelemetry, as: OTel
  require Model

  def buffered(nil, _model, _messages, admit, dispatch) do
    with :ok <- admit.(), do: dispatch.()
  end

  def buffered(observation, model, messages, admit, dispatch) do
    state = open(observation, model, false)

    OTel.within(state.owned_span, fn ->
      OTel.messages(state.owned_span, messages)

      {state, result} =
        case admit.() do
          :ok ->
            state = dispatched(state)
            {state, invoke(state, dispatch)}

          {:error, _} = error ->
            {state, error}
        end

      finish(state, result)
      result
    end)
  end

  defp invoke(state, dispatch) do
    dispatch.()
  catch
    kind, reason ->
      finish(state, {:error, reason})
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  def stream(nil, _model, _messages, admit, dispatch) do
    case admit.() do
      :ok -> dispatch.()
      {:error, _} = error -> [error]
    end
  end

  def stream(observation, model, messages, admit, dispatch) do
    Stream.resource(
      fn ->
        state = open(observation, model, true)

        OTel.within(state.owned_span, fn ->
          OTel.messages(state.owned_span, messages)

          {state, source} =
            case admit.() do
              :ok -> {dispatched(state), dispatch}
              {:error, _} = error -> {state, fn -> [error] end}
            end

          %{state | pull: fn cmd -> Enumerable.reduce(source.(), cmd, &suspend/2) end}
        end)
      end,
      &next/1,
      &close/1
    )
  end

  defp open(%{trace: trace, metadata: request} = observation, model, stream?) do
    identity = OTel.model_attributes(model)

    metadata =
      request
      |> Map.take([:agent, :run_id, :root_run_id, :model_request_id, :step, :fixture, :namespace])
      |> Map.update!(:agent, &(OTel.label(&1) || "other"))
      |> Map.merge(%{
        model: identity["gen_ai.request.model"] || "other",
        provider: identity["gen_ai.provider.name"] || "other",
        operation: "chat",
        conversation_compacted: if(observation[:compacted?], do: true),
        source: if(is_struct(model, ExAgent.Models.Test), do: :test, else: :adapter),
        stream: stream?
      })

    {span, owned_span} = spans(trace, identity, stream?)

    %{
      span: span,
      owned_span: owned_span,
      model: model,
      metadata: metadata,
      started_at: nil,
      pull: nil,
      usage: nil
    }
  end

  defp spans(nil, _, _), do: {nil, nil}
  defp spans(%OTel.Operation{} = operation, _, _), do: {operation, nil}

  defp spans({parent, attrs}, identity, stream?) do
    attrs =
      attrs
      |> Map.merge(identity)
      |> Map.put("exagent.attempt.dispatched", false)
      |> Map.put("gen_ai.request.stream", if(stream?, do: true))

    span = OTel.start(parent.config, :model, attrs, parent)
    {span, span}
  end

  defp dispatched(state) do
    metadata = Map.put(state.metadata, :telemetry_span_context, Run.new_id("span"))

    OTel.attributes(state.span, %{
      "exagent.attempt.dispatched" => true,
      "exagent.attempt.id" => metadata.telemetry_span_context,
      "gen_ai.conversation.compacted" => metadata.conversation_compacted
    })

    ExAgent.Telemetry.execute(
      [:model, :attempt, :start],
      %{system_time: System.system_time()},
      metadata
    )

    %{state | metadata: metadata, started_at: System.monotonic_time()}
  end

  # Attach for each pull and cleanup so suspension leaves the caller's
  # logical request context intact. ReqLLM's producer inherits the child.
  defp next(:done), do: {:halt, :done}

  defp next(state) do
    OTel.within(state.owned_span, fn ->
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

  defp suspend(event, _), do: {:suspend, event}

  defp observe({:usage, %Usage{} = report}, state),
    do: %{state | usage: merge_usage(state.usage, retained_report(report))}

  defp observe({:response, %Response{} = response, %_{}}, state),
    do: finish(state, {:ok, response, nil})

  defp observe({:error, _} = error, state), do: finish(state, error)

  defp observe({kind, text}, state)
       when kind in [:text_delta, :commentary_delta, :thinking_delta] and is_binary(text),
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
    {[error], OTel.within(state.owned_span, fn -> finish(state, error) end)}
  end

  defp finish(state, result) do
    # The terminal always closes the model's enumerable. Close it before
    # quota settlement while the stock bridge still owns this client span.
    halt(state.pull)
    response = response(result)

    usage =
      case retained_report(response && response.usage) do
        nil -> state.usage && Usage.partial(state.usage)
        terminal -> merge_usage(state.usage, terminal)
      end

    emit_stop(state, result, response, usage)

    OTel.attempt_result(state.owned_span, state.model, response, available_report(usage))
    OTel.finish(state.owned_span, trace_result(result))

    :done
  end

  defp emit_stop(%{started_at: nil}, _, _, _), do: :ok

  defp emit_stop(state, result, response, usage) do
    tokens = Usage.known_measurements(usage)
    duration = System.monotonic_time() - state.started_at

    coverage =
      cond do
        map_size(tokens) == 0 ->
          :unknown

        Usage.complete?(usage) and "partial" not in Map.values(usage.accounting["availability"]) ->
          :complete

        true ->
          :partial
      end

    metadata =
      Map.merge(state.metadata, %{
        outcome: outcome(result),
        finish_reason: finish_reason(result, response),
        http_status: http_status(result),
        usage_status: coverage,
        usage_quality: if(coverage != :unknown, do: usage.accounting["quality"])
      })

    ExAgent.Telemetry.execute(
      [:model, :attempt, :stop],
      Map.put(tokens, :duration, duration),
      metadata
    )

    OTel.attempt_metrics(state.span, metadata, duration, state.model, usage, trace_result(result))
  end

  defp retained_report(report) do
    case Retention.retain_usage(report) do
      {%Usage{} = usage, error} when error != :invalid_model_usage ->
        usage |> Usage.qualify() |> Usage.for_export() |> available_report()

      _ ->
        nil
    end
  end

  defp merge_usage(
         %Usage{accounting: %{"quality" => earlier}} = previous,
         %Usage{accounting: %{"quality" => latest}} = report
       )
       when earlier != latest do
    merged = Usage.preserve_reported(previous, report)
    current = Usage.known_measurements(report)
    known = Usage.known_measurements(merged)

    quality =
      cond do
        current == known -> latest
        map_size(current) == 0 -> earlier
        true -> "mixed"
      end

    put_in(merged.accounting["quality"], quality)
  end

  defp merge_usage(previous, report), do: Usage.preserve_reported(previous, report)

  # Unavailable dimensions cannot replace earlier evidence during a stream.
  defp available_report(nil), do: nil

  defp available_report(%Usage{} = usage) do
    availability = usage.accounting["availability"]

    details =
      for {dimension, key} <- [
            {"cache_read", "cached_tokens"},
            {"cache_write", "cache_creation_input_tokens"},
            {"reasoning", "reasoning_tokens"}
          ],
          availability[dimension] != "unavailable",
          do: key

    %{
      usage
      | input_tokens: if(availability["input"] != "unavailable", do: usage.input_tokens),
        output_tokens: if(availability["output"] != "unavailable", do: usage.output_tokens),
        details: Map.take(usage.details, details)
    }
  end

  defp close(:done), do: :ok

  defp close(state),
    do: OTel.within(state.owned_span, fn -> finish(state, {:error, :cancelled}) end)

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

  defp finish_reason({:error, %RequestError{reason: {:incomplete_response, finish}}}, _),
    do: Model.normalize_finish(finish)

  defp finish_reason(_, %Response{finish_reason: finish}), do: Model.normalize_finish(finish)
  defp finish_reason(_, _), do: nil

  defp http_status({:error, %RequestError{status: status}})
       when is_integer(status) and status in 100..599,
       do: status

  defp http_status(_), do: nil

  defp outcome({:ok, %Response{finish_reason: finish}, _}) when Model.complete_finish?(finish),
    do: :succeeded

  defp outcome({:ok, %Response{}, _}), do: :incomplete
  defp outcome({:error, %RequestError{reason: reason}}), do: outcome({:error, reason})
  defp outcome({:error, {:incomplete_response, _}}), do: :incomplete
  defp outcome({:error, {:throw, :exagent_stream_cancelled}}), do: :cancelled

  defp outcome({:error, reason}) when reason in [:cancelled, :exagent_stream_cancelled],
    do: :cancelled

  defp outcome(_), do: :failed

  defp trace_result({:error, {:throw, :exagent_stream_cancelled}}), do: {:error, :cancelled}
  defp trace_result(result), do: result
end
