defmodule ExAgent.Message.Transcript do
  @moduledoc false
  # Bounded, provider-neutral text rendering of a conversation, for a second
  # model (a reviewer or an advisor) that must not receive another provider's
  # replay data such as signed reasoning.

  alias ExAgent.Message.{Part, Request, Response}
  alias ExAgent.Retention
  alias ExAgent.Tool.OutputLimit

  @entry_bytes 4_096
  @gap_reserve 128

  @doc false
  @spec render([ExAgent.Message.t()], pos_integer()) :: String.t()
  def render(messages, max_bytes) when is_list(messages) and max_bytes >= 256 do
    {entries, _} = Enum.flat_map_reduce(messages, {0, %{}}, &entries/2)
    render_suffix(Enum.reverse(Enum.with_index(entries)), max_bytes, max_bytes + 2, [])
  end

  defp render_suffix([], _max_bytes, _remaining, rendered),
    do: Enum.map_join(rendered, "\n\n", &elem(&1, 0))

  defp render_suffix([{entry, index} | rest], max_bytes, remaining, rendered) do
    line = render_entry(entry)
    remaining = remaining - byte_size(line) - 2
    rendered = [{line, index} | rendered]

    if remaining >= 0 do
      render_suffix(rest, max_bytes, remaining, rendered)
    else
      render_shortened(Enum.reverse(rendered, rest), max_bytes)
    end
  end

  defp render_shortened(entries, max_bytes) do
    # Keep the latest user message (the current task) and as many of the most
    # recent other entries as fit; gaps are marked.
    {newer, rest} = Enum.split_while(entries, fn {entry, _} -> not user_entry?(entry) end)

    {pinned, others} =
      case rest do
        [task | older] -> {fit_task(task, newer, max_bytes), newer ++ older}
        [] -> {nil, newer}
      end

    pinned_size = if pinned, do: byte_size(elem(pinned, 0)) + 2, else: 0
    kept = take_tail(others, max_bytes - pinned_size - @gap_reserve, [])

    (List.wrap(pinned) ++ kept)
    |> Enum.sort_by(&elem(&1, 1))
    |> with_gaps(length(entries))
    |> Enum.join("\n\n")
    |> bound(max_bytes)
  end

  defp user_entry?({:user, _content}), do: true
  defp user_entry?(line) when is_binary(line), do: String.starts_with?(line, "User:")
  defp user_entry?(_), do: false

  defp fit_task(task, [], _max_bytes), do: task

  defp fit_task({{:user, _} = task, index}, _newer, max_bytes) do
    # The rendered entries after this task already exceed the full budget.
    {bound(render_entry(task), max(256, div(max_bytes, 2))), index}
  end

  defp fit_task({text, index}, newer, max_bytes) do
    # Preserve at least half for the task. Short recent entries need only their
    # actual size, so a brief receipt leaves more of the task intact.
    newer_bytes = Enum.reduce(newer, 0, fn {entry, _}, n -> n + byte_size(entry) + 2 end)
    budget = max(div(max_bytes, 2), max_bytes - @gap_reserve - 2 - newer_bytes)
    {bound(text, max(256, budget)), index}
  end

  defp take_tail(_, budget, kept) when budget < 2, do: kept
  defp take_tail([], _budget, kept), do: kept

  defp take_tail([{entry, index} | rest], budget, kept) do
    line = render_entry(entry)
    size = byte_size(line)
    room = budget - 2

    cond do
      size <= room -> take_tail(rest, room - size, [{line, index} | kept])
      room >= 256 -> [{bound(line, room), index} | kept]
      true -> kept
    end
  end

  defp with_gaps(items, total) do
    {lines, last} =
      Enum.flat_map_reduce(items, -1, fn {entry, index}, previous ->
        {gap(index - previous - 1) ++ [entry], index}
      end)

    lines ++ gap(total - last - 1)
  end

  defp gap(0), do: []
  defp gap(n), do: ["[#{n} entries omitted]"]

  defp entries(%Request{parts: parts}, {count, pending}) when is_list(parts) do
    {lines, pending} =
      Enum.flat_map_reduce(parts, pending, fn
        %Part.JobNotice{} = notice, _ ->
          {[{:job_notice, notice}], %{}}

        %Part.User{content: content}, _ ->
          {[{:user, content}], %{}}

        %Part.ToolReturn{tool_name: name, tool_call_id: id} = part, pending ->
          {number, pending} = Map.pop(pending, {name, id})
          {[{:return, part, number}], pending}

        %Part.Retry{content: content, tool_name: name, tool_call_id: id}, pending ->
          {number, pending} = Map.pop(pending, {name, id})
          {[{:retry, name, number, content}], pending}

        _, pending ->
          {[], pending}
      end)

    {lines, {count, pending}}
  end

  defp entries(%Response{parts: parts, payload_omitted: marker}, {count, _pending})
       when is_list(parts) do
    {lines, state} = response_entries(parts, count)

    if Retention.content_omitted?(marker),
      do: {["[Model response parts omitted by the runtime]" | lines], state},
      else: {lines, state}
  end

  defp entries(_message, state), do: {[], state}

  defp response_entries(parts, count) do
    # Provider IDs can repeat across responses. Number calls before truncating
    # and match only results from the current batch, including split requests.
    Enum.flat_map_reduce(parts, {count, %{}}, fn
      %Part.Text{phase: :commentary, content: content}, state
      when is_binary(content) and content != "" ->
        {[{:commentary, content}], state}

      %Part.Text{content: content}, state when is_binary(content) and content != "" ->
        {[{:assistant, content}], state}

      %Part.ToolCall{tool_name: name, tool_call_id: id} = call, {count, pending} ->
        if is_binary(id) and id != "" do
          number = count + 1
          {[{:call, call, number}], {number, Map.put(pending, {name, id}, number)}}
        else
          {[{:call, call, nil}], {count, pending}}
        end

      _, state ->
        {[], state}
    end)
  end

  defp render_entry(line) when is_binary(line), do: line
  defp render_entry({:user, content}), do: "User: " <> bound(user_text(content), @entry_bytes)
  defp render_entry({:job_notice, notice}), do: bound(Part.JobNotice.text(notice), @entry_bytes)
  defp render_entry({:assistant, content}), do: "Assistant: " <> bound(content, @entry_bytes)

  defp render_entry({:commentary, content}),
    do: "Assistant commentary: " <> bound(content, @entry_bytes)

  defp render_entry({:return, part, number}), do: tool_return(part, number)

  defp render_entry({:retry, name, number, content}) do
    label =
      if number,
        do: "Runtime retry for #{call_label(name, number)}: ",
        else: "Runtime retry: "

    label <> bound(text(content), 1_024)
  end

  defp render_entry({:call, call, number}) do
    args =
      case Part.ToolCall.args_as_map(call) do
        {:ok, map} -> text(map)
        _ -> text(call.args || "")
      end

    "Assistant called #{call_label(call.tool_name, number)} with #{bound(args, 1_024)}"
  end

  defp call_label(name, nil), do: name
  defp call_label(name, number), do: "#{name} ##{number}"

  defp tool_return(%Part.ToolReturn{tool_name: name, status: status} = part, number) do
    label = if status in [nil, :succeeded], do: "", else: " (#{status})"
    prefix = "Tool #{call_label(name, number)} returned#{label}"

    if Retention.content_omitted?(part.payload_omitted) do
      prefix <> " [result omitted by the runtime]"
    else
      prefix <> ": " <> bound(text(part.content), @entry_bytes)
    end
  end

  @doc false
  # A user prompt as text: images and files become short placeholders.
  def user_text(content) when is_binary(content), do: content

  def user_text(parts) when is_list(parts) do
    Enum.map_join(parts, " ", fn part ->
      case part[:type] || part["type"] do
        type when type in [:text, "text"] -> part[:text] || part["text"] || ""
        type when type in [:file, "file"] -> "[file #{part[:filename] || part["filename"] || ""}]"
        type when type in [:file_reference, "file_reference"] -> "[file attachment]"
        _ -> "[image]"
      end
    end)
  end

  def user_text(other), do: text(other)

  @doc false
  def text(value) when is_binary(value), do: value
  def text(%ExAgent.Tool.Content{} = content), do: ExAgent.Tool.Content.preview(content)

  def text(value) do
    Jason.encode!(value)
  rescue
    _ -> inspect(value, limit: 50, printable_limit: 4_096)
  end

  defp bound(text, max) when byte_size(text) <= max, do: text
  defp bound(text, max), do: OutputLimit.shorten(text, OutputLimit.new(max_bytes: max), nil, "")
end
