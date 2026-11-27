defmodule ExAgent.Dashboard.Inspection do
  @moduledoc false

  alias ExAgent.{Chat, Continuation, Store}
  alias ExAgent.Chat.Reader
  alias ExAgent.Dashboard.Data
  alias ExAgent.Message.{Part, Request, Response}
  alias ExAgent.Server.Snapshot

  @history_limit 40
  @row_limit 200
  @preview_bytes 4_096
  @changed {:error, "The selected run changed. Open it again to inspect the current run."}

  def saved(kind, scope, id, content, binding, fork?) do
    if binding && elem(binding, 0) != scope do
      @changed
    else
      with {:ok, identity, view} <- read_saved(kind, scope, id, content, fork?),
           true <- is_nil(binding) or binding == identity do
        {:ok, identity, view}
      else
        false -> @changed
        {:error, reason} -> {:error, read_error(reason)}
      end
    end
  end

  defp read_saved(:conversations, scope, id, content, fork?) do
    case Store.load_agent_snapshot(scope, id) do
      {:ok, snapshot} ->
        with {:ok, messages} <- Snapshot.messages(snapshot) do
          {:ok, {scope, id}, snapshot_view(snapshot, messages, content, fork?)}
        end

      {:error, :atomic_record_required} ->
        read_saved(:continuations, scope, id, content, fork?)

      {:error, _} = error ->
        error
    end
  end

  defp read_saved(:continuations, scope, id, content, _fork?) do
    with {:ok, run} <- Continuation.get(scope, id, timeline: if(content, do: content, else: true)) do
      {:ok, {scope, run.record_id, run.run_id}, journal_view(run)}
    end
  end

  defp read_error(:not_found), do: "This run or conversation is unavailable."
  defp read_error(:legacy_snapshot), do: "This conversation has a snapshot but no run journal."
  defp read_error(_), do: "Could not read the selected run or conversation."

  defp journal_view(run) do
    timeline = run.timeline
    entries = Enum.group_by(timeline.entries, & &1.run_id)

    root = %{title: "Root run", id: run.run_id, status: nil}

    children =
      Enum.map(timeline.children, fn child ->
        %{
          title: "Child run",
          id: child.run_id,
          status: Data.show(child.status),
          fields: facts([{"Parent run", child.parent_run_id}, {"Link", child.name}])
        }
      end)

    groups =
      for group <- [root | children] do
        rows = Enum.map(Map.get(entries, group.id, []), &journal_row/1)
        group |> Map.put_new(:fields, []) |> Map.merge(window(rows))
      end

    changes =
      for item <- timeline.reconciliations do
        row(
          :reconciliation,
          "Reconciliation",
          "Reconciled",
          [
            {"Revision", item.revision},
            {"Operation", item.operation},
            {"Actor", item.actor_id},
            {"Tool", item[:tool]},
            {"Call reference", item[:call_ref]}
          ] ++ delegation_fields(item)
        )
      end

    groups =
      if changes == [], do: groups, else: groups ++ [group("Journal decisions", changes)]

    view(
      "Run timeline",
      run.id,
      [
        {"Request", timeline.request_id},
        {"Status", Data.run_status(run.status)},
        {"Revision", run.revision},
        {"Updated", Data.time(run.updated_at)},
        {"Model requests", timeline.request_count},
        {"Tool calls", timeline.tool_calls}
      ] ++ active_time(timeline.active_time),
      "Run usage",
      timeline.usage,
      groups,
      timeline.history
    )
    |> Map.merge(%{
      source: Map.take(run, [:kind, :record_id, :run_id, :revision]),
      fork_point: if(run.kind == :agent and run.status == :completed, do: run.run_id),
      export_point: if(exportable?(run), do: run.run_id)
    })
  end

  defp exportable?(%{
         kind: :agent,
         pending: 0,
         status: status,
         effects: effects,
         timeline: %{children: []}
       }) do
    status in [:completed, :failed, :cancelled, :denied, :expired] and
      Enum.all?(effects, &(&1.state == :confirmed and &1.status not in [:deferred, :unknown]))
  end

  defp exportable?(_), do: false

  defp journal_row(%{kind: :model} = entry) do
    row(
      :model,
      "Model attempt",
      effect_status(entry),
      [
        {"Step", entry.step},
        {"Request", entry.request_id},
        {"Model", reference(entry.model_ref)}
      ],
      usage: Data.usage_fields(entry.usage)
    )
  end

  defp journal_row(%{kind: :tool} = entry) do
    row(
      :tool,
      "Tool call",
      effect_status(entry),
      [
        {"Step", entry.step},
        {"Tool", entry.tool},
        {"Call reference", entry.call_ref},
        {"Arguments supplied by", entry.args_source}
      ] ++ delegation_fields(entry),
      usage: if(entry.usage, do: Data.usage_fields(entry.usage), else: [])
    )
  end

  defp journal_row(%{kind: :approval} = entry) do
    status =
      if entry[:delegation_path] && entry.status != :pending,
        do: "Decided · #{entry.status}",
        else: entry.status

    row(
      :approval,
      "Approval",
      status,
      [
        {"Step", entry.step},
        {"Tool", entry.tool},
        {"Call reference", entry.call_ref},
        {"Rule", entry.permission_rule},
        {"Requested revision", entry.revision},
        {"Actor", entry.actor_id}
      ] ++ delegation_fields(entry),
      at: entry.decided_at
    )
  end

  defp journal_row(%{kind: :deferred} = entry) do
    row(
      :deferred,
      pause_label(entry.deferral_kind, entry.mcp_input?),
      entry.status,
      [
        {"Step", entry.step},
        {"Tool", entry.tool},
        {"Call reference", entry.call_ref},
        {"Wakes at", if(entry.wake_at, do: Data.time(entry.wake_at))},
        {"Resolved revision", entry.revision},
        {"Actor", entry.actor_id}
      ] ++ delegation_fields(entry)
    )
  end

  defp pause_label(:input, true), do: "MCP form"
  defp pause_label(:input, _), do: "Input requested"
  defp pause_label(:timer, _), do: "Timer deferral"
  defp pause_label(_, _), do: "Deferred call"

  defp delegation_fields(%{delegation_path: [%{parent_run_id: root} | _] = path}) do
    hops =
      for %{tool_name: tool, call_ref: ref, run_id: run} <- path,
          do: "#{tool} (#{ref}) → #{run}"

    [{"Delegation path", Enum.join([root | hops], " → ")}]
  end

  defp delegation_fields(_), do: []

  defp effect_status(%{state: state}) when state in [:running, :uncertain],
    do: "Outcome unconfirmed"

  defp effect_status(%{state: :retired}), do: "Retired · outcome unconfirmed"
  defp effect_status(%{phase: :deferred}), do: "Deferred"

  defp effect_status(%{phase: :raw, status: status}),
    do: "Effect recorded · #{Data.show(status)} · result awaiting finalization"

  defp effect_status(%{status: status}), do: "Confirmed · #{Data.show(status)}"

  defp reference(%{"id" => id, "version" => version}), do: "#{id} · #{version}"
  defp reference(_), do: nil

  defp active_time(nil), do: []

  defp active_time(time) do
    [
      {"Active time limit (ms)", time.limit_ms},
      {"Active time remaining (ms)", time.remaining_ms},
      {"Reserved active time (ms)", time.reserved_ms}
    ]
  end

  defp snapshot_view(snapshot, messages, content, fork?) do
    recent = messages |> Enum.with_index() |> Enum.take(-@history_limit)
    points = if fork?, do: snapshot_fork_points(messages), else: MapSet.new()
    rows = Enum.flat_map(recent, fn {message, _} -> snapshot_rows(message, points) end)

    groups = [group("Retained conversation messages", rows)]

    view(
      "Conversation timeline",
      snapshot.agent_id,
      [{"Revision", snapshot.revision}, {"Saved at", Data.time(snapshot.saved_at)}],
      "Conversation usage",
      Snapshot.usage_struct(snapshot),
      groups,
      snapshot_history(recent, snapshot, content)
    )
    |> Map.put(:source, %{
      kind: :snapshot,
      revision: snapshot.revision,
      saved_at: snapshot.saved_at
    })
  end

  # The core also checks the selected turn's closure inside the fork transaction.
  # Here we exclude prefixes carrying an unknown historical return in a standalone snapshot.
  defp snapshot_fork_points(messages) do
    {last, settled} = Enum.reduce_while(messages, {nil, MapSet.new()}, &snapshot_point/2)
    MapSet.put(settled, last)
  end

  defp snapshot_point(%Request{parts: parts, run_id: id}, {last, settled}) do
    {last, settled} =
      if Enum.any?(parts, &turn_input?/1) and (id != last or is_nil(id)),
        do: {id, MapSet.put(settled, last)},
        else: {last, settled}

    if Enum.any?(parts, &unconfirmed_return?/1),
      do: {:halt, {nil, settled}},
      else: {:cont, {last, settled}}
  end

  defp snapshot_point(_, state), do: {:cont, state}

  defp turn_input?(%Part.User{}), do: true
  defp turn_input?(%Part.JobNotice{}), do: true
  defp turn_input?(_), do: false

  defp unconfirmed_return?(%Part.ToolReturn{status: status}), do: status in [:unknown, :deferred]
  defp unconfirmed_return?(_), do: false

  defp snapshot_rows(%Request{parts: parts} = message, points) do
    point = if MapSet.member?(points, message.run_id), do: message.run_id

    Enum.flat_map(parts, fn
      %Part.User{} ->
        [
          row(:turn, "Turn", nil, [{"Run", message.run_id}],
            at: message.timestamp,
            fork_point: point
          )
        ]

      %Part.JobNotice{} ->
        [
          row(:turn, "Job turn", nil, [{"Run", message.run_id}],
            at: message.timestamp,
            fork_point: point
          )
        ]

      %Part.ToolReturn{status: status} ->
        [row(:tool, "Tool return", status, [], at: message.timestamp)]

      _ ->
        []
    end)
  end

  defp snapshot_rows(%Response{} = message, _points) do
    model =
      row(:model, "Model response", nil, [],
        at: message.timestamp,
        usage: Data.usage_fields(message.usage)
      )

    [model | Enum.map(Response.tool_calls(message), fn _ -> row(:tool, "Tool call", nil, []) end)]
  end

  defp snapshot_history(_recent, _snapshot, false), do: []

  defp snapshot_history(recent, snapshot, content) do
    accepted = Map.new(snapshot.accepted_rows || [], fn [position, text] -> {position, text} end)

    values =
      for {message, position} <- recent,
          {label, field, value} <-
            snapshot_content(message, accepted[position], snapshot.output_guarded),
          value not in [nil, ""],
          do: {label, field, value}

    values
    |> Enum.take(-@history_limit)
    |> Enum.flat_map(fn {label, field, value} -> preview(content, label, field, value) end)
  end

  defp snapshot_content(%Request{parts: parts}, _accepted, _guarded) do
    Enum.flat_map(parts, fn
      %Part.User{content: content} ->
        [{"Prompt", :history, content}]

      %Part.ToolReturn{
        status: status,
        content_withheld: false,
        payload_omitted: nil,
        content: content
      }
      when status in [:succeeded, :tool_error] ->
        [{"Tool result", :content, content}]

      _ ->
        []
    end)
  end

  defp snapshot_content(%Response{} = response, accepted, guarded) do
    text = accepted || if(guarded == false, do: Response.text(response))
    args = for call <- Response.tool_calls(response), do: {"Tool arguments", :args, call.args}
    [{"Answer", :history, text} | args]
  end

  def live(detail, content) do
    info = detail.info
    rows = Enum.flat_map(detail.events, &event_rows/1)

    groups = [group("Recent run events", rows)]

    view(
      "Live run timeline",
      info.agent_id,
      [
        {"Status", info.status},
        {"Active run", info.current[:run_id]},
        {"Active request", info.current[:request_id]}
      ],
      "Conversation usage",
      info.usage,
      groups,
      live_history(detail, content)
    )
    |> Map.put(:notice, if(detail.lost, do: "Some events expired from the process buffer."))
  end

  defp event_rows(%{type: :approval_requested} = event) do
    for item <- event.payload[:pending] || [] do
      {kind, label} =
        if item[:kind] == :deferred,
          do: {:deferred, pause_label(item[:deferral_kind], false)},
          else: {:approval, "Approval requested"}

      fields =
        tool_fields(item) ++
          [
            {"Rule", item[:permission_rule]},
            {"Wakes at", if(item[:wake_at], do: Data.time(item.wake_at))}
          ]

      live_row(event, kind, label, :pending, fields)
    end
  end

  defp event_rows(%{type: type, payload: payload} = event) do
    case type do
      :server_request_queued ->
        [live_row(event, :turn, "Turn queued", :queued)]

      :run_started ->
        label = if event.parent_run_id, do: "Child run started", else: "Turn started"
        [live_row(event, :turn, label, :running)]

      :run_step_started ->
        [live_row(event, :turn, "Step started", nil)]

      :model_response ->
        [live_row(event, :model, "Model response observed", nil, [], Data.usage_fields(nil))]

      :tool_call_started ->
        [live_tool_row(event, "Tool call started", :running)]

      :tool_call_finished ->
        [live_tool_row(event, "Tool call finished", payload[:status])]

      :approval_decided ->
        [live_row(event, :approval, "Approval decided", payload[:action], tool_fields(payload))]

      :deferred_result_supplied ->
        [
          live_row(
            event,
            :tool,
            "Deferred result supplied",
            payload[:status],
            tool_fields(payload)
          )
        ]

      :context_compacted ->
        [
          live_row(event, :compaction, "Context compacted", nil, [
            {"Estimated tokens saved", payload[:estimated_tokens_saved]}
          ])
        ]

      :child_run_stopped ->
        [live_row(event, :turn, "Child run stopped", payload[:status])]

      :run_finished ->
        [live_terminal(event, "Turn finished", :succeeded)]

      :run_paused ->
        [live_terminal(event, "Turn paused", :paused)]

      :run_failed ->
        [live_terminal(event, "Turn failed", :failed)]

      :server_request_cancelled ->
        [live_terminal(event, "Turn cancelled", payload[:status])]

      _ ->
        []
    end
  end

  defp live_tool_row(event, label, status) do
    status = if status == :unknown, do: "Outcome unconfirmed", else: status
    usage = if value = event_usage(event.payload[:usage]), do: Data.usage_fields(value), else: []
    live_row(event, :tool, label, status, tool_fields(event.payload), usage)
  end

  defp tool_fields(payload),
    do:
      [{"Tool", payload[:tool]}, {"Call reference", payload[:call_ref]}] ++
        delegation_fields(payload)

  defp live_terminal(event, label, status) do
    payload = event.payload

    status =
      if get_in(payload, [:persistence, :status]) == :unconfirmed,
        do: "Outcome unconfirmed",
        else: Data.run_status(status)

    usage =
      payload[:usage] || get_in(payload, [:partial, :usage]) ||
        get_in(payload, [:error, :partial, :usage])

    live_row(event, :turn, label, status, [], Data.usage_fields(event_usage(usage)))
  end

  defp event_usage(%{"accounting" => accounting} = usage) do
    %{
      input_tokens: usage["input_tokens"],
      output_tokens: usage["output_tokens"],
      accounting: accounting
    }
  end

  defp event_usage(_), do: nil

  defp live_row(event, kind, label, status, fields \\ [], usage \\ []) do
    fields = [
      {"Run", event.run_id},
      {"Parent run", event.parent_run_id},
      {"Request", event.request_id},
      {"Step", event.payload[:step]}
      | fields
    ]

    row(kind, label, status, fields, at: event.occurred_at, usage: usage)
  end

  defp live_history(%{pid: pid, info: info}, {:redact, _} = content) when node(pid) == node() do
    chat = Chat.new(info.namespace, info.agent_id)

    case Reader.history(pid, chat) do
      {:ok, _, {:reset, rows}} ->
        for %{kind: :message, text: text} <- rows,
            value <- preview(content, "Message", :history, text),
            do: value

      _ ->
        []
    end
  end

  defp live_history(_, _), do: []

  defp preview({:redact, {m, f, a}}, label, field, value) do
    case apply(m, f, [field, value | a]) do
      nil ->
        []

      text when is_binary(text) and byte_size(text) <= @preview_bytes ->
        [%{label: label, text: if(String.valid?(text), do: text, else: :redaction_failed)}]

      _ ->
        [%{label: label, text: :redaction_failed}]
    end
  catch
    _, _ -> [%{label: label, text: :redaction_failed}]
  end

  defp view(title, id, fields, usage_title, usage, groups, history) do
    %{
      title: title,
      id: id,
      fields: facts(fields),
      usage_title: usage_title,
      usage: Data.usage_fields(usage),
      groups: groups,
      history: history,
      notice: nil,
      source: nil,
      fork_point: nil,
      export_point: nil
    }
  end

  defp group(title, rows) do
    Map.merge(%{title: title, id: nil, status: nil, fields: []}, window(rows))
  end

  defp window(rows),
    do: %{rows: Enum.take(rows, -@row_limit), truncated?: length(rows) > @row_limit}

  defp row(kind, label, status, fields, opts \\ []) do
    %{
      kind: kind,
      label: label,
      status: if(status, do: Data.show(status)),
      at: if(opts[:at], do: Data.time(opts[:at])),
      fields: facts(fields),
      usage: Keyword.get(opts, :usage, []),
      fork_point: opts[:fork_point]
    }
  end

  defp facts(fields) do
    for {label, value} <- fields, not is_nil(value), do: {label, Data.show(value)}
  end
end
