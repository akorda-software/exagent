defmodule ExAgent.Run.DurableToolExecution do
  @moduledoc false
  # One tool call in a durable composition (Frame10/11): the persisted phase
  # machine from preparation through outcome, wrapping and settlement.

  alias ExAgent.Tool
  alias ExAgent.Message.{Request, Usage}
  alias ExAgent.ExecutionScope
  alias ExAgent.Retention
  alias ExAgent.Observability.OpenTelemetry, as: Observability
  alias ExAgent.Run
  alias ExAgent.Run.{ToolBudget, ToolExecution}

  def run_tool10(original, ctx, state, operation) do
    alias ExAgent.Continuation.Writer

    tool = ToolExecution.find_tool(state, original.tool_name)

    ctx =
      Run.put_tool_info(
        ctx,
        original.tool_name,
        original.tool_call_id,
        Map.get(state.tool_retries, original.tool_name, 0),
        ToolExecution.max_retries(tool),
        tool
      )

    with {:ok, phase} <- Writer.call10(state.continuation, state, original.tool_call_id) do
      cond do
        phase["state"] == "settled" ->
          decode_outcome10(phase["result"], phase["control"])

        phase["state"] in ["preparing", "wrapping", "blocked"] ->
          {ToolExecution.tool_return(original, :unknown, "Unconfirmed callback control"), false,
           :execution_uncertain}

        phase["raw"] ->
          call =
            if phase.reviewed_args, do: %{original | args: phase.reviewed_args}, else: original

          wrap_tool10(call, ctx, state, phase)

        phase.reviewed_args && phase["state"] in ["prepared", "approval"] ->
          execute_reviewed10(original, ctx, state, operation, phase.reviewed_args)

        phase["state"] == "child" ->
          execute_tool10(original, ctx, state, operation, phase["binding"]["args"])

        phase["state"] in ["prepared", "approval"] ->
          execute_tool10(original, ctx, state, operation, phase["binding"]["args"])

        phase["state"] == "queued" ->
          with :ok <-
                 Writer.phase10(state.continuation, state, original.tool_call_id, "call_prepare"),
               :ok <- check_callback10(state) do
            case ToolExecution.prepare_call(state, ctx, original) do
              {:ok, effective} -> prepare_tool10(original, effective, ctx, state, operation)
              {:deny, message} -> reject_tool10(original, state, "capability_denied", message)
              {:error, error} -> reject_tool10(original, state, "before_hook_error", error)
            end
          else
            {:error, reason} ->
              {ToolExecution.tool_return(original, :unknown, ToolExecution.reason_msg(reason)),
               false, reason}
          end

        true ->
          {ToolExecution.tool_return(original, :unknown, "Unconfirmed tool dispatch"), false,
           :execution_uncertain}
      end
    else
      {:error, reason} ->
        {ToolExecution.tool_return(original, :unknown, ToolExecution.reason_msg(reason)), false,
         reason}
    end
  end

  defp prepare_tool10(original, effective, ctx, state, operation) do
    tool = ToolExecution.find_tool(state, effective.tool_name)

    cond do
      is_nil(tool) ->
        reject_tool10(original, state, "unknown_tool", {:unknown_tool, effective.tool_name})

      true ->
        case Retention.check(effective, state.max_payload_bytes, :hook) do
          {:error, reason} ->
            reject_tool10(original, state, "preparation_retention", reason)

          :ok ->
            case ToolExecution.decode_args(effective) do
              {:error, reason} ->
                reject_tool10(
                  original,
                  state,
                  "malformed_args",
                  diagnostic(original, effective, reason)
                )

              {:ok, args} ->
                case Tool.validate_args(tool, args) do
                  {:error, reason} ->
                    reject_tool10(
                      original,
                      state,
                      "args_validation_error",
                      diagnostic(original, effective, reason)
                    )

                  {:ok, args} ->
                    with {:ok, args} <- Tool.JSON.normalize(args),
                         :ok <-
                           ExAgent.Run.Capabilities.check_guardrails(state, :tool_input, %{
                             effective
                             | args: args
                           }),
                         :ok <-
                           ToolExecution.check_deferral(tool, state, %{effective | args: args}),
                         :ok <-
                           ExAgent.Continuation.Writer.phase10(
                             state.continuation,
                             state,
                             original.tool_call_id,
                             "call_prepared",
                             %{"args" => args}
                           ) do
                      execute_tool10(original, ctx, state, operation, args)
                    else
                      {:denied, message} ->
                        reject_tool10(original, state, "capability_denied", message)

                      {:error, {:tool_requires_deferral, _} = reason} ->
                        reject_tool10(original, state, "tool_requires_deferral", reason)

                      {:error, {:guardrail_tripped, _, :tool_input, _} = reason} ->
                        reject_tool10(original, state, "guardrail_tripped", reason)

                      {:error, {:capability_failed, _, :tool_input, _} = reason} ->
                        reject_tool10(original, state, "before_hook_error", reason)

                      {:error, reason} ->
                        {ToolExecution.tool_return(
                           original,
                           :unknown,
                           ToolExecution.reason_msg(reason)
                         ), false, reason}
                    end
                end
            end
        end
    end
  end

  defp diagnostic(call, call, reason), do: reason

  defp diagnostic(_, _, _),
    do: [
      %{
        path: "",
        keyword: "preparation",
        message: "Tool arguments were rejected after preparation."
      }
    ]

  defp reject_tool10(call, state, reason, error) do
    alias ExAgent.Continuation.{ToolEvidence, Writer}

    with :ok <-
           Writer.phase10(state.continuation, state, call.tool_call_id, "call_reject", %{
             "reason" => reason,
             "error" => ToolEvidence.rejection_error(reason, error)
           }),
         {:ok, phase} <- Writer.call10(state.continuation, state, call.tool_call_id) do
      {part, retry, persisted} = decode_outcome10(phase["result"], phase["control"])

      case error do
        {:capability_failed, _, :tool_input, _} -> {part, false, error}
        _ -> {part, retry, persisted}
      end
    else
      {:error, reason} ->
        {ToolExecution.tool_return(call, :unknown, ToolExecution.reason_msg(reason)), false,
         reason}
    end
  end

  defp execute_reviewed10(original, ctx, state, operation, args) do
    call = %{original | args: args}
    tool = ToolExecution.find_tool(state, call.tool_name)

    with :ok <- Retention.check(args, state.max_payload_bytes, :hook),
         {:ok, _} <- Tool.validate_args(tool, args) do
      execute_tool10(call, ctx, state, operation, args, :reviewer)
    else
      {:error, reason} ->
        {ToolExecution.tool_return(call, :failed, ToolExecution.reason_msg(reason)), false,
         reason}
    end
  end

  defp execute_tool10(original, ctx, state, operation, args, source \\ :model) do
    alias ExAgent.Continuation.{ToolEvidence, Writer}
    tool = ToolExecution.find_tool(state, original.tool_name)
    call = %{original | args: args}

    ctx =
      Run.put_tool_info(
        ctx,
        call.tool_name,
        call.tool_call_id,
        Map.get(state.tool_retries, call.tool_name, 0),
        ToolExecution.max_retries(tool),
        tool
      )

    {permission, hold} =
      case Writer.admit(state.continuation, state, call, tool) do
        {:budget_reserved, permission, hold} -> {permission, hold}
        permission -> {permission, nil}
      end

    {permission, usage_id} =
      case permission do
        {:allow, attempt} -> {:allow, attempt}
        other -> {other, {state.model_request_id, call.tool_call_id}}
      end

    cond do
      permission == :pending ->
        {ToolExecution.tool_return(call, :pending, nil), false, nil}

      permission == :deny ->
        reject_tool10(original, state, "permission_denied", nil)

      permission == :reviewer_denied ->
        reject_tool10(original, state, "reviewer_denied", nil)

      match?({:budget_refused, _}, permission) ->
        {:budget_refused, reason} = permission
        reject_tool10(original, state, "admission_error", reason)

      match?({:error, {:tool_execution_failed, _, _}}, permission) ->
        {:error, reason} = permission
        reject_tool10(original, state, "admission_error", reason)

      permission != :allow ->
        {ToolExecution.tool_return(call, :unknown, ToolExecution.reason_msg(permission)), false,
         permission}

      true ->
        with :ok <- check_callback10(state) do
          Observability.content(operation, :tool_arguments, args)
          Run.emit(state, :tool_call_started, %{call: call, args_source: source})

          outcome =
            if tool.delegation do
              ToolExecution.delegated_outcome(tool, ctx, state, call)
            else
              ToolBudget.invoke(hold, fn ->
                ToolExecution.invoke_outcome(tool, ctx, call, args)
              end)
            end

          outcome = ToolExecution.deferral(outcome, call, state)

          {part, retry, error} =
            outcome
            |> Retention.durable_tool_outcome(state.tool_return_bytes)
            |> ToolExecution.offload_callable(tool, state, ctx)

          if part.status == :pending do
            {part, retry, error}
          else
            persisted =
              if tool.delegation do
                :ok
              else
                with {:ok, observation, accounting} <-
                       ExecutionScope.observe_tool(
                         state.execution_scope,
                         usage_id,
                         elem(outcome, 0).usage
                       ) do
                  control_error =
                    if match?({:error, _}, accounting),
                      do: :invalid_tool_accounting,
                      else: error

                  data = %{
                    "result" => ExAgent.Continuation.Outcome.encode(%{part | usage: nil}),
                    "control" => %{
                      "retry" => if(match?({:error, _}, accounting), do: false, else: retry),
                      "error" => ToolEvidence.error(control_error)
                    }
                  }

                  data =
                    cond do
                      observation["application"]["status"] == "rejected" ->
                        Map.put(data, "observation", observation)

                      elem(outcome, 0).usage ->
                        Map.put(data, "usage", Usage.to_map(elem(outcome, 0).usage))

                      true ->
                        data
                    end

                  Writer.phase10(state.continuation, state, call.tool_call_id, "outcome", data)
                end
              end

            with :ok <- persisted,
                 {:ok, phase} <- Writer.call10(state.continuation, state, call.tool_call_id) do
              if is_map(phase["raw"]),
                do: wrap_tool10(call, ctx, state, phase),
                else: fail_unwrapped(part, tool, state, error || :execution_uncertain)
            else
              {:error, reason} -> fail_unwrapped(part, tool, state, reason)
              other -> fail_unwrapped(part, tool, state, other)
            end
          end
        else
          {:error, reason} ->
            ToolBudget.release(hold)

            {ToolExecution.tool_return(call, :unknown, ToolExecution.reason_msg(reason)), false,
             reason}
        end
    end
  end

  defp wrap_tool10(call, ctx, state, phase) do
    tool = ToolExecution.find_tool(state, call.tool_name)

    case decode_outcome10(phase["raw"]["result"], phase["raw"]["control"]) do
      {part, false, error} when not is_nil(error) -> fail_unwrapped(part, tool, state, error)
      raw -> wrap_result10(call, ctx, state, tool, raw)
    end
  end

  defp wrap_result10(call, ctx, state, tool, raw) do
    alias ExAgent.Continuation.{ToolEvidence, Writer}

    with :ok <- Writer.phase10(state.continuation, state, call.tool_call_id, "call_wrap"),
         :ok <- check_callback10(state) do
      {part, retry, error} =
        case Retention.durable_tool_outcome(raw, state.tool_return_bytes) do
          {part, _, {:retention_limit_exceeded, _} = reason} ->
            fail_unwrapped(part, tool, state, reason)

          _ ->
            raw
            |> ToolExecution.after_tool_outcome(state, ctx, call, tool)
            |> Retention.durable_tool_outcome(state.tool_return_bytes)
        end

      data = %{
        "result" => ExAgent.Continuation.Outcome.encode(%{part | usage: nil}),
        "control" => %{"retry" => retry, "error" => ToolEvidence.error(error)}
      }

      case Writer.phase10(state.continuation, state, call.tool_call_id, "call_settle", data) do
        :ok -> {part, retry, error}
        {:error, reason} -> {part, false, reason}
      end
    else
      {:error, reason} -> fail_unwrapped(elem(raw, 0), tool, state, reason)
    end
  end

  defp fail_unwrapped(part, tool, state, reason),
    do: {ToolExecution.provisional_return(part, tool, state), false, reason}

  defp decode_outcome10(bytes, control) do
    {:ok, [%Request{parts: [part]}]} = ExAgent.Message.from_json(bytes)
    {part, control["retry"], ExAgent.Continuation.ToolEvidence.live_error(control["error"])}
  end

  def check_callback10(state) do
    with :ok <- ExecutionScope.check(state.execution_scope),
         {:ok, deadline} <- ExAgent.Continuation.Writer.attempt_deadline(state.continuation),
         do: ExAgent.Continuation.CompositionRestore.check_deadline(deadline)
  end
end
