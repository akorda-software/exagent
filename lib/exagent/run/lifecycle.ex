defmodule ExAgent.Run.Lifecycle do
  @moduledoc false
  # Run attempt lifecycle behind `ExAgent.run/3` and `ExAgent.resume/3`:
  # admission, observability span, run telemetry/events, execution scope and
  # continuation writer opening and closing.

  alias ExAgent.Message.Part
  alias ExAgent.Continuation.{Capabilities, GuardrailEvidence, HandoffJournal, Record}
  alias ExAgent.{Catalog, ExecutionScope}
  alias ExAgent.Continuation.Writer
  alias ExAgent.Retention
  alias ExAgent.Observability.OpenTelemetry, as: Observability
  alias ExAgent.Run
  alias ExAgent.Run.{Handoff, Loop, Restore, Result}
  alias ExAgent.UsageCoverage

  def run(agent, prompt, opts, observer \\ &ExAgent.Run.Capabilities.after_run/2, admitted \\ nil) do
    opts = ExAgent.Continuation.Writer.bind_run_options(opts)
    {prompt, prompt_check} = prompt_content(prompt)
    state = Run.init_state(agent, prompt, opts)

    admission =
      with :ok <- prompt_check,
           :ok <- Run.retention_input(state),
           :ok <- steering_supported(opts),
           :ok <- durable_definition(state, opts),
           {:ok, config} <- continuation_config(opts),
           {:ok, state} <- HandoffJournal.prepare(state, config) do
        policy = if config, do: GuardrailEvidence.bind(state.guardrails, config.policy)
        {:ok, %{state | continuation_guardrail_policy: policy}}
      end

    case admission do
      {:ok, state} -> run_retained(state, opts, observer, admitted)
      {:error, reason} -> rejected(state, opts, reason)
    end
  end

  # A run refused before it starts (ExAgent.run_child/4 inside a durable run):
  # the same failed result as an admission error, without telemetry or effects.
  def reject(agent, prompt, opts, reason) do
    {prompt, _} = prompt_content(prompt)
    rejected(Run.init_state(agent, prompt, opts), opts, reason)
  end

  defp rejected(state, opts, reason) do
    previous = Keyword.get(opts, :message_history, [])

    previous =
      if Retention.limit?(state.max_history_bytes) and
           Retention.bytes(previous) <= state.max_history_bytes, do: previous, else: []

    Run.fail(
      %{state | messages: previous, first_new_message_index: length(previous), prompt: nil},
      reason
    )
  end

  defp prompt_content(prompt) do
    case Part.User.normalize_content(prompt) do
      {:ok, content} -> {content, :ok}
      error -> {prompt, error}
    end
  end

  # Option keys and static values were checked at the ExAgent boundary; the
  # continuation map itself is checked by its writer.
  defp continuation_config(opts), do: ExAgent.Continuation.Writer.config(opts[:continuation])

  defp durable_definition(state, opts) do
    case opts[:continuation] do
      %{} = config ->
        with :ok <- Capabilities.structured_output(state.agent, :agent),
             :ok <- ExAgent.Tool.CodeMode.check_durable(state.agent, :agent),
             :ok <- GuardrailEvidence.support(state.agent, state.guardrails, config),
             do: ExAgent.Continuation.Delegation.check_agent(state.agent, :agent)

      _ ->
        :ok
    end
  end

  defp steering_supported(opts) do
    if opts[:on_steering] && opts[:continuation],
      do: Capabilities.check(:steering, :agent),
      else: :ok
  end

  def resume(
        source,
        reference,
        opts,
        observer \\ &ExAgent.Run.Capabilities.after_run/2,
        admitted \\ nil
      )

  def resume(source, reference, opts, observer, admitted) do
    case Catalog.cast(source) do
      {:ok, catalog} ->
        resume_catalog(catalog, reference, opts, observer, admitted)

      :error ->
        resume_record(source, reference, Writer.bind_run_options(opts), observer, admitted, nil)
    end
  end

  defp resume_catalog(catalog, reference, opts, observer, admitted) do
    with {:ok, runtime} <- Writer.agent_runtime_config(opts[:continuation]),
         {:ok, record} <- Record.load_resume_record(runtime.store, runtime.id, reference),
         :ok <- Writer.check_fence(runtime, record),
         :ok <- Record.resume_ready(record),
         true <- record["record_version"] == 1,
         identity = Catalog.record_identity(record),
         {:ok, entry} <- Catalog.resolve(catalog, identity.definition),
         opts <-
           Writer.bind_run_options(
             Keyword.put(opts, :continuation, Catalog.binding(entry, runtime))
           ),
         bound = %{entry | binding: opts[:continuation]},
         {:ok, _} <- Catalog.check_identity(bound, identity) do
      ExAgent.RunStream.bind_capabilities(entry.agent.capabilities)

      entry.agent
      |> resume_record(reference, opts, observer, admitted, record)
      |> Catalog.classify(catalog)
    else
      false -> unresolved_resume(reference, :unsupported_operation)
      {:error, reason} -> unresolved_resume(reference, reason)
    end
  end

  defp resume_record(agent, reference, opts, observer, admitted, loaded) do
    state = Run.init_state(agent, nil, opts)

    with :ok <- steering_supported(opts),
         :ok <- durable_definition(state, opts),
         {:ok, config} when not is_nil(config) <- continuation_config(opts),
         {:ok, record} <- load_resume(config, reference, loaded),
         :ok <- Writer.check_fence(config, record),
         :ok <- Record.resume_ready(record),
         {:ok, state, frame, floor} <- ExAgent.Continuation.Frame.restore(state, record, config),
         state = %{state | continuation_frame: frame},
         {:ok, state} <- Restore.restore_children(state, record, config),
         :ok <- Restore.continuation_model_preflight(state),
         :ok <- Run.retention_input(state) do
      state = Restore.protect_reconciled_response(state, record)

      opts =
        Keyword.merge(opts,
          continuation_record: record,
          continuation_reference: reference,
          permission_floor: floor
        )

      run_retained(state, opts, observer, admitted)
    else
      {:error, reason} -> Run.fail(state, reason)
      _ -> Run.fail(state, :invalid_continuation_configuration)
    end
  end

  defp load_resume(_config, _reference, %{} = record), do: {:ok, record}

  defp load_resume(config, reference, nil),
    do: Record.load_resume_record(config.store, config.id, reference)

  defp unresolved_resume(reference, reason) do
    run_id =
      if Record.runtime_reference?(reference), do: reference.run_id, else: Run.new_id("run")

    partial = %ExAgent.Result{
      status: :failed,
      output: nil,
      messages: [],
      new_messages: [],
      usage: ExAgent.Message.Usage.qualify(nil),
      run_id: run_id,
      root_run_id: run_id,
      usage_status: :unknown
    }

    {:error, %ExAgent.RunError{reason: ExAgent.Retention.reason(reason), partial: partial}}
  end

  def run_retained(
        state,
        opts,
        observer \\ &ExAgent.Run.Capabilities.after_run/2,
        admitted \\ nil
      ) do
    if admitted,
      do: admitted.(Result.result(nil, state, :running) |> Map.put(:attempt_id, state.attempt_id))

    agent = Handoff.agent(state)
    config = Observability.configuration(agent.observability, opts)
    state = %{state | observability: config}

    result =
      case Keyword.get(opts, :observability_operation) do
        %Observability.Operation{} = operation ->
          Observability.within(operation, fn -> run_observed(state, opts, operation) end)

        _ when is_nil(config) ->
          run_observed(state, opts, nil)

        _ ->
          Observability.around(
            config,
            :run,
            Map.merge(Observability.ids(state), Observability.agent_attributes(agent.name)),
            opts[:trace_context],
            get_in(opts[:continuation_record], ["execution", "pause_trace"]),
            fn operation ->
              run_observed(state, opts, operation)
            end
          )
      end

    observer.(agent.capabilities, result)
  end

  defp run_observed(state, opts, operation) do
    agent = state.agent
    state = %{state | trace_context: Observability.context(operation)}
    host_operation = opts[:observability_operation]

    if operation do
      Observability.attributes(operation, Observability.agent_attributes(agent.name))

      Observability.content(
        operation,
        :input_messages,
        Observability.prompt_messages(opts[:job_notice] || state.prompt)
      )
    end

    run_metadata = %{
      agent: agent.name,
      run_id: state.run_id,
      root_run_id: state.root_run_id,
      parent_run_id: state.parent_run_id,
      attempt_id: state.attempt_id,
      namespace: ExAgent.Telemetry.namespace(state.namespace),
      telemetry_span_context: Run.new_id("span")
    }

    run_metadata = ExAgent.Jobs.Durable.ToolModel.mark(run_metadata, agent.model)
    start = System.monotonic_time()
    ExAgent.Telemetry.execute([:run, :start], %{system_time: System.system_time()}, run_metadata)

    result = Run.protect(state, fn -> execute_scoped(state, opts) end)
    duration = System.monotonic_time() - start

    case result do
      {:ok, %{status: :paused} = res} ->
        finish_step(state, res, :paused)

        Run.emit(
          %{state | run_step: res.run_step, attempt_id: res[:attempt_id]},
          :run_paused,
          Map.merge(
            %{continuation: res.continuation},
            Map.take(res, [:historical_uncertainty, :attempt_id])
          )
        )

        emit_run_stop(run_metadata, res, duration)

      {:ok, %{usage: usage, run_step: steps} = res} ->
        finish_step(state, res, :succeeded)

        Run.emit(
          %{state | run_step: steps, attempt_id: res[:attempt_id]},
          :run_finished,
          Map.merge(
            %{
              output: res.output,
              usage: usage,
              steps: steps
            },
            Map.take(res, [:historical_uncertainty, :attempt_id])
          )
        )

        emit_run_stop(run_metadata, res, duration)

      {:error, %ExAgent.RunError{} = error} ->
        finish_step(state, error.partial, :failed)

        Run.emit(
          %{state | run_step: error.partial.run_step, attempt_id: error.partial[:attempt_id]},
          :run_failed,
          %{reason: error.reason}
        )

        ExAgent.Telemetry.execute(
          [:run, :exception],
          %{duration: duration},
          Map.merge(run_metadata, %{
            attempt_id: error.partial[:attempt_id],
            reason: ExAgent.ErrorProjection.diagnostic(error.reason)
          })
          |> Map.merge(UsageCoverage.telemetry(error.partial))
        )
    end

    unless host_operation, do: Observability.run_result(operation, result)
    result
  end

  # The run's outcome closes the step still open, after its last element.
  defp finish_step(state, result, outcome),
    do: Run.finish_step(%{state | attempt_id: result[:attempt_id]}, outcome)

  defp emit_run_stop(run_metadata, result, duration) do
    ExAgent.Telemetry.execute(
      [:run, :stop],
      %{duration: duration},
      Map.merge(run_metadata, %{
        attempt_id: result[:attempt_id],
        status: result.status,
        usage: ExAgent.Message.Usage.for_export(result.usage),
        steps: result.run_step
      })
      |> Map.merge(UsageCoverage.telemetry(result))
    )
  end

  defp execute_scoped(
         %{
           continuation: writer,
           execution_scope: %ExecutionScope{} = scope,
           parent_run_id: parent
         } = state,
         _opts
       )
       when is_pid(writer) and not is_nil(parent) do
    try do
      state = Result.progress(state)
      Run.emit(state, :run_started, %{prompt: state.prompt})
      Run.protect(state, fn -> Loop.prepare_run(state) end)
    after
      ExecutionScope.finish_run(scope)
    end
  end

  defp execute_scoped(state, opts) do
    continuation = opts[:continuation]
    on_steering = opts[:on_steering]
    job_notice = opts[:job_notice]

    scope_options =
      opts
      |> Keyword.take([
        :permissions,
        :approve,
        :estimate_cost,
        :deadline,
        :max_depth,
        :max_concurrent_requests,
        :permission_floor,
        :fixture
      ])
      |> Keyword.put(:usage_limits, state.usage_limits)
      |> Keyword.put(:rate_limiter, Handoff.agent(state).rate_limiter)
      |> Keyword.put(:spend_budget, Handoff.agent(state).spend_budget)
      |> Keyword.put(:deadline, ExAgent.Continuation.Writer.deadline(opts))

    opened =
      case Keyword.get(opts, :parent_context) do
        nil ->
          ExecutionScope.start(state.run_id, Handoff.model(state), scope_options)

        %{execution_scope: %ExecutionScope{} = parent} ->
          {view, scope_options} = Keyword.pop(scope_options, :fixture)
          scope_options = Keyword.put(scope_options, :fixture_child_view, view)
          ExecutionScope.join(parent, state.run_id, state.model, scope_options)

        _ ->
          {:error, :invalid_parent_execution_scope}
      end

    case opened do
      {:ok, scope} ->
        state = %{
          state
          | execution_scope: scope,
            root_run_id: scope.root_run_id,
            parent_run_id: scope.parent_run_id
        }

        try do
          with {:ok, state} <- Restore.restore_scope(state),
               {:ok, state} <- Restore.open_continuation(state, opts) do
            try do
              # A resumed run has finished using the decoded journal. Collect
              # its validation buffers before the next external effect.
              if state.continuation_frame, do: :erlang.garbage_collect()

              ExAgent.Steering.with_mailbox(state, on_steering, fn state ->
                state = Result.progress(state)

                unless state.continuation_error &&
                         is_binary(Map.get(job_notice || %{}, :follow_up)) do
                  Run.emit(state, :run_started, %{prompt: job_notice || state.prompt})
                end

                case state.continuation_error do
                  nil -> Run.protect(state, fn -> Loop.prepare_run(state) end)
                  reason -> Run.fail(state, reason)
                end
              end)
            after
              ExAgent.Continuation.Writer.close(state.continuation, continuation)
            end
          else
            {:error, reason} -> Run.fail(state, reason)
          end
        after
          ExecutionScope.finish_run(scope)
          if scope.parent_run_id == nil, do: ExecutionScope.stop(scope)
        end

      {:error, reason} ->
        Run.fail(state, reason)
    end
  end
end
