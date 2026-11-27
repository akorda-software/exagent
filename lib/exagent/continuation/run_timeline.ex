defmodule ExAgent.Continuation.RunTimeline do
  @moduledoc false

  alias ExAgent.Continuation.{Approval, Record, ScopeLedger, ToolEvidence}
  alias ExAgent.Message
  alias ExAgent.Message.{Part, Request, Response, Usage}

  @entry_order %{model: 0, approval: 1, tool: 2}
  @history_limit 40
  @preview_bytes 4_096

  def options!(value) when is_boolean(value), do: value

  def options!({:redact, {m, f, a}} = value) when is_atom(m) and is_atom(f) and is_list(a),
    do: value

  def options!(_),
    do: ExAgent.Options.invalid!("Continuation.get", :timeline, "a boolean or {:redact, MFA}")

  def project(record, effects, content) do
    execution = record["execution"]
    run_id = execution["run_id"]
    progress = execution["progress"]
    scope = progress["runtime"]["scope"]
    children = children(execution)
    positions = positions(effects, execution)
    ledger = ledger(scope, run_id)
    accounting = ScopeLedger.accounting(scope, run_id) || %{}

    entries =
      Enum.map(effects, &effect(&1, execution, positions, ledger)) ++
        approvals(execution, positions)

    %{
      request_id: execution["request_id"],
      request_count: accounting[:request_count],
      tool_calls: accounting[:tool_calls],
      usage: usage(accounting[:usage]),
      active_time: active_time(progress["active_budget"]),
      children: children,
      entries: Enum.sort_by(entries, &entry_order/1),
      reconciliations: reconciliations(record["receipts"], run_id),
      history: history(record, content)
    }
  end

  defp children(execution) do
    execution
    |> Record.tree_children()
    |> Enum.sort()
    |> Enum.map(fn {id, node} ->
      %{
        run_id: id,
        parent_run_id: node["parent_run_id"],
        name: node["call"]["tool_name"] || node["link"]["tool_name"] || node["link"]["step_id"],
        status: node["status"]
      }
    end)
  end

  defp positions(effects, execution) do
    for %{kind: :model} = effect <- effects, into: %{} do
      payload = execution["effects"][effect.effect_id]["intent"]["payload"]
      {{effect.run_id, effect.call_id}, payload["step"]}
    end
  end

  defp ledger(%{"operations" => operations}, root) do
    Map.new(operations, fn op ->
      value = if Map.has_key?(op, "ancestors"), do: op["ancestors"][root], else: op["usage"]
      {{op["run_id"] || root, op["id"]}, value}
    end)
  end

  defp ledger(_, _), do: %{}

  defp effect(effect, execution, positions, ledger) do
    intent = execution["effects"][effect.effect_id]["intent"]
    payload = intent["payload"]
    common = Map.take(effect, [:kind, :run_id, :state, :status, :phase])

    case effect.kind do
      :model ->
        key = {effect.run_id, effect.call_id}

        Map.merge(common, %{
          step: positions[key],
          request_id: effect.call_id,
          model_ref: payload["request_data"]["model_ref"] || get_in(effect, [:leaf, :model_ref]),
          usage: usage(ledger[{effect.run_id, ["model", effect.call_id]}])
        })

      :tool ->
        {_, request} =
          ToolEvidence.effect_location(execution, effect.effect_id, intent) || {nil, nil}

        usage_id =
          if request,
            do:
              ToolEvidence.scope_usage_id(
                effect.run_id,
                request,
                effect.call_id,
                effect.effect_id
              )

        Map.merge(common, %{
          step: positions[{effect.run_id, request}],
          tool: tool_name(effect, payload),
          call_ref: effect.call_ref,
          args_source: effect.args_source,
          usage: usage(ledger[{effect.run_id, usage_id}])
        })
    end
  end

  defp tool_name(_, %{"phase" => "pre_dispatch", "schema_hash" => nil}), do: "unknown_tool"
  defp tool_name(effect, _), do: effect.tool_name

  defp approvals(execution, positions) do
    for {_, approval} <- execution["progress"]["approvals"] || %{} do
      decision = approval["decision"]

      %{
        kind: :approval,
        run_id: approval["run_id"],
        step: positions[ToolEvidence.approval_location(execution, approval)],
        call_ref: ToolEvidence.approval_call_ref(execution, approval),
        tool: approval["tool_name"],
        permission_rule: approval["permission_rule"],
        revision: approval["requested_revision"],
        status: approval_status(approval),
        actor_id: decision["actor_id"],
        decided_at: decision["at"]
      }
    end
  end

  defp approval_status(%{"decision" => nil}), do: :pending
  defp approval_status(%{"decision" => %{"action" => "deny"}}), do: :denied
  defp approval_status(approval), do: if(Approval.edited?(approval), do: :edited, else: :approved)

  defp entry_order(entry) do
    {entry.run_id, entry.step || :unpositioned, @entry_order[entry.kind], entry[:revision] || 0,
     entry[:call_ref] || entry[:request_id]}
  end

  defp reconciliations(receipts, run_id) do
    changes =
      for {_, %{"run_id" => ^run_id, "operation" => operation} = receipt} <- receipts,
          operation in ~w(reconcile reconcile_tool reconcile_model) do
        %{operation: operation, actor_id: receipt["actor_id"], revision: receipt["revision"]}
      end

    Enum.sort_by(changes, & &1.revision)
  end

  defp active_time(%{"limit_ms" => limit} = budget) when is_integer(limit) do
    %{limit_ms: limit, remaining_ms: budget["remaining_ms"], reserved_ms: budget["reserved_ms"]}
  end

  defp active_time(_), do: nil

  defp usage(nil), do: nil

  defp usage(%Usage{} = value),
    do: usage_fields(value.input_tokens, value.output_tokens, value.accounting)

  defp usage(value),
    do: usage_fields(value["input_tokens"], value["output_tokens"], value["accounting"])

  defp usage_fields(input, output, %{"availability" => _} = accounting) do
    %{
      input_tokens: input,
      output_tokens: output,
      accounting: Map.take(accounting, ~w(source quality availability cost))
    }
  end

  defp usage_fields(_, _, _), do: nil

  defp history(
         %{
           "execution" => %{
             "run_id" => run_id,
             "state" => state,
             "progress" => %{"runtime" => %{"first_new_message_index" => index}}
           },
           "snapshot" => %{"message_history" => encoded} = snapshot
         },
         {:redact, _} = policy
       ) do
    with {:ok, messages} <- Message.from_json(encoded),
         {_, [%Request{run_id: ^run_id, parts: parts} | rest]} <- Enum.split(messages, index) do
      prompt =
        Enum.find_value(parts, fn
          %Part.User{content: text} -> text
          _ -> nil
        end)

      turns = previews([{"Prompt", :history, prompt}], policy)

      if state == "completed" do
        tool_content =
          rest
          |> Enum.take(-@history_limit)
          |> Enum.flat_map(&tool_content/1)
          |> Enum.take(-@history_limit)

        answer = {"Answer", :history, accepted_output(snapshot, messages)}
        turns ++ previews(tool_content ++ [answer], policy)
      else
        turns
      end
    else
      _ -> []
    end
  end

  defp history(_, _), do: []

  defp accepted_output(%{"output_guarded" => false}, messages) do
    case List.last(messages) do
      %Response{payload_omitted: nil} = response -> Response.text(response)
      _ -> nil
    end
  end

  defp accepted_output(snapshot, messages) do
    last = length(messages) - 1

    case List.last(snapshot["accepted_rows"] || []) do
      [^last, text] -> text
      _ -> nil
    end
  end

  defp tool_content(%Response{parts: parts}) do
    for %Part.ToolCall{args: args} <- parts, do: {"Tool arguments", :args, args}
  end

  defp tool_content(%Request{parts: parts}) do
    for %Part.ToolReturn{status: status, content_withheld: false, payload_omitted: nil} = part <-
          parts,
        status in [:succeeded, :tool_error],
        do: {"Tool result", :content, ExAgent.Tool.Content.preview(part.content)}
  end

  defp previews(values, policy) do
    for {label, field, content} <- values,
        content not in [nil, ""],
        text = redact(policy, field, content),
        not is_nil(text),
        do: %{label: label, text: text}
  end

  defp redact({:redact, {m, f, a}}, field, value) do
    case apply(m, f, [field, value | a]) do
      nil ->
        nil

      text when is_binary(text) and byte_size(text) <= @preview_bytes ->
        if String.valid?(text), do: text, else: :redaction_failed

      _ ->
        :redaction_failed
    end
  catch
    _, _ -> :redaction_failed
  end
end
