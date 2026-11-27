defmodule ExAgent.Event.Export do
  @moduledoc false
  alias ExAgent.Message.Usage

  # The wire and in-process forms use the same schema. Never turn an input
  # string into an atom or copy an application map through a scalar slot.
  @fields %{
    run_started: ~w(run_id root_run_id parent_run_id attempt_id prompt)a,
    child_run_stopped: [:status],
    job_started: [:job_id, :tool],
    run_step_started: [:step],
    run_step_finished: [:step, :outcome],
    steering_applied: [:step, :correction_id],
    run_handoff: [:step, :from, :to, :call_ref],
    guardrail_tripped: [:step, :name, :stage],
    context_compacted: [:step, :reason, :estimated_tokens_saved],
    text_delta: [:step, :text, :stream_checked?],
    commentary_delta: [:step, :text, :stream_checked?],
    thinking_delta: [:step, :text],
    tool_call_delta: [:step, :index, :tool, :fragment],
    output_partial: [:step, :output],
    model_response: [:step, :response],
    tool_call_started:
      ~w(step tool call_ref args args_source program_call_ref program_step effect)a,
    tool_call_finished:
      ~w(step tool call_ref status content content_withheld usage duration_ms duration_measured
         program_call_ref program_step effect)a,
    tool_data: ~w(step call_ref tool part_id name data transient)a,
    approval_requested: [:continuation, :pending],
    approval_decided: ~w(action approval_id call_ref tool continuation delegation_path)a,
    deferred_result_supplied: ~w(deferral_id call_ref tool status continuation delegation_path)a,
    server_request_queued: [:position],
    server_stopped: [:reason],
    session_started: [:first, :persistence],
    session_paused: [:persistence],
    session_resumed: [:persistence],
    session_done: [:persistence],
    session_closed: [:persistence],
    participant_joined: [:participant_id, :kind, :persistence],
    participant_left: [:participant_id, :persistence],
    session_turn_changed: [:participant_id, :via, :call_ref, :persistence],
    shared_state_updated: [:participant_id, :persistence]
  }
  @result ~w(output output_kind output_text output_mode new_messages pending_response citations usage run_id status
             usage_status run_step root_run_id parent_run_id model_request_id attempt_id
             request_count tool_calls cost_cents cost_status retention continuation handoff_target)a
  @content ~w(prompt text fragment output response args content data output_text new_messages pending_response citations)a
  @content_keys @content ++ Enum.map(@content, &Atom.to_string/1)

  def content_field?(key), do: key in @content_keys

  def payload(:run_finished, map), do: project(map, [:persistence, :output_name | @result])
  def payload(:run_paused, map), do: project(map, [:persistence | @result])

  def payload(:run_failed, map), do: error(map, [:persistence])

  def payload(:server_request_cancelled, map), do: error(map, [:persistence, :status])

  def payload(:server_stopped, map) do
    if get(map, :reason) in [:idle, :superseded, :stopped, "idle", "superseded", "stopped"],
      do: project(map, [:reason]),
      else: %{}
  end

  def payload(type, map)
      when type in [:approval_requested, :approval_decided, :deferred_result_supplied] do
    clean = project(map, Map.fetch!(@fields, type))

    if Map.has_key?(clean, "continuation"),
      do: clean,
      else: Map.put_new(clean, :continuation, nil)
  end

  def payload(type, map), do: project(map, Map.get(@fields, type, []))

  defp project(map, fields, transform \\ &field/2)

  defp project(map, fields, transform) when is_non_struct_map(map) do
    Enum.reduce(fields, %{}, fn key, acc ->
      string = Atom.to_string(key)

      cond do
        Map.has_key?(map, key) and Map.has_key?(map, string) -> acc
        Map.has_key?(map, key) -> Map.put(acc, key, transform.(key, map[key]))
        Map.has_key?(map, string) -> Map.put(acc, string, transform.(key, map[string]))
        true -> acc
      end
    end)
  end

  defp project(_, _, _), do: %{}

  defp get(map, key) when is_non_struct_map(map),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp get(_, _), do: nil

  defp field(key, _) when key in @content, do: nil

  defp field(:persistence, map) when is_non_struct_map(map) do
    project(map, [:mode, :status, :revision, :error], fn
      :error, nested when is_non_struct_map(nested) ->
        project_error(nested, [:operation, :revision])

      :error, _ ->
        nil

      key, value ->
        field(key, value)
    end)
  end

  defp field(:partial, map) when is_non_struct_map(map), do: project(map, @result)
  defp field(:error, map) when is_non_struct_map(map), do: error(map)

  defp field(:retention, map) when is_non_struct_map(map) do
    project(
      map,
      ~w(version measurement data_bytes history_bytes max_history_bytes max_payload_bytes control_reserve_bytes)a
    )
  end

  defp field(:continuation, map) when is_non_struct_map(map) do
    keys = ~w(version id record_id run_id revision attempt_id)a
    ref = Map.new(keys, &{&1, get(map, &1)})
    if ExAgent.Event.continuation_reference(ref), do: project(map, keys)
  end

  defp field(:pending, items) when is_list(items) do
    if not List.improper?(items) do
      for item <- items,
          is_non_struct_map(item),
          do:
            project(
              item,
              ~w(kind id run_id call_ref tool permission_rule deferral_kind wake_at delegation_path)a
            )
    end
  end

  defp field(:delegation_path, path) when is_list(path) do
    if not List.improper?(path) and Enum.count_until(path, 257) <= 256 do
      for step <- path,
          is_non_struct_map(step),
          do: project(step, ~w(parent_run_id run_id call_ref call_id tool_name)a)
    end
  end

  defp field(:wake_at, value), do: if(ExAgent.Continuation.Record.timestamp?(value), do: value)

  defp field(:usage, map) when is_non_struct_map(map), do: export_usage(map)

  defp field(key, _)
       when key in [
              :persistence,
              :partial,
              :error,
              :retention,
              :continuation,
              :pending,
              :usage,
              :delegation_path
            ],
       do: nil

  defp field(key, value)
       when key in ~w(step index version revision run_step request_count tool_calls
            duration_ms estimated_tokens_saved data_bytes history_bytes max_history_bytes
            max_payload_bytes control_reserve_bytes)a do
    if is_integer(value) and value >= 0, do: value
  end

  defp field(:cost_cents, value) when is_number(value) and value >= 0, do: value

  defp field(:program_step, value) when is_integer(value) and value in 1..32, do: value

  defp field(key, value)
       when key in [:duration_measured, :transient, :content_withheld, :stream_checked?] and
              is_boolean(value),
       do: value

  defp field(key, value) when key in [:first, :participant_id], do: participant_id(value)

  for {key, labels} <- [
        reason: ~w(context_overflow idle superseded stopped)a,
        mode: ~w(disabled snapshot atomic)a,
        type: ~w(checkpoint runtime run)a,
        operation: [:agent, :session],
        position: ~w(front back)a,
        args_source: ~w(model reviewer)a,
        effect: [:read, :write],
        outcome: ~w(continued retry paused succeeded failed)a,
        action: ~w(approve edit deny cancel)a,
        stage: ~w(input stream output tool_input tool_output)a,
        output_kind: ~w(text structured)a,
        output_mode: ~w(text tool native prompted)a,
        usage_status: ~w(complete partial unknown)a,
        cost_status: ~w(known unknown)a,
        measurement: [:erlang_external_term],
        via: [:handoff, :model_handoff],
        kind: ~w(agent human approval deferred)a,
        deferral_kind: ~w(input external timer)a,
        status: ~w(ok error applied confirmed unconfirmed succeeded paused failed running
                   cancelled cancelled_before_start uncertain deferred tool_error validation_error
                   denied unknown not_executed input)a
      ] do
    values = labels ++ Enum.map(labels, &Atom.to_string/1)
    defp field(unquote(key), value) when value in unquote(values), do: value
  end

  defp field(key, value) when key in [:call_ref, :program_call_ref],
    do: if(ExAgent.Tool.Identity.call_ref?(value), do: value)

  defp field(:job_id, value), do: if(ExAgent.Continuation.Record.text?(value), do: value)

  defp field(:permission_rule, value), do: if(ExAgent.Permissions.rule_ref?(value), do: value)

  defp field(:output_name, value), do: if(ExAgent.Output.tool_name?(value), do: value)

  defp field(key, value) when key in [:from, :to, :handoff_target],
    do: if(ExAgent.Handoff.id?(value), do: value)

  defp field(key, value) when key in ~w(name tool id run_id root_run_id call_id tool_name
        parent_run_id model_request_id attempt_id correction_id part_id
        approval_id deferral_id record_id)a and is_binary(value) do
    if String.valid?(value), do: value
  end

  defp field(_, _), do: nil

  def participant_id(value) when is_number(value), do: value
  def participant_id(value) when is_binary(value), do: if(String.valid?(value), do: value)
  def participant_id(_), do: nil

  defp error(map, extra \\ []) do
    fields =
      case get(map, :type) do
        type when type in [:checkpoint, "checkpoint"] -> [:operation, :revision, :result]
        type when type in [:run, "run"] -> [:partial]
        _ -> []
      end

    project_error(map, extra ++ fields)
  end

  defp project_error(map, fields) do
    diagnostic = diagnostic(get(map, :diagnostic))

    project(map, [:type, :reason, :diagnostic | fields], fn
      key, _ when key in [:reason, :diagnostic] -> diagnostic
      :result, outcome -> outcome(outcome)
      key, value -> field(key, value)
    end)
  end

  defp outcome(map) when is_non_struct_map(map) do
    fields =
      case get(map, :status) do
        status when status in [:ok, "ok"] -> [:status, :result]
        status when status in [:error, "error"] -> [:status, :error]
        _ -> [:status]
      end

    project(map, fields, fn
      :result, result when is_non_struct_map(result) -> project(result, @result)
      :result, _ -> nil
      key, value -> field(key, value)
    end)
  end

  defp outcome(_), do: nil

  defp diagnostic(map) do
    type = get(map, :type)

    if token?(type, 255) do
      project(map, [:type, :provider, :status, :version], fn
        :provider, value -> if token?(value, 64), do: value
        :status, value -> if value in 100..599, do: value
        :version, value when type == "store_migration_required" and value in [4, 5] -> value
        :version, 1 when type == "rate_limiter_migration_required" -> 1
        :version, _ -> nil
        :type, value -> value
      end)
    else
      %{type: "operation_failed"}
    end
  end

  defp token?(value, max),
    do:
      is_binary(value) and byte_size(value) in 1..max and
        Regex.match?(~r/\A[A-Za-z0-9_.:-]+\z/, value)

  # Usage owns the closed accounting and omission schemas. Project the fixed
  # JSON keys first so host-built maps and decoded maps take the same path.
  defp export_usage(map) do
    data =
      string_fields(map, ~w(input_tokens output_tokens details units accounting payload_omitted)a)

    details = Map.get(data, "details", %{})

    if Map.has_key?(data, "input_tokens") and Map.has_key?(data, "output_tokens") and
         is_non_struct_map(details) do
      data
      |> Map.put("details", Usage.canonical_details(%{details: details}))
      |> Map.update("accounting", nil, &accounting/1)
      |> Map.update("payload_omitted", nil, &omission/1)
      |> Usage.from_map!()
      |> Usage.to_map()
    end
  rescue
    ArgumentError -> nil
  end

  defp accounting(nil), do: nil

  defp accounting(map) do
    map
    |> string_fields(
      ~w(version source quality provider_presence input_semantics reasoning_semantics availability cost)a
    )
    |> Map.update(
      "availability",
      nil,
      &string_fields(&1, ~w(input output cache_read cache_write reasoning)a)
    )
    |> Map.update(
      "cost",
      nil,
      &string_fields(&1, ~w(cents subtotal_cents source quality availability)a)
    )
  end

  defp omission(nil), do: nil
  defp omission(map), do: string_fields(map, ~w(version boundary bytes limit)a)

  defp string_fields(map, keys) do
    map
    |> project(keys, fn _, value -> value end)
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
  end
end
