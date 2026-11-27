defmodule ExAgent.Chat.AISDK.ToolParts do
  @moduledoc false

  alias ExAgent.Event
  alias ExAgent.Chat.Review
  alias ExAgent.Continuation.Record

  defstruct open: %{}, decisions: %{}, approval_requested?: false

  def push(state, %Event{type: :tool_call_started, payload: %{args: args} = payload})
      when is_map(args) do
    with {:ok, ref, tool} <- identity(payload),
         false <- state.open[ref] == :available,
         true <- json?(args) do
      input = %{
        type: "tool-input-available",
        toolCallId: ref,
        toolName: tool,
        dynamic: true,
        input: args
      }

      state = %{state | open: Map.put(state.open, ref, :available)}
      {state, decision} = take_decision(state, ref)
      {state, [input | decision]}
    else
      _ -> {state, []}
    end
  end

  def push(state, %Event{type: :tool_call_finished, payload: %{status: status} = payload})
      when status in [
             :succeeded,
             :tool_error,
             :validation_error,
             :denied,
             :failed,
             :unknown,
             :not_executed
           ] do
    with {:ok, ref, tool} <- identity(payload) do
      {state, input} = ensure_invocation(state, ref, tool)
      review_denied? = match?({_seq, %{action: :deny}}, state.decisions[ref])
      {state, decision} = take_decision(state, ref)

      output =
        if status == :denied and review_denied?,
          do: denied(ref),
          else: output(payload, ref, state.open[ref] == :withheld)

      {%{state | open: Map.delete(state.open, ref)}, input ++ decision ++ [output]}
    else
      _ -> {state, []}
    end
  end

  def push(state, %Event{type: :approval_requested, payload: payload}) do
    items = Review.pending(payload)

    {approvals, state} =
      Enum.map_reduce(items, state, fn
        %{kind: :approval, id: id} = item, state ->
          with {:ok, ref, tool} <- identity(item), true <- Record.text?(id) do
            {state, input} = ensure_invocation(state, ref, tool)
            {input ++ [request(id, ref)], %{state | approval_requested?: true}}
          else
            _ -> {[], state}
          end

        _item, state ->
          {[], state}
      end)

    {state, Enum.concat(approvals) ++ [status(:approval_requested, %{pending: items})]}
  end

  def push(state, %Event{type: :approval_decided, payload: payload, seq: seq}) do
    decision = Review.decision(payload)

    state =
      with %{action: action, approval_id: id} <- decision,
           true <- action in [:approve, :edit, :deny] and Record.text?(id),
           {:ok, ref, _tool} <- identity(decision) do
        %{state | decisions: Map.put(state.decisions, ref, {seq, decision})}
      else
        _ -> state
      end

    {state, [status(:approval_decided, decision)]}
  end

  def push(state, %Event{type: :deferred_result_supplied, payload: payload}) do
    {state, [status(:deferred_result_supplied, %{result: Review.supplied(payload)})]}
  end

  def push(state, _event), do: {state, []}

  def finish(state) do
    decisions = state.decisions |> Map.values() |> Enum.sort_by(&elem(&1, 0))

    {parts, _state} =
      Enum.map_reduce(decisions, state, fn {_seq, decision}, state ->
        ref = decision.call_ref
        {state, input} = ensure_invocation(state, ref, decision.tool)
        output = if decision.action == :deny, do: [denied(ref)], else: []
        {input ++ response(decision) ++ output, state}
      end)

    Enum.concat(parts)
  end

  defp identity(%{call_ref: ref, tool: tool}) do
    if Record.text?(ref) and Record.text?(tool), do: {:ok, ref, tool}, else: :error
  end

  defp identity(_payload), do: :error

  defp ensure_invocation(state, ref, tool) do
    if Map.has_key?(state.open, ref) do
      {state, []}
    else
      input = %{
        type: "tool-input-start",
        toolCallId: ref,
        toolName: tool,
        dynamic: true,
        toolMetadata: %{exagent: %{inputWithheld: true}}
      }

      # Keep a JSON-serializable null input without firing the SDK's
      # onToolCall callback for a tool that has yet to be admitted.
      withheld = %{type: "tool-input-delta", toolCallId: ref, inputTextDelta: "null"}
      {%{state | open: Map.put(state.open, ref, :withheld)}, [input, withheld]}
    end
  end

  # A resumed attempt must parse on its own. The SDK needs the invocation
  # and approval request before it can apply a response.
  defp take_decision(state, ref) do
    case Map.pop(state.decisions, ref) do
      {nil, _decisions} -> {state, []}
      {{_seq, decision}, decisions} -> {%{state | decisions: decisions}, response(decision)}
    end
  end

  defp request(id, ref), do: %{type: "tool-approval-request", approvalId: id, toolCallId: ref}

  defp response(%{approval_id: id, action: action, call_ref: ref}) do
    [
      request(id, ref),
      %{type: "tool-approval-response", approvalId: id, approved: action != :deny}
    ]
  end

  defp output(%{status: :succeeded} = payload, ref, input_withheld?) do
    available? =
      match?(%{content_withheld: false, content: _}, payload) and json?(payload.content)

    %{
      type: "tool-output-available",
      toolCallId: ref,
      output: if(available?, do: payload.content),
      toolMetadata: metadata(:succeeded, input_withheld?, not available?)
    }
  end

  defp output(%{status: status}, ref, input_withheld?) do
    %{
      type: "tool-output-error",
      toolCallId: ref,
      errorText: error_text(status),
      toolMetadata: metadata(status, input_withheld?, true)
    }
  end

  defp denied(ref), do: %{type: "tool-output-denied", toolCallId: ref}

  defp error_text(:unknown), do: "The tool outcome needs reconciliation."
  defp error_text(:validation_error), do: "The tool input was invalid."
  defp error_text(:not_executed), do: "The tool did not execute."
  defp error_text(:denied), do: "The tool was denied."
  defp error_text(_status), do: "The tool returned an error."

  defp metadata(status, input_withheld?, content_withheld?) do
    %{
      exagent: %{
        status: status,
        inputWithheld: input_withheld?,
        contentWithheld: content_withheld?
      }
    }
  end

  defp status(status, data),
    do: %{type: "data-exagent-status", data: Map.put(data, :status, status), transient: true}

  defp json?(%{serialization_error: true}), do: false
  defp json?(value), do: match?({:ok, _}, Jason.encode(value))
end
