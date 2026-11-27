defmodule ExAgent.Continuation.Frame.Position do
  @moduledoc false

  alias ExAgent.{Message, Retention}
  alias ExAgent.Continuation.{Approval, Outcome, Record, Retry}
  alias ExAgent.Continuation.Frame.{Delegation, Tree}

  def put_outcome(frame, run_id, part),
    do: Tree.put_node(frame, run_id, put_outcome(Tree.node(frame, run_id), part))

  def put_outcome(frame, part),
    do:
      put_in(
        frame,
        ["outcomes", part.tool_call_id],
        Message.to_json([%Message.Request{parts: [part]}])
      )

  def outcomes(frame) do
    Map.new(frame["outcomes"], fn {id, bytes} ->
      {:ok, [%Message.Request{parts: [%Message.Part.ToolReturn{tool_call_id: ^id} = part]}]} =
        Message.from_json(bytes)

      :ok = executable([%Message.Request{parts: [part]}])
      {id, part}
    end)
  end

  def outcome(frame, id) do
    with %Message.Part.ToolReturn{} = part <- outcome_evidence(frame, id),
         :ok <- executable([%Message.Request{parts: [part]}]),
         do: part
  end

  # An omission can prove the effect even though its return cannot be replayed.
  def outcome_evidence(frame, id) do
    case frame["outcomes"][id] do
      nil ->
        nil

      bytes ->
        case Message.from_json(bytes) do
          {:ok, [%Message.Request{parts: [%Message.Part.ToolReturn{tool_call_id: ^id} = part]}]} ->
            part

          {:error, _} = error ->
            error

          _ ->
            {:error, :invalid_continuation_frame}
        end
    end
  end

  def outcomes_valid(frame) do
    Enum.reduce_while(frame["outcomes"], :ok, fn {id, _}, :ok ->
      case outcome(frame, id) do
        %Message.Part.ToolReturn{} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  def outcomes_consistent(record, %{"cursor" => "batch"} = frame, messages) do
    case List.last(messages) do
      %Message.Response{} = response ->
        Enum.reduce_while(Message.Response.tool_calls(response), :ok, fn call, :ok ->
          {:ok, digest} =
            Record.digest([frame["run_id"], frame["model_request_id"], "tool", call.tool_call_id])

          effect =
            record["execution"]["effects"][
              Retry.active_id(record["execution"], "tool-" <> digest)
            ]

          bytes = frame["outcomes"][call.tool_call_id]

          tree = Tree.tree_runtime(record)

          delegated =
            Tree.child_for(tree, frame["run_id"], frame["model_request_id"], call.tool_call_id)

          cond do
            match?({_, %{"outcome" => outcome}} when not is_nil(outcome), delegated) and
                is_nil(bytes) ->
              {:halt, {:error, :continuation_outcome_unavailable}}

            # An open deferral is confirmed without a return until it is supplied.
            effect && effect["state"] == "confirmed" && is_nil(bytes) &&
                not (record["execution"]["state"] == "pending" and
                       ExAgent.Continuation.Deferral.deferred?(effect) and
                         effect["outcome"]["status"] == "deferred") ->
              {:halt, {:error, :continuation_outcome_unavailable}}

            bytes &&
                not (journal_matches?(effect, call, bytes, frame, record) or
                         Delegation.delegation_matches?(record, frame, call, bytes)) ->
              {:halt, {:error, :continuation_outcome_mismatch}}

            true ->
              {:cont, :ok}
          end
        end)

      _ ->
        {:error, :invalid_continuation_frame}
    end
  end

  def outcomes_consistent(_, _, _), do: :ok

  def position_consistent(record, frame, messages) do
    {:ok, scope} = Tree.position_scope(frame)
    effects = record["execution"]["effects"]
    model_id = frame["model_request_id"]
    {:ok, digest} = Record.digest([frame["run_id"], model_id, "model", model_id])

    model_effect =
      if Retry.model_plan(record["execution"], frame), do: nil, else: effects["model-" <> digest]

    calls =
      case List.last(messages) do
        %Message.Response{} = r -> Message.Response.tool_calls(r)
        _ -> []
      end

    open = open_calls(messages)
    model_ok = model_effect && model_matches?(model_effect, frame, messages)

    cursor_ok =
      case frame["cursor"] do
        "request" ->
          open == [] and frame["outcomes"] == %{} and is_nil(model_effect) and
            not Map.has_key?(scope.batches, model_id)

        "response" ->
          match?(%Message.Response{}, List.last(messages)) and open === calls and
            frame["outcomes"] == %{} and model_ok and
            not Map.has_key?(scope.batches, model_id)

        "batch" ->
          calls != [] and open === calls and model_ok and
            scope.batches[model_id] === length(calls) and
            Enum.all?(Map.keys(frame["outcomes"]), fn id ->
              Enum.any?(calls, &(&1.tool_call_id == id))
            end)

        "finish" ->
          record["execution"]["state"] == "completed" and open == []
      end

    if cursor_ok and frame["first_new_message_index"] <= length(messages) and
         scope.requests === frame["run_step"] and
         approvals_position?(record, frame, calls),
       do: :ok,
       else: {:error, :invalid_continuation_position}
  rescue
    _ -> {:error, :invalid_continuation_position}
  end

  defp model_matches?(effect, frame, messages) do
    data = effect["outcome"]["data"]
    payload = effect["intent"]["payload"]
    response = List.last(messages)

    effect["state"] == "confirmed" and effect["outcome"]["status"] == "succeeded" and
      Outcome.model_valid?(data) and data["state_available"] and
      payload["run_id"] == frame["run_id"] and payload["step"] === frame["run_step"] and
      payload["history_index"] === length(messages) - 1 and
      Outcome.hash(Message.to_json([response])) == {:ok, data["response_hash"]} and
      Record.digest(frame["model_data"]) == {:ok, data["model_state_hash"]}
  end

  defp approvals_position?(record, frame, calls) do
    approvals = Map.get(record["execution"]["progress"], "approvals", %{})

    Enum.all?(approvals, fn {approval_id, approval} ->
      if approval["run_id"] == frame["run_id"] and Approval.decided?(approval) do
        request =
          Enum.find_value(record["execution"]["effects"], fn {_, effect} ->
            id = effect["intent"]["call_id"]
            {:ok, hash} = Record.digest([frame["run_id"], id, "approval", approval["call_id"]])
            if effect["intent"]["kind"] == "model" and approval_id == "approval-" <> hash, do: id
          end)

        if request do
          {:ok, hash} = Record.digest([frame["run_id"], request, "tool", approval["call_id"]])

          case record["execution"]["effects"][
                 Retry.active_id(record["execution"], "tool-" <> hash)
               ] do
            %{"state" => "confirmed"} ->
              true

            _ ->
              tree = Tree.tree_runtime(record)

              confirmed_child? =
                case Tree.child_for(tree, frame["run_id"], request, approval["call_id"]) do
                  {_, %{"status" => "completed", "outcome" => %{"data" => data}}} ->
                    Outcome.valid?(data)

                  _ ->
                    false
                end

              confirmed_child? or
                (frame["cursor"] == "batch" and frame["model_request_id"] == request and
                   Enum.any?(
                     calls,
                     &(&1.tool_call_id == approval["call_id"] and
                         &1.tool_name == approval["tool_name"])
                   ))
          end
        else
          false
        end
      else
        true
      end
    end)
  end

  defp journal_matches?(%{"state" => "confirmed"} = effect, call, bytes, frame, record) do
    # Evidence remains verifiable when retention forbids executing these bytes.
    {:ok, [%Message.Request{parts: [%Message.Part.ToolReturn{} = part]}]} =
      Message.from_json(bytes)

    payload = effect["intent"]["payload"]
    data = effect["outcome"]["data"]
    {:ok, call_hash} = Outcome.call_hash(call)

    {:ok, approval_hash} =
      Record.digest([frame["run_id"], frame["model_request_id"], "approval", call.tool_call_id])

    approval =
      get_in(record, ["execution", "progress", "approvals", "approval-" <> approval_hash])

    base =
      match?(%Message.Part.ToolReturn{}, part) and effect["intent"]["kind"] == "tool" and
        effect["intent"]["call_id"] === call.tool_call_id and
        payload["tool_name"] === call.tool_name and
        payload["call_hash"] === call_hash and
        payload["schema_hash"] === frame["selected_tools"][call.tool_name] and
        part.tool_name === call.tool_name and
        effect["outcome"]["status"] === Atom.to_string(part.status) and
        (Outcome.valid?(data) or Outcome.supplied?(data)) and
        Outcome.hash(bytes) == {:ok, data["result_hash"]}

    case payload["phase"] do
      "pre_dispatch" ->
        base and part.status in [:validation_error, :denied, :not_executed, :unknown]

      # Reviewed calls dispatch the approved arguments: the model's, or an
      # edit's exact bytes. A denied call never has a dispatch intent.
      "dispatch" ->
        base and is_map(payload["args"]) and
          (is_nil(approval) or
             (Approval.approved?(approval) and
                Record.digest(payload["args"]) == Record.digest(Approval.approved_args(approval))))

      _ ->
        false
    end
  end

  defp journal_matches?(_, _, _, _, _), do: false

  @doc false
  def open_batch?(messages), do: open_calls(messages) != []

  defp open_calls(messages) do
    Enum.reduce(messages, [], fn
      %Message.Response{} = response, open ->
        open ++ Message.Response.tool_calls(response)

      %Message.Request{parts: parts}, open ->
        Enum.reduce(parts, open, fn
          %module{tool_call_id: id}, pending
          when module in [Message.Part.ToolReturn, Message.Part.Retry] and not is_nil(id) ->
            case Enum.split_while(pending, &(&1.tool_call_id != id)) do
              {before, [_ | rest]} -> before ++ rest
              _ -> raise ArgumentError, "unpaired tool result"
            end

          _, pending ->
            pending
        end)
    end)
  end

  def executable(messages),
    do: if(Retention.executable?(messages), do: :ok, else: {:error, :omitted_payload_history})
end
