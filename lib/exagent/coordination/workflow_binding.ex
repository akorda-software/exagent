defmodule ExAgent.Coordination.WorkflowBinding do
  @moduledoc false

  alias ExAgent.Continuation.Record
  alias ExAgent.Coordination.Flow.Manifest

  @common_keys ~w(kind id version fingerprint)
  @sequence_keys ~w(composition_definition_version steps) ++ @common_keys
  @flow_keys @common_keys ++
               ~w(flow_definition_version max_concurrency failure_policy max_result_bytes max_branch_result_bytes select_version merge_version)
  @references ~w(definition policy model_ref output_ref)
  @step_keys @references ++ ~w(id input_kind input_version)

  @typep validation :: :ok | {:error, :invalid_composition_binding}

  @spec validate_stored(term()) :: validation()
  def validate_stored(%{"flow_definition_version" => _} = binding), do: validate_flow(binding)

  def validate_stored(
        %{"composition_definition_version" => 1, "kind" => "sequence", "steps" => steps} = binding
      )
      when is_list(steps) and length(steps) in 1..255 do
    with true <- Record.exact?(binding, @sequence_keys),
         true <-
           Enum.with_index(steps) |> Enum.all?(fn {step, index} -> stored_step?(step, index) end),
         true <- unique_steps?(steps),
         true <- valid_identity?(binding),
         true <- within_size_limit?(binding) and fingerprint_matches?(binding) do
      :ok
    else
      _ -> {:error, :invalid_composition_binding}
    end
  end

  def validate_stored(_), do: {:error, :invalid_composition_binding}

  @spec validate_flow(term()) :: validation()
  def validate_flow(%{"flow_definition_version" => 1, "kind" => kind, "steps" => steps} = binding)
      when kind in ["router", "parallel"] and is_list(steps) and length(steps) in 1..32 do
    if Record.exact?(binding, ["steps" | @flow_keys]) and
         Enum.all?(steps, &stored_branch?/1) and unique_steps?(steps),
       do: validate_flow_options(binding),
       else: {:error, :invalid_composition_binding}
  end

  def validate_flow(%{"flow_definition_version" => 2, "kind" => "map"} = binding) do
    if Record.exact?(binding, @flow_keys ++ ~w(template max_items)) and
         stored_branch?(binding["template"]) and Manifest.item_limit?(binding["max_items"]),
       do: validate_flow_options(binding),
       else: {:error, :invalid_composition_binding}
  end

  def validate_flow(_), do: {:error, :invalid_composition_binding}

  defp validate_flow_options(binding) do
    with true <- binding["max_concurrency"] in 1..32,
         true <- binding["failure_policy"] in ~w(fail_fast collect),
         true <- binding["max_result_bytes"] in 1..65_536,
         true <- binding["max_branch_result_bytes"] in 1..65_536,
         true <-
           if(binding["kind"] == "router",
             do: Record.text?(binding["select_version"]),
             else: is_nil(binding["select_version"])
           ),
         true <- is_nil(binding["merge_version"]) or Record.text?(binding["merge_version"]),
         true <- valid_identity?(binding),
         true <- fingerprint_matches?(binding) and within_size_limit?(binding) do
      :ok
    else
      _ -> {:error, :invalid_composition_binding}
    end
  end

  @spec within_size_limit?(map()) :: boolean()
  def within_size_limit?(binding), do: byte_size(Jason.encode!(binding)) <= 65_536

  defp valid_identity?(binding) do
    hash = binding["fingerprint"]

    Record.text?(binding["id"]) and Record.text?(binding["version"]) and
      is_binary(hash) and byte_size(hash) == 64
  end

  defp unique_steps?(steps), do: MapSet.size(MapSet.new(steps, & &1["id"])) == length(steps)

  defp fingerprint_matches?(binding) do
    Record.digest(Map.delete(binding, "fingerprint")) == {:ok, binding["fingerprint"]}
  end

  defp stored_descriptor?(step) do
    Record.exact?(step, @step_keys) and Record.text?(step["id"]) and
      Enum.all?(@references, &Record.reference?(step[&1]))
  end

  defp stored_step?(step, index) do
    stored_descriptor?(step) and
      case step["input_kind"] do
        "host" ->
          Record.text?(step["input_version"])

        kind ->
          kind == if(index == 0, do: "initial", else: "previous_output") and
            is_nil(step["input_version"])
      end
  end

  defp stored_branch?(step) do
    stored_descriptor?(step) and step["input_kind"] == "initial" and is_nil(step["input_version"])
  end
end
