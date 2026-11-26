defmodule ExAgent.Server.AcceptedRows do
  @moduledoc false
  alias ExAgent.{Message, Retention}
  alias ExAgent.Message.{Part, Request, Response}
  alias ExAgent.OutputSchema.Projection

  @max_bytes 67_108_864

  def guarded_definition?(agent),
    do: agent.output != :text or agent.output_validators != [] or agent.handoffs != []

  def valid?(nil, _messages), do: true

  def valid?(rows, messages), do: valid?(rows, messages, 0, @max_bytes)

  defp valid?([], _messages, _next, _left), do: true

  defp valid?([[pos, text] | rest], messages, next, left)
       when is_integer(pos) and pos >= next and
              is_binary(text) and byte_size(text) <= left do
    case Enum.drop(messages, pos - next) do
      [message | tail] ->
        final_slot?(message) and String.valid?(text) and
          valid?(rest, tail, pos + 1, left - byte_size(text))

      [] ->
        false
    end
  end

  defp valid?(_, _, _, _), do: false

  defp final_slot?(%Response{payload_omitted: nil}), do: true

  defp final_slot?(%Request{parts: [%Part.ToolReturn{} | _] = parts}),
    do: Enum.all?(parts, &match?(%Part.ToolReturn{}, &1))

  defp final_slot?(_), do: false

  def add(rows, pos, output, result, limit) do
    text = display_text(output, result, limit)

    rows =
      if pos >= 0 and is_binary(text) and byte_size(text) <= limit and String.valid?(text) do
        earlier = Enum.take_while(rows, fn [index, _] -> index < pos end)
        earlier ++ [[pos, Retention.detach_slices(text)]]
      else
        rows
      end

    trim(rows, limit)
  end

  def trim(rows, limit) do
    bytes = Enum.reduce(rows, 0, fn [_, text], size -> size + byte_size(text) end)
    trim_oldest(rows, bytes - limit)
  end

  defp trim_oldest(rows, excess) when excess <= 0, do: rows
  defp trim_oldest([[_, text] | rest], excess), do: trim_oldest(rest, excess - byte_size(text))

  defp display_text(output, _result, _limit) when is_binary(output), do: output

  defp display_text(output, result, limit) do
    case Projection.project(output, result, limit) do
      {:ok, _, json} -> json
      :error -> nil
    end
  end

  # An offset is evidence only on the same conversation prefix. A live
  # message may still contain application terms normalized by the wire codec.
  def matching([], _saved, _messages), do: []

  def matching(rows, saved, messages) do
    [last, _] = List.last(rows)
    {:ok, previous} = Message.from_json(saved)
    prefix = Enum.take(previous, last + 1)

    if List.starts_with?(messages, prefix) or
         portable_equal?(Enum.take(messages, last + 1), prefix),
       do: rows,
       else: []
  end

  defp portable_equal?(messages, prefix) do
    Message.from_json(Message.to_json(messages)) === {:ok, prefix}
  rescue
    _ in [ArgumentError, Jason.EncodeError, Protocol.UndefinedError] -> false
  end
end
