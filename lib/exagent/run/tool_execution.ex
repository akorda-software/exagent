defmodule ExAgent.Run.ToolExecution do
  @moduledoc false
  # One live tool call: hooks, argument validation, authorization, invocation,
  # delegation and normalized outcomes, plus model-facing diagnostics.

  alias ExAgent.Tool
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.ExecutionScope
  alias ExAgent.Retention
  alias ExAgent.Observability.OpenTelemetry, as: Observability
  alias ExAgent.Run
  alias ExAgent.Run.{DurableToolExecution, Lifecycle, Restore}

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

      nil ->
        run_unsaved_tool(original, ctx, state, owner, batch_ref, operation)

      {:error, reason} ->
        {tool_return(original, :not_executed, reason_msg(reason)), false, reason}
    end
  end

  defp run_unsaved_tool(original, ctx, state, owner, batch_ref, operation) do
    ctx =
      Run.put_tool_info(
        ctx,
        original.tool_name,
        original.tool_call_id,
        Map.get(state.tool_retries, original.tool_name, 0),
        max_retries(state, find_tool(state, original.tool_name))
      )

    case before_tool_call(state.capabilities, ctx, original) do
      {:ok, call} ->
        transformed? = call.args !== original.args
        execute_effective_call(call, ctx, state, owner, batch_ref, operation, transformed?)

      {:error, {:tool_hook_failed, _, _} = reason} ->
        {tool_return(original, :not_executed, "The tool preparation hook failed."), false, reason}

      {:error, reason} ->
        {tool_return(original, :not_executed, reason_msg(reason)), false, reason}
    end
  end

  def before_tool_call(caps, ctx, original) do
    call = ExAgent.Capabilities.before_tool_execute(caps, ctx, original)

    if match?(%Part.ToolCall{}, call) and call.tool_call_id == original.tool_call_id and
         call.tool_name == original.tool_name and call.kind == original.kind and
         call.metadata == original.metadata,
       do: {:ok, call},
       else: {:error, :tool_call_identity_changed}
  rescue
    reason -> {:error, {:tool_hook_failed, original.tool_name, reason}}
  catch
    kind, reason -> {:error, {:tool_hook_failed, original.tool_name, {kind, reason}}}
  end

  defp execute_effective_call(call, ctx, state, owner, batch_ref, operation, transformed?) do
    tool = find_tool(state, call.tool_name)

    Observability.attributes(operation, %{
      "gen_ai.tool.call.id" => Observability.label(call.tool_call_id)
    })

    if tool,
      do:
        Observability.attributes(operation, %{
          "gen_ai.tool.name" => Observability.label(tool.name)
        })

    ctx =
      Run.put_tool_info(
        ctx,
        call.tool_name,
        call.tool_call_id,
        Map.get(state.tool_retries, call.tool_name, 0),
        max_retries(state, tool)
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
        Observability.content(operation, :input, args)

        permission =
          if state.continuation,
            do: ExAgent.Continuation.Writer.admit(state.continuation, state, call, tool),
            else: ExecutionScope.authorize(state.execution_scope, call, state.model_request_id)

        {permission, ctx, effect_attempt} =
          case permission do
            {:allow, key, id} -> {:allow, %{ctx | idempotency_key: key}, id}
            other -> {other, ctx, nil}
          end

        case permission do
          :pending ->
            {tool_return(call, :pending, nil), false, nil}

          {:error, {:tool_approval_failed, _, _} = reason} ->
            {tool_return(call, :not_executed, "The tool approval callback failed."), false,
             reason}

          {:error, reason} ->
            {tool_return(call, :not_executed, reason_msg(reason)), false, reason}

          :allow ->
            Run.emit(state, :tool_call_started, %{
              tool_name: call.tool_name,
              tool_call_id: call.tool_call_id,
              args: args
            })

            outcome =
              if state.continuation && tool.delegation,
                do: delegated_outcome(tool, ctx, state, call),
                else: invoke_outcome(tool, ctx, call, args)

            observed_usage = elem(outcome, 0).usage
            outcome = Retention.tool_outcome(outcome, state.tool_return_bytes)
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
                  {part, false, elem(persistence, 1)}

                part.payload_omitted || (part.usage && part.usage.payload_omitted) ->
                  outcome

                true ->
                  outcome
                  |> after_tool_outcome(state.capabilities, ctx, call, tool)
                  |> Retention.tool_outcome(state.tool_return_bytes)
              end
            end

          _ ->
            {tool_return(call, :denied, "Tool #{inspect(call.tool_name)} is not permitted."),
             false, nil}
        end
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
        case Tool.validate_result(tool, value) do
          {:ok, value} ->
            {tool_return(call, :succeeded, value), false, nil}

          {:error, reason} ->
            {interrupted_return(call), false, {:invalid_tool_result, tool.name, reason}}
        end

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
    with {:ok, entry} <-
           ExAgent.Continuation.Writer.delegate_definition(parent.continuation, descriptor),
         :ok <- DurableToolExecution.check_callback10(parent),
         do: ExAgent.Continuation.Delegation.resolve10(descriptor, entry, ctx, args)
  end

  def resolve_delegate(_, descriptor, ctx, args),
    do: ExAgent.Continuation.Delegation.resolve(descriptor, ctx, args)

  # The closed `Tool.result()` table: success and `:tool_error` are confirmed
  # effects the model sees; a retry is a correctable rejection; every fatal
  # outcome carries a fixed notice, and its cause stays in the RunError reason.
  def invoke_outcome(tool, ctx, call, args) do
    case invoke(tool, ctx, args) do
      {:ok, value, usage} ->
        case Tool.validate_result(tool, value) do
          {:ok, value} ->
            {%{tool_return(call, :succeeded, value) | usage: usage}, false, nil}

          {:error, reason} ->
            {%{interrupted_return(call) | usage: usage}, false,
             {:invalid_tool_result, tool.name, reason}}
        end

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

      {:invalid, :unsupported_return} ->
        {interrupted_return(call), false, {:invalid_tool_result, tool.name, :unsupported_return}}

      {:invalid, :unsupported_return, usage} ->
        {%{interrupted_return(call) | usage: usage}, false,
         {:invalid_tool_result, tool.name, :unsupported_return}}

      {:interrupted, reason} ->
        {interrupted_return(call), false, {:tool_execution_failed, tool.name, reason}}
    end
  end

  def after_tool_outcome({part, retry?, error} = outcome, caps, ctx, call, tool) do
    hook_result = if error, do: {:error, error}, else: {:ok, part}

    case ExAgent.Capabilities.after_tool_execute(caps, ctx, call, hook_result) do
      ^hook_result ->
        outcome

      {:ok, %Part.ToolReturn{} = updated}
      when updated.tool_call_id == part.tool_call_id and updated.tool_name == part.tool_name ->
        case Tool.validate_result(tool, updated.content) do
          {:ok, _} -> {%{part | content: updated.content}, retry?, error}
          {:error, reason} -> {part, false, {:tool_hook_failed, tool.name, reason}}
        end

      other ->
        {part, false, {:tool_hook_failed, tool.name, other}}
    end
  rescue
    reason -> {part, false, {:tool_hook_failed, tool.name, reason}}
  catch
    kind, reason -> {part, false, {:tool_hook_failed, tool.name, {kind, reason}}}
  end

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

  def find_tool(%Run{prepared_tools: tools}, name), do: Map.get(tools, name)

  def max_retries(nil), do: 0
  def max_retries(%Tool{max_retries: m}), do: m

  defp max_retries(state, nil), do: ExAgent.Continuation.ToolEvidence.unknown_tool_retries(state)
  defp max_retries(_state, tool), do: max_retries(tool)

  def decode_args(%Part.ToolCall{} = call) do
    case Part.ToolCall.args_as_map(call) do
      :empty -> {:ok, %{}}
      {:ok, map} when is_map(map) -> {:ok, map}
      {:error, _} = e -> e
    end
  end

  defp invoke(tool, ctx, args) do
    res = if tool.takes_ctx, do: tool.call.(ctx, args), else: tool.call.(args)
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
