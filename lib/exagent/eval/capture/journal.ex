defmodule ExAgent.Eval.Capture.Journal do
  @moduledoc false

  alias ExAgent.{Message, Model}

  alias ExAgent.Continuation.{
    Approval,
    FailureEvidence,
    Frame,
    GuardrailEvidence,
    Outcome,
    Record,
    ScopeLedger
  }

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
          record:
            %{
              "record_id" => record_id,
              "revision" => revision,
              "receipts" => receipts,
              "execution" =>
                %{
                  "run_id" => run,
                  "effects" => effects,
                  "progress" => %{"runtime" => frame} = progress
                } = execution,
              "snapshot" => %{"message_history" => _}
            } = record
        },
        redact
      ) do
    approvals = Map.get(progress, "approvals", %{})

    frame =
      Map.put(frame, "outcomes", progress["failure_evidence"]["outcomes"] || frame["outcomes"])

    with :ok <- supported(summaries, run, frame, receipts),
         :ok <- stream_body(progress),
         {:ok, messages} <- FailureEvidence.history(record),
         {models, tools} <- index_effects(effects),
         true <- models != [] or missing({:model_response, 1}, :never_retained),
         %{request_count: requests, tool_calls: calls, usage: usage} <-
           ScopeLedger.accounting(frame["scope"], run),
         :ok <- model_count(models, requests),
         {:ok, script, actions, stubs} <-
           project_rounds(models, tools, approvals, messages, frame, redact) do
      {:ok, script,
       %{
         "actions" => actions,
         "tools" => stubs,
         "requests" => requests,
         "tool_calls" => calls,
         "usage" => usage |> safe_usage() |> Usage.to_map()
       }, failure_verdict(execution)}
    else
      {:error, {:capture_body_unavailable, _, _}} = error -> error
      {:error, {kind, _}} = error when kind in [:unsupported, :redaction_failed] -> error
      {:error, :unconfirmed_terminal} = error -> error
      _ -> {:error, :capture_journal_mismatch}
    end
  end

  def project(%{kind: :agent} = details, _) when not is_map_key(details, :record),
    do: missing(:journal, :diagnostics_required)

  def project(_, _), do: {:error, :capture_journal_mismatch}

  def prompt(%{
        kind: :agent,
        run_id: run,
        record_id: record_id,
        revision: revision,
        record: %{
          "record_id" => record_id,
          "revision" => revision,
          "execution" => %{"run_id" => run, "effects" => effects} = execution,
          "receipts" => receipts
        }
      }) do
    progress = execution["progress"]

    with :ok <- stream_body(progress) do
      first_model =
        effects
        |> Map.values()
        |> Enum.find(
          &match?(
            %{"intent" => %{"kind" => "model", "payload" => %{"run_id" => ^run, "step" => 1}}},
            &1
          )
        )

      case request_history(first_model) do
        {:ok, messages} ->
          case Enum.find_value(messages, &Case.prompt(&1, run)) do
            input when is_binary(input) -> {:ok, input}
            _ -> missing(:input, :never_retained)
          end

        _ ->
          missing_input(execution, receipts)
      end
    end
  end

  def prompt(%{kind: :agent} = details) when not is_map_key(details, :record),
    do: missing(:journal, :diagnostics_required)

  def prompt(_), do: {:error, :capture_journal_mismatch}

  defp missing_input(execution, receipts) do
    progress = execution["progress"]

    purged =
      (execution["state"] == "failed" and is_nil(progress["failure_evidence"]) and
         map_size(execution["effects"]) > 0) or
        Enum.any?(receipts, fn {_, receipt} ->
          receipt["run_id"] == execution["run_id"] and receipt["operation"] == "reset_snapshot"
        end)

    missing(:input, if(purged, do: :purged, else: :never_retained))
  end

  defp request_history(%{
         "intent" => %{"payload" => %{"request_data" => %{"messages" => messages}}}
       }),
       do: Message.from_json(messages)

  defp request_history(_), do: {:error, :no_model_request}

  defp stream_body(%{
         "guardrail_terminal" => %{"stream" => _},
         "runtime" => %{"run_step" => step}
       }),
       do: missing({:model_response, step}, :withheld)

  defp stream_body(_), do: :ok

  defp failure_verdict(%{"state" => "failed", "progress" => progress, "effects" => effects}) do
    case progress["guardrail_terminal"] do
      %{"output" => cert} ->
        {:guardrail, GuardrailEvidence.failure(cert)}

      %{"effect_id" => id} ->
        {:guardrail, GuardrailEvidence.failure(effects[id]["outcome"]["data"]["guardrail"])}

      _ ->
        if Enum.any?(effects, fn {_, effect} ->
             effect["intent"]["payload"]["phase"] == "dispatch" and
               effect["outcome"]["status"] == "failed"
           end),
           do: :tool_failure,
           else: :failed
    end
  end

  defp failure_verdict(_), do: nil

  defp model_count(models, requests) when length(models) == requests, do: :ok

  defp model_count(models, requests) when length(models) < requests,
    do: missing({:model_response, length(models) + 1}, :never_retained)

  defp model_count(_, _), do: {:error, :capture_journal_mismatch}

  defp missing(body, cause), do: {:error, {:capture_body_unavailable, body, cause}}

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
    recovered = recover_replies(models, tuple_size(history), frame["run_id"])

    result =
      models
      |> Enum.with_index(1)
      |> Enum.reduce_while({:ok, [], [], %{}, 0}, fn {model, step}, acc ->
        case round(model, step, {history, recovered}, frame, tools, approvals, redact) do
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
        {:error, :capture_journal_mismatch}
    end
  end

  # A later model intent can still carry an earlier reply after the conversation
  # rolled back. Only exact matches with the recorded response hash qualify.
  # The paired returns are checked independently against their tool receipts.
  defp recover_replies(models, history_size, run) do
    missing =
      for %{
            "intent" => %{"payload" => %{"history_index" => index}},
            "outcome" => %{"data" => %{"response_hash" => hash}}
          } <- models,
          index >= history_size,
          into: MapSet.new(),
          do: hash

    if MapSet.size(missing) == 0 do
      %{}
    else
      for model <- Enum.reverse(models),
          {:ok, messages} <- [request_history(model)],
          [%Response{} = response, following] <- Enum.chunk_every(messages, 2, 1, [nil]),
          {:ok, hash} <- [Outcome.hash(Message.to_json([response]))],
          MapSet.member?(missing, hash),
          into: %{},
          do: {hash, {response, tool_returns(following, run)}}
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
         {history, recovered},
         %{"first_new_message_index" => first, "run_id" => run} = frame,
         tools,
         approvals,
         redact
       ) do
    with true <- index > first or {:error, :capture_journal_mismatch},
         {:ok, response, returns} <- response_at(history, recovered, index, hash, step, run) do
      outcomes = if request == frame["model_request_id"], do: frame, else: %{}
      context = {run, request, tools, approvals, returns, outcomes}

      with {:ok, parts, actions, stubs} <- parts(response.parts, step, context, redact) do
        response = %Response{
          parts: parts,
          finish_reason: response.finish_reason,
          usage: safe_usage(response.usage)
        }

        {:ok, response, actions, stubs}
      end
    end
  end

  defp round(_, step, _, _, _, _, _),
    do: missing({:model_response, step}, :never_retained)

  defp response_at(history, recovered, index, hash, step, run) do
    body = {:model_response, step}

    evidence =
      case tuple_at(history, index) do
        nil -> recovered[hash]
        response -> {response, tool_returns(tuple_at(history, index + 1), run)}
      end

    with {%Response{} = response, returns} <- evidence,
         true <- is_nil(response.payload_omitted) or missing(body, :retention_limit),
         true <-
           Model.complete_finish?(response.finish_reason) or
             {:error, {:unsupported, :model_finish}},
         {:ok, ^hash} <- Outcome.hash(Message.to_json([response])) do
      {:ok, response, returns}
    else
      nil -> missing(body, :purged)
      {:error, _} = error -> error
      _ -> {:error, :capture_journal_mismatch}
    end
  end

  defp tuple_at(history, index) when index < tuple_size(history), do: elem(history, index)
  defp tuple_at(_, _), do: nil

  defp tool_returns(%Request{run_id: run, parts: parts}, run),
    do: for(%Part.ToolReturn{tool_call_id: id} = part <- parts, into: %{}, do: {id, part})

  defp tool_returns(_, _), do: %{}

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
    {run, request, tools, approvals, returns, outcomes} = context
    old_id = original.tool_call_id
    {:ok, hash} = Record.digest([run, request, "approval", old_id])
    approval = approvals["approval-" <> hash]

    with {:ok, name} <- tool_name(original.tool_name, redact),
         {:ok, args} <- call_args(original, redact),
         {:ok, action} <- action(approval, name, id, redact),
         {:ok, stub} <-
           stub(
             tools[{request, old_id}],
             returns[old_id] || Frame.outcome_evidence(outcomes, old_id),
             name,
             id,
             redact
           ) do
      call = %Part.ToolCall{tool_name: name, tool_call_id: id, args: args, kind: original.kind}
      {:ok, call, action, stub}
    end
  end

  defp part(_, _, _, _), do: {:error, {:unsupported, :model_response_part}}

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

  defp stub(nil, _, _, _, _), do: {:ok, nil}

  defp stub(
         %{
           "state" => "confirmed",
           "intent" => %{"payload" => %{"args" => args}},
           "outcome" => %{"data" => data}
         },
         retained,
         name,
         id,
         redact
       ) do
    with {:ok, part} <- tool_body(retained, data, {:tool_result, id}),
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
    end
  end

  defp stub(_, _, _, _, _), do: {:error, :capture_journal_mismatch}

  defp tool_body(part, data, body) do
    cond do
      match?(%Part.ToolReturn{content_withheld: true}, part) or
          match?(
            %{"stage" => "tool_output", "decision" => decision}
            when decision in ~w(tripwire check_failed unconfirmed),
            data["guardrail"]
          ) ->
        missing(body, :withheld)

      match?(%Part.ToolReturn{payload_omitted: omitted} when not is_nil(omitted), part) or
          match?(%{"decision" => "omitted"}, data["guardrail"]) ->
        missing(body, :retention_limit)

      is_nil(part) ->
        missing(body, :purged)

      data["raw_hash"] != data["result_hash"] ->
        missing(body, :projected)

      match?(%Part.ToolReturn{}, part) and Outcome.hash(part) == {:ok, data["raw_hash"]} ->
        {:ok, part}

      true ->
        {:error, :capture_journal_mismatch}
    end
  end

  defp tool_result(%Part.ToolReturn{status: :failed}, _), do: {:ok, nil}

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
