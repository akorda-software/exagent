defmodule ExAgent.Run do
  @moduledoc false
  # Per-run state and the transitions every stage shares: construction,
  # RunEvent emission, history appends under retention, protected execution,
  # failure with progress (stubs for unresolved calls) and confirmed success.

  alias ExAgent.{ModelSettings, ModelRequestParameters, RunContext, UsageLimits}
  alias ExAgent.Message.{Part, Request, Response}
  alias ExAgent.Retention
  alias __MODULE__
  alias ExAgent.Run.{Loop, Result, ToolExecution}
  alias ExAgent.Tool.Identity

  defstruct agent: nil,
            model: nil,
            messages: [],
            # index into `messages` where this run's new messages begin
            first_new_message_index: 0,
            usage: %ExAgent.Message.Usage{input_tokens: 0, output_tokens: 0},
            deps: nil,
            settings: nil,
            params: nil,
            prompt: nil,
            output_retries_used: 0,
            # per-tool-name failure counters (drives the per-tool retry budget)
            tool_retries: %{},
            tool_timeout: 30_000,
            max_concurrent_tools: nil,
            usage_limits: nil,
            capabilities: [],
            restored_working_data: %{},
            guardrails: [],
            continuation_guardrail_policy: nil,
            output_guardrail_verdict: nil,
            tool_guardrail_stop: nil,
            tool_program_step: nil,
            confirmed_program_steps: [],
            # transient override of messages sent to the model (set by capabilities)
            request_messages: nil,
            request_compacted?: false,
            # prepared function tools of the agent, in inventory order
            inventory: [],
            # System instructions and memory data (nil until evaluated)
            attempt_context: nil,
            # the ExAgent.ModelRequest sent by the current model request
            model_request: nil,
            # the run's settings, where every model request starts
            base_settings: nil,
            run_step: 0,
            max_steps: 50,
            max_payload_bytes: 1_048_576,
            max_history_bytes: 8_388_608,
            tool_return_bytes: 1_048_576,
            # optional event sink: (ExAgent.RunEvent.t() -> any()). No-op by
            # default so one-shot callers that don't pass :on_event pay nothing.
            on_event: nil,
            on_test_request: nil,
            on_progress: nil,
            on_stream_progress: nil,
            on_input: nil,
            steering: nil,
            run_id: nil,
            namespace: nil,
            execution_scope: nil,
            root_run_id: nil,
            parent_run_id: nil,
            observability: nil,
            trace_context: nil,
            model_request_id: nil,
            admitted_requests: 0,
            overflow_retry_used: false,
            scope_snapshot: nil,
            usage_status: :complete,
            pending_response: nil,
            continuation: nil,
            continuation_version: nil,
            job_result: false,
            settle_failed_turn?: false,
            continuation_frame: nil,
            reconciled_response_index: nil,
            continuation_nodes: %{},
            continuation_retry: nil,
            continuation_error: nil,
            continuation_memory_policy: :new,
            handoff_catalog: nil,
            handoff_journal: nil,
            handoff_usage_limits: [],
            handoff_history: nil,
            handoff_target: nil,
            on_handoff: nil,
            attempt_id: nil,
            prepared_tools: %{},
            prepared_output: nil,
            output_name: nil,
            # number of tool calls executed so far this run (drives tool_calls_limit)
            tool_calls: 0,
            # optional (Usage.t() -> cents()) for max_budget_cents enforcement
            cost_estimator: nil,
            # optional ExAgent.Permissions.t() for per-tool admission control
            permissions: nil,
            # optional (tool_call -> :approve | :deny) for :ask permissions
            approve: nil,
            # when true, the loop consumes the model's stream and emits
            # :text_delta RunEvents so a UI can render tokens live. Tool
            # calls emitted mid-stream still feed the agentic loop normally.
            stream_text: false,
            # opt-in :tool_call_delta previews while streaming
            tool_call_deltas: false,
            # :all hands the event sink to run_child/4 children
            child_events: :none

  def init_state(agent, prompt, opts) do
    history = Keyword.get(opts, :message_history, [])

    settings = request_settings(agent, opts)

    input = opts[:job_notice] || %Part.User{content: prompt, timestamp: DateTime.utc_now()}
    run_id = Keyword.get(opts, :run_id) || new_id("run")

    first_request = %Request{
      parts: [input],
      run_id: run_id,
      timestamp: DateTime.utc_now()
    }

    %Run{
      agent: agent,
      model: agent.model,
      messages:
        Loop.seed_messages(
          agent,
          history,
          first_request,
          Keyword.get(opts, :prepend_instructions, true)
        ),
      first_new_message_index: length(history),
      deps: Keyword.get(opts, :deps),
      settings: settings,
      base_settings: settings,
      params: %ModelRequestParameters{},
      prompt: prompt,
      tool_timeout: agent.tool_timeout,
      max_concurrent_tools: opts[:max_concurrent_tools],
      max_steps: agent.max_steps,
      max_payload_bytes: Keyword.get(opts, :max_payload_bytes, agent.max_payload_bytes),
      max_history_bytes: Keyword.get(opts, :max_history_bytes, agent.max_history_bytes),
      usage_limits: UsageLimits.intersect(agent.usage_limits, opts[:usage_limits]),
      capabilities: agent.capabilities,
      guardrails: ExAgent.Run.Capabilities.guardrails!(agent.capabilities),
      on_event: Keyword.get(opts, :on_event),
      on_test_request: opts[:on_test_request],
      on_progress: Keyword.get(opts, :on_progress),
      on_stream_progress: Keyword.get(opts, :on_stream_progress),
      on_input: opts[:on_input],
      on_handoff: Keyword.get(opts, :on_handoff),
      run_id: run_id,
      namespace: runtime_namespace(opts),
      root_run_id: get_in(opts, [:parent_context, Access.key(:root_run_id)]) || run_id,
      parent_run_id: get_in(opts, [:parent_context, Access.key(:run_id)]),
      cost_estimator: Keyword.get(opts, :estimate_cost),
      permissions: Keyword.get(opts, :permissions),
      approve: Keyword.get(opts, :approve),
      stream_text: Keyword.get(opts, :stream_text, false),
      tool_call_deltas: Keyword.get(opts, :tool_call_deltas, false),
      child_events: Keyword.get(opts, :child_events, :none)
    }
  end

  def request_settings(agent, opts) do
    ModelSettings.merge(
      ModelSettings.new(agent.model_settings),
      ModelSettings.new(Keyword.get(opts, :model_settings, []))
    )
  end

  def retention_input(state) do
    cond do
      not Retention.limit?(state.max_payload_bytes) or
          not Retention.limit?(state.max_history_bytes) ->
        {:error, :invalid_retention_limits}

      not Retention.executable?(state.messages) ->
        {:error, :omitted_payload_history}

      true ->
        Retention.check(state.messages, state.max_history_bytes, :input)
    end
  end

  # Emit a loop event to the optional :on_event sink, from the run process or
  # one of its tool tasks. No-op when unset, so the pure one-shot path is
  # unaffected. `state` supplies the lineage and the step.
  def emit(%Run{on_event: nil}, _type, _data), do: :ok

  def emit(%Run{on_event: fun} = state, type, data) when is_function(fun, 1) do
    deliver(
      fun,
      ExAgent.RunEvent.new(type,
        run_id: state.run_id,
        root_run_id: state.root_run_id,
        parent_run_id: state.parent_run_id,
        attempt_id: state.attempt_id,
        step: state.run_step,
        data: event_data(type, data, state)
      )
    )
  end

  defp event_data(:tool_call_started, %{call: call} = data, state) do
    data
    |> Map.merge(%{
      tool: Identity.name(state.prepared_tools[call.tool_name]),
      call_ref: Identity.call_ref(state.run_id, state.model_request_id, call.tool_call_id)
    })
    |> Map.merge(state.tool_program_step || %{})
  end

  defp event_data(:tool_call_finished, data, state),
    do: Map.merge(data, state.tool_program_step || %{})

  defp event_data(_, data, _state), do: data

  @doc false
  # Hands one event to a sink, from any process of the run (tool data and
  # child runs included). Stream cancellation passes through.
  def deliver(fun, event) do
    fun.(event)
    :ok
  rescue
    # A misbehaving event sink must never break a run.
    _ -> :ok
  catch
    :throw, :exagent_stream_cancelled -> throw(:exagent_stream_cancelled)
    _, _ -> :ok
  end

  # Every :run_step_started has exactly one :run_step_finished with its outcome.
  # The open step lives in the run process, keyed by run, so a stale state
  # threaded through a failure path can neither lose nor repeat it. Only the
  # loop closes a step to continue (:continued, :retry); the lifecycle closes
  # the last one with the run's outcome (:succeeded, :paused, :failed).
  def start_step(%Run{on_event: nil}), do: :ok

  def start_step(%Run{} = state) do
    Process.put({__MODULE__, :open_step, state.run_id}, state.run_step)
    emit(state, :run_step_started, %{step: state.run_step})
  end

  def finish_step(%Run{} = state, outcome)
      when outcome in [:continued, :retry, :succeeded, :paused, :failed] do
    case Process.delete({__MODULE__, :open_step, state.run_id}) do
      nil -> :ok
      step -> emit(%{state | run_step: step}, :run_step_finished, %{outcome: outcome})
    end
  end

  def build_context(
        %Run{
          agent: agent,
          deps: deps,
          model: model,
          messages: messages,
          usage: usage,
          prompt: prompt,
          run_id: run_id,
          execution_scope: execution_scope,
          continuation: continuation,
          root_run_id: root_run_id,
          parent_run_id: parent_run_id,
          observability: observability,
          trace_context: trace_context,
          model_request_id: model_request_id,
          run_step: run_step,
          tool_retries: retries
        } = state
      ) do
    %RunContext{
      deps: deps,
      agent_name: agent && agent.name,
      model: model,
      prompt: prompt,
      run_id: run_id,
      execution_scope: execution_scope,
      continuation: continuation,
      deadline: if(execution_scope, do: execution_scope.deadline),
      root_run_id: root_run_id,
      parent_run_id: parent_run_id,
      observability: observability,
      trace_context: trace_context,
      model_request_id: model_request_id,
      run_step: run_step,
      retries: retries,
      restored_working_data: state.restored_working_data,
      messages: messages,
      usage: usage,
      events: %{
        sink: state.on_event,
        namespace: state.namespace,
        attempt_id: state.attempt_id,
        child_events: state.child_events,
        stream_text: state.stream_text,
        tool_call_deltas: state.tool_call_deltas
      }
    }
  end

  defp runtime_namespace(opts) do
    opts[:runtime_namespace] ||
      get_in(opts, [:parent_context, Access.key(:events), :namespace]) ||
      continuation_namespace(opts[:continuation])
  end

  defp continuation_namespace(%{store: %ExAgent.Store.Scope{namespace: namespace}}), do: namespace
  defp continuation_namespace(_), do: nil

  # A call keeps one emission counter across its hooks and its tool function.
  def put_tool_info(%RunContext{} = ctx, tool_name, tool_call_id, retry, max_retries, tool) do
    ref = Identity.call_ref(ctx.run_id, ctx.model_request_id, tool_call_id)

    events =
      case ctx.events do
        %{call: ^tool_call_id} = events ->
          events

        %{} = events ->
          Map.merge(events, %{
            call: tool_call_id,
            tool: Identity.name(tool),
            call_ref: ref,
            emitted: :atomics.new(1, [])
          })

        nil ->
          nil
      end

    %{
      ctx
      | tool_name: tool_name,
        tool_call_id: tool_call_id,
        call_ref: ref,
        idempotency_key: if(ref == ctx.call_ref, do: ctx.idempotency_key || ref, else: ref),
        retry: retry,
        max_retries: max_retries,
        events: events
    }
  end

  defdelegate append(messages, message), to: Retention, as: :append_message

  def append_message(state, message), do: %{state | messages: append(state.messages, message)}

  def append_returns(state, parts) do
    case retain_returns(state, parts) do
      {:ok, updated} -> updated
      {:error, reason} -> throw({:exagent_retention, state, reason})
    end
  end

  defp retain_returns(state, []), do: {:ok, state}

  defp retain_returns(state, parts) do
    request =
      if state.continuation_version in [10, 11],
        # Frame10 consumes the canonical attested request, including its absent
        # timestamp/run ID. A fresh live timestamp would change RequestData2's
        # history relative to the just-acknowledged journal.
        do: %Request{parts: parts},
        else: %Request{parts: parts, run_id: state.run_id, timestamp: DateTime.utc_now()}

    with :ok <-
           Retention.check_bytes(
             Retention.appended_history_bytes(state.messages, request),
             state.max_history_bytes,
             :history
           ) do
      {:ok, Result.progress(append_message(state, request))}
    end
  end

  def protect(state, fun) do
    fun.()
  rescue
    error -> fail(state, {:execution_failed, error})
  catch
    :throw, {:exagent_retention, confirmed, reason} -> fail(confirmed, reason)
    :throw, :exagent_stream_cancelled -> fail(state, :cancelled)
    kind, reason -> fail(state, {:execution_failed, {kind, reason}})
  end

  def fail_before_tools(state, calls, reason) do
    message = ToolExecution.reason_msg(reason)
    parts = Enum.map(calls, &restored_or_stub(state, &1, message))
    fail(state, reason, parts)
  end

  def reject_request(state, reason) do
    case ExAgent.Continuation.Writer.reject_request(state, reason) do
      :ok -> fail(state, reason)
      {:error, checkpoint_reason} -> fail(state, checkpoint_reason)
    end
  end

  def fail(state, reason) do
    missing =
      if state.continuation_version in [10, 11] do
        # These calls already have immutable attested returns. If retention
        # prevents appending them, preserve the confirmed history in the error;
        # do not fabricate contradictory stubs (or overflow again in fail/2).
        []
      else
        state.messages
        |> Enum.drop(state.first_new_message_index)
        |> unresolved_calls()
        |> Enum.map(&restored_or_stub(state, &1, "Run stopped before tool execution"))
      end

    fail(state, reason, missing)
  end

  def fail(state, reason, missing) do
    reason = ExAgent.Continuation.Writer.failure_reason(state.continuation, reason)

    if state.continuation_version in [10, 11],
      do: ExAgent.Continuation.Writer.failed(state.continuation)

    reason =
      case ExAgent.Continuation.Writer.fail_turn(state, reason) do
        :ok -> Retention.reason(reason)
        {:error, checkpoint_error} -> Retention.reason(checkpoint_error)
      end

    # Keep the failure and the bounded history if the diagnostic will not fit.
    state =
      case retain_returns(state, missing) do
        {:ok, updated} -> updated
        {:error, _} -> state
      end

    state = Result.refresh_scope(state)
    partial = Result.failure(state, reason)
    Result.notify_progress(state, partial)

    {:error,
     %ExAgent.RunError{
       reason: reason,
       partial: partial,
       hint: ExAgent.RunError.hint_for(reason),
       confirmed_program_steps: state.confirmed_program_steps
     }}
  end

  defp restored_or_stub(state, call, message) do
    restored_tool_return(state, call) || ToolExecution.tool_return(call, :not_executed, message)
  end

  def restored_tool_return(state, call) do
    with %{"cursor" => "batch"} = frame <- state.continuation_frame,
         %Part.ToolReturn{} = part <- ExAgent.Continuation.Frame.outcome(frame, call.tool_call_id) do
      case ExAgent.Continuation.Writer.saved(state.continuation, state.run_id, call.tool_call_id) do
        %Part.ToolReturn{} = settled ->
          settled

        {:settled, settled, _, _} ->
          settled

        _ ->
          ToolExecution.provisional_return(
            part,
            ToolExecution.find_tool(state, call.tool_name),
            state
          )
      end
    else
      _ -> nil
    end
  end

  def fail_guardrail(state, reason, nil), do: fail(state, reason)

  def fail_guardrail(state, reason, verdict) do
    case ExAgent.Continuation.Writer.guardrail_failed(state.continuation, state, verdict) do
      :ok -> fail(state, reason)
      {:error, checkpoint_error} -> fail(state, checkpoint_error)
    end
  end

  defp unresolved_calls(messages) do
    Enum.reduce(messages, [], fn
      %Response{} = response, pending ->
        pending ++ Response.tool_calls(response)

      %Request{parts: parts}, pending ->
        Enum.reduce(parts, pending, fn
          %Part.ToolReturn{tool_call_id: id}, pending -> resolve_call(pending, id)
          %Part.Retry{tool_call_id: id}, pending -> resolve_call(pending, id)
          _, pending -> pending
        end)
    end)
  end

  defp resolve_call(pending, id) do
    case Enum.split_while(pending, &(&1.tool_call_id != id)) do
      {before, [_ | after_call]} -> before ++ after_call
      {before, []} -> before
    end
  end

  def succeed(output, completion, state) do
    case Retention.check(output, state.max_payload_bytes, :output) do
      {:error, reason} -> fail(state, reason)
      :ok -> retained_success(output, completion, state)
    end
  end

  defp retained_success(output, completion, state) do
    state = Result.refresh_scope(state)

    case ExAgent.Continuation.Writer.finish(state.continuation, state, output) do
      :ok -> confirmed_success(output, completion, state)
      {:error, reason} -> fail(state, reason)
    end
  end

  defp confirmed_success(output, {mode, repair, checks}, state) do
    result = %{
      Result.result(output, state, :succeeded)
      | output_mode: mode,
        output_repair: repair,
        output_checks: checks
    }

    report_output_checks(state, mode, checks)
    Result.notify_progress(state, result)
    {:ok, result}
  end

  defp report_output_checks(_state, _mode, nil), do: :ok

  defp report_output_checks(state, mode, checks) do
    counts = Enum.frequencies_by(checks, fn {_name, verdict} -> verdict.status end)
    measures = Map.merge(%{total: map_size(checks), passed: 0, failed: 0, error: 0}, counts)
    names = Enum.map(state.agent.output_checks, &elem(&1, 0))

    ExAgent.Telemetry.execute([:output, :checks], measures, %{
      agent: state.agent.name,
      run_id: state.run_id,
      root_run_id: state.root_run_id,
      attempt_id: state.attempt_id,
      mode: mode,
      failed_checks: Enum.filter(names, &(checks[&1].status == :failed)),
      error_checks: Enum.filter(names, &(checks[&1].status == :error))
    })
  end

  def new_id(prefix),
    do: prefix <> "_" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
end
