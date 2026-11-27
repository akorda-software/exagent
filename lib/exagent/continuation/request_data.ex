defmodule ExAgent.Continuation.RequestData do
  @moduledoc false
  alias ExAgent.{Message, Model, Tool}
  alias ExAgent.Continuation.{Frame, Record, ToolEvidence}
  alias ExAgent.Models.{Fallback, ReqLLM}
  alias ExAgent.Models.ReqLLM.HistoryCodec
  alias ExAgent.Tool.Search.Bridge

  @fields ~w(request_version messages instructions settings tools output_fingerprint model_state_hash model_ref)
  @tool_order "lexical"

  # The structural frame, not a public mode option, selects the new evidence.
  def capture(run, frame, config, %{"frame_version" => version} = root)
      when version in [10, 11] do
    with :ok <- Frame.validate(root),
         true <- root["children"][frame["run_id"]]["frame"] === frame,
         {:ok, data} <- capture(run, frame, config),
         {:ok, descriptors} <- descriptors(Map.values(run.prepared_tools), data["tools"]) do
      data = Map.merge(data, %{"request_version" => 2, "tool_descriptors" => descriptors})
      if valid10?(data), do: {:ok, data}, else: {:error, :unrepresentable_model_request}
    else
      _ -> {:error, :unrepresentable_model_request}
    end
  end

  def capture(run, frame, config, _), do: capture(run, frame, config)

  defp descriptors(tools, inventory) do
    Enum.reduce_while(tools, {:ok, %{}}, fn tool, {:ok, acc} ->
      case Frame.fingerprint_data(tool, inventory[tool.name]) do
        {:ok, data} -> {:cont, {:ok, Map.put(acc, tool.name, data)}}
        error -> {:halt, error}
      end
    end)
  end

  def valid10?(data) do
    request_fields?(Map.delete(data, "plan_projection"), @fields ++ ["tool_descriptors"]) and
      ExAgent.Continuation.PlanProjection.valid?(data) and
      data["request_version"] === 2 and Record.reference?(data["model_ref"]) and
      hash?(data["model_state_hash"]) and
      (is_nil(data["output_fingerprint"]) or hash?(data["output_fingerprint"])) and
      is_map(data["settings"]) and is_map(data["tools"]) and
      is_map(data["tool_descriptors"]) and
      Enum.sort(Map.keys(data["tools"])) === Enum.sort(Map.keys(data["tool_descriptors"])) and
      Enum.all?(data["tool_descriptors"], fn {name, descriptor} ->
        descriptor?(name, descriptor) and Record.digest(descriptor) == {:ok, data["tools"][name]}
      end) and
      match?({:ok, _}, Message.from_json(data["messages"])) and
      match?({:ok, [%Message.Request{}]}, Message.from_json(data["instructions"])) and
      Tool.JSON.normalize(data) === {:ok, data} and
      byte_size(Jason.encode!(data)) <= Record.max_bytes()
  rescue
    _ -> false
  end

  defp descriptor?(name, d) do
    Record.text?(name) and
      Record.exact?(
        d,
        ~w(definition kind takes_ctx max_retries) ++
          Enum.filter(~w(effect reconcile), &Map.has_key?(d, &1)) ++
          if(Map.has_key?(d, "result_mode"), do: ["result_mode"], else: []) ++
          if(Map.has_key?(d, "result_schema"), do: ["result_schema"], else: []) ++
          if(Map.has_key?(d, "requires_approval"), do: ["requires_approval"], else: []) ++
          if(Map.has_key?(d, "requires_deferral"), do: ["requires_deferral"], else: []) ++
          if(Map.has_key?(d, "delegation"), do: ["delegation"], else: []) ++
          if(Map.has_key?(d, "execution_binding"), do: ["execution_binding"], else: [])
      ) and
      d["kind"] in ~w(function output external unapproved) and is_boolean(d["takes_ctx"]) and
      Record.counter?(d["max_retries"]) and
      Map.get(d, "result_mode", "multimodal") === "multimodal" and
      Map.get(d, "requires_approval", true) === true and
      Map.get(d, "requires_deferral", true) === true and
      ToolEvidence.valid_controls?(d) and
      (d["reconcile"] != true or d["takes_ctx"] === true) and
      Record.exact?(d["definition"], ~w(name description parameters)) and
      d["definition"]["name"] === name and
      (is_nil(d["definition"]["description"]) or is_binary(d["definition"]["description"])) and
      (is_map(d["definition"]["parameters"]) or is_boolean(d["definition"]["parameters"])) and
      (is_nil(d["result_schema"]) or
         (not Map.has_key?(d, "result_mode") and
            (is_map(d["result_schema"]) or is_boolean(d["result_schema"])))) and
      (not Map.has_key?(d, "delegation") or delegation?(d["delegation"])) and
      (not Map.has_key?(d, "execution_binding") or
         Tool.valid_execution_binding?(d["execution_binding"]))
  end

  defp delegation?(d) do
    Record.exact?(d, ~w(descriptor_version prompt_arg definition policy model_ref)) and
      d["descriptor_version"] === 1 and Record.text?(d["prompt_arg"]) and
      Enum.all?(~w(definition policy model_ref), &Record.reference?(d[&1]))
  end

  defp hash?(value),
    do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  defp request_fields?(%{} = data, fields),
    do:
      Record.exact?(Map.drop(data, ["tool_result_order", "wire_tool_names"]), fields) and
        Map.get(data, "tool_result_order", @tool_order) == @tool_order and
        wire_tools?(data)

  defp request_fields?(_, _), do: false

  defp wire_tools?(%{"wire_tool_names" => names, "tools" => tools})
       when is_list(names) and is_map(tools),
       do:
         Enum.all?(names, &(is_binary(&1) and Map.has_key?(tools, &1))) and
           Enum.uniq(names) == names

  defp wire_tools?(data), do: not Map.has_key?(data, "wire_tool_names")

  def restore(state, %{"request_version" => 2} = data, %{"frame_version" => version} = root)
      when version in [10, 11] do
    with :ok <- Frame.validate(root),
         true <-
           root["children"][state.continuation_frame["run_id"]]["frame"] ===
             state.continuation_frame,
         # A Plan proof can only be certified against the effect journal.
         false <- Map.has_key?(data, "plan_projection") do
      restore_structural(state, data)
    else
      _ -> {:error, :retry_model_request_changed}
    end
  end

  def restore(_state, %{"request_version" => 2}, _), do: {:error, :retry_model_request_changed}
  def restore(state, data, _), do: restore(state, data)

  def capture(run, frame, config) do
    with {:ok, inventory} <-
           Frame.inventory(Map.values(run.prepared_tools), frame["selected_tools"]),
         {:ok, fingerprint} <- Frame.output_fingerprint(run.params),
         {:ok, state_hash} <- Record.digest(frame["model_data"]),
         {:ok, settings} <-
           Tool.JSON.normalize(Map.from_struct(run.settings) |> Map.delete(:timeout)) do
      messages = run.request_messages || run.messages

      data = %{
        "request_version" => 1,
        "messages" => Message.to_json(messages),
        "instructions" => Message.to_json([%Message.Request{parts: run.params.instructions}]),
        "settings" => settings,
        "tools" => inventory,
        "output_fingerprint" => fingerprint,
        "model_state_hash" => state_hash,
        "model_ref" => config.model_ref
      }

      # Bridge descriptors include tools for execution only. Record the wire
      # subset in order so an authorized model retry can send the same array.
      data =
        if Bridge.configuration(Map.get(run, :capabilities, [])) do
          Map.put(data, "wire_tool_names", Enum.map(run.params.function_tools, & &1.name))
        else
          data
        end

      {:ok,
       if(ordered_tool_results?(Map.get(run, :model), messages),
         do: Map.put(data, "tool_result_order", @tool_order),
         else: data
       )}
    end
  rescue
    _ -> {:error, :unrepresentable_model_request}
  end

  # Frame.restore_composition_node has already certified this leaf's request
  # and any Plan projection against the complete journal.
  def restore(%{continuation_version: 11} = state, %{"request_version" => 2} = data),
    do: restore_structural(state, data)

  def restore(state, data) do
    with true <- request_fields?(data, @fields) and data["request_version"] == 1,
         {:ok, messages} <- Message.from_json(data["messages"]),
         true <-
           data["tool_result_order"] == @tool_order or
             not ordered_tool_results?(Map.get(state, :model), messages),
         true <- ExAgent.Retention.executable?(messages),
         {:ok, [%Message.Request{parts: instructions}]} <- Message.from_json(data["instructions"]),
         {:ok, tools} <- Frame.inventory(Map.values(state.prepared_tools), data["tools"]),
         true <- tools === data["tools"],
         true <- Frame.output_fingerprint(state.params) == {:ok, data["output_fingerprint"]},
         true <-
           Record.digest(state.continuation_frame["model_data"]) ==
             {:ok, data["model_state_hash"]},
         {:ok, settings} <- request_settings(state.settings, data["settings"]) do
      {:ok,
       %{
         state
         | request_messages: messages,
           settings: settings,
           params: %{restore_wire_tools(state, data) | instructions: instructions}
       }}
    else
      _ -> {:error, :retry_model_request_changed}
    end
  end

  defp restore_wire_tools(state, %{"wire_tool_names" => names}) do
    %{state.params | function_tools: Enum.map(names, &Map.fetch!(state.prepared_tools, &1))}
  end

  defp restore_wire_tools(state, _), do: state.params

  # An older capture only retains logical JSON. The provider may have seen a
  # different ordering of the object keys under the original request key.
  defp ordered_tool_results?(%ReqLLM{} = model, messages),
    do:
      match?(%{reasoning_binding: :prefix}, Model.profile(model)) and
        HistoryCodec.ordered_tool_results?(messages)

  defp ordered_tool_results?(%Fallback{models: models}, messages),
    do: Enum.any?(models, &ordered_tool_results?(&1, messages))

  defp ordered_tool_results?(_, _), do: false

  defp restore_structural(state, data) do
    with true <- valid10?(data),
         {:ok, current} <- descriptors(Map.values(state.prepared_tools), data["tools"]),
         true <- current === data["tool_descriptors"] do
      restore(
        state,
        data |> Map.drop(~w(tool_descriptors plan_projection)) |> Map.put("request_version", 1)
      )
    else
      _ -> {:error, :retry_model_request_changed}
    end
  end

  # A retry sends the settings its request was sent with, which a hook may have
  # changed; the frame keeps the run's settings, where later requests start.
  # Only the attempt-local timeout comes from the restored run. Records written
  # before 3.0 hold the same settings in both places.
  defp request_settings(%ExAgent.ModelSettings{} = current, data) do
    keys = Map.keys(Map.from_struct(current)) -- [:timeout]

    with true <- Record.exact?(data, Enum.map(keys, &Atom.to_string/1)),
         fields = Map.new(keys, &{&1, Map.fetch!(data, Atom.to_string(&1))}),
         settings = struct!(ExAgent.ModelSettings, Map.put(fields, :timeout, current.timeout)),
         {:ok, ^data} <- Tool.JSON.normalize(Map.from_struct(settings) |> Map.delete(:timeout)) do
      {:ok, settings}
    end
  end
end
