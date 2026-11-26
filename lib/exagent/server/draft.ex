defmodule ExAgent.Server.Draft do
  @moduledoc false

  @max_bytes 1_048_576
  @block_bytes 4096
  defstruct blocks: [], tail: "", bytes: 0

  def max_bytes, do: @max_bytes

  def visible?(_guarded?, %{stream_checked?: true}), do: true
  def visible?(false, %{output_guarded?: false}), do: true
  def visible?(_, _), do: false

  def append(:omitted, _text), do: :omitted
  def append(draft, <<>>), do: draft

  def append(%__MODULE__{bytes: bytes}, text) when bytes + byte_size(text) > @max_bytes,
    do: :omitted

  def append(%__MODULE__{} = draft, text) do
    # Seal blocks to bound both text and list overhead, regardless of chunk size.
    tail =
      case draft.tail do
        "" -> ExAgent.Retention.detach_binary(text)
        prefix -> prefix <> text
      end

    draft = %{draft | bytes: draft.bytes + byte_size(text)}

    if byte_size(tail) >= @block_bytes do
      %{draft | blocks: [tail | draft.blocks], tail: ""}
    else
      %{draft | tail: tail}
    end
  end

  def read(:omitted), do: :omitted

  def read(%__MODULE__{blocks: blocks, tail: tail}),
    do: IO.iodata_to_binary(Enum.reverse(blocks, [tail]))
end
