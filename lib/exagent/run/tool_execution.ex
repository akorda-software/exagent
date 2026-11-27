defmodule ExAgent.Run.ToolExecution do
  @moduledoc false
  # One live tool call: hooks, argument validation, authorization, invocation,
  # delegation and normalized outcomes, plus model-facing diagnostics.

  alias ExAgent.Tool
  alias ExAgent.Tool.Search.Bridge
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.ExecutionScope
  alias ExAgent.MCP.Input, as: MCPInput
  alias ExAgent.Continuation.{GuardrailEvidence, HandoffJournal, Record, Writer}
  alias ExAgent.Continuation.Capabilities, as: DurableCapabilities
  alias ExAgent.Retention
  alias ExAgent.Observability.OpenTelemetry, as: Observability
  alias ExAgent.Run
  alias ExAgent.Run.{Capabilities, DurableToolExecution, Handoff, Lifecycle, Restore, ToolBudget}

  @hook_notice "The tool preparation hook failed."
  @not_admitted_notice "The tool call was stopped before it ran."
  @edit_notice "The reviewer's arguments were rejected."

  # A raw schema-bound success with no portable result becomes a confirmed
  # error with no content. The callable's domain errors always carry text.
  defguardp unportable_result?(part)
            when part.status == :tool_error and is_nil(part.content) and
                   is_nil(part.payload_omitted)

  def run_tool_raw(
        original,
        ctx,
        %Run{continuation_version: durable_version} = state,
        _owner,
        _batch_ref,
        operation
      )
      when durable_version in [10, 11],
      do: DurableToolExecution.run_tool10(original, ctx, state, operation)

  def run_tool_raw(original, ctx, state, owner, batch_ref, operation) do
    case ExAgent.Continuation.Writer.saved(
           state.continuation,
           state.run_id,
           original.tool_call_id
         ) do
      %Part.ToolReturn{} = part ->
        {part, false, nil}

      {:settled, part, retry, reason} ->
        {part, retry, reason}

      {:raw, part} ->
        restore_raw(part, state, ctx, original)

      # A host-supplied result of a deferred call: its after-hook runs once,
      # on the first attempt after the supply, before the call is finalized.
      {:supplied, part, args} ->
        supplied_outcome(part, state, ctx, %{original | args: args}, owner, batch_ref)

      {:delegation, args} ->
        resume_delegation(%{original | args: args}, ctx, state, owner, batch_ref)

      {:retry, args, input} ->
        if guardrail_stopped?(state) do
          {not_admitted_return(original), false, nil}
        else
          execute_effective_call(
            %{original | args: args},
            ctx,
            state,
            owner,
            batch_ref,
            operation,
            true,
            input
          )
        end

      nil ->
        run_unsaved_tool(original, ctx, state, owner, batch_ref, operation)

      {:error, reason} ->
        {tool_return(original, :not_executed, reason_msg(reason)), false, reason}
    end
  end

  # The raw receipt guarantees that the callable ran. Recheck pure guards on
  # the same retained result when it can be reconstructed without host hooks.
  defp restore_raw(part, state, ctx, call) do
    tool = find_tool(state, call.tool_name)
    guarded = GuardrailEvidence.active?(state, :tool_output)

    cond do
      guarded and result_hooks?(state.capabilities) ->
        {Part.ToolReturn.withhold(part), false, :continuation_guardrail_control_unconfirmed}

      HandoffJournal.transfer_batch?(state) and result_hooks?(state.capabilities) ->
        {withhold_unchecked(part, tool), false, :continuation_handoff_control_unconfirmed}

      true ->
        retry =
          (state.handoff_journal != nil or guarded) and
            part.status == :validation_error

        limits =
          for %Tool.OutputLimit{} = cap <- state.capabilities, do: %{cap | on_truncate: nil}

        {part, retry, nil}
        |> Retention.tool_outcome(state.tool_return_bytes)
        |> validate_outcome(tool)
        |> recheck_tool_output(state, guarded)
        |> project_result(limits, ctx, call, tool, :preview)
        |> Retention.tool_outcome(state.tool_return_bytes)
    end
  end

  defp result_hooks?(caps),
    do: Enum.any?(caps, &function_exported?(Capabilities.impl(&1), :after_tool_call, 4))

  defp recheck_tool_output(outcome, state, true), do: check_tool_output(outcome, state)
  defp recheck_tool_output(outcome, _state, false), do: outcome

  defp supplied_outcome(part, state, ctx, call, owner, batch_ref) do
    # The supplied result is an effect that already happened.
    ExAgent.Run.ToolBatch.dispatch(owner, batch_ref, call.tool_call_id)

    case find_tool(state, call.tool_name) do
      %Tool{} = tool ->
        ctx =
          Run.put_tool_info(
            ctx,
            call.tool_name,
            call.tool_call_id,
            Map.get(state.tool_retries, call.tool_name, 0),
            max_retries(tool),
            tool
          )

        {part, false, nil}
        |> after_tool_outcome(state, ctx, call, tool)
        |> Retention.tool_outcome(state.tool_return_bytes)

      nil ->
        {part, false, nil}
    end
  end

  defp run_unsaved_tool(original, ctx, state, owner, batch_ref, operation) do
    if guardrail_stopped?(state) do
      {not_admitted_return(original), false, nil}
    else
      prepare_unsaved_tool(original, ctx, state, owner, batch_ref, operation)
    end
  end

  defp guardrail_stopped?(%{tool_guardrail_stop: nil}), do: false
  defp guardrail_stopped?(state), do: :atomics.get(state.tool_guardrail_stop, 1) == 1

  defp prepare_unsaved_tool(original, ctx, state, owner, batch_ref, operation) do
    tool = find_tool(state, original.tool_name)

    ctx =
      Run.put_tool_info(
        ctx,
        original.tool_name,
        original.tool_call_id,
        Map.get(state.tool_retries, original.tool_name, 0),
        max_retries(state, tool),
        tool
      )

    case prepare_call(state, ctx, original) do
      {:ok, call} ->
        transformed? = call.args !== original.args
        execute_effective_call(call, ctx, state, owner, batch_ref, operation, transformed?)

      # A capability denial needs no authority and runs nothing.
      {:deny, message} ->
        {tool_return(original, :denied, message), false, nil}

      {:error, reason} ->
        {tool_return(original, :not_executed, @hook_notice), false, reason}
    end
  end

  def prepare_call(state, ctx, original) do
    with :ok <- Bridge.check_call(original, state.capabilities),
         do: Capabilities.before_tool_call(state.capabilities, ctx, original)
  end

  defp execute_effective_call(
         call,
         ctx,
         state,
         owner,
         batch_ref,
         operation,
         transformed?,
         input \\ nil
       ) do
    tool = find_tool(state, call.tool_name)

    ctx =
      Run.put_tool_info(
        ctx,
        call.tool_name,
        call.tool_call_id,
        Map.get(state.tool_retries, call.tool_name, 0),
        max_retries(state, tool),
        tool
      )

    args =
      with %Tool{} <- tool,
           :ok <- Retention.check(call, state.max_payload_bytes, :hook),
           {:ok, args} <- decode_args(call),
           {:ok, args} <- Tool.validate_args(tool, args) do
        {:ok, args}
      else
        nil -> {:error, {:unknown_tool, call.tool_name}}
        {:error, reason} -> {:error, reason}
      end

    case args do
      {:error, {:retention_limit_exceeded, _} = reason} ->
        {tool_return(call, :not_executed, reason_msg(reason)), false, reason}

      {:error, reason} ->
        message =
          if transformed? and not is_nil(tool),
            do: "Tool arguments were rejected after preparation.",
            else: reason_msg(reason)

        {tool_return(call, :validation_error, message), true, reason}

      {:ok, args} ->
        call = %{call | args: args}
        Observability.content(operation, :tool_arguments, args)

        {permission, call, args, source} =
          with :ok <- check_initial_tool_input(state, call),
               :ok <- check_deferral(tool, state, call) do
            admit(call, tool, state)
          else
            error -> {error, call, args, :model}
          end

        {permission, hold} = monetary_admission(permission, tool, state, call)

        {permission, ctx, effect_attempt} =
          case permission do
            {:allow, key, id} -> {:allow, %{ctx | idempotency_key: key}, id}
            other -> {other, ctx, nil}
          end

        permission =
          if permission == :allow do
            scope = if(state.continuation, do: state.execution_scope)

            with :ok <- ExAgent.Run.ToolBatch.dispatch(owner, batch_ref, call.tool_call_id),
                 :ok <- ExecutionScope.check_lease(scope) do
              :allow
            else
              :stopped ->
                ToolBudget.release(hold)
                :guardrail_stopped

              {:error, _} = error ->
                ToolBudget.release(hold)
                error
            end
          else
            permission
          end

        case permission do
          :allow ->
            Run.emit(state, :tool_call_started, %{call: call, args_source: source})

            destination = Handoff.destination(state, call.tool_name)

            outcome =
              cond do
                destination ->
                  {tool_return(call, :succeeded, %{"requested" => true}), false, nil}

                state.continuation && tool.delegation ->
                  delegated_outcome(tool, ctx, state, call)

                true ->
                  ToolBudget.invoke(hold, fn ->
                    invoke_live(tool, ctx, state, call, args, input)
                  end)
              end

            outcome
            |> confirm_callable(state, ctx, call, tool, {owner, batch_ref}, effect_attempt)
            |> then(&Handoff.capture(destination, call, &1))

          refusal ->
            refused_call(refusal, call)
        end
    end
  end

  defp refused_call(:guardrail_stopped, call), do: {not_admitted_return(call), false, nil}
  defp refused_call(:pending, call), do: {tool_return(call, :pending, nil), false, nil}

  defp refused_call({:denied, message}, call),
    do: {tool_return(call, :denied, message), false, nil}

  defp refused_call({:error, {:tool_approval_failed, _, {:invalid_args, _}} = reason}, call),
    do: {tool_return(call, :not_executed, @edit_notice), false, reason}

  defp refused_call({:error, {:tool_approval_failed, _, _} = reason}, call),
    do: {tool_return(call, :not_executed, "The tool approval callback failed."), false, reason}

  defp refused_call({:error, {:tool_requires_deferral, _} = reason}, call),
    do: {not_admitted_return(call), false, reason}

  defp refused_call({:budget_refused, reason}, call),
    do: {not_admitted_return(call), false, reason}

  defp refused_call({:error, {kind, _, :tool_input, _} = reason}, call)
       when kind in [:guardrail_tripped, :capability_failed],
       do: {not_admitted_return(call), false, reason}

  defp refused_call({:error, reason}, call),
    do: {tool_return(call, :not_executed, reason_msg(reason)), false, reason}

  defp refused_call(_, call),
    do:
      {tool_return(call, :denied, "Tool #{inspect(call.tool_name)} is not permitted."), false,
       nil}

  # Re-admit the prepared invocation before advancing the already bound child.
  defp resume_delegation(call, ctx, state, owner, batch_ref) do
    tool = find_tool(state, call.tool_name)

    with %Tool{delegation: %ExAgent.Continuation.Delegation{}} <- tool,
         {:allow, effective, _, _} <- admit(call, tool, state),
         :ok <- ExAgent.Run.ToolBatch.dispatch(owner, batch_ref, effective.tool_call_id),
         :ok <- ExecutionScope.check_lease(state.execution_scope) do
      ctx =
        Run.put_tool_info(
          ctx,
          call.tool_name,
          call.tool_call_id,
          Map.get(state.tool_retries, call.tool_name, 0),
          max_retries(state, tool),
          tool
        )

      tool
      |> delegated_outcome(ctx, state, effective)
      |> confirm_callable(state, ctx, effective, tool, {owner, batch_ref}, nil)
    else
      {refusal, checked, _, _} -> refused_call(refusal, checked)
      :stopped -> {not_admitted_return(call), false, nil}
      {:error, reason} -> {not_admitted_return(call), false, reason}
      _ -> {not_admitted_return(call), false, :continuation_delegation_changed}
    end
  end

  defp confirm_callable(outcome, state, ctx, call, tool, {owner, batch_ref}, effect_attempt) do
    outcome = deferral(outcome, call, state)
    observed_usage = elem(outcome, 0).usage
    outcome = retained(call, outcome, state, tool)

    outcome =
      if Handoff.destination(state, call.tool_name),
        do: outcome,
        else: offload_callable(outcome, tool, state, ctx)

    {part, _, _} = outcome

    if part.status == :pending do
      outcome
    else
      send(
        owner,
        {:exagent_tool_confirmed, batch_ref, self(), part, effect_attempt, observed_usage}
      )

      {part, persistence} =
        receive do
          {^batch_ref, :confirmed, id, retained, result} when id == part.tool_call_id ->
            {retained, result}
        end

      outcome = put_elem(outcome, 0, part)

      cond do
        match?({:error, _}, persistence) ->
          {provisional_return(part, tool, state), false, elem(persistence, 1)}

        # Hooks run once a deferred result arrives or an effect executes.
        part.status in [:deferred, :not_executed] ->
          outcome

        part.payload_omitted || (part.usage && part.usage.payload_omitted) ->
          put_elem(outcome, 0, provisional_return(part, tool, state))

        true ->
          outcome
          |> after_tool_outcome(state, ctx, call, tool)
          |> Retention.tool_outcome(state.tool_return_bytes)
      end
    end
  end

  defp monetary_admission({:budget_reserved, permission, hold}, _, _, _),
    do: {permission, hold}

  defp monetary_admission(:allow, tool, %Run{continuation: nil} = state, call) do
    if Handoff.destination(state, call.tool_name) do
      {:allow, nil}
    else
      case ToolBudget.reserve(tool, state, call) do
        {:ok, hold} -> {:allow, hold}
        {:error, reason} -> {{:budget_refused, reason}, nil}
      end
    end
  end

  defp monetary_admission(permission, _, _, _), do: {permission, nil}

  # Admission returns the call to execute and where its arguments came from. A
  # reviewer's edit (persisted or from the synchronous callback) is revalidated
  # against the tool before execution; the durable writer then compares its
  # canonical bytes with the stored decision before journaling the intent.
  defp check_initial_tool_input(state, call) do
    if GuardrailEvidence.active?(state, :tool_input),
      do: :ok,
      else: Capabilities.check_tool_input(state, call)
  end

  defp admit(call, tool, %Run{continuation: nil} = state) do
    with {:allow, effective, args, source} <- authorize_live(call, tool, state) do
      admitted =
        if Handoff.destination(state, tool.name),
          do: :ok,
          else: ExAgent.Testing.admit(state.execution_scope.fixture, tool, false)

      case admitted do
        :ok -> {:allow, effective, args, source}
        error -> {error, effective, args, source}
      end
    end
  end

  defp admit(call, tool, state) do
    case Writer.admit(state.continuation, state, call, tool) do
      {:edit, edited} ->
        with {:ok, args} <- revalidate(call, tool, edited, state),
             permission = Writer.admit_edited(state.continuation, state, call, tool, args),
             permission = check_authorized_args(permission, state, call, tool, args) do
          {permission, %{call | args: args}, args, :reviewer}
        else
          {:error, reason} -> {{:error, reason}, call, call.args, :reviewer}
        end

      other ->
        permission = check_authorized_args(other, state, call, tool, nil)
        {permission, call, call.args, :model}
    end
  end

  defp check_authorized_args({:check_guardrail, args}, state, call, tool, edited) do
    # The writer proposed the approved JSON object without an intent. It
    # rechecks the approval and the bytes before accepting this verdict.
    decision = Capabilities.check_guardrails(state, :tool_input, %{call | args: args})
    {:ok, hash} = Record.digest(args)

    case GuardrailEvidence.certificate(
           state.continuation_guardrail_policy,
           :tool_input,
           hash,
           decision
         ) do
      nil ->
        decision

      cert ->
        case Writer.admit_checked(state.continuation, state, call, tool, edited, cert) do
          :guardrail_rejected -> decision
          permission -> permission
        end
    end
  end

  defp check_authorized_args(permission, _state, _call, _tool, _edited), do: permission

  defp authorize_live(call, tool, state) do
    case ExecutionScope.authorize(state.execution_scope, tool, call, state.model_request_id) do
      {:allow, edited} ->
        case revalidate(call, tool, edited, state) do
          {:ok, args} ->
            edited = %{call | args: args}

            decision =
              cond do
                args === call.args ->
                  :ok

                ExecutionScope.permits_edit?(
                  state.execution_scope,
                  call.tool_name,
                  call.args,
                  args
                ) ->
                  Capabilities.check_tool_input(state, edited)

                true ->
                  :deny
              end

            {if(decision == :ok, do: :allow, else: decision), edited, args, :reviewer}

          {:error, reason} ->
            {{:error, reason}, call, call.args, :reviewer}
        end

      {:deny, message} ->
        {{:denied, message}, call, call.args, :model}

      other ->
        {other, call, call.args, :model}
    end
  end

  # Measured like `ExAgent.Continuation.decide/4` measures an edit: the arguments alone.
  defp revalidate(call, tool, edited, state) do
    with :ok <- Retention.check(edited, state.max_payload_bytes, :hook),
         {:ok, args} <- Tool.validate_args(tool, edited) do
      {:ok, args}
    else
      {:error, reason} ->
        {:error, {:tool_approval_failed, call.tool_name, {:invalid_args, reason}}}
    end
  end

  def delegated_outcome(tool, ctx, parent, call) do
    writer = parent.continuation

    result =
      case ExAgent.Continuation.Writer.child(writer, parent, call) do
        {:completed, value} ->
          {:ok, %{status: :succeeded, output: value}}

        {:resume, node} ->
          observe_durable_delegation(parent, ctx, fn trace ->
            state = %{node.state | continuation: writer, attempt_id: parent.attempt_id}
            Lifecycle.run_retained(state, Keyword.put(node.options, :trace_context, trace))
          end)

        nil ->
          observe_durable_delegation(parent, ctx, fn trace ->
            with {:ok, agent, prompt, options, config} <-
                   resolve_delegate(parent, tool.delegation, ctx, call.args),
                 options = Restore.child_options(%{parent | trace_context: trace}, options),
                 state = Run.init_state(agent, prompt, options),
                 :ok <- Restore.continuation_model_preflight(state),
                 :ok <- Run.retention_input(state),
                 scope_options = Keyword.put(options, :usage_limits, state.usage_limits),
                 {:ok, state} <-
                   ExAgent.Continuation.Writer.attach(
                     writer,
                     parent,
                     state,
                     call,
                     config,
                     scope_options
                   ) do
              Lifecycle.run_retained(state, options)
            end
          end)

        {:error, _} = error ->
          error
      end

    case result do
      {:ok, %{status: :paused}} ->
        {tool_return(call, :pending, nil), false, nil}

      {:ok, %{status: :succeeded, output: value}} ->
        successful_outcome(tool, call, value, nil)

      {:error, {:unsupported, {:guardrail, _, :agent_continuation_delegate}} = reason} ->
        {tool_return(call, :not_executed, reason_msg(reason)), false, nil}

      {:error, %ExAgent.RunError{reason: {:tool_execution_failed, _, cause} = reason}}
      when cause in [:missing_tool_stub, :invalid_delegate_stub] ->
        {fatal_return(call, :failed), false, reason}

      {:error, reason} ->
        {fatal_return(call, :failed), false, reason}
    end
  end

  defp observe_durable_delegation(parent, ctx, execute) do
    Observability.around(
      parent.observability,
      :delegation,
      Observability.ids(ctx),
      ctx.trace_context,
      fn operation -> execute.(Observability.context(operation)) end
    )
  end

  def resolve_delegate(
        %Run{continuation_version: durable_version} = parent,
        descriptor,
        ctx,
        args
      )
      when durable_version in [10, 11] do
    frame = DurableCapabilities.workflow(durable_version)

    with {:ok, entry} <-
           ExAgent.Continuation.Writer.delegate_definition(parent.continuation, descriptor),
         :ok <- DurableToolExecution.check_callback10(parent),
         do: ExAgent.Continuation.Delegation.resolve10(descriptor, entry, ctx, args, frame)
  end

  def resolve_delegate(_, descriptor, ctx, args),
    do: ExAgent.Continuation.Delegation.resolve(descriptor, ctx, args)

  def check_deferral(%Tool{requires_deferral: false}, _state), do: :ok

  def check_deferral(%Tool{requires_deferral: true, name: name}, state) do
    DurableCapabilities.check(
      :deferral,
      DurableCapabilities.run_frame(state),
      {:tool_requires_deferral, name}
    )
  end

  def check_deferral(tool, state, call) do
    with {:error, _} = error <- check_deferral(tool, state) do
      if Bridge.routed?(call) and
           match?({:deny, _}, ExecutionScope.decision(state.execution_scope, tool, call.args)) do
        {:denied, "Permission to use this tool was denied."}
      else
        error
      end
    end
  end

  # A deferral waits in the root agent's durable record. Anywhere else the
  # callable already ran, so the call is unconfirmed and the run fails.
  def deferral({%Part.ToolReturn{status: :deferred} = part, _, _}, call, state) do
    frame = DurableCapabilities.run_frame(state)

    case DurableCapabilities.check(:deferral, frame, {:deferral_unsupported, call.tool_name}) do
      :ok -> {part, false, nil}
      {:error, reason} -> {%{interrupted_return(call) | usage: part.usage}, false, reason}
    end
  end

  def deferral(outcome, _call, _state), do: outcome

  # A delegation's source is the child's independently journaled terminal.
  # Its parent preview runs in the ordinary wrapping phase.
  # Schema-bound results must still be available to the business hooks and JSV.
  def offload_callable(outcome, %Tool{result_schema: schema}, _state, _ctx)
      when not is_nil(schema),
      do: outcome

  def offload_callable(outcome, %Tool{delegation: nil}, state, ctx) do
    retain =
      if state.continuation_version in [10, 11],
        do: &Retention.durable_tool_outcome/2,
        else: &Retention.tool_outcome/2

    Tool.OutputLimit.offload_retained(outcome, state.capabilities, ctx, fn preview ->
      retain.(preview, state.tool_return_bytes)
    end)
  end

  def offload_callable(outcome, _tool, _state, _ctx), do: outcome

  # Retention applies to the deferral metadata as to any return; metadata the
  # limit omits cannot be resumed, so the unconfirmed call fails the run.
  defp retained(call, outcome, state, tool) do
    case Retention.tool_outcome(outcome, state.tool_return_bytes) do
      {%{status: :deferred, content: nil}, _, reason} ->
        if is_function(MCPInput.callback(tool), 4) and
             match?({%{content: %{"kind" => "input"}}, _, _}, outcome) do
          {tool_return(
             call,
             :tool_error,
             "The MCP input request exceeds the continuation limit."
           ), false, nil}
        else
          {interrupted_return(call), false, reason}
        end

      retained ->
        retained
    end
  end

  # The closed `Tool.result()` table: success and `:tool_error` are confirmed
  # effects the model sees; a retry is a correctable rejection; every fatal
  # outcome carries a fixed notice, and its cause stays in the RunError reason.
  defp invoke_live(
         %Tool{code_mode: %Tool.CodeMode{} = config} = tool,
         ctx,
         %Run{continuation: nil} = state,
         call,
         args,
         nil
       ) do
    case ExAgent.RunContext.fixture(ctx) do
      %ExAgent.Fixture{tool_stubs: stubs} when is_map(stubs) ->
        invoke_outcome(tool, ctx, call, args)

      _ ->
        case ExAgent.Run.CodeMode.run(config, args, ctx, state, call) do
          {:stop, status, reason, notice} ->
            status = if status == :unknown, do: :unknown, else: :failed
            {tool_return(call, status, notice), false, reason}

          result ->
            outcome(Tool.Result.normalize(result), tool, ctx, call)
        end
    end
  end

  defp invoke_live(tool, ctx, state, call, args, input) do
    cond do
      DurableCapabilities.run_frame(state) in [:agent, :agent_delegate] and MCPInput.tool?(tool) ->
        outcome(invoke(tool, ctx, args, input || {%{}, 1}), tool, ctx, call)

      is_nil(state.continuation) and is_function(state.on_input, 1) and
          is_function(MCPInput.callback(tool), 4) ->
        invoke_mcp_round(tool, ctx, state, call, args, {%{}, 1})

      is_nil(input) ->
        invoke_outcome(tool, ctx, call, args)

      true ->
        outcome({:error, :mcp_input_callback_changed}, tool, ctx, call)
    end
  end

  defp invoke_mcp_round(tool, ctx, state, call, args, input) do
    case outcome(invoke(tool, ctx, args, input), tool, ctx, call) do
      {%Part.ToolReturn{status: :deferred, content: %{"kind" => "input", "meta" => meta}} = part,
       _, _} = deferred ->
        case retained(call, deferred, state, tool) do
          {%{status: :deferred}, _, _} ->
            with {:ok, forms} <- MCPInput.review(meta, part, state, true),
                 {:ok, responses} <- request_input(state.on_input, ctx, forms),
                 {:ok, responses} <- MCPInput.answers(meta, responses),
                 :ok <- ExecutionScope.check(ctx.execution_scope),
                 false <- guardrail_stopped?(state) do
              invoke_mcp_round(tool, ctx, state, call, args, MCPInput.resume(meta, responses))
            else
              :deny ->
                {tool_return(call, :denied, "The host declined the MCP input request."), false,
                 nil}

              {:error, :unsupported_mcp_form} ->
                {tool_return(call, :tool_error, "The MCP peer requested unsupported input."),
                 false, nil}

              true ->
                {not_admitted_return(call), false, nil}

              {:error, reason} ->
                {not_admitted_return(call), false, reason}
            end

          refusal ->
            refusal
        end

      terminal ->
        terminal
    end
  end

  defp request_input(callback, ctx, forms) do
    case callback.(%{tool: ctx.tool_name, call_ref: ctx.call_ref, forms: forms}) do
      {:ok, value} when is_map(value) -> {:ok, value}
      :deny -> :deny
      _ -> {:error, :mcp_input_callback_failed}
    end
  rescue
    _ -> {:error, :mcp_input_callback_failed}
  catch
    _, _ -> {:error, :mcp_input_callback_failed}
  end

  def invoke_outcome(tool, ctx, call, args), do: outcome(invoke(tool, ctx, args), tool, ctx, call)

  defp outcome(result, tool, ctx, call) do
    case result do
      {:ok, value, usage} ->
        successful_outcome(tool, call, value, usage)

      {:tool_error, message, usage} ->
        {%{tool_return(call, :tool_error, message) | usage: usage}, false, nil}

      {:retry, message} ->
        {tool_return(call, :validation_error, message), true, message}

      {:error, %ExAgent.RunError{partial: %{usage: %Usage{} = usage}} = error} ->
        status = if ExAgent.RunError.unconfirmed_effect?(error), do: :unknown, else: :failed

        accounted =
          Map.has_key?(error.partial, :run_id) and
            ExecutionScope.accounted?(ctx.execution_scope, error.partial.run_id)

        # Keep the child's history and model out of the parent's bounded error.
        reason = if accounted, do: error.reason, else: error

        {%{
           fatal_return(call, status)
           | usage: if(accounted, do: nil, else: usage)
         }, false, {:tool_execution_failed, tool.name, reason}}

      {:error, reason} ->
        {fatal_return(call, :failed), false, {:tool_execution_failed, tool.name, reason}}

      {:unknown, reason} ->
        {interrupted_return(call), false, {:tool_execution_failed, tool.name, reason}}

      {:unknown, reason, usage} ->
        {%{interrupted_return(call) | usage: usage}, false,
         {:tool_execution_failed, tool.name, reason}}

      {:defer, %{"kind" => "timer"}} when not tool.requires_deferral ->
        {interrupted_return(call), false, {:invalid_tool_result, tool.name, :unsupported_return}}

      {:defer, data} ->
        {tool_return(call, :deferred, data), false, nil}

      {:invalid, :unsupported_return} ->
        {interrupted_return(call), false, {:invalid_tool_result, tool.name, :unsupported_return}}

      {:invalid, :unsupported_return, usage} ->
        {%{interrupted_return(call) | usage: usage}, false,
         {:invalid_tool_result, tool.name, :unsupported_return}}

      {:interrupted, reason} ->
        {interrupted_return(call), false, {:tool_execution_failed, tool.name, reason}}
    end
  end

  defp successful_outcome(tool, call, value, usage) do
    case Tool.validate_result_payload(tool, value) do
      {:ok, value} ->
        {%{tool_return(call, :succeeded, value) | usage: usage}, false, nil}

      {:error, reason} when is_nil(tool.result_schema) ->
        {%{interrupted_return(call) | usage: usage}, false,
         {:invalid_tool_result, tool.name, reason}}

      {:error, _} ->
        {%{tool_return(call, :tool_error, nil) | usage: usage}, false, nil}
    end
  end

  # The confirmed outcome stays the effect of record: a failing hook keeps it
  # and fails the run after the batch (the tool's own cause takes precedence).
  def after_tool_outcome(outcome, state, ctx, call, tool, projection \\ :preview)

  def after_tool_outcome(
        {%Part.ToolReturn{status: :succeeded} = part, false, nil},
        state,
        ctx,
        call,
        %Tool{result_schema: schema} = tool,
        projection
      )
      when not is_nil(schema) do
    {limits, hooks} = Enum.split_with(state.capabilities, &is_struct(&1, Tool.OutputLimit))

    # The chain can change the representation. The last value alone is checked
    # and converted to the JSON representation that will be delivered.
    case Capabilities.after_tool_call(hooks, ctx, call, part, &{:ok, &1}) do
      {:ok, updated} ->
        {updated, false, nil}
        |> Retention.tool_outcome(state.tool_return_bytes)
        |> validate_outcome(tool)
        |> check_tool_output(state)
        |> project_result(limits, ctx, call, tool, projection)

      {:error, reason} ->
        {provisional_return(part, tool, state), false, reason}
    end
  end

  def after_tool_outcome(
        {%Part.ToolReturn{status: :succeeded} = part, false, error},
        state,
        _ctx,
        _call,
        %Tool{result_schema: schema} = tool,
        _projection
      )
      when not is_nil(schema) and not is_nil(error),
      do: {provisional_return(part, tool, state), false, error}

  def after_tool_outcome(
        {part, retry?, error},
        state,
        _ctx,
        _call,
        %Tool{result_schema: schema},
        _projection
      )
      when not is_nil(schema) and unportable_result?(part) do
    {schema_rejection(part), retry?, error}
    |> recheck_tool_output(state, GuardrailEvidence.active?(state, :tool_output))
  end

  def after_tool_outcome({part, retry?, error}, state, ctx, call, tool, _projection) do
    case run_result_hooks(state.capabilities, ctx, call, part, tool) do
      {:ok, updated} ->
        check_tool_output({updated, retry?, error}, state)

      {:error, reason} ->
        {provisional_return(part, tool, state), false,
         if(retry?, do: reason, else: error || reason)}
    end
  end

  defp run_result_hooks(caps, ctx, call, part, tool) do
    Capabilities.after_tool_call(caps, ctx, call, part, &Tool.validate_result_payload(tool, &1))
  end

  defp check_tool_output({part, retry?, error} = outcome, state) when is_nil(error) or retry? do
    if GuardrailEvidence.active?(state, :tool_output) do
      case Retention.tool_outcome(outcome, state.tool_return_bytes) do
        {%{payload_omitted: nil} = part, retry?, error} = retained when is_nil(error) or retry? ->
          certify_tool_output(retained, state, part)

        retained ->
          retained
      end
    else
      case Capabilities.check_guardrails(state, :tool_output, part) do
        :ok -> outcome
        {:error, reason} -> {Part.ToolReturn.withhold(part), false, reason}
      end
    end
  end

  defp check_tool_output({part, retry?, error} = outcome, state) do
    if output_guarded?(state), do: {Part.ToolReturn.withhold(part), retry?, error}, else: outcome
  end

  defp certify_tool_output(outcome, state, part) do
    decision = Capabilities.check_guardrails(state, :tool_output, part)

    with %{} = cert <- GuardrailEvidence.tool_certificate(state, :tool_output, part, decision),
         :ok <- Writer.tool_output_checked(state.continuation, state, part.tool_call_id, cert),
         :ok <- decision do
      outcome
    else
      {:error, reason} -> {Part.ToolReturn.withhold(part), false, reason}
      nil -> {Part.ToolReturn.withhold(part), false, elem(decision, 1)}
    end
  end

  defp project_result(
         {%Part.ToolReturn{status: status, payload_omitted: nil} = part, false, nil},
         limits,
         ctx,
         call,
         tool,
         :preview
       )
       when status in [:succeeded, :tool_error] do
    case run_result_hooks(limits, ctx, call, part, tool) do
      {:ok, preview} -> {preview, false, nil}
      {:error, reason} -> {withhold_unchecked(part, tool), false, reason}
    end
  end

  defp project_result(outcome, _limits, _ctx, _call, _tool, _format), do: outcome

  defp validate_outcome(
         {%Part.ToolReturn{status: :succeeded, payload_omitted: nil} = part, false, nil},
         %Tool{result_schema: schema} = tool
       )
       when not is_nil(schema) do
    case Tool.checked_result_data(tool, part.content) do
      {:ok, data} ->
        {%{part | content: data}, false, nil}

      {:error, _} ->
        {schema_rejection(part), false, nil}
    end
  end

  defp validate_outcome({part, false, nil}, %Tool{result_schema: schema})
       when not is_nil(schema) and unportable_result?(part),
       do: {schema_rejection(part), false, nil}

  defp validate_outcome({part, false, error}, tool) when not is_nil(error),
    do: {withhold_unchecked(part, tool), false, error}

  defp validate_outcome(outcome, _tool), do: outcome

  defp schema_rejection(part),
    do: %{part | status: :tool_error, content: Tool.Result.schema_error()}

  # The owner can attest the effect while its result hooks are still in flight.
  # Provisional snapshots and interrupted checks withhold unchecked values.
  def withhold_unchecked(part, %Tool{result_schema: schema})
      when not is_nil(schema) and unportable_result?(part),
      do: schema_rejection(part)

  def withhold_unchecked(
        %Part.ToolReturn{status: :succeeded, payload_omitted: nil} = part,
        %Tool{result_schema: schema}
      )
      when not is_nil(schema),
      do: %{part | status: :tool_error, content: Tool.Result.withheld()}

  def withhold_unchecked(%Part.ToolReturn{status: :succeeded} = part, %Tool{result_schema: schema})
      when not is_nil(schema),
      do: %{part | content: nil}

  def withhold_unchecked(part, _tool), do: part

  def provisional_return(part, tool, state) do
    if part.status != :deferred and output_guarded?(state),
      do: Part.ToolReturn.withhold(part),
      else: withhold_unchecked(part, tool)
  end

  defp output_guarded?(state),
    do:
      GuardrailEvidence.active?(state, :tool_output) or
        Enum.any?(state.guardrails, &(&1.stage == :tool_output))

  def tool_return(call, status, content),
    do: %Part.ToolReturn{
      tool_name: call.tool_name,
      tool_call_id: call.tool_call_id,
      status: status,
      content: content
    }

  @failed_notice "The tool failed."
  @unconfirmed_notice "The tool did not return a confirmed result."

  # A fatal tool outcome never copies its cause into history or the provider.
  def fatal_return(call, :failed), do: tool_return(call, :failed, @failed_notice)
  def fatal_return(call, :unknown), do: tool_return(call, :unknown, @unconfirmed_notice)

  def interrupted_return(call), do: fatal_return(call, :unknown)

  def not_admitted_return(call), do: tool_return(call, :not_executed, @not_admitted_notice)

  def find_tool(%Run{prepared_tools: tools}, name), do: Map.get(tools, name)

  def max_retries(nil), do: 0
  def max_retries(%Tool{max_retries: m}), do: m

  defp max_retries(_state, nil), do: ExAgent.Continuation.ToolEvidence.unknown_tool_retries()
  defp max_retries(_state, tool), do: max_retries(tool)

  def decode_args(%Part.ToolCall{} = call) do
    case Part.ToolCall.args_as_map(call) do
      :empty -> {:ok, %{}}
      {:ok, map} when is_map(map) -> {:ok, map}
      {:error, _} = e -> e
    end
  end

  defp invoke(tool, ctx, args, input \\ nil) do
    fixture = ExAgent.RunContext.fixture(ctx)
    tool = ExAgent.Testing.callable(fixture, tool)

    res =
      case {input, MCPInput.callback(tool)} do
        {{_, _}, callback} when is_function(callback, 4) ->
          validator = tool.prepared_result_validator && elem(tool.prepared_result_validator, 1)
          callback.(ctx, args, input, validator)

        {{params, _}, _} when map_size(params) > 0 ->
          {:error, :mcp_input_callback_changed}

        _ ->
          if tool.takes_ctx, do: tool.call.(ctx, args), else: tool.call.(args)
      end

    Tool.Result.normalize(res)
  rescue
    e in ExAgent.ModelRetry -> Tool.Result.normalize({:retry, e.message})
    error -> {:interrupted, error}
  catch
    kind, reason -> {:interrupted, {kind, reason}}
  end

  def reason_msg(%ExAgent.CheckpointError{}), do: "The state checkpoint was not confirmed."
  def reason_msg(reason), do: bounded_reason_msg(Retention.reason(reason))

  defp bounded_reason_msg(reason) when is_binary(reason), do: String.replace_invalid(reason, "?")

  defp bounded_reason_msg(reasons) when is_list(reasons) do
    case Jason.encode(%{"errors" => reasons}) do
      {:ok, json} -> json
      # A diagnostic tuple can contain a RunError with a live model in its partial.
      {:error, _} -> inspect(Enum.map(reasons, &ExAgent.ErrorProjection.reason/1))
    end
  rescue
    # An improper list or a custom encoder can raise instead of returning an error.
    _ -> "Tool diagnostic could not be encoded."
  end

  defp bounded_reason_msg(reason), do: inspect(safe_reason(reason))

  # Runtime errors can carry live model configuration. Never copy their partial
  # model into a tool result sent to a provider or serialized as conversation.
  defp safe_reason(%ExAgent.RunError{reason: reason}), do: safe_reason(reason)

  defp safe_reason(%ExAgent.RequestError{} = error),
    do: %{provider: error.provider, status: error.status, reason: safe_reason(error.reason)}

  defp safe_reason(reason) when is_tuple(reason),
    do: reason |> Tuple.to_list() |> Enum.map(&safe_reason/1) |> List.to_tuple()

  defp safe_reason(reason), do: reason
end
