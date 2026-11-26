defmodule ExAgent.Fixture.StreamEvents do
  @moduledoc false

  alias ExAgent.{Model, Retention}
  alias ExAgent.Message.{Response, Usage}
  alias ExAgent.Run.StreamGuard
  alias ExAgent.Tool.JSON
  require Model

  @max_events 4096
  @max_bytes 1_048_576
  @text_types [:text_delta, :commentary_delta, :thinking_delta]
  @usage_keys ~w(input_tokens output_tokens accounting details)
  @usage_optional ~w(payload_omitted units)

  def new, do: %{count: 0, bytes: 2, rows: []}
  def finish(state), do: Enum.reverse(state.rows)

  def validate_terminal(%Response{finish_reason: finish} = response)
      when Model.complete_finish?(finish),
      do: Response.validate_tool_call_ids(response)

  def validate_terminal(_), do: {:error, :invalid_fixture}

  def capture(state, event, policy, guard \\ nil) do
    with :ok <- check_count(state.count + 1),
         {:ok, row, event} <- normalize(event) do
      redacted = redact(policy, row, event)

      with :ok <- review(guard, event, redacted) do
        retain(%{state | count: state.count + 1}, redacted)
      end
    end
  end

  defp review(guard, event, {:ok, _row, replacement}),
    do: StreamGuard.rewritten_event(guard, event, replacement)

  defp review(_, _, _), do: :ok

  defp redact(:verbatim, row, event), do: {:ok, row, event}
  defp redact(:drop, _, _), do: :drop

  defp redact(callback, _, {type, _} = event) do
    case callback.(event) do
      {^type, _} = replacement -> normalize(replacement)
      :drop -> :drop
      _ -> {:error, :invalid_fixture_stream_event}
    end
  rescue
    _ -> {:error, :invalid_fixture_stream_event}
  catch
    _, _ -> {:error, :invalid_fixture_stream_event}
  end

  defp retain(state, :drop), do: {:ok, [], state}
  defp retain(_, {:error, _} = error), do: error

  defp retain(state, {:ok, row, event}) do
    with {:ok, bytes} <- add_bytes(row, state.bytes) do
      {row, event} = Retention.detach_slices({row, event})
      {:ok, [event], %{state | bytes: bytes, rows: [row | state.rows]}}
    end
  end

  def validate(rows) when is_list(rows) do
    with :ok <- check_count(length(rows)) do
      Enum.reduce_while(rows, 2, fn row, bytes ->
        with {:ok, _} <- decode(row),
             {:ok, bytes} <- add_bytes(row, bytes) do
          {:cont, bytes}
        else
          error -> {:halt, error}
        end
      end)
      |> case do
        {:error, _} = error -> error
        _ -> :ok
      end
    end
  end

  def validate(_), do: {:error, :invalid_fixture}

  def replay(rows) do
    Stream.map(rows, fn row ->
      {:ok, event} = decode(row)
      event
    end)
  end

  defp check_count(count) when count <= @max_events, do: :ok
  defp check_count(_), do: {:error, {:fixture_limit, :stream_events}}

  defp add_bytes(row, bytes) do
    size = IO.iodata_length(Jason.encode_to_iodata!(row))
    total = bytes + size + if(bytes == 2, do: 0, else: 1)
    if total <= @max_bytes, do: {:ok, total}, else: {:error, {:fixture_limit, :stream_bytes}}
  end

  defp normalize(event) do
    with {:ok, row} <- encode(event),
         # Bound the input to the JSON encoder as well as its escaped output.
         true <- Retention.bytes(row) <= @max_bytes || {:error, {:fixture_limit, :stream_bytes}},
         {:ok, event} <- decode(row) do
      {:ok, row, event}
    else
      {:error, :invalid_fixture} -> {:error, :invalid_fixture_stream_event}
      error -> error
    end
  end

  defp encode({type, text}) when type in @text_types,
    do: {:ok, [Atom.to_string(type), text]}

  defp encode({:tool_call_delta, %{index: index, fragment: fragment} = delta}) do
    case delta[:arguments_codec] do
      nil ->
        {:ok, ["tool_call_delta", index, delta[:name], fragment, nil]}

      :arguments_envelope ->
        {:ok, ["tool_call_delta", index, delta[:name], fragment, "arguments_envelope"]}

      _ ->
        {:error, :invalid_fixture_stream_event}
    end
  end

  defp encode({:usage, %Usage{} = usage}) do
    with true <- Retention.bytes(usage) <= @max_bytes || {:error, {:fixture_limit, :stream_bytes}},
         {:ok, usage} <- JSON.normalize(Usage.to_map(usage)) do
      {:ok, ["usage", usage]}
    else
      {:error, {:fixture_limit, _}} = error -> error
      _ -> {:error, :invalid_fixture_stream_event}
    end
  rescue
    _ -> {:error, :invalid_fixture_stream_event}
  end

  defp encode(_), do: {:error, :invalid_fixture_stream_event}

  defp decode(["text_delta", text]), do: text_event(:text_delta, text)
  defp decode(["commentary_delta", text]), do: text_event(:commentary_delta, text)
  defp decode(["thinking_delta", text]), do: text_event(:thinking_delta, text)

  defp decode(["tool_call_delta", index, name, fragment, codec])
       when is_integer(index) and index >= 0 and codec in [nil, "arguments_envelope"] do
    if (is_nil(name) or utf8?(name)) and utf8?(fragment) do
      delta = %{index: index, name: name, fragment: fragment}
      delta = if codec, do: Map.put(delta, :arguments_codec, :arguments_envelope), else: delta
      {:ok, {:tool_call_delta, delta}}
    else
      {:error, :invalid_fixture}
    end
  end

  defp decode(["usage", %{"accounting" => accounting} = map]) when is_map(accounting) do
    if Enum.all?(@usage_keys, &Map.has_key?(map, &1)) and
         Enum.all?(Map.keys(map), &(&1 in (@usage_keys ++ @usage_optional))) do
      {:ok, {:usage, Usage.from_map!(map)}}
    else
      {:error, :invalid_fixture}
    end
  rescue
    _ -> {:error, :invalid_fixture}
  end

  defp decode(_), do: {:error, :invalid_fixture}

  defp text_event(kind, text) do
    if utf8?(text), do: {:ok, {kind, text}}, else: {:error, :invalid_fixture}
  end

  defp utf8?(value), do: is_binary(value) and String.valid?(value)
end
