defmodule ExAgent.Server.HistoryPage do
  @moduledoc false
  alias ExAgent.{Message, Options, Retention}
  alias ExAgent.Event.Buffer
  alias ExAgent.Message.Part
  alias ExAgent.Server.{AcceptedRows, Draft}

  # The tuple shares message terms with the canonical list. Rebuild on writer
  # transitions so a reader only visits its own window.
  defstruct messages: {}, revision: nil, accepted: :gb_trees.empty()

  def options!(opts) do
    label = "Server.history_page"

    opts =
      Options.validate!(opts, label,
        limit: 40,
        max_bytes: 65_536,
        before: nil,
        since: nil,
        projection: :messages,
        include_draft: false,
        timeout: 5_000
      )

    Options.check!(is_integer(opts[:limit]) and opts[:limit] in 1..1024, label, :limit, "1..1024")

    Options.check!(
      is_integer(opts[:max_bytes]) and opts[:max_bytes] in 64..67_108_864,
      label,
      :max_bytes,
      "64..67108864"
    )

    Options.check!(
      opts[:projection] in [:messages, :visible_text, :chat],
      label,
      :projection,
      ":messages, :visible_text or :chat"
    )

    Options.check!(is_boolean(opts[:include_draft]), label, :include_draft, "a boolean")

    for key <- [:before, :since] do
      cursor = opts[key]

      Options.check!(
        is_nil(cursor) or
          match?({rev, pos} when is_reference(rev) and is_integer(pos) and pos >= 0, cursor),
        label,
        key,
        "a history page cursor"
      )
    end

    Options.check!(
      is_nil(opts[:before]) or is_nil(opts[:since]),
      label,
      :since,
      "only one cursor per page"
    )

    {ExAgent.CallTimeout.validate!(opts[:timeout]), Map.new(opts)}
  end

  def new(messages, rows \\ []),
    do: %__MODULE__{
      messages: List.to_tuple(messages),
      revision: make_ref(),
      accepted: index_rows(rows)
    }

  defp index_rows(rows) do
    rows
    |> Enum.map(fn [pos, text] -> {pos, Retention.detach_slices(text)} end)
    |> :gb_trees.from_orddict()
  end

  def accepted_rows(state) do
    for {pos, text} <- :gb_trees.to_list(state.history_index.accepted), do: [pos, text]
  end

  def restored_guarded?(%{output_guarded: guarded}) when is_boolean(guarded), do: guarded
  def restored_guarded?(%{history: history}), do: history != []

  def update(state, messages) do
    cond do
      messages === state.history ->
        state

      List.starts_with?(messages, state.history) ->
        appended = Enum.drop(messages, tuple_size(state.history_index.messages))
        messages = state.history ++ Retention.detach_slices(appended)

        %{
          state
          | history: messages,
            history_index: %{state.history_index | messages: List.to_tuple(messages)}
        }

      true ->
        messages = Retention.detach_slices(messages)
        %{state | history: messages, history_index: new(messages)}
    end
  end

  # Project the accepted output before building a snapshot. Keep using the
  # confirmed rows in the page until the Store acknowledges this candidate.
  def candidate(
        %{output_guarded?: true} = state,
        {:ok, %{status: :succeeded, output: output, new_messages: [_ | _]} = result}
      ) do
    AcceptedRows.add(
      accepted_rows(state),
      tuple_size(state.history_index.messages) - 1,
      output,
      result,
      state.max_history_bytes
    )
  end

  def candidate(state, _), do: accepted_rows(state)

  def publish(state, rows, previous_count) do
    index = state.history_index
    previous = accepted_rows(state)

    if previous == rows do
      state
    else
      before = fn [pos, _] -> pos < previous_count end

      revision =
        if Enum.take_while(previous, before) == Enum.take_while(rows, before),
          do: index.revision,
          else: make_ref()

      %{state | history_index: %{index | accepted: index_rows(rows), revision: revision}}
    end
  end

  def read(state, opts) do
    index = state.history_index
    count = tuple_size(index.messages)

    case opts.before || opts.since do
      {rev, pos} when rev != index.revision or pos > count ->
        {:error, :cursor_expired}

      _ ->
        stop = if opts.before, do: elem(opts.before, 1), else: count
        floor = if opts.since, do: elem(opts.since, 1), else: 0
        # ETF version, LIST_EXT header and NIL_EXT tail total seven bytes.
        {items, start} =
          collect(
            state,
            stop,
            min(opts.limit, stop - floor),
            opts.max_bytes - 7,
            opts.projection,
            []
          )

        page = %{
          items: items,
          start: start,
          total: count,
          revision: index.revision,
          before: if(start > 0, do: {index.revision, start}),
          head: {index.revision, count},
          status: state.status,
          output_guarded?: state.output_guarded?,
          event_cursor: Buffer.head(state),
          emitter_id: state.emitter_id
        }

        page =
          if opts.projection == :chat do
            Map.merge(page, %{failure: state.last_failure, activities: state.activities})
          else
            page
          end

        page =
          if opts.projection == :chat or opts.include_draft do
            active_run_id = if state.status == :running, do: state.current[:run_id]
            Map.put(page, :active_run_id, active_run_id)
          else
            page
          end

        {:ok, if(opts.include_draft, do: include_draft(page, state), else: page)}
    end
  end

  defp include_draft(page, state) do
    {draft, commentary, stream_checked?} =
      case state do
        %{
          output_guarded?: guarded?,
          status: :running,
          event_buffer: buffer,
          current: %{draft: draft, commentary: commentary, stream_checked?: stream_checked?}
        }
        when not is_nil(buffer) and (not guarded? or stream_checked?) ->
          {Draft.read(draft), Draft.read(commentary), stream_checked?}

        _ ->
          {nil, nil, false}
      end

    Map.merge(page, %{
      checkpoint_pending?:
        not is_nil(state.checkpoint_error) or not is_nil(state.continuation_checkpoint),
      draft: draft,
      commentary: commentary,
      stream_checked?: stream_checked?,
      draft_limit: Draft.max_bytes()
    })
  end

  defp collect(_, pos, limit, _, _, acc) when pos == 0 or limit == 0, do: {acc, pos}

  defp collect(state, pos, limit, remaining, projection, acc) do
    item = project(state, pos - 1, projection)
    bytes = :erlang.external_size(item) - 1

    cond do
      bytes <= remaining ->
        collect(state, pos - 1, limit - 1, remaining - bytes, projection, [item | acc])

      acc == [] ->
        {[:omitted], pos - 1}

      true ->
        {acc, pos}
    end
  end

  defp project(state, pos, :messages), do: elem(state.history_index.messages, pos)

  defp project(state, pos, projection) do
    message = elem(state.history_index.messages, pos)

    case :gb_trees.lookup(pos, state.history_index.accepted) do
      {:value, final} -> final
      :none -> visible(message, state.output_guarded?, projection)
    end
  end

  defp visible(%Message.Request{parts: parts}, _, :chat) do
    case Enum.find(parts, &is_struct(&1, Part.JobNotice)) do
      nil -> visible_request(parts)
      notice -> {:job_notice, notice}
    end
  end

  defp visible(%Message.Request{parts: parts}, _, _), do: visible_request(parts)

  defp visible(%Message.Response{parts: parts}, false, _) do
    join(
      for %Part.Text{content: text} = part <- parts,
          is_binary(text) and Part.Text.answer?(part),
          do: text
    )
  end

  defp visible(_, _, _), do: nil

  defp visible_request(parts) do
    parts
    |> Enum.flat_map(fn
      %Part.User{content: text} when is_binary(text) ->
        [text]

      %Part.User{content: items} when is_list(items) ->
        for %{"type" => "text", "text" => text} <- items, is_binary(text), do: text

      _ ->
        []
    end)
    |> join()
  end

  defp join([]), do: nil
  defp join(texts), do: Enum.join(texts, " ")
end
