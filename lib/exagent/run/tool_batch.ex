defmodule ExAgent.Run.ToolBatch do
  @moduledoc false
  # Tool batch dispatch: all-or-nothing admission, parallel/exclusive groups,
  # owner/producer protocol, progress while in flight, settlement and pause.

  alias ExAgent.Tool
  alias ExAgent.Tool.Identity
  alias ExAgent.Message.Part.ToolReturn
  alias ExAgent.Message.Request
  alias ExAgent.ExecutionScope
  alias ExAgent.Retention
  alias ExAgent.Continuation.{GuardrailEvidence, HandoffJournal, Writer}
  alias ExAgent.Observability.OpenTelemetry, as: Observability
  alias ExAgent.Run
  alias ExAgent.Run.{CodeMode, Handoff, Loop, Output, Result, ToolExecution}

  @phase :exagent_tool_phase

  def handle_tool_calls(tool_calls, %Run{} = state) do
    if Handoff.conflict?(state, tool_calls),
      do: Run.fail_before_tools(state, tool_calls, :multiple_handoffs),
      else: dispatch_tool_calls(tool_calls, state)
  end

  defp dispatch_tool_calls(tool_calls, state) do
    output_names = MapSet.new(state.params.output_tools, & &1.name)

    case Enum.split_with(tool_calls, &MapSet.member?(output_names, &1.tool_name)) do
      # The model occasionally emits MORE than one output call in one response.
      # Only the first is processed; the rest must still get ToolReturns so the
      # assistant→tool_result pairing stays 1:1 and the history replays cleanly
      # on the next provider request (OpenAI/Anthropic reject mismatched pairs).
      {[output_call | extra_output_calls], siblings} ->
        Output.handle_output_call(output_call, extra_output_calls ++ siblings, state)

      # Derived from the step, not the request flag, so a response recovered
      # after a crash is guarded too.
      {[], fn_calls} ->
        if Loop.final_step?(state),
          do: Run.fail_before_tools(state, fn_calls, {:max_steps_exceeded, state.max_steps}),
          else: execute_tool_calls(fn_calls, state)
    end
  end

  defp execute_tool_calls(fn_calls, state) do
    case check_tool_calls_limit(state, length(fn_calls)) do
      :ok ->
        {parts, controls, transfer, timing, state} = execute_function_tools(fn_calls, state)

        {parts, checkpoint_error} =
          Writer.settle(state.continuation, state, parts, controls)

        parts =
          if settlement_unconfirmed?(checkpoint_error) &&
               GuardrailEvidence.active?(state, :tool_output),
             do: withhold_unconfirmed(parts),
             else: parts

        if state.continuation_guardrail_policy, do: publish_returns(parts, timing, state)

        inputs =
          Enum.zip(parts, controls)
          |> Enum.map(fn {part, {retry, error}} ->
            {part.tool_name, part.status, retry, error}
          end)

        limits = ExAgent.Continuation.Writer.limits(state.continuation, state)

        {retries, error} =
          ExAgent.Continuation.ToolEvidence.reduce(inputs, state.tool_retries, limits)

        error =
          case Writer.tool_resolution(
                 state.continuation,
                 state,
                 parts,
                 controls,
                 checkpoint_error,
                 error
               ) do
            :ok -> error || checkpoint_error
            {:error, reason} -> error || checkpoint_error || reason
            {:child_refusal, reason} -> reason
          end

        state =
          Enum.reduce(parts, state, fn part, st ->
            %{st | usage: Result.merge_usage(st.usage, part.usage)}
          end)

        state = %{
          state
          | tool_calls: state.tool_calls + length(fn_calls),
            tool_retries: retries
        }

        program_steps = CodeMode.take_steps(state, parts)

        cond do
          error ->
            state =
              Run.append_returns(
                %{state | confirmed_program_steps: program_steps},
                Enum.reject(parts, &(&1.status in [:pending, :deferred]))
              )

            verdict =
              if state.continuation_guardrail_policy &&
                   not settlement_unconfirmed?(checkpoint_error),
                 do: :tool

            Run.fail_guardrail(state, error, verdict)

          # An approval or a deferred call waits; the batch resumes when all resolve.
          Enum.any?(parts, &(&1.status in [:pending, :deferred])) ->
            pause_run(state, parts)

          true ->
            with {:ok, transfer} <- recover_transfer(state, parts, transfer),
                 :ok <- consume_tool_batch(state) do
              state = Run.append_returns(%{state | continuation_frame: nil}, parts)
              Run.protect(state, fn -> Handoff.continue(state, transfer, parts) end)
            else
              {:error, reason} ->
                Run.fail(state, reason)
            end
        end

      {:error, reason} ->
        Run.fail_before_tools(state, fn_calls, reason)
    end
  end

  defp settlement_unconfirmed?(error),
    do: error not in [nil, :continuation_guardrail_control_unconfirmed]

  defp withhold_unconfirmed(parts) do
    Enum.map(parts, fn part ->
      if part.status in [:pending, :deferred],
        do: part,
        else: ToolReturn.withhold(part)
    end)
  end

  defp recover_transfer(%{handoff_journal: nil}, _parts, transfer), do: {:ok, transfer}

  defp recover_transfer(state, parts, _volatile_transfer) do
    candidate =
      Enum.find_value(parts, fn
        %{status: :succeeded, payload_omitted: nil} = part ->
          if target = HandoffJournal.target(state, part.tool_name), do: {part, target}

        _ ->
          nil
      end)

    case candidate do
      nil ->
        {:ok, nil}

      {part, target} ->
        with {:ok, args} <-
               Writer.handoff_args(state.continuation, state, part.tool_call_id, target),
             do: {:ok, {target["to"], args, part.tool_call_id}}
    end
  end

  defp check_tool_calls_limit(%{continuation_frame: %{"cursor" => "batch"}} = state, _),
    do: ExecutionScope.check_reserved_tools(state.execution_scope, state.model_request_id)

  defp check_tool_calls_limit(state, incoming) do
    if state.continuation,
      do: ExAgent.Continuation.Writer.batch(state.continuation, state),
      else: ExecutionScope.admit_tools(state.execution_scope, state.model_request_id, incoming)
  end

  defp consume_tool_batch(%Run{continuation_version: durable_version} = state)
       when durable_version in [10, 11],
       do: ExAgent.Continuation.Writer.consume10(state.continuation, state, "batch_consume")

  defp consume_tool_batch(_), do: :ok

  defp pause_run(state, parts) do
    state = Result.refresh_scope(state)

    case ExAgent.Continuation.Writer.pause(state.continuation, state, parts) do
      {:ok, reference} ->
        reference = Map.put(reference, :attempt_id, state.attempt_id)
        paused = Result.result(nil, state, :paused) |> Map.put(:continuation, reference)
        Result.notify_progress(state, paused)

        if is_nil(state.parent_run_id) do
          record = ExAgent.Continuation.Writer.confirmed_record(state.continuation)

          Run.emit(state, :approval_requested, %{
            continuation: reference,
            pending: ExAgent.Continuation.inbox(record)
          })
        end

        {:ok, paused}

      {:error, reason} ->
        Run.fail(state, reason)
    end
  end

  # All admitted outcomes are collected before deciding whether to continue.
  # A task publishes its successful effect before running fallible after-hooks,
  # so even a timeout in that hook cannot erase the completed operation.
  defp execute_function_tools(calls, %Run{} = state, base_ctx \\ nil, observe \\ nil) do
    # A live tool batch can contain queued calls or several exclusive groups.
    # Fence new work on a trip while already dispatched calls settle. Durable
    # compositions have their own persisted fatal frontier at admission.
    state =
      if is_nil(state.continuation) and is_nil(state.tool_guardrail_stop) and
           Enum.any?(state.guardrails, &(&1.stage in [:tool_input, :tool_output])) do
        %{state | tool_guardrail_stop: :atomics.new(1, [])}
      else
        state
      end

    base_ctx = base_ctx || Run.build_context(state)
    owner = self()
    batch_ref = make_ref()
    state = batch_progress(state, calls, %{})
    {worker_state, base_ctx} = worker_input(state, base_ctx, calls)
    batch_started = System.monotonic_time()

    {producer, monitor} =
      Process.spawn(
        fn ->
          state = worker_state
          Process.flag(:trap_exit, true)

          if state.continuation_version not in [10, 11],
            do: ExecutionScope.watch_worker(state.execution_scope)

          results =
            ExAgent.Continuation.Worker.run(state, :producer, nil, fn ->
              execute_call =
                fn call ->
                  ExAgent.Continuation.Worker.run(state, :tool, call.tool_call_id, fn ->
                    start = System.monotonic_time()

                    outcome =
                      try do
                        watched =
                          if state.continuation_version in [10, 11],
                            do: {:ok, nil},
                            else: ExecutionScope.watch_worker(state.execution_scope)

                        case watched do
                          {:ok, _guardian} ->
                            reference =
                              Identity.call_ref(
                                state.run_id,
                                state.model_request_id,
                                call.tool_call_id
                              )

                            tool = ToolExecution.find_tool(state, call.tool_name)

                            attrs =
                              state
                              |> Observability.ids()
                              |> Map.merge(
                                Observability.tool_attributes(reference, tool, state.agent.name)
                              )
                              |> Map.merge(program_span_attributes(state.tool_program_step))

                            Observability.around(
                              state.observability,
                              :tool,
                              attrs,
                              state.trace_context,
                              fn operation ->
                                ctx = %{
                                  base_ctx
                                  | trace_context: Observability.context(operation)
                                }

                                outcome =
                                  ToolExecution.run_tool_raw(
                                    call,
                                    ctx,
                                    state,
                                    owner,
                                    batch_ref,
                                    operation
                                  )

                                {part, _, _} = Handoff.outcome(outcome)

                                cond do
                                  part.content_withheld ->
                                    Observability.attributes(operation, %{
                                      "exagent.tool.content_withheld" => true
                                    })

                                  part.status == :succeeded and
                                      not GuardrailEvidence.active?(state, :tool_output) ->
                                    Observability.content(
                                      operation,
                                      :tool_result,
                                      ExAgent.Tool.Content.preview(part.content)
                                    )

                                  true ->
                                    :ok
                                end

                                outcome
                              end
                            )

                          {:error, reason} ->
                            {ToolExecution.tool_return(
                               call,
                               :not_executed,
                               ToolExecution.reason_msg(reason)
                             ), false, reason}
                        end
                      catch
                        kind, reason ->
                          part =
                            if state.continuation_version in [10, 11] or dispatched?(),
                              do: ToolExecution.interrupted_return(call),
                              else: ToolExecution.not_admitted_return(call)

                          {part, false, {:tool_execution_failed, call.tool_name, {kind, reason}}}
                      end

                    {Handoff.retain(outcome, state.tool_return_bytes),
                     System.monotonic_time() - start}
                  end)
                end

              try do
                # Consecutive parallel calls share a concurrent group; an
                # exclusive tool runs alone, as a barrier between groups.
                calls
                |> tool_batch_groups(state)
                |> Enum.flat_map(fn group ->
                  run_tool_group(group, execute_call, state, owner, batch_ref)
                end)
              catch
                kind, reason -> Enum.map(calls, &{{:exit, {kind, reason}}, &1})
              end
            end)

          send(owner, {:exagent_batch, batch_ref, results})
        end,
        [:monitor]
      )

    watch_batch_owner(owner, producer)

    {results, {confirmed, dispatched}, state} =
      try do
        {results, confirmed, dispatched, state, down?} =
          await_tool_batch(batch_ref, monitor, calls, state, %{}, MapSet.new(), observe)

        if state.continuation do
          for {{:exit, :killed}, call} <- results,
              match?(
                %Tool{effect: :write, max_heap_bytes: bytes} when is_integer(bytes),
                ToolExecution.find_tool(state, call.tool_name)
              ) do
            Writer.interrupted_tool(state.continuation, state, call.tool_call_id)
          end
        end

        if state.continuation_version in [10, 11] do
          unless down? do
            receive do
              {:DOWN, ^monitor, :process, ^producer, _} -> :ok
            end
          end

          case ExAgent.Continuation.Writer.drain_node(state.continuation, state.run_id) do
            :ok -> :ok
            {:error, reason} -> throw({:exagent_retention, state, reason})
          end
        end

        {results, {confirmed, dispatched}, state}
      after
        Process.unlink(producer)
        if Process.alive?(producer), do: Process.exit(producer, :kill)
        Process.demonitor(monitor, [:flush])
        flush_tool_batch(batch_ref)
      end

    batch_duration = System.monotonic_time() - batch_started

    {parts, controls, transfer, timing} =
      Enum.reduce(results, {[], [], nil, []}, fn {task_result, call},
                                                 {parts, controls, transfer, timing} ->
        {outcome, duration, duration_measured?} =
          case task_result do
            {:ok, {outcome, duration}} ->
              {outcome, duration, true}

            {:exit, reason} ->
              {stopped(call, reason, confirmed, dispatched, state), batch_duration, false}
          end

        {part, retry?, error} = Handoff.outcome(outcome)
        timing = [{duration, duration_measured?} | timing]

        {[part | parts], [{retry?, error} | controls], Handoff.transfer(outcome) || transfer,
         timing}
      end)

    parts = Enum.reverse(parts)
    timing = Enum.reverse(timing)
    if is_nil(state.continuation_guardrail_policy), do: publish_returns(parts, timing, state)
    {parts, Enum.reverse(controls), transfer, timing, state}
  end

  def run_nested(call, ctx, %Run{continuation: nil} = state, metadata, observe) do
    {:effect, _, scope, _, deadline, _} = Process.get(@phase)
    scope = ExecutionScope.limit_deadline(scope, deadline)
    request = state.model_request_id

    # A separate admission under the already reserved model request, like a
    # retry after a lost read. The enclosing exclusive tool holds its slot.
    with :ok <- check_nested_deadline(scope),
         :ok <- Retention.check(call, state.max_payload_bytes, :hook),
         :ok <- ExecutionScope.admit_retry_tool(scope, call.tool_call_id, request) do
      state = %{
        state
        | execution_scope: scope,
          on_progress: nil,
          trace_context: ctx.trace_context,
          tool_program_step: metadata
      }

      ctx = %{ctx | execution_scope: scope, deadline: scope.deadline}

      {[part], [{retry?, reason}], nil, _timing, _state} =
        execute_function_tools([call], state, ctx, observe)

      if part.status == :unknown do
        ExecutionScope.retain_uncertain_tool_usage(scope, {request, call.tool_call_id})
      end

      {:ok, part, retry?, reason}
    end
  end

  defp program_span_attributes(nil), do: %{}

  defp program_span_attributes(%{program_call_ref: ref, program_step: step, effect: effect}) do
    %{
      "exagent.tool.program_call_ref" => ref,
      "exagent.tool.program_step" => step,
      "exagent.tool.effect" => Atom.to_string(effect)
    }
  end

  defp check_nested_deadline(scope) do
    if ExecutionScope.remaining_timeout(scope, :infinity) > 0,
      do: :ok,
      else: {:error, :deadline_exceeded}
  end

  defp publish_returns(parts, timing, state) do
    Enum.each(Enum.zip(parts, timing), fn {part, {duration, duration_measured?}} ->
      # A call waiting for approval finishes in the attempt that executes it.
      tool = Identity.name(ToolExecution.find_tool(state, part.tool_name))
      reference = Identity.call_ref(state.run_id, state.model_request_id, part.tool_call_id)

      if part.status != :pending,
        do:
          Run.emit(state, :tool_call_finished, %{
            tool: tool,
            call_ref: reference,
            return: %{
              part
              | content:
                  if(part.status != :deferred, do: ExAgent.Tool.Content.preview(part.content))
            },
            duration_measured: duration_measured?,
            duration_ms: System.convert_time_unit(duration, :native, :millisecond)
          })

      metadata =
        %{
          tool_name: tool,
          call_ref: reference,
          run_id: state.run_id,
          agent: state.agent.name,
          status: part.status,
          duration_measured: duration_measured?,
          success: part.status == :succeeded
        }
        |> Map.merge(state.tool_program_step || %{})
        |> ExAgent.Jobs.Durable.ToolModel.mark(state.model)

      ExAgent.Telemetry.execute([:tool, :stop], %{duration: duration}, metadata)
    end)
  end

  # The live worker reads request history only through the context of a tool
  # or tool hook. Keep the owner's canonical list and its model projection
  # out of the producer and Task.async_stream closures. Durable workers use
  # the complete state for their attested checkpoints.
  defp worker_input(%{continuation: nil} = state, ctx, calls) do
    needs_context =
      not is_nil(state.execution_scope.fixture) or
        Enum.any?(calls, fn call ->
          match?(%Tool{takes_ctx: true}, ToolExecution.find_tool(state, call.tool_name))
        end) or
        Enum.any?(state.capabilities, fn cap ->
          mod = ExAgent.Run.Capabilities.impl(cap)

          not Code.ensure_loaded?(mod) or function_exported?(mod, :before_tool_call, 3) or
            function_exported?(mod, :after_tool_call, 4)
        end)

    worker = %{
      state
      | messages: [],
        handoff_history: nil,
        model_request: nil,
        request_messages: nil
    }

    {worker, if(needs_context, do: ctx, else: %{ctx | messages: []})}
  end

  defp worker_input(state, ctx, _calls), do: {state, ctx}

  # A task stopped before the owner recorded its dispatch never started the
  # effect (K3 C4); afterwards it may have. Durable frames classify by their
  # persisted phase and keep `:unknown`. The exit reason stays in the RunError.
  defp stopped(call, reason, confirmed, dispatched, state) do
    cond do
      part = Map.get(confirmed, call.tool_call_id) || Run.restored_tool_return(state, call) ->
        {part, false, {:tool_execution_failed, call.tool_name, {:exit, reason}}}

      state.continuation_version in [10, 11] or MapSet.member?(dispatched, call.tool_call_id) ->
        retain_capped_usage(state, call)

        {ToolExecution.interrupted_return(call), false,
         {:tool_execution_failed, call.tool_name, {:exit, reason}}}

      reason == :timeout ->
        {ToolExecution.not_admitted_return(call), false,
         {:tool_admission_timeout, call.tool_name}}

      true ->
        {ToolExecution.not_admitted_return(call), false,
         {:tool_execution_failed, call.tool_name, {:exit, reason}}}
    end
  end

  defp retain_capped_usage(%Run{continuation: nil} = state, call) do
    case ToolExecution.find_tool(state, call.tool_name) do
      %Tool{max_heap_bytes: bytes} when is_integer(bytes) ->
        ExecutionScope.retain_uncertain_tool_usage(
          state.execution_scope,
          {state.model_request_id, call.tool_call_id}
        )

      _ ->
        :ok
    end
  end

  defp retain_capped_usage(_state, _call), do: :ok

  # Results stay in call order: groups preserve it, and run one after another.
  defp tool_batch_groups(calls, state) do
    calls
    |> Enum.map(fn call ->
      tool = ToolExecution.find_tool(state, call.tool_name)
      heap = heap_options(tool)
      timer_status = if heap, do: :atomics.new(1, [])
      {{call, tool_timeout(tool, state.tool_timeout), heap, timer_status}, exclusive_tool?(tool)}
    end)
    |> Enum.chunk_while(
      [],
      fn
        {entry, false}, [{_, false} | _] = group -> {:cont, [{entry, false} | group]}
        {entry, exclusive}, [] -> {:cont, [{entry, exclusive}]}
        {entry, exclusive}, group -> {:cont, tool_group(group), [{entry, exclusive}]}
      end,
      fn
        [] -> {:cont, []}
        group -> {:cont, tool_group(group), []}
      end
    )
  end

  defp tool_group(group), do: group |> Enum.reverse() |> Enum.map(&elem(&1, 0))

  # Observe completed tasks as they arrive. Apply their results in model call
  # order after the group finishes.
  defp run_tool_group(entries, execute_call, state, owner, batch_ref) do
    scope = state.execution_scope

    concurrency =
      state.max_concurrent_tools || state.agent.max_concurrent_tools || System.schedulers_online()

    max_timeout = entries |> Enum.map(&elem(&1, 1)) |> Enum.max()
    # Admission and effect each have the tool's timeout; each task arms its
    # own timers, and this bound only backs them up.
    backstop = ExecutionScope.remaining_timeout(scope, 2 * max_timeout)
    publish? = is_function(state.on_progress, 1) and is_nil(state.continuation)

    outcomes =
      entries
      |> Task.async_stream(
        fn {call, timeout, heap, timer_status} ->
          outcome = execute_timed_tool(call, execute_call, scope, timeout, heap, timer_status)
          {call.tool_call_id, outcome}
        end,
        max_concurrency: concurrency,
        ordered: false,
        zip_input_on_exit: true,
        timeout: backstop,
        on_timeout: :kill_task
      )
      |> Map.new(fn
        {:ok, {id, :slot_expired}} ->
          {id, {:exit, :timeout}}

        {:ok, {id, {outcome, _} = result}} ->
          {part, _, _} = Handoff.outcome(outcome)

          if publish? and part.status not in [:pending, :deferred],
            do: send(owner, {:exagent_tool_settled, batch_ref, part})

          {id, {:ok, result}}

        # Without a heap override, the task's own timer sends the kill.
        {:exit, {{call, _, nil, nil}, :killed}} ->
          {call.tool_call_id, {:exit, :timeout}}

        {:exit, {{call, _, _heap, timer_status}, :killed}} ->
          reason = if :atomics.get(timer_status, 1) == 1, do: :timeout, else: :killed
          {call.tool_call_id, {:exit, reason}}

        {:exit, {{call, _, _, _}, reason}} ->
          {call.tool_call_id, {:exit, reason}}
      end)

    Enum.map(entries, fn {call, _timeout, _heap, _timer_status} ->
      {Map.fetch!(outcomes, call.tool_call_id), call}
    end)
  end

  # The admission (hooks, validation, permissions, `:approve`) runs under its
  # own timer, within the run deadline; `dispatch/3` rearms it for the effect.
  # A kill stops the task even when it traps exits. A later wave may have spent
  # part of its deadline waiting for a slot.
  defp execute_timed_tool(call, execute_call, scope, timeout, heap, timer_status) do
    case ExecutionScope.remaining_timeout(scope, timeout) do
      0 ->
        :slot_expired

      remaining ->
        if heap, do: Process.flag(:max_heap_size, heap)
        arm_timer(:admission, scope, timeout, remaining, timer_status)

        try do
          execute_call.(call)
        after
          case Process.delete(@phase) do
            {_, timer, _, _, _, _} -> :timer.cancel(timer)
            nil -> :ok
          end
        end
    end
  end

  defp arm_timer(phase, scope, timeout, remaining, timer_status) do
    deadline = System.monotonic_time(:millisecond) + remaining
    {:ok, timer} = kill_after(remaining, timer_status)
    Process.put(@phase, {phase, timer, scope, timeout, deadline, timer_status})
  end

  defp kill_after(remaining, nil), do: :timer.kill_after(remaining)

  defp kill_after(remaining, timer_status) do
    task = self()

    expire = fn ->
      if Process.alive?(task) do
        :atomics.put(timer_status, 1, 1)
        Process.exit(task, :kill)
      end
    end

    :timer.apply_after(remaining, :erlang, :apply, [expire, []])
  end

  @doc false
  def remaining_tool_time do
    case Process.get(@phase) do
      {_, _, _, _, deadline, _} -> max(deadline - System.monotonic_time(:millisecond), 0)
      nil -> :infinity
    end
  end

  @doc false
  # Called by a tool task right before the effect. The task waits until the
  # owner has recorded the dispatch, so a task stopped earlier never started it
  # (`:not_executed`), and one stopped later may have (`:unknown`).
  def dispatch(owner, batch_ref, call_id) do
    case Process.get(@phase) do
      {:admission, timer, scope, timeout, _deadline, timer_status} ->
        send(owner, {:exagent_tool_dispatched, batch_ref, self(), call_id})

        receive do
          {^batch_ref, :dispatched, ^call_id} ->
            :timer.cancel(timer)

            case ExecutionScope.remaining_timeout(scope, timeout) do
              0 ->
                {:error, :deadline_exceeded}

              remaining ->
                arm_timer(:effect, scope, timeout, remaining, timer_status)
                :ok
            end

          {^batch_ref, :stopped, ^call_id} ->
            :stopped
        end

      _ ->
        :ok
    end
  end

  defp dispatched?, do: match?({:effect, _, _, _, _, _}, Process.get(@phase))

  defp heap_options(%Tool{max_heap_bytes: bytes}) when is_integer(bytes) do
    %{
      size: div(bytes, :erlang.system_info(:wordsize)),
      kill: true,
      error_logger: false,
      include_shared_binaries: true
    }
  end

  defp heap_options(_tool), do: nil

  defp tool_timeout(%Tool{timeout: timeout}, _default) when is_integer(timeout) and timeout > 0,
    do: timeout

  defp tool_timeout(_tool, default), do: default

  defp exclusive_tool?(%Tool{concurrency: :exclusive}), do: true
  defp exclusive_tool?(_tool), do: false

  @doc false
  def await_tool_batch(ref, monitor, calls, state, confirmed, dispatched, observe \\ nil) do
    receive do
      {:exagent_tool_dispatched, ^ref, task, call_id} ->
        # The owner's atomic read is the grant point, including requests that
        # were already waiting in its mailbox when another tool tripped.
        dispatched =
          if state.tool_guardrail_stop && :atomics.get(state.tool_guardrail_stop, 1) == 1 do
            send(task, {ref, :stopped, call_id})
            dispatched
          else
            send(task, {ref, :dispatched, call_id})
            MapSet.put(dispatched, call_id)
          end

        await_tool_batch(ref, monitor, calls, state, confirmed, dispatched, observe)

      {:exagent_tool_confirmed, ^ref, task, part, _effect_attempt, observed_usage} ->
        persistence =
          ExAgent.Continuation.Writer.observed_outcome(
            state.continuation,
            state,
            part,
            observed_usage
          )

        {part, persistence} =
          case persistence do
            {:omitted, retained, reason} -> {retained, {:error, reason}}
            other -> {part, other}
          end

        provisional =
          ToolExecution.provisional_return(
            part,
            ToolExecution.find_tool(state, part.tool_name),
            state
          )

        if observe, do: observe.(part)

        confirmed = Map.put(confirmed, part.tool_call_id, provisional)
        state = batch_progress(state, calls, confirmed)
        send(task, {ref, :confirmed, part.tool_call_id, part, persistence})
        await_tool_batch(ref, monitor, calls, state, confirmed, dispatched, observe)

      {:exagent_tool_settled, ^ref, part} ->
        case Map.get(confirmed, part.tool_call_id) do
          ^part ->
            await_tool_batch(ref, monitor, calls, state, confirmed, dispatched, observe)

          _ ->
            confirmed = Map.put(confirmed, part.tool_call_id, part)
            state = batch_progress(state, calls, confirmed)
            await_tool_batch(ref, monitor, calls, state, confirmed, dispatched, observe)
        end

      {:exagent_batch, ^ref, results} ->
        {results, confirmed, dispatched, state, false}

      {:DOWN, ^monitor, :process, _, reason} ->
        {Enum.map(calls, &{{:exit, reason}, &1}), confirmed, dispatched, state, true}
    end
  end

  defp flush_tool_batch(ref) do
    receive do
      {:exagent_tool_confirmed, ^ref, _, _, _, _} -> flush_tool_batch(ref)
      {:exagent_tool_dispatched, ^ref, _, _} -> flush_tool_batch(ref)
      {:exagent_tool_settled, ^ref, _} -> flush_tool_batch(ref)
      {:exagent_batch, ^ref, _} -> flush_tool_batch(ref)
    after
      0 -> :ok
    end
  end

  defp watch_batch_owner(owner, producer) do
    spawn(fn ->
      owner_monitor = Process.monitor(owner)
      producer_monitor = Process.monitor(producer)

      receive do
        {:DOWN, ^owner_monitor, :process, ^owner, _} -> Process.exit(producer, :kill)
        {:DOWN, ^producer_monitor, :process, ^producer, _} -> :ok
      end
    end)
  end

  defp batch_progress(state, calls, confirmed) do
    captured = Result.refresh_scope(state)
    if captured.on_progress, do: publish_batch_progress(captured, calls, confirmed)

    # Keep only accounting on the waiting owner. Provisional tool resolutions
    # are a published projection, never appended repeatedly to canonical history.
    %{state | scope_snapshot: captured.scope_snapshot, usage_status: captured.usage_status}
  end

  defp publish_batch_progress(state, calls, confirmed) do
    parts =
      Enum.map(calls, fn call ->
        Map.get(confirmed, call.tool_call_id) ||
          ToolExecution.tool_return(call, :unknown, "Tool batch is still in flight")
      end)

    request = %Request{parts: parts, run_id: state.run_id, timestamp: DateTime.utc_now()}
    # A provisional snapshot must not evict the owner's canonical history index.
    snapshot = %{
      state
      | tool_calls: state.tool_calls + length(calls),
        messages: state.messages ++ [request]
    }

    Result.notify_progress(snapshot, Result.result(nil, snapshot, :running))
  end
end
