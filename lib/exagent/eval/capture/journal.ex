defmodule ExAgent.Eval.Capture.Journal do
  @moduledoc false

  alias ExAgent.{Message, Model}
  alias ExAgent.Continuation.{Approval, Frame, Outcome, Record, ScopeLedger}
  alias ExAgent.Eval.Case
  alias ExAgent.Message.{Part, Request, Response, Usage}
  require Model

  def project(
        %{
          kind: :agent,
          run_id: run,
          record_id: record_id,
          revision: revision,
          effects: summaries,
          record: %{
            "record_id" => record_id,
            "revision" => revision,
            "receipts" => receipts,
            "execution" => %{
              "run_id" => run,
              "effects" => effects,
              "progress" => %{"runtime" => frame} = progress
            },
            "snapshot" => %{"message_history" => history}
          }
        },
        redact
      ) do
    approvals = Map.get(progress, "approvals", %{})

    with :ok <- supported(summaries, run, frame, receipts),
         {:ok, messages} <- Message.from_json(history),
         %{request_count: requests, tool_calls: calls, usage: usage} <-
           ScopeLedger.accounting(frame["scope"], run),
         {models, tools} <- index_effects(effects),
         true <- length(models) == requests and requests > 0,
         {:ok, script, actions, stubs} <-
           project_rounds(models, tools, approvals, messages, frame, redact) do
      {:ok, script,
       %{
         "actions" => actions,
         "tools" => stubs,
         "requests" => requests,
         "tool_calls" => calls,
         "usage" => usage |> safe_usage() |> Usage.to_map()
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :capture_history_unavailable}
    end
  end

  def project(_, _), do: {:error, :capture_history_unavailable}

  defp supported(effects, run, frame, receipts) do
    cond do
      Enum.any?(effects, &(&1.state == :retired)) ->
        {:error, {:unsupported, :retried_effects}}

      frame["children"] not in [nil, %{}] or frame["handoff"] != nil or
          Enum.any?(effects, &(&1.run_id != run)) ->
        {:error, {:unsupported, :nested_run}}

      Enum.any?(receipts, fn {_, receipt} ->
        receipt["run_id"] == run and
            receipt["operation"] in ~w(supply_result supply_input wake_timer)
      end) ->
        # A final result can replace the deferred outcome in the effect journal.
        # A synchronous stub would silently omit that pause.
        {:error, {:unsupported, :deferred_tool}}

      true ->
        :ok
    end
  end

  defp index_effects(effects) do
    {models, tools} = Enum.split_with(Map.values(effects), &(&1["intent"]["kind"] == "model"))

    models = Enum.sort_by(models, & &1["intent"]["payload"]["step"])

    tools =
      for %{
            "intent" => %{
              "kind" => "tool",
              "call_id" => call,
              "payload" => %{"phase" => "dispatch", "model_request_id" => request}
            }
          } = effect <- tools,
          into: %{},
          do: {{request, call}, effect}

    {models, tools}
  end

  defp project_rounds(models, tools, approvals, messages, frame, redact) do
    # Absolute positions bind replies to the current run and exclude prefix history.
    history = List.to_tuple(messages)

    result =
      models
      |> Enum.with_index(1)
      |> Enum.reduce_while({:ok, [], [], %{}, 0}, fn {model, step}, acc ->
        case round(model, step, history, frame, tools, approvals, redact) do
          {:ok, response, actions, stubs} ->
            {:ok, script, previous, seen, decided} = acc
            batch = if actions == [], do: [], else: actions ++ [%{"action" => "resume"}]

            {:cont,
             {:ok, [response | script], Enum.reverse(batch, previous), Map.merge(seen, stubs),
              decided + length(actions)}}

          {:error, _} = error ->
            {:halt, error}
        end
      end)

    case result do
      {:ok, script, actions, stubs, decided}
      when map_size(stubs) == map_size(tools) and decided == map_size(approvals) ->
        {:ok, Enum.reverse(script), Enum.reverse(actions), stubs}

      {:error, _} = error ->
        error

      _ ->
        {:error, :capture_history_unavailable}
    end
  end

  defp round(
         %{
           "state" => "confirmed",
           "intent" => %{
             "call_id" => request,
             "payload" => %{"history_index" => index, "step" => step, "run_id" => run}
           },
           "outcome" => %{"status" => "succeeded", "data" => %{"response_hash" => hash}}
         },
         step,
         history,
         %{"first_new_message_index" => first, "run_id" => run} = frame,
         tools,
         approvals,
         redact
       ) do
    with true <- index > first and index < tuple_size(history),
         %Response{payload_omitted: nil, finish_reason: finish} = response <- elem(history, index),
         true <- Model.complete_finish?(finish),
         {:ok, ^hash} <- Outcome.hash(Message.to_json([response])) do
      returns =
        if index + 1 < tuple_size(history) do
          case elem(history, index + 1) do
            %Request{run_id: ^run, parts: parts} ->
              for %Part.ToolReturn{tool_call_id: id} = part <- parts, into: %{}, do: {id, part}

            _ ->
              %{}
          end
        else
          %{}
        end

      context = {run, request, tools, approvals, returns, frame}

      with {:ok, parts, actions, stubs} <- parts(response.parts, step, context, redact) do
        response = %Response{
          parts: parts,
          finish_reason: finish,
          usage: safe_usage(response.usage)
        }

        {:ok, response, actions, stubs}
      end
    else
      _ -> {:error, :capture_history_unavailable}
    end
  end

  defp round(_, _, _, _, _, _, _), do: {:error, :capture_history_unavailable}

  defp parts(parts, step, context, redact) do
    parts
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, [], [], %{}}, fn
      {%Part.Thinking{}, _}, acc ->
        {:cont, acc}

      {part, index}, {:ok, parts, actions, stubs} ->
        case part(part, "call-#{step}-#{index}", context, redact) do
          {:ok, part, action, stub} ->
            actions = if action, do: [action | actions], else: actions
            stubs = if stub, do: Map.put(stubs, part.tool_call_id, stub), else: stubs
            {:cont, {:ok, [part | parts], actions, stubs}}

          {:error, _} = error ->
            {:halt, error}
        end
    end)
    |> case do
      {:ok, parts, actions, stubs} -> {:ok, Enum.reverse(parts), Enum.reverse(actions), stubs}
      error -> error
    end
  end

  defp part(%Part.Text{phase: phase, content: content}, _id, _context, redact) do
    with {:ok, text} when is_binary(text) <- Case.redact_value(:model_text, content, redact) do
      {:ok, %Part.Text{phase: phase, content: text}, nil, nil}
    else
      _ -> {:error, {:redaction_failed, :model_text}}
    end
  end

  defp part(%Part.ToolCall{} = original, id, context, redact) do
    {run, request, tools, approvals, returns, frame} = context
    old_id = original.tool_call_id
    {:ok, hash} = Record.digest([run, request, "approval", old_id])
    approval = approvals["approval-" <> hash]

    with {:ok, name} <- tool_name(original.tool_name, redact),
         {:ok, args} <- call_args(original, redact),
         {:ok, action} <- action(approval, name, id, redact),
         {:ok, stub} <-
           stub(tools[{request, old_id}], returns[old_id], frame, name, old_id, redact) do
      call = %Part.ToolCall{tool_name: name, tool_call_id: id, args: args, kind: original.kind}
      {:ok, call, action, stub}
    end
  end

  defp tool_name(name, redact) do
    with {:ok, replacement} <- Case.redact_value(:tool_name, name, redact),
         true <- Record.text?(replacement),
         do: {:ok, replacement},
         else: (_ -> {:error, {:redaction_failed, :tool_name}})
  end

  defp call_args(%Part.ToolCall{args: nil}, _), do: {:ok, nil}

  defp call_args(%Part.ToolCall{args: value}, redact) do
    with {:ok, args} when is_binary(args) or is_map(args) <-
           Case.redact_value(:tool_arguments, value, redact) do
      {:ok, args}
    else
      _ -> {:error, {:redaction_failed, :tool_arguments}}
    end
  end

  defp action(nil, _, _, _), do: {:ok, nil}

  defp action(%{"decision" => %{"action" => verdict} = decision}, name, id, redact) do
    binding = %{"action" => verdict, "name" => name, "id" => id}

    case decision do
      %{"args" => args} ->
        with {:ok, value} <- object(:tool_arguments, args, redact),
             do: {:ok, Map.merge(binding, %{"action" => "edit", "args" => value})}

      %{"message" => message} ->
        with {:ok, value} <- Case.redact_value(:denial_message, message, redact),
             true <- Approval.message?(value) do
          {:ok, Map.put(binding, "message", value)}
        else
          _ -> {:error, {:redaction_failed, :denial_message}}
        end

      _ ->
        {:ok, binding}
    end
  end

  defp action(_, _, _, _), do: {:error, :unconfirmed_terminal}

  defp stub(nil, _, _, _, _, _), do: {:ok, nil}

  defp stub(
         %{
           "state" => "confirmed",
           "intent" => %{"payload" => %{"args" => args}},
           "outcome" => %{"data" => %{"raw_hash" => hash, "result_hash" => hash}}
         },
         retained,
         frame,
         name,
         id,
         redact
       ) do
    with %Part.ToolReturn{payload_omitted: nil, content_withheld: false} = part <-
           retained || Frame.outcome_evidence(frame, id),
         {:ok, ^hash} <- Outcome.hash(part),
         {:ok, args} <- object(:tool_arguments, args, redact),
         {:ok, content} <- tool_result(part, redact) do
      {:ok,
       %{
         "name" => name,
         "args" => args,
         "status" => Atom.to_string(part.status),
         "content" => content,
         "usage" => part.usage && Usage.to_map(safe_usage(part.usage))
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :capture_history_unavailable}
    end
  end

  defp stub(_, _, _, _, _, _), do: {:error, {:unsupported, :projected_tool_result}}

  defp tool_result(%Part.ToolReturn{status: :failed, usage: nil}, _), do: {:ok, nil}

  defp tool_result(%Part.ToolReturn{status: status, content: content}, redact)
       when status in [:succeeded, :tool_error, :validation_error] do
    with {:ok, value} <- Case.redact_value(:tool_result, content, redact),
         true <- status == :succeeded or is_binary(value),
         do: {:ok, value},
         else: (_ -> {:error, {:redaction_failed, :tool_result}})
  end

  defp tool_result(_, _), do: {:error, {:unsupported, :tool_result}}

  defp object(field, value, redact) do
    with {:ok, value} when is_map(value) <- Case.redact_value(field, value, redact),
         do: {:ok, value},
         else: (_ -> {:error, {:redaction_failed, field}})
  end

  defp safe_usage(nil), do: nil

  defp safe_usage(%Usage{} = usage) do
    usage = Usage.qualify(usage)

    %{
      usage
      | details: Usage.canonical_details(usage),
        accounting: Map.delete(usage.accounting, "service_tier")
    }
  end
end
