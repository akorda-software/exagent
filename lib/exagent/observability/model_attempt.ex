defmodule ExAgent.Observability.ModelAttempt do
  @moduledoc false
  alias ExAgent.{Model, RequestError, Retention, Run, UsageCoverage}
  alias ExAgent.Message.{Response, Usage}
  alias ExAgent.Observability.OpenTelemetry, as: OTel
  require Model

  def buffered(nil, _model, _messages, admit, dispatch) do
    with :ok <- admit.(), do: dispatch.()
  end

  def buffered(observation, model, messages, admit, dispatch) do
    {metadata, {_span, owned_span, _capture_response?} = spans} =
      prepare(observation, model, false)

    if owned_span do
      OTel.within(owned_span, fn ->
        OTel.messages(owned_span, messages)
        run_buffered(metadata, spans, model, admit, dispatch)
      end)
    else
      run_buffered(metadata, spans, model, admit, dispatch)
    end
  end

  defp run_buffered(metadata, {span, _, _} = spans, model, admit, dispatch) do
    case admit.() do
      :ok ->
        started_at = dispatch_start(metadata, span)
        invoke(metadata, started_at, spans, model, dispatch)

      {:error, _} = error ->
        finish_attempt(metadata, nil, spans, model, nil, error)
        error
    end
  end

  defp invoke(metadata, started_at, spans, model, dispatch) do
    result =
      try do
        dispatch.()
      catch
        kind, reason ->
          finish_attempt(metadata, started_at, spans, model, nil, {:error, reason})
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    finish_attempt(metadata, started_at, spans, model, nil, result)
    result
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
        {metadata, {span, owned_span, capture_response?}} = prepare(observation, model, true)

        OTel.within(owned_span, fn ->
          OTel.messages(owned_span, messages)

          {started_at, source} =
            case admit.() do
              :ok -> {dispatch_start(metadata, span), dispatch}
              {:error, _} = error -> {nil, fn -> [error] end}
            end

          %{
            span: span,
            owned_span: owned_span,
            capture_response?: capture_response?,
            model: model,
            metadata: metadata,
            started_at: started_at,
            pull: fn cmd -> Enumerable.reduce(source.(), cmd, &suspend/2) end,
            usage: nil
          }
        end)
      end,
      &next/1,
      &close/1
    )
  end

  defp prepare(%{trace: trace, metadata: request} = observation, model, stream?) do
    identity = OTel.model_attributes(model)

    metadata = %{
      agent: OTel.label(request.agent) || "other",
      run_id: request.run_id,
      root_run_id: request.root_run_id,
      model_request_id: request.model_request_id,
      step: request.step,
      fixture: request.fixture,
      namespace: request.namespace,
      model: Map.get(identity, "gen_ai.request.model", "other"),
      provider: Map.get(identity, "gen_ai.provider.name", "other"),
      operation: "chat",
      conversation_compacted: if(observation[:compacted?], do: true),
      source: if(is_struct(model, ExAgent.Models.Test), do: :test, else: :adapter),
      stream: stream?,
      telemetry_span_context: Run.new_id("span")
    }

    metadata = ExAgent.Jobs.Durable.ToolModel.mark(metadata, model)
    {span, owned_span} = spans(trace, identity, stream?)
    capture_response? = owned_span != nil and not Map.get(observation, :stream_guard?, false)
    {metadata, {span, owned_span, capture_response?}}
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

  defp dispatch_start(metadata, span) do
    if span do
      OTel.attributes(span, %{
        "exagent.attempt.dispatched" => true,
        "exagent.attempt.id" => metadata.telemetry_span_context,
        "gen_ai.conversation.compacted" => metadata.conversation_compacted
      })
    end

    ExAgent.Telemetry.execute(
      [:model, :attempt, :start],
      %{system_time: System.system_time()},
      metadata
    )

    System.monotonic_time()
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
    do: %{state | usage: UsageCoverage.merge_reports(state.usage, retained_report(report))}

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

    finish_attempt(
      state.metadata,
      state.started_at,
      {state.span, state.owned_span, state.capture_response?},
      state.model,
      state.usage,
      result
    )

    :done
  end

  defp finish_attempt(
         metadata,
         started_at,
         {span, owned_span, capture_response?},
         model,
         previous_usage,
         result
       ) do
    response = response(result)

    usage =
      case retained_report(response && response.usage) do
        nil -> previous_usage && Usage.partial(previous_usage)
        terminal -> UsageCoverage.merge_reports(previous_usage, terminal)
      end

    emit_stop(metadata, started_at, span, model, result, response, usage)

    if owned_span do
      OTel.attempt_result(owned_span, model, response, available_report(usage), capture_response?)
      OTel.finish(owned_span, trace_result(result))
    end
  end

  defp emit_stop(_, nil, _, _, _, _, _), do: :ok

  defp emit_stop(metadata, started_at, span, model, result, response, usage) do
    tokens = Usage.known_measurements(usage)
    duration = System.monotonic_time() - started_at

    metadata =
      metadata
      |> Map.merge(UsageCoverage.telemetry(UsageCoverage.project(usage)))
      |> Map.merge(%{
        outcome: outcome(result),
        finish_reason: finish_reason(result, response),
        http_status: http_status(result)
      })

    ExAgent.Telemetry.execute(
      [:model, :attempt, :stop],
      Map.put(tokens, :duration, duration),
      metadata
    )

    OTel.attempt_metrics(span, metadata, duration, model, usage, trace_result(result))
  end

  defp retained_report(report) do
    case Retention.retain_usage(report) do
      {%Usage{} = usage, error} when error != :invalid_model_usage ->
        usage |> Usage.qualify() |> Usage.for_export() |> available_report()

      _ ->
        nil
    end
  end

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
