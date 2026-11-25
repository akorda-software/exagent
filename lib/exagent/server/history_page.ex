defmodule ExAgent.Server.HistoryPage do
  @moduledoc false
  alias ExAgent.{Message, Options, Retention}
  alias ExAgent.Event.Buffer
  alias ExAgent.Message.Part
  alias ExAgent.Server.Draft

  # The tuple shares message terms with the canonical list. Rebuild on writer
  # transitions so a reader only visits its own window.
  defstruct messages: {}, revision: nil, accepted: :gb_trees.empty(), accepted_bytes: 0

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

  def new(messages),
    do: %__MODULE__{
      messages: List.to_tuple(messages),
      revision: make_ref(),
      accepted: :gb_trees.empty()
    }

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

  # Keep final output separately: a validator can transform the model's text
  # and intermediate responses were never approved. This cache is owner-local.
  def accept(
        %{output_guarded?: true} = state,
        {:ok, %{status: :succeeded, output: output} = result}
      ) do
    index = state.history_index
    pos = tuple_size(index.messages) - 1

    text =
      if is_binary(output),
        do: output,
        else: structured_text(output, result, state.max_history_bytes)

    if pos >= 0 and is_binary(text) and byte_size(text) <= state.max_history_bytes and
         String.valid?(text) do
      old_bytes =
        case :gb_trees.lookup(pos, index.accepted) do
          {:value, old} -> byte_size(old)
          :none -> 0
        end

      accepted = :gb_trees.enter(pos, :binary.copy(text), index.accepted)
      bytes = index.accepted_bytes - old_bytes + byte_size(text)

      %{
        state
        | history_index:
            trim(%{index | accepted: accepted, accepted_bytes: bytes}, state.max_history_bytes)
      }
    else
      state
    end
  end

  def accept(state, _), do: state

  def confirm(state, outcome) do
    old_index = state.history_index

    case accept(state, outcome) do
      %{history_index: ^old_index} = state -> state
      %{history_index: index} = state -> %{state | history_index: %{index | revision: make_ref()}}
    end
  end

  defp structured_text(output, result, limit) do
    case ExAgent.OutputSchema.Projection.project(output, result, limit) do
      {:ok, _, json} -> json
      :error -> nil
    end
  end

  defp trim(%{accepted_bytes: bytes} = index, limit) when bytes <= limit, do: index

  defp trim(index, limit) do
    {_, text, tree} = :gb_trees.take_smallest(index.accepted)
    trim(%{index | accepted: tree, accepted_bytes: index.accepted_bytes - byte_size(text)}, limit)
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

        {:ok, if(opts.include_draft, do: include_draft(page, state), else: page)}
    end
  end

  defp include_draft(page, state) do
    draft =
      case state do
        %{
          output_guarded?: false,
          status: :running,
          event_buffer: buffer,
          current: %{draft: draft}
        }
        when not is_nil(buffer) ->
          Draft.read(draft)

        _ ->
          nil
      end

    Map.merge(page, %{draft: draft, draft_limit: Draft.max_bytes()})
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
    join(for %Part.Text{content: text} <- parts, is_binary(text), do: text)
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
