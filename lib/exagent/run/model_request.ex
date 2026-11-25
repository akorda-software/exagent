defmodule ExAgent.Run.ModelRequest do
  @moduledoc false
  # Model request admission, observed dispatch, bounded response acceptance,
  # after-model hooks and request failure accounting.

  alias ExAgent.Model
  alias ExAgent.Message.{Part, Response, Usage}
  alias ExAgent.ExecutionScope
  alias ExAgent.Retention
  alias ExAgent.Observability.OpenTelemetry, as: Observability
  alias ExAgent.Run
  alias ExAgent.Run.{Capabilities, Loop, ModelStream, Output, RateAdmission, Result}

  # Terminal responses that are not a usable answer. The run ends with
  # {:incomplete_response, finish} before after-model hooks, history or tools.
  @incomplete [:length, :content_filter, :unknown, :incomplete, :error]

  @doc false
  def incomplete_finish?(finish), do: finish in @incomplete

  def request_model(state) do
    case ExAgent.Continuation.Writer.check_request_projection(state) do
      :ok -> prepare_request(state)
      {:error, reason} -> Run.fail(state, reason)
    end
  end

  defp prepare_request(state) do
    id =
      if state.continuation_retry,
        do: state.continuation_retry["plan"]["new_request_id"],
        else: Run.new_id("model_request")

    fixture = state.execution_scope.fixture
    name = state.execution_scope.rate_limiter || state.agent.rate_limiter

    plan =
      if name && fixture && fixture.mode == :record_missing,
        do: fixture_plan(state),
        else: :deferred

    replay =
      (fixture && fixture.mode == :replay) || match?({:replay, _}, plan) ||
        match?({:miss, _}, plan)

    case RateAdmission.prepare(state, id, if(replay, do: nil, else: name)) do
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
      messages = state.request_messages || state.messages

      {response, accounting} = observed_model_request(state, messages, gate, plan)
      RateAdmission.discard(gate)

      case response do
        {:ok, %Response{finish_reason: finish} = response, model}
        when finish in @incomplete ->
          incomplete_response(state, response, model)

        {:ok, %Response{} = response, model} ->
          accept_response(state, response, model, accounting)

        {:stream_response, %Response{finish_reason: finish} = response, model, snapshot, _}
        when finish in @incomplete ->
          incomplete_response(%{state | scope_snapshot: snapshot}, response, model)

        {:stream_response, %Response{} = response, model, snapshot, _complete?} ->
          accept_response(%{state | scope_snapshot: snapshot}, response, model, accounting)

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
  defp request_error(state, reason, accounting) do
    case Capabilities.on_model_request_error(
           state.capabilities,
           reason,
           state.model_request || Loop.sent_request(state),
           Run.build_context(state)
         ) do
      {:recover, _response} when not is_nil(state.continuation) ->
        Run.fail(state, {:unsupported, {:capability_recover, :continuation}})

      # The failed request keeps its recorded (partial) usage; its partial
      # response is replaced by the capability's answer.
      {:recover, response} ->
        state = %{state | request_messages: nil, pending_response: nil}
        accepted(Result.refresh_scope(state), response, accounting, :supplied)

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

  defp fixture_plan(state) do
    ExAgent.Fixture.Dispatch.prepare(
      state.execution_scope.fixture,
      state.model,
      state.request_messages || state.messages,
      state.settings,
      Output.model_params(state.params)
    )
  end

  defp observed_model_request(state, messages, gate, prepared_plan) do
    plan = if prepared_plan == :deferred, do: fixture_plan(state), else: prepared_plan

    fixture_mode = ExAgent.Fixture.Dispatch.mode(plan)

    attrs =
      Observability.ids(state)
      |> Map.merge(Observability.model_attributes(state.observability, state.model))
      |> Map.put(
        "exagent.fixture.mode",
        fixture_mode && to_string(fixture_mode)
      )
      |> Map.put("exagent.run_step", state.run_step)
      |> Map.put("gen_ai.request.stream", if(state.stream_text, do: true))

    operation = Observability.start(state.observability, :model, attrs, state.trace_context)
    telemetry = request_telemetry_start(state, fixture_mode)

    Observability.within(operation, fn ->
      try do
        if operation do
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

              state = %{
                state
                | settings: Model.attempt_settings(state.model, state.settings, deadline),
                  params: %{
                    state.params
                    | deadline: deadline,
                      fixture: plan,
                      rate_admission: gate
                  }
              }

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
              Observability.response(operation, result)

              ExecutionScope.record_usage(
                state.execution_scope,
                state.model_request_id,
                result.usage,
                true
              )

            {:stream_response, %Response{} = result, _, _, complete?} ->
              Observability.response(operation, result)

              ExecutionScope.record_usage(
                state.execution_scope,
                state.model_request_id,
                result.usage,
                complete?
              )

            _ ->
              :ok
          end

        snapshot = ExecutionScope.request_snapshot(state.execution_scope, state.model_request_id)

        if operation do
          Observability.model_result(operation, snapshot, state.model)
        end

        observed =
          with {:request_failed, _state, reason, _accounting} <- response,
               do: {:error, reason}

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

  # [:exagent, :model, :request, *]: one start and one stop or exception per
  # admitted request, output retries included. Metadata never carries content;
  # token measurements appear only for dimensions the request reported.
  defp request_telemetry_start(state, fixture_mode) do
    metadata = %{
      agent: state.agent.name,
      run_id: state.run_id,
      root_run_id: state.root_run_id,
      model_request_id: state.model_request_id,
      step: state.run_step,
      model: model_identity(&Model.model_name/1, state.model),
      provider: model_identity(&Model.system/1, state.model),
      fixture: fixture_mode,
      stream: state.stream_text,
      telemetry_span_context: Run.new_id("span")
    }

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

  defp request_accounting({:ok, snapshot}) do
    quality =
      case snapshot.usage do
        %Usage{} = usage -> Usage.qualify(usage).accounting["quality"]
        _ -> nil
      end

    accounting = %{
      usage_status: snapshot.usage_status,
      usage_quality: quality,
      cost_status: snapshot.cost_status
    }

    if is_number(snapshot.cost_cents),
      do: Map.put(accounting, :cost_cents, snapshot.cost_cents),
      else: accounting
  end

  defp request_accounting(_),
    do: %{usage_status: :unknown, usage_quality: nil, cost_status: :unknown}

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

      {:error, reason} ->
        request_failed(state, reason)

      other ->
        request_failed(state, {:invalid_model_result, other})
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
        {:ok, response, model}

      # As for an adapter's RequestError {:incomplete_response, f}: the terminal
      # keeps its reason and only the oversized diagnostic payload is omitted.
      {:error, _} when is_nil(usage_error) and response.finish_reason in @incomplete ->
        {:ok, Retention.omit_response(response, state.max_payload_bytes), model}

      check ->
        error = usage_error || elem(check, 1)
        ExecutionScope.record_usage(state.execution_scope, state.model_request_id, usage, true)
        omitted = Retention.omit_response(response, state.max_payload_bytes)
        Run.fail(%{state | model: model, pending_response: omitted}, error)
    end
  end

  # The same terminal as an adapter's RequestError {:incomplete_response, f}:
  # the bounded response is only diagnostic (pending_response), never history,
  # and after-model hooks cannot replace the provider's finish reason.
  defp incomplete_response(state, response, model) do
    ExecutionScope.finish_request(state.execution_scope, state.model_request_id)
    response = snapshot_usage(state, response)

    state = %{
      state
      | model: model,
        request_messages: nil,
        pending_response: response,
        usage: Result.merge_usage(state.usage, response.usage),
        usage_status: if(response.usage, do: state.usage_status, else: :partial)
    }

    Run.fail(Result.refresh_scope(state), {:incomplete_response, response.finish_reason})
  end

  defp snapshot_usage(state, response) do
    case ExecutionScope.request_snapshot(state.execution_scope, state.model_request_id) do
      {:ok, snapshot} ->
        %{
          response
          | usage: snapshot.usage,
            payload_omitted: response.payload_omitted || snapshot.usage.payload_omitted
        }

      _ ->
        response
    end
  end

  defp accept_response(state, response, model, accounting) do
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

    accepted(Result.refresh_scope(state), response, accounting, :model)
  end

  # The accepted answer of a step, from the model or a capability (:supplied,
  # which after-model hooks cannot turn into a tool batch or foreign thinking):
  # history, after-model hooks, checkpoint and the next stage of the loop.
  defp accepted(state, response, accounting, source) do
    confirmed_messages = state.messages

    with {:ok, response} <- identify_calls(response),
         :ok <- Retention.check(response, state.max_payload_bytes, :response),
         {:ok, slot} <-
           response_slots(
             state,
             state.messages,
             response,
             state.run_id,
             state.max_history_bytes,
             state.max_payload_bytes
           ) do
      state = %{state | tool_return_bytes: slot}
      state = %{state | messages: Run.append(state.messages, response)}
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
                   do: effective_response(transformed, response, state)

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
                          Run.emit(transformed, :model_response, %{response: effective})
                          Loop.handle_response(effective, transformed)

                        {:error, :invalid_checkpoint_response = reason} ->
                          pending =
                            Retention.omit_response(
                              effective,
                              transformed.max_payload_bytes,
                              :checkpoint
                            )

                          Run.fail(
                            %{
                              transformed
                              | messages: confirmed_messages,
                                pending_response: pending
                            },
                            reason
                          )

                        {:error, reason} ->
                          Run.fail(transformed, reason)
                      end

                    {:error, reason} ->
                      Run.fail(transformed, reason)
                  end
                end)

              {:error, reason} ->
                Run.fail(state, reason)
            end
          end)

        {:error, reason} ->
          Run.fail(state, reason)
      end
    else
      {:error, reason} ->
        # Invalid identity cannot be repaired by executing or inventing a
        # successful history. Keep the raw response separately for diagnosis.
        Run.fail(
          %{state | pending_response: Retention.omit_response(response, state.max_payload_bytes)},
          reason
        )
    end
  end

  # The hooks control the parts, never the provider's reported bill, finish
  # reason or identity; the effective response is bounded again.
  defp effective_response(original, original, confirmed), do: {:ok, original, confirmed}

  defp effective_response(%Response{} = response, original, confirmed) do
    with {:ok, response} <- identify_calls(response),
         response = %{response | usage: original.usage, finish_reason: original.finish_reason},
         messages = List.replace_at(confirmed.messages, -1, response),
         :ok <- Retention.check(messages, confirmed.max_history_bytes, :hook),
         :ok <- Retention.check(response, confirmed.max_payload_bytes, :response),
         {:ok, slot} <-
           response_slots(
             confirmed,
             Enum.drop(messages, -1),
             response,
             confirmed.run_id,
             confirmed.max_history_bytes,
             confirmed.max_payload_bytes
           ) do
      {:ok, response, Result.progress(%{confirmed | messages: messages, tool_return_bytes: slot})}
    else
      {:error, {:retention_limit_exceeded, _}} = error -> error
      _ -> {:error, :invalid_model_response_transform}
    end
  end

  defp response_slots(state, messages, response, run_id, history_limit, payload_limit) do
    if state.continuation_version in [10, 11],
      do: Retention.durable_slots(messages, response, run_id, history_limit, payload_limit),
      else: Retention.slots(messages, response, run_id, history_limit, payload_limit)
  end

  def request_failed(
        %{params: %{rate_admission: gate}} = state,
        %ExAgent.RequestError{provider: :rate_limiter, reason: reason, model: model} = error
      )
      when not is_nil(gate) do
    # A later Fallback candidate can be denied after an earlier leaf reported usage.
    if match?(%Response{usage: %Usage{}}, error.partial_response) do
      ExecutionScope.record_usage(
        state.execution_scope,
        state.model_request_id,
        error.partial_response.usage,
        true
      )
    end

    state = if is_struct(model), do: %{state | model: model}, else: state
    Run.fail(state, reason)
  end

  def request_failed(state, %ExAgent.RequestError{} = reason) do
    model = if is_struct(reason.model), do: reason.model, else: state.model

    state = %{
      state
      | model: model,
        usage_status: :partial,
        params: %{state.params | rate_admission: nil}
    }

    reason = %{reason | model: nil}

    case reason.partial_response do
      %Response{} = raw ->
        # A terminal bill can arrive without echoing the delivered stream.
        raw =
          if raw.parts == [] and raw.payload_omitted == nil and state.pending_response,
            do: %{raw | parts: state.pending_response.parts},
            else: raw

        {bounded_usage, usage_error} = Retention.usage(raw.usage)

        response =
          if Retention.check(raw, state.max_payload_bytes, :response) == :ok,
            do: %{raw | usage: bounded_usage},
            else: Retention.omit_response(raw, state.max_payload_bytes)

        previous = if state.pending_response, do: state.pending_response.usage, else: nil
        usage = replace_request_usage(state.usage, previous, response.usage)
        state = %{state | pending_response: response, usage: usage}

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

  # The accounting result is the one an accepted response would get: it
  # decides only when a capability recovers the request.
  defp fail_model_request(state, reason, usage \\ nil, usage_error \\ nil) do
    # A terminal report can settle individual dimensions even on an explicit
    # rejection. The ledger preserves absent dimensions and partial coverage.
    complete? =
      usage != nil and
        (reason.reason == :context_overflow or
           match?(
             %ExAgent.RequestError{reason: {:incomplete_response, finish}}
             when finish in @incomplete,
             reason
           ))

    accounting =
      ExecutionScope.record_usage(state.execution_scope, state.model_request_id, usage, complete?)

    accounting = if usage_error, do: {:error, usage_error}, else: accounting
    ExecutionScope.finish_request(state.execution_scope, state.model_request_id)

    cond do
      # The provider answered: its incomplete terminal outranks the deadline.
      match?(%ExAgent.RequestError{reason: {:incomplete_response, _}}, reason) ->
        Run.fail(state, reason.reason)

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
