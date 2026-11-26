defmodule ExAgent.Eval.Online.Sample do
  @moduledoc false

  alias ExAgent.{Continuation, Event, Result, RunError}
  alias ExAgent.Continuation.Record
  alias ExAgent.Observability.OpenTelemetry
  alias ExAgent.Tool.Identity

  @sources ~w(run server session continuation)
  @statuses ~w(succeeded failed cancelled cancelled_before_start denied expired)
  @tool_statuses ~w(succeeded tool_error validation_error denied failed not_executed unknown deferred)
  @tool_limit 64
  @fields ~w(input output expected transcript)

  defguardp confirmed_cancellation?(mode, revision)
            when is_integer(revision) and
                   ((mode == :atomic and revision > 0) or
                      (mode in [:disabled, :snapshot] and revision >= 0))

  def terminal({:run, outcome}, _queue), do: from_result(outcome, "run")

  def terminal({:server, %Event{} = event}, queue), do: from_event(event, queue.scope)

  def terminal({:server, {:ok, %{status: :cancelled_before_start} = receipt}}, queue),
    do: from_admission(receipt, queue.scope)

  def terminal({:server, outcome}, _queue), do: from_result(outcome, "server")

  def terminal({:session, outcome}, _queue), do: from_result(outcome, "session")

  def terminal({:session, {:ok, _shared, _next}, {:continuation, ref}}, queue),
    do: pending(ref, queue.store_namespace, "session")

  def terminal({:session, {:ok, _shared, _next}, outcome}, _queue),
    do: from_result(outcome, "session")

  def terminal({:continuation, ref}, queue),
    do: pending(ref, queue.store_namespace, "continuation")

  def terminal(_, _), do: {:error, :unconfirmed_terminal}

  defp from_result(
         {:ok, %Result{status: :succeeded, continuation_checkpoint: nil} = result},
         source
       ),
       do: known(result.run_id, "succeeded", source)

  # A failed C7 attempt can leave a resumable record or an uncertain effect.
  defp from_result(
         {:error,
          %RunError{
            reason: reason,
            partial:
              %Result{continuation: nil, continuation_checkpoint: nil, status: status} =
                result
          }},
         source
       )
       when status in [:failed, :cancelled] and reason != :superseded,
       do: known(result.run_id, Atom.to_string(status), source)

  defp from_result(_, _), do: {:error, :unconfirmed_terminal}

  defp from_admission(%{namespace: namespace}, scope) when namespace != scope,
    do: {:error, :scope_mismatch}

  defp from_admission(
         %{
           namespace: scope,
           run_id: id,
           persistence: %{status: :confirmed, mode: mode, revision: rev}
         },
         scope
       )
       when mode in [:atomic, :disabled] and is_integer(rev) and rev > 0,
       do: known(id, "cancelled_before_start", "server")

  defp from_admission(_, _), do: {:error, :unconfirmed_terminal}

  defp from_event(%Event{namespace: namespace}, scope) when namespace != scope,
    do: {:error, :scope_mismatch}

  defp from_event(%Event{type: type, source: source, run_id: id, payload: payload}, _scope)
       when {type, source} in [
              {:run_finished, :run},
              {:run_failed, :run},
              {:server_request_cancelled, :server}
            ] do
    case {type, value(payload, :persistence)} do
      {:run_finished, %{status: :confirmed}} ->
        if value(payload, :status) == :succeeded,
          do: known(id, "succeeded", "server"),
          else: {:error, :unconfirmed_terminal}

      {:run_failed, %{status: :confirmed, mode: mode}} when mode in [:disabled, :snapshot] ->
        known(id, "failed", "server")

      {:server_request_cancelled, %{status: :confirmed, mode: mode} = persistence} ->
        case {value(payload, :status), value(payload, :partial), persistence[:revision]} do
          {:cancelled_before_start, nil, revision} when confirmed_cancellation?(mode, revision) ->
            known(id, "cancelled_before_start", "server")

          {:cancelled, nil, revision}
          when mode == :atomic and is_integer(revision) and revision > 0 ->
            known(id, "cancelled", "server")

          {nil, %{status: :cancelled, run_id: ^id}, _} when mode in [:disabled, :snapshot] ->
            known(id, "cancelled", "server")

          _ ->
            {:error, :unconfirmed_terminal}
        end

      _ ->
        {:error, :unconfirmed_terminal}
    end
  end

  defp from_event(_, _), do: {:error, :unconfirmed_terminal}

  defp known(id, status, source) do
    if Record.text?(id),
      do: {:ok, %{"run_id" => :binary.copy(id), "status" => status, "source" => source}, nil},
      else: {:error, :unconfirmed_terminal}
  end

  defp pending(ref, namespace, source) when is_map(ref) do
    id = value(ref, :id)
    record_id = value(ref, :record_id)
    run_id = value(ref, :run_id)
    revision = value(ref, :revision)

    cond do
      value(ref, :version) != 1 or not Enum.all?([id, record_id, run_id], &Record.text?/1) or
          revision not in 1..9_223_372_036_854_775_807 ->
        {:error, :unconfirmed_terminal}

      is_nil(namespace) ->
        {:error, :no_continuation_store}

      value(ref, :namespace) not in [nil, namespace] ->
        {:error, :scope_mismatch}

      true ->
        {:ok, %{"run_id" => :binary.copy(run_id), "source" => source},
         {:binary.copy(id), :binary.copy(record_id), revision}}
    end
  end

  defp pending(_, _, _), do: {:error, :unconfirmed_terminal}

  def confirm(sample, nil, _store), do: {:ok, sample}

  def confirm(%{"run_id" => run_id} = sample, {id, record_id, rev}, store) do
    with {:ok, %{record_id: ^record_id, run_id: ^run_id, revision: ^rev} = info} <-
           Continuation.get(store, id, diagnostics: true),
         status when not is_nil(status) <- durable_status(info.status),
         false <- Record.unresolved?(info.record["execution"]) do
      # The journal only proves actual effects. The host can supply complete
      # observations of model tool calls via runtime events, including denials.
      {:ok, %{sample | "status" => status, "tools" => confirmed_tools(sample, info.effects)}}
    else
      _ -> {:error, :unconfirmed_terminal}
    end
  end

  defp confirmed_tools(%{"tools_complete" => true, "tools" => tools}, _effects), do: tools
  defp confirmed_tools(%{"tools" => [_ | _] = tools}, _effects), do: tools

  defp confirmed_tools(%{"run_id" => run_id}, effects) do
    effects
    |> Stream.flat_map(fn
      %{kind: :tool, state: :confirmed, run_id: ^run_id, status: status, call_ref: ref} = effect ->
        tool = Identity.name(%{name: effect.tool_name})
        status = if status, do: Atom.to_string(status)
        if valid_tool?(tool, ref, status), do: [tool_row(tool, ref, status)], else: []

      _ ->
        []
    end)
    |> Enum.take(@tool_limit)
  end

  defp durable_status(:completed), do: "succeeded"

  defp durable_status(status) when status in [:failed, :cancelled, :denied, :expired],
    do: Atom.to_string(status)

  defp durable_status(_), do: nil

  def build(sample, receipt, opts, config) do
    namespace = if receipt, do: config.store_namespace, else: config.scope

    with {:ok, response_id} <- response_id(opts[:response_id]),
         {:ok, content} <- content(opts[:content], config.content, config.max_content_bytes),
         {:ok, {tools, complete?}} <- tools(opts[:tools], namespace, sample["run_id"]) do
      trace =
        opts
        |> Keyword.get_lazy(:trace_context, &OpenTelemetry.capture_context/0)
        |> OpenTelemetry.trace_identifiers()

      {:ok,
       sample
       |> Map.put_new("status", nil)
       |> Map.merge(%{
         "scope" => config.scope,
         "response_id" => response_id,
         "content" => content,
         "tools" => tools,
         "tools_complete" => complete?,
         "trace" => trace
       })}
    end
  end

  defp response_id(nil), do: {:ok, nil}

  defp response_id(value) do
    if OpenTelemetry.label(value) == value,
      do: {:ok, :binary.copy(value)},
      else: {:error, :invalid_response_id}
  end

  defp content(_content, false, _limit), do: {:ok, %{}}
  defp content(nil, true, _limit), do: {:ok, %{}}

  defp content(content, true, limit) when is_map(content) and not is_struct(content) do
    fields = [:input, :output, :expected, :transcript]

    if Enum.all?(content, fn {key, value} -> key in fields and is_binary(value) end) do
      content = Map.new(content, fn {key, value} -> {Atom.to_string(key), value} end)

      if valid_content?(content, limit),
        do: {:ok, Map.new(content, fn {k, value} -> {k, :binary.copy(value)} end)},
        else: {:error, :invalid_content}
    else
      {:error, :invalid_content}
    end
  end

  defp content(_, _, _), do: {:error, :invalid_content}

  defp valid_content?(content, limit) when is_map(content) and map_size(content) <= 4 do
    Enum.all?(content, fn {k, v} ->
      k in @fields and is_binary(v) and byte_size(v) <= limit
    end) and
      Enum.sum(Enum.map(Map.values(content), &byte_size/1)) <= limit and
      Enum.all?(Map.values(content), &String.valid?/1)
  end

  defp valid_content?(_, _), do: false

  defp tools(nil, _, _), do: {:ok, {[], false}}

  defp tools({coverage, observations}, scope, id) when coverage in [:complete, :partial] do
    project_tools(observations, scope, id, coverage == :complete, [], @tool_limit)
  end

  defp tools(_, _, _), do: {:error, :invalid_tools}

  defp project_tools([], _scope, _id, complete?, items, _remaining) do
    {:ok, {Enum.reverse(items), complete?}}
  end

  defp project_tools([_ | _], scope, id, _complete?, items, 0),
    do: project_tools([], scope, id, false, items, 0)

  defp project_tools([event | rest], scope, id, complete?, items, remaining) do
    case project_tool(event, scope, id) do
      {:ok, row} -> project_tools(rest, scope, id, complete?, [row | items], remaining - 1)
      :error -> {:error, :invalid_tools}
    end
  end

  defp project_tools(_, _, _, _, _, _), do: {:error, :invalid_tools}

  defp project_tool(
         %Event{type: :tool_call_finished, namespace: scope, run_id: id} = event,
         scope,
         id
       ) do
    tool = value(event.payload, :tool)
    ref = value(event.payload, :call_ref)
    status = value(event.payload, :status)
    project_tool_row(tool, ref, status)
  end

  # The host attaches the already scoped tool-stop telemetry to the receipt.
  defp project_tool(%{run_id: id, tool_name: tool, call_ref: ref, status: status}, _scope, id),
    do: project_tool_row(tool, ref, status)

  defp project_tool(_, _, _), do: :error

  defp project_tool_row(tool, ref, status) when is_atom(status) do
    status = Atom.to_string(status)
    if valid_tool?(tool, ref, status), do: {:ok, tool_row(tool, ref, status)}, else: :error
  end

  defp project_tool_row(_, _, _), do: :error

  defp tool_row(tool, ref, status),
    do: %{"tool" => :binary.copy(tool), "call_ref" => :binary.copy(ref), "status" => status}

  defp valid_tool?(tool, ref, status) do
    is_binary(tool) and OpenTelemetry.label(tool) == tool and
      Identity.call_ref?(ref) and status in @tool_statuses
  end

  def valid_wire?(sample, scope, limit) do
    Record.exact?(
      sample,
      ~w(scope run_id status source content tools tools_complete trace response_id)
    ) and
      sample["scope"] == scope and Record.text?(sample["run_id"]) and
      sample["status"] in @statuses and sample["source"] in @sources and
      is_boolean(sample["tools_complete"]) and valid_content?(sample["content"], limit) and
      valid_wire_tools?(sample["tools"]) and
      OpenTelemetry.valid_trace_identifiers?(sample["trace"]) and
      OpenTelemetry.label(sample["response_id"]) == sample["response_id"]
  end

  defp valid_wire_tools?(tools) when is_list(tools) and length(tools) <= @tool_limit do
    Enum.all?(tools, fn row ->
      Record.exact?(row, ~w(tool call_ref status)) and
        valid_tool?(row["tool"], row["call_ref"], row["status"])
    end)
  end

  defp valid_wire_tools?(_), do: false

  defp value(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp value(_, _), do: nil
end
