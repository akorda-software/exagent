defmodule ExAgent.Run.ModelRequest do
  @moduledoc false
  # Model request admission, observed dispatch, bounded response acceptance,
  # after-model hooks and request failure accounting.

  alias ExAgent.Model
  alias ExAgent.RequestError
  alias ExAgent.Continuation.GuardrailEvidence
  alias ExAgent.Continuation.Capabilities, as: DurableCapabilities
  alias ExAgent.Message.{Part, Response, Usage}
  alias ExAgent.ExecutionScope
  alias ExAgent.Models.ReqLLM.ReasoningPrefix
  alias ExAgent.Retention
  alias ExAgent.Tool.Search.Bridge
  alias ExAgent.UsageCoverage
  alias ExAgent.Observability.OpenTelemetry, as: Observability
  alias ExAgent.Run
  alias ExAgent.Run.{Capabilities, Loop, ModelStream, Output, RateAdmission, Result, StreamGuard}
  alias ExAgent.Run.StreamGuard.Rejection
  require Model

  def request_model(state) do
    with :ok <- check_test_model(state),
         :ok <- ExAgent.Continuation.Writer.check_request_projection(state),
         :ok <- check_file_references(state) do
      prepare_request(state)
    else
      {:error, reason} -> Run.fail(state, reason)
    end
  end

  defp check_test_model(%{on_test_request: observer, model: model})
       when is_function(observer, 2) and not is_struct(model, ExAgent.Models.Test),
       do: {:error, {:unsupported, :test_request_model}}

  defp check_test_model(_), do: :ok

  defp check_file_references(state) do
    with {:error, reason} <-
           Model.validate_file_references(state.model, state.request_messages || state.messages),
         do: {:error, {:model_request_failed, reason}}
  end

  defp prepare_request(state) do
    id =
      if state.continuation_retry,
        do: state.continuation_retry["plan"]["new_request_id"],
        else: Run.new_id("model_request")

    fixture = state.execution_scope.fixture

    %{rate_limiter: name, spend_budget: budget} =
      ExecutionScope.inherit_model_admission(state.execution_scope, state.agent)

    plan =
      if (name || budget) && fixture && fixture.mode == :record_missing,
        do: fixture_plan(state, wire_history(state)),
        else: :deferred

    replay =
      (fixture && fixture.mode == :replay) || match?({:replay, _}, plan) ||
        match?({:miss, _}, plan)

    admission =
      if replay, do: {:ok, nil}, else: RateAdmission.prepare(state, id, name, budget)

    case admission do
      {:ok, gate} ->
        try do
          admit(state, id, {gate, plan})
        after
          RateAdmission.discard(gate)
        end

      {:selection_error, reason} ->
        if fixture && fixture.mode in [:record, :record_missing],
          do: ExAgent.Fixture.abort(fixture)

        request_error(%{state | model_request_id: nil}, {:model_request_failed, reason}, :ok)

      {:error, reason} ->
        if fixture && fixture.mode in [:record, :record_missing],
          do: ExAgent.Fixture.abort(fixture)

        Run.reject_request(state, reason)
    end
  end

  defp admit(state, id, dispatch) do
    admission =
      if state.continuation,
        do: :ok,
        else: ExecutionScope.admit_request(state.execution_scope, id, state.model)

    case admission do
      :ok ->
        admitted = %{
          state
          | model_request_id: id,
            admitted_requests: state.admitted_requests + 1
        }

        try do
          case ExAgent.Continuation.Writer.model_begin(state.continuation, admitted) do
            :ok ->
              perform_model_request(
                %{admitted | continuation_retry: nil, continuation_frame: nil},
                dispatch
              )

            {:request_refused, reason} ->
              Run.reject_request(state, reason)

            {:error, reason} ->
              Run.fail(admitted, reason)
          end
        after
          ExecutionScope.finish_request(state.execution_scope, id)
        end

      {:error, reason} ->
        Run.fail(state, reason)
    end
  end

  defp perform_model_request(state, {gate, plan}) do
    Run.protect(state, fn ->
      messages = wire_history(state)

      {response, accounting} = observed_model_request(state, messages, gate, plan)
      RateAdmission.discard(gate)

      case response do
        {:ok, %Response{} = response, model} ->
          finish_response(state, response, model, accounting)

        {:stream_response, %Response{} = response, model, snapshot, _complete?} ->
          finish_response(%{state | scope_snapshot: snapshot}, response, model, accounting)

        {:stream_guard_rejected, failed, error} ->
          stream_rejected(failed, error.reason)

        {:request_failed, failed,
         {:model_request_failed, %ExAgent.RequestError{reason: :context_overflow}} = reason,
         accounting}
        when not is_nil(state.agent.context_overflow) ->
          # Discard the dispatch-local deadline/settings, fixture plan and rate
          # permit. Preserve the failure's model state, ledger and diagnostics.
          failed = %{failed | settings: state.settings, params: state.params}
          recover_overflow(Result.refresh_scope(failed), reason, accounting)

        {:request_failed, failed, reason, accounting} ->
          request_error(failed, reason, accounting)

        {:error, %ExAgent.RunError{}} = error ->
          error
      end
    end)
  end

  defp recover_overflow(%{overflow_retry_used: true} = state, reason, _),
    do: Run.fail(state, reason)

  defp recover_overflow(state, _, {:error, limit}), do: Run.fail(state, limit)

  defp recover_overflow(state, reason, :ok) do
    {module, opts} = state.agent.context_overflow
    policy = %ExAgent.Compaction.Capability{compactor: module, opts: opts}

    with :ok <- ExecutionScope.check_request(state.execution_scope),
         :ok <- ExAgent.RunStream.check_cancellation(),
         :ok <- Loop.check_model_requirements(state),
         {request, saved} when saved > 0 <-
           ExAgent.Compaction.Capability.project(
             policy,
             Loop.sent_request(state),
             Run.build_context(state),
             :context_overflow
           ),
         :ok <- Retention.check(request.messages, state.max_history_bytes, :projection) do
      Run.emit(state, :context_compacted, %{
        reason: :context_overflow,
        estimated_tokens_saved: saved
      })

      request_model(%{
        state
        | overflow_retry_used: true,
          request_messages: request.messages,
          request_compacted?: true,
          model_request: request,
          pending_response: nil
      })
    else
      {:error, limit} -> Run.fail(state, limit)
      {_request, 0} -> Run.fail(state, reason)
    end
  end

  # Error hooks run after the failed request is closed, as after-model hooks
  # do after an accepted one: they observe it or answer for it. A recovered
  # answer keeps the failed request's accounting result, as an accepted
  # response keeps its own.
  def request_error(state, reason, accounting) do
    case Capabilities.on_model_request_error(
           state.capabilities,
           reason,
           state.model_request || Loop.sent_request(state),
           Run.build_context(state)
         ) do
      # The failed request keeps its recorded (partial) usage; its partial
      # response is replaced by the capability's answer.
      {:recover, response} ->
        case DurableCapabilities.check(:capability_recover, DurableCapabilities.run_frame(state)) do
          :ok ->
            state = %{state | request_messages: nil, pending_response: nil}
            accepted(Result.refresh_scope(state), response, accounting, :supplied)

          {:error, reason} ->
            Run.fail(state, reason)
        end

      {:error, reason} ->
        Run.fail(state, reason)
    end
  end

  @doc false
  # A before-model hook answered instead of the model: no request was
  # admitted, so there is nothing to finish, record or observe.
  def accept_skipped(state, response) do
    state = %{state | model_request_id: nil, request_messages: nil, pending_response: nil}
    accepted(Result.refresh_scope(state), response, :ok, :supplied)
  end

  defp wire_history(state), do: Bridge.wire_history(state.request_messages || state.messages)

  defp fixture_plan(state, messages) do
    ExAgent.Fixture.Dispatch.prepare(
      state.execution_scope.fixture,
      state.model,
      messages,
      state.settings,
      Output.model_params(state.params)
    )
  end

  defp observed_model_request(state, messages, gate, prepared_plan) do
    plan = if prepared_plan == :deferred, do: fixture_plan(state, messages), else: prepared_plan

    fixture_mode = ExAgent.Fixture.Dispatch.mode(plan)
    {kind, operation, trace} = request_trace(state, fixture_mode)
    {metadata, _} = telemetry = request_telemetry_start(state, fixture_mode)
    stream_guard = StreamGuard.new(state)

    attempts = %{
      trace: trace,
      metadata: metadata,
      compacted?: state.request_compacted?,
      stream_guard?: stream_guard != nil
    }

    Observability.within(operation, fn ->
      try do
        if kind == :model do
          Observability.messages(operation, messages)
        end

        # The deadline or shared budget can be reached while waiting for the durable
        # intent ACK or observability callbacks. Check the reservation before dispatch.
        response =
          case ExecutionScope.check_reserved_request(
                 state.execution_scope,
                 state.model_request_id
               ) do
            :ok ->
              deadline = state.execution_scope.deadline

              if fixture_mode != :replay,
                do: ReasoningPrefix.report_projection(state.messages, messages, metadata)

              state = %{
                state
                | settings: Model.attempt_settings(state.model, state.settings, deadline),
                  params: %{
                    state.params
                    | deadline: deadline,
                      fixture: plan,
                      rate_admission: gate,
                      stream_guard: stream_guard,
                      attempt_observation: attempts,
                      dispatch_scope: if(state.continuation, do: state.execution_scope)
                  }
              }

              if state.on_test_request, do: state.on_test_request.(messages, state.params)

              if state.stream_text,
                do:
                  ModelStream.drive_stream(
                    state.model,
                    messages,
                    state.settings,
                    Output.model_params(state.params),
                    state
                  ),
                else: request_sync(state, messages)

            {:error, reason} ->
              Run.fail(state, reason)
          end

        accounting =
          case response do
            {:ok, %Response{} = result, _} ->
              if kind == :model, do: Observability.response(operation, result)

              ExecutionScope.record_usage(
                state.execution_scope,
                state.model_request_id,
                result.usage,
                true
              )

            {:stream_response, %Response{} = result, _, _, complete?} ->
              if kind == :model, do: Observability.response(operation, result)

              ExecutionScope.record_usage(
                state.execution_scope,
                state.model_request_id,
                result.usage,
                complete?
              )

            {:stream_guard_rejected, _, error} ->
              usage = error.partial_response && error.partial_response.usage

              ExecutionScope.record_usage(
                state.execution_scope,
                state.model_request_id,
                usage,
                error.reason.terminal?
              )

              ExecutionScope.finish_request(state.execution_scope, state.model_request_id)

            _ ->
              :ok
          end

        snapshot = ExecutionScope.request_snapshot(state.execution_scope, state.model_request_id)

        if operation do
          Observability.model_result(operation, snapshot, state.model)
        end

        observed =
          case response do
            {:request_failed, _, reason, _} -> {:error, reason}
            {:stream_guard_rejected, _, error} -> {:error, error.reason.reason}
            _ -> response
          end

        Observability.finish(operation, observed)
        request_telemetry_end(telemetry, observed, snapshot)
        {response, accounting}
      catch
        kind, reason ->
          Observability.finish(operation, {:error, reason})
          request_telemetry_end(telemetry, {:raised, kind, reason}, nil)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    end)
  end

  defp request_trace(%{observability: nil}, _fixture_mode), do: {nil, nil, nil}

  defp request_trace(state, fixture_mode) do
    fallback? = is_struct(state.model, ExAgent.Models.Fallback)

    attrs =
      Observability.ids(state)
      |> Map.put("exagent.fixture.mode", fixture_mode && to_string(fixture_mode))
      |> Map.put("exagent.run_step", state.run_step)

    {kind, span_attrs} =
      if fallback? or fixture_mode == :replay do
        {:model_request, attrs}
      else
        {:model,
         attrs
         |> Map.merge(Observability.model_attributes(state.observability, state.model))
         |> Map.put("exagent.attempt.dispatched", false)
         |> Map.put("gen_ai.request.stream", if(state.stream_text, do: true))}
      end

    operation = Observability.start(state.observability, kind, span_attrs, state.trace_context)

    trace =
      cond do
        is_nil(operation) -> nil
        fallback? -> {Observability.context(operation), attrs}
        kind == :model -> operation
        true -> nil
      end

    {kind, operation, trace}
  end

  # [:exagent, :model, :request, *]: one start and one stop or exception per
  # admitted request, output retries included. Metadata never carries content;
  # token measurements appear only for dimensions the request reported.
  defp request_telemetry_start(state, fixture_mode) do
    metadata = %{
      agent: state.agent.name,
      run_id: state.run_id,
      root_run_id: state.root_run_id,
      namespace: ExAgent.Telemetry.namespace(state.namespace),
      model_request_id: state.model_request_id,
      step: state.run_step,
      model: Observability.label(model_identity(&Model.model_name/1, state.model)) || "other",
      provider: model_identity(&Model.system/1, state.model),
      fixture: fixture_mode,
      stream: state.stream_text,
      telemetry_span_context: Run.new_id("span")
    }

    metadata = ExAgent.Jobs.Durable.ToolModel.mark(metadata, state.model)

    ExAgent.Telemetry.execute(
      [:model, :request, :start],
      %{system_time: System.system_time()},
      metadata
    )

    {metadata, System.monotonic_time()}
  end

  defp request_telemetry_end({metadata, start}, response, snapshot) do
    duration = System.monotonic_time() - start
    accounting = request_accounting(snapshot)

    case response do
      {:ok, %Response{finish_reason: finish}, _} ->
        request_stop(metadata, accounting, finish, duration, snapshot)

      {:stream_response, %Response{finish_reason: finish}, _, _, _} ->
        request_stop(metadata, accounting, finish, duration, snapshot)

      # An adapter's incomplete terminal is the provider's answer, as for a
      # custom model's incomplete finish: a stop with that finish reason.
      {:error, %ExAgent.RunError{reason: {:incomplete_response, finish}}} ->
        request_stop(metadata, accounting, finish, duration, snapshot)

      {:error, %ExAgent.RunError{reason: reason}} ->
        request_exception(metadata, accounting, reason, duration)

      {:error, reason} ->
        request_exception(metadata, accounting, reason, duration)

      {:raised, _kind, reason} ->
        request_exception(metadata, accounting, reason, duration)

      _ ->
        request_exception(metadata, accounting, :invalid_model_result, duration)
    end
  end

  defp request_stop(metadata, accounting, finish, duration, snapshot) do
    tokens =
      case snapshot do
        {:ok, %{usage: usage}} -> Usage.available_measurements(usage)
        _ -> %{}
      end

    ExAgent.Telemetry.execute(
      [:model, :request, :stop],
      Map.put(tokens, :duration, duration),
      metadata |> Map.merge(accounting) |> Map.put(:finish_reason, finish)
    )
  end

  defp request_exception(metadata, accounting, reason, duration) do
    reason = if reason == :exagent_stream_cancelled, do: :cancelled, else: reason

    ExAgent.Telemetry.execute(
      [:model, :request, :exception],
      %{duration: duration},
      metadata
      |> Map.merge(accounting)
      |> Map.put(:reason, ExAgent.ErrorProjection.diagnostic(reason))
    )
  end

  defp request_accounting({:ok, snapshot}), do: UsageCoverage.telemetry(snapshot)

  defp request_accounting(_),
    do: UsageCoverage.telemetry(UsageCoverage.project(nil))

  defp model_identity(fun, model) do
    case fun.(model) do
      value when is_binary(value) or is_atom(value) -> value
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp request_sync(state, messages) do
    case Model.request(
           state.model,
           messages,
           state.settings,
           Output.model_params(state.params)
         ) do
      {:ok, %Response{} = response, %_{} = model} ->
        bounded_model_response(state, response, model)

      {:error, %RequestError{reason: %Rejection{}} = error} ->
        {:stream_guard_rejected, state, error}

      {:error, reason} ->
        request_failed(state, reason)

      _ ->
        request_failed(state, :invalid_model_result)
    end
  rescue
    error -> request_failed(state, error)
  catch
    kind, reason -> request_failed(state, {kind, reason})
  end

  def bounded_model_response(state, response, model) do
    {usage, usage_error} = Retention.usage(response.usage)

    case Retention.check(response, state.max_payload_bytes, :response) do
      :ok when is_nil(usage_error) ->
        check_envelope_budget(state, Retention.detach_slices(response), model)

      :ok when not Model.complete_finish?(response.finish_reason) ->
        {:ok, Retention.detach_slices(%{response | usage: usage}), model}

      # Keep the incomplete terminal and omit the oversized diagnostic payload.
      {:error, _} when not Model.complete_finish?(response.finish_reason) ->
        {:ok, Retention.omit_response(response, state.max_payload_bytes), model}

      check ->
        error = usage_error || elem(check, 1)
        ExecutionScope.record_usage(state.execution_scope, state.model_request_id, usage, true)
        omitted = Retention.omit_response(response, state.max_payload_bytes)
        Run.fail(%{state | model: model, pending_response: omitted}, error)
    end
  end

  # Both delivery modes reach this boundary before the request span closes.
  # A positive budget is only committed when the loop saves the correction.
  defp check_envelope_budget(state, response, model) do
    with true <- Model.complete_finish?(response.finish_reason),
         true <- Run.EnvelopeRetry.malformed?(response),
         {:error, {:model_request_failed, reason}} <-
           Run.EnvelopeRetry.charge(state, Response.tool_calls(response)) do
      state = model_failure_state(state, model)
      state = %{state | usage: Result.merge_usage(state.usage, response.usage)}
      fail_model_request(state, reason, response.usage, nil, true)
    else
      _ -> {:ok, response, model}
    end
  end

  defp snapshot_usage(state, response) do
    case ExecutionScope.request_snapshot(state.execution_scope, state.model_request_id) do
      {:ok, %{usage: %Usage{} = usage}} ->
        %{
          response
          | usage: usage,
            payload_omitted: response.payload_omitted || usage.payload_omitted
        }

      _ ->
        response
    end
  end

  defp finish_response(state, response, model, accounting) do
    # Release the model slot before hooks can delegate and before tools execute.
    ExecutionScope.finish_request(state.execution_scope, state.model_request_id)

    response = snapshot_usage(state, response)

    state = %{
      state
      | model: model,
        request_messages: nil,
        pending_response: nil,
        usage: Result.merge_usage(state.usage, response.usage),
        usage_status: if(response.usage, do: state.usage_status, else: :partial)
    }

    if Model.complete_finish?(response.finish_reason) do
      accepted(Result.refresh_scope(state), response, accounting, :model)
    else
      # As with an adapter's RequestError, the response is diagnostic only.
      Run.fail(
        %{state | pending_response: response},
        {:incomplete_response, Model.normalize_finish(response.finish_reason)}
      )
    end
  end

  # The accepted answer of a step, from the model or a capability (:supplied,
  # which after-model hooks cannot turn into a tool batch or foreign thinking):
  # history, after-model hooks, checkpoint and the next stage of the loop.
  defp accepted(state, response, accounting, source) do
    with :ok <- review_supplied(state, response, source),
         {:ok, response} <- identify_calls(response) do
      if Run.EnvelopeRetry.malformed?(response),
        do: Run.EnvelopeRetry.handle(state, response, accounting),
        else: accepted_response(state, response, accounting, source)
    else
      {:error, %Rejection{} = reason} -> stream_rejected(state, reason)
      {:error, reason} -> reject_response(state, response, reason)
    end
  end

  defp accepted_response(state, response, accounting, source) do
    prefix = state

    with response = Bridge.resolve(response, state.params.function_tools, state.capabilities),
         :ok <- Retention.check(response, state.max_payload_bytes, :response),
         size = Retention.appended_history_bytes(state.messages, response),
         {:ok, slot} <- response_slots(state, response, size) do
      # Skipped and recovered responses enter here without a model terminal.
      response = if source == :supplied, do: Retention.detach_slices(response), else: response
      appended = Run.append_message(state, response)
      state = %{appended | tool_return_bytes: slot}
      state = Result.progress(state)

      case accounting do
        :ok ->
          Run.protect(state, fn ->
            effective =
              with {:ok, transformed} <-
                     Capabilities.after_model_request(
                       state.capabilities,
                       response,
                       state.model_request || Loop.sent_request(state),
                       Run.build_context(state),
                       source == :supplied
                     ),
                   do: effective_response(transformed, response, state, prefix)

            case effective do
              {:ok, effective, transformed} ->
                Run.protect(transformed, fn ->
                  case ExecutionScope.check(transformed.execution_scope) do
                    :ok ->
                      case ExAgent.Continuation.Writer.model_done(
                             transformed.continuation,
                             transformed
                           ) do
                        :ok ->
                          if not transformed.stream_text and transformed.on_event do
                            checked? = Enum.any?(transformed.guardrails, &(&1.stage == :stream))

                            for %Part.Text{phase: :commentary, content: text} <- effective.parts do
                              data =
                                if checked?,
                                  do: %{text: text, stream_checked?: true},
                                  else: %{text: text}

                              Run.emit(transformed, :commentary_delta, data)
                            end
                          end

                          Run.emit(transformed, :model_response, %{response: effective})
                          Loop.handle_response(effective, transformed)

                        {:error, :invalid_checkpoint_response} ->
                          reject_checkpoint(transformed, prefix, effective)

                        {:error, reason} ->
                          Run.fail(transformed, reason)
                      end

                    {:error, reason} ->
                      Run.fail(transformed, reason)
                  end
                end)

              {:error, %Rejection{} = reason} ->
                stream_rejected(state, reason)

              {:error, {:invalid_checkpoint_response, invalid}} ->
                reject_checkpoint(state, prefix, invalid)

              {:error, reason} ->
                Run.fail(state, reason)
            end
          end)

        {:error, reason} ->
          Run.fail(state, reason)
      end
    else
      {:error, reason} -> reject_response(state, response, reason)
    end
  end

  defp reject_response(state, response, reason) do
    pending = Retention.omit_response(response, state.max_payload_bytes)
    Run.fail(%{state | pending_response: pending}, reason)
  end

  defp reject_checkpoint(state, prefix, response) do
    pending = Retention.omit_response(response, state.max_payload_bytes, :checkpoint)

    Run.fail(
      %{state | messages: prefix.messages, pending_response: pending},
      :invalid_checkpoint_response
    )
  end

  # The hooks control the parts, never the provider's reported bill, finish
  # reason or identity; the effective response is bounded again.
  defp effective_response(original, original, confirmed, _prefix), do: {:ok, original, confirmed}

  defp effective_response(%Response{} = response, original, confirmed, prefix) do
    with :ok <- StreamGuard.rewritten_response(StreamGuard.new(confirmed), original, response),
         {:ok, response} <- identify_calls(response),
         false <- Run.EnvelopeRetry.malformed?(response),
         response =
           Bridge.resolve(response, confirmed.params.function_tools, confirmed.capabilities),
         response = %{response | usage: original.usage, finish_reason: original.finish_reason},
         size = Retention.appended_history_bytes(prefix.messages, response),
         :ok <- Retention.check_bytes(size, confirmed.max_history_bytes, :hook),
         :ok <- Retention.check(response, confirmed.max_payload_bytes, :response),
         {:ok, slot} <- response_slots(confirmed, response, size) do
      response = Retention.detach_slices(response)
      updated = %{confirmed | messages: Run.append(prefix.messages, response)}
      {:ok, response, Result.progress(%{updated | tool_return_bytes: slot})}
    else
      {:error, %Rejection{}} = error -> error
      {:error, {:retention_limit_exceeded, _}} = error -> error
      _ -> {:error, :invalid_model_response_transform}
    end
  end

  defp review_supplied(state, response, :supplied),
    do: StreamGuard.response(StreamGuard.new(state), response)

  defp review_supplied(_, _, :model), do: :ok

  def review_restored(%{reconciled_response_index: nil}, _response), do: :ok

  def review_restored(state, response) do
    case StreamGuard.response(StreamGuard.new(state), response) do
      :ok ->
        :ok

      {:error, reason} ->
        state = %{state | messages: Enum.drop(state.messages, -1)}

        case reason do
          %Rejection{} -> stream_rejected(state, reason)
          _ -> Run.fail(state, reason)
        end
    end
  end

  defp stream_rejected(state, %Rejection{reason: reason, hash: hash}) do
    if fixture = state.execution_scope.fixture do
      if fixture.mode in [:record, :record_missing], do: ExAgent.Fixture.abort(fixture)
    end

    verdict =
      if GuardrailEvidence.active?(state, :stream) do
        cert =
          GuardrailEvidence.certificate(
            state.continuation_guardrail_policy,
            :stream,
            hash,
            {:error, reason}
          )

        {:stream, cert}
      end

    failure = Run.fail_guardrail(state, reason, verdict)

    case reason do
      {:guardrail_tripped, name, :stream, _} -> Capabilities.report_tripwire(state, name, :stream)
      _ -> :ok
    end

    failure
  end

  defp response_slots(state, response, size) do
    payload_limit = Retention.slot_limit(state.continuation_version, state.max_payload_bytes)

    Retention.slots_for_size(
      size,
      response,
      state.run_id,
      state.max_history_bytes,
      payload_limit
    )
  end

  def request_failed(
        %{params: %{rate_admission: gate}} = state,
        %ExAgent.RequestError{provider: provider, reason: reason, model: model} = error
      )
      when not is_nil(gate) and provider in [:rate_limiter, :spend_budget] do
    state = if is_struct(model), do: %{state | model: model}, else: state

    state =
      case error.partial_response do
        %Response{finish_reason: finish} = raw when Model.complete_finish?(finish) ->
          # The provider answered before the settlement ACK was abandoned.
          {state, _} = retain_failed_response(state, raw)
          response = state.pending_response
          record_rate_usage(state, response.usage)
          %{state | pending_response: snapshot_usage(state, response)}

        %Response{usage: %Usage{} = usage} ->
          # A later Fallback leaf can be refused after an earlier leaf reported usage.
          record_rate_usage(state, usage)
          state

        _ ->
          state
      end

    Run.fail(state, reason)
  end

  # A malformed completed terminal used to reach Writer.model_done/2.
  # Preserve its checkpoint failure and byte count without retaining the
  # invalid parts or giving a recovery hook a chance to authorize them.
  def request_failed(
        %{continuation: writer} = state,
        %ExAgent.RequestError{
          provider: nil,
          reason: :invalid_model_result,
          details: %{response_bytes: bytes},
          partial_response: %Response{finish_reason: finish, parts: []} = partial,
          model: model
        }
      )
      when not is_nil(writer) and Model.complete_finish?(finish) and is_integer(bytes) and
             bytes >= 0 do
    state = model_failure_state(state, model)

    ExecutionScope.record_usage(
      state.execution_scope,
      state.model_request_id,
      partial.usage,
      true
    )

    ExecutionScope.finish_request(state.execution_scope, state.model_request_id)
    marker = Retention.marker(:checkpoint, bytes, state.max_payload_bytes)
    pending = %{snapshot_usage(state, partial) | payload_omitted: marker}
    previous = state.pending_response && state.pending_response.usage
    usage = replace_request_usage(state.usage, previous, pending.usage)
    Run.fail(%{state | usage: usage, pending_response: pending}, :invalid_checkpoint_response)
  end

  def request_failed(state, %ExAgent.RequestError{} = reason) do
    state = model_failure_state(state, reason.model)
    reason = %{reason | model: nil}

    case reason.partial_response do
      %Response{} = raw ->
        {state, usage_error} = retain_failed_response(state, raw)
        response = state.pending_response

        fail_model_request(
          state,
          %{reason | partial_response: response},
          response.usage,
          usage_error
        )

      _ ->
        fail_model_request(state, %{reason | partial_response: nil})
    end
  end

  # A bare reason, an exception or a throw from a custom model has the single
  # model failure shape of a run.
  def request_failed(state, reason),
    do: request_failed(state, ExAgent.RequestError.wrap(reason))

  defp model_failure_state(state, model) do
    %{
      state
      | model: if(is_struct(model), do: model, else: state.model),
        usage_status: :partial,
        params: %{
          state.params
          | rate_admission: nil,
            attempt_observation: nil,
            dispatch_scope: nil
        }
    }
  end

  defp record_rate_usage(state, usage),
    do: ExecutionScope.record_usage(state.execution_scope, state.model_request_id, usage, true)

  defp retain_failed_response(state, raw) do
    # A terminal bill can arrive without echoing the delivered stream.
    raw =
      if raw.parts == [] and raw.payload_omitted == nil and state.pending_response,
        do: %{raw | parts: state.pending_response.parts},
        else: raw

    {bounded_usage, usage_error} = Retention.usage(raw.usage)

    response =
      if Retention.check(raw, state.max_payload_bytes, :response) == :ok,
        do: Retention.detach_slices(%{raw | usage: bounded_usage}),
        else: Retention.omit_response(raw, state.max_payload_bytes)

    previous = if state.pending_response, do: state.pending_response.usage, else: nil
    usage = replace_request_usage(state.usage, previous, response.usage)
    {%{state | pending_response: response, usage: usage}, usage_error}
  end

  # The accounting result is the one an accepted response would get: it
  # decides only when a capability recovers the request.
  defp fail_model_request(state, reason, usage \\ nil, usage_error \\ nil, terminal? \\ false) do
    # A terminal report can settle individual dimensions even on an explicit
    # rejection. The ledger preserves absent dimensions and partial coverage.
    incomplete? = match?({:incomplete_response, _}, reason.reason)
    complete? = terminal? or incomplete? or (usage != nil and reason.reason == :context_overflow)

    accounting =
      ExecutionScope.record_usage(state.execution_scope, state.model_request_id, usage, complete?)

    accounting = if usage_error, do: {:error, usage_error}, else: accounting
    ExecutionScope.finish_request(state.execution_scope, state.model_request_id)

    cond do
      # The provider answered: its incomplete terminal outranks the deadline.
      incomplete? ->
        {:incomplete_response, finish} = reason.reason
        finish = Model.normalize_finish(finish)

        pending =
          if state.pending_response do
            snapshot_usage(state, %{state.pending_response | finish_reason: finish})
          end

        Run.fail(%{state | pending_response: pending}, {:incomplete_response, finish})

      ExecutionScope.remaining_timeout(state.execution_scope, :infinity) == 0 ->
        Run.fail(state, :deadline_exceeded)

      # The error hooks run once the request's span and telemetry are closed.
      true ->
        {:request_failed, state, {:model_request_failed, reason}, accounting}
    end
  end

  defp identify_calls(%Response{} = response) do
    parts =
      Enum.map(response.parts, fn
        %Part.ToolCall{tool_call_id: nil} = call -> %{call | tool_call_id: Run.new_id("call")}
        part -> part
      end)

    response = %{response | parts: parts}
    with :ok <- Response.validate_tool_call_ids(response), do: {:ok, response}
  end

  defp replace_request_usage(acc, _previous, nil), do: acc

  defp replace_request_usage(acc, nil, current), do: Result.merge_usage(acc, current)

  defp replace_request_usage(acc, previous, current) do
    negative = %Usage{
      input_tokens: -(previous.input_tokens || 0),
      output_tokens: -(previous.output_tokens || 0),
      details: negate_details(previous.details)
    }

    acc |> Result.merge_usage(negative) |> Result.merge_usage(current)
  end

  defp negate_details(details) do
    Map.new(details, fn {key, value} ->
      {key,
       cond do
         is_number(value) -> -value
         is_map(value) -> negate_details(value)
         true -> value
       end}
    end)
  end
end
