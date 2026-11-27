defmodule ExAgent.Chat.Activity do
  @moduledoc false

  alias ExAgent.Continuation.Record
  alias ExAgent.Event
  alias ExAgent.Message.Part.JobNotice

  @max_activities 256

  def from_event(%Event{type: :run_started, parent_run_id: parent, run_id: id})
      when is_binary(parent),
      do: child(id, parent, :running)

  def from_event(%Event{
        type: :child_run_stopped,
        parent_run_id: parent,
        run_id: id,
        payload: %{status: status}
      })
      when status in [:succeeded, :failed, :cancelled, :paused],
      do: child(id, parent, status)

  def from_event(%Event{
        type: :run_started,
        parent_run_id: nil,
        payload: %{
          prompt: %{
            "type" => "job_notice",
            "job_id" => id,
            "tool_name" => tool,
            "status" => status
          }
        }
      })
      when is_binary(status),
      do: job(id, tool, JobNotice.decode_status(status))

  def from_event(%Event{type: :job_started, payload: %{job_id: id, tool: tool}}),
    do: job(id, tool, :running)

  def from_event(_event), do: nil

  def observe(activities, nil), do: {activities, nil}

  def observe(activities, activity) do
    case Enum.split_with(activities, &(&1.kind == activity.kind and &1.id == activity.id)) do
      {[^activity], _} -> {activities, nil}
      {[_previous], others} -> {[activity | others], :delta}
      {[], _} when length(activities) < @max_activities -> {[activity | activities], :snapshot}
      {[], _} -> {activities, nil}
    end
  end

  def close_children(activities) do
    Enum.map_reduce(activities, [], fn
      %{kind: :child_run, status: :running} = child, changed ->
        child = %{child | status: :unknown}
        {child, [child | changed]}

      activity, changed ->
        {activity, changed}
    end)
  end

  def pause_path(activities, path) do
    Enum.reduce(path, activities, fn %{run_id: id, parent_run_id: parent}, current ->
      {next, _} = observe(current, child(id, parent, :paused))
      next
    end)
  end

  defp child(id, parent, status) do
    if Record.text?(id) and Record.text?(parent),
      do: %{kind: :child_run, id: id, parent_run_id: parent, status: status}
  end

  defp job(id, tool, status) do
    if Record.text?(id) and not is_nil(status) do
      %{kind: :job, id: id, tool: if(Record.text?(tool), do: tool), status: status}
    end
  end
end
