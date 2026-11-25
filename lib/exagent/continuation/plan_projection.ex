defmodule ExAgent.Continuation.PlanProjection do
  @moduledoc false
  alias ExAgent.{Message, Plan, WorkingData}
  alias ExAgent.Continuation.{Frame, Record}

  defp capability(run), do: Enum.find(run.capabilities, &is_struct(&1, Plan))

  defp policy(run, cap) do
    %{
      "max_items" => cap.max_items,
      "max_bytes" => cap.max_bytes,
      "allow_edit" =>
        not Enum.any?(run.guardrails, &(&1.stage == :tool_input)) and
          not Enum.any?(run.capabilities, fn cap ->
            module = ExAgent.Run.Capabilities.impl(cap)
            Code.ensure_loaded?(module) and function_exported?(module, :before_tool_call, 3)
          end)
    }
  end

  def check_live(run) do
    items = if capability(run), do: WorkingData.get(run, :plan, nil), else: {:ok, nil}

    with {:ok, items} <- items do
      if (run.request_messages || run.messages) === Plan.project(run.messages, items),
        do: :ok,
        else: {:error, {:unsupported, :composition_request_projection}}
    end
  end

  def capture(data, run, execution) do
    case capability(run) do
      nil ->
        {:ok, data}

      cap ->
        source =
          execution
          |> WorkingData.plan_sources(run.run_id, run.messages)
          |> Enum.max_by(&elem(&1, 0), fn -> {0, nil} end)
          |> elem(1)

        {id, items} = source || {nil, nil}

        with true <- data["messages"] === Message.to_json(Plan.project(run.messages, items)),
             proof = %{"policy" => policy(run, cap), "source" => id},
             {:ok, hash} <- Record.digest([data, proof]) do
          {:ok, Map.put(data, "plan_projection", Map.put(proof, "hash", hash))}
        else
          _ -> {:error, {:unsupported, :composition_request_projection}}
        end
    end
  end

  def valid?(data) do
    case Map.fetch(data, "plan_projection") do
      :error ->
        true

      {:ok,
       %{"policy" => %{"max_items" => n, "max_bytes" => b, "allow_edit" => edit} = policy} = proof} ->
        Record.exact?(proof, ~w(policy source hash)) and map_size(policy) == 3 and
          is_boolean(edit) and
          is_integer(n) and n in 1..128 and is_integer(b) and b in 1..32_768 and
          (is_nil(proof["source"]) or is_binary(proof["source"])) and
          Record.digest([Map.delete(data, "plan_projection"), Map.delete(proof, "hash")]) ==
            {:ok, proof["hash"]}

      _ ->
        false
    end
  end

  # Verify each request against the prefix available at its intent. A write in
  # the response to this request can first affect the following request.
  def verify_node?([], _, _, _), do: true

  def verify_node?([first | _] = models, execution, id, messages) do
    initial = first["intent"]["payload"]["request_data"]
    bounds = initial["plan_projection"]["policy"]
    cap = if bounds, do: %Plan{max_items: bounds["max_items"], max_bytes: bounds["max_bytes"]}
    sources = if cap, do: WorkingData.plan_sources(execution, id, messages), else: %{}

    tool_matches?(cap, initial["tools"]["write_todos"]) and
      Enum.reduce_while(models, {nil, nil}, fn model, {source, items} = current ->
        p = model["intent"]["payload"]
        data = p["request_data"]
        history = Enum.take(messages, p["history_index"])
        proof = data["plan_projection"]

        if proof["policy"] === bounds and proof["source"] === source and
             (is_nil(items) or Plan.valid?(cap, items)) and
             data["messages"] === Message.to_json(Plan.project(history, items)) do
          {:cont, Map.get(sources, p["step"], current)}
        else
          {:halt, false}
        end
      end) != false
  end

  defp tool_matches?(nil, _), do: true
  defp tool_matches?(_, nil), do: true

  defp tool_matches?(cap, hash) do
    [tool] = Plan.tools(cap)
    Frame.fingerprint_matches?(tool, hash)
  end

  def check_restore(run, record, id) do
    cap = capability(run)
    expected = if cap, do: policy(run, cap)

    matches? =
      Enum.all?(record["execution"]["effects"], fn {_, effect} ->
        intent = effect["intent"]
        p = intent["payload"]

        intent["kind"] != "model" or p["run_id"] != id or
          p["request_data"]["plan_projection"]["policy"] === expected
      end)

    if matches?, do: :ok, else: {:error, :continuation_definition_changed}
  end
end
