defmodule ExAgent.Media.WAV do
  @moduledoc false

  @open_length 0xFFFFFFFF

  def finalize(<<"RIFF", riff_size::little-32, "WAVE", chunks::binary>> = audio)
      when riff_size == @open_length or riff_size == byte_size(audio) - 8 do
    case data_chunk(chunks, 12, false) do
      {:open, length_offset, samples} ->
        headers = binary_part(audio, 8, length_offset - 8)
        size = byte_size(samples)
        padding = if rem(size, 2) == 1, do: <<0>>, else: <<>>
        riff_size = byte_size(audio) - 8 + byte_size(padding)

        <<"RIFF", riff_size::little-32, headers::binary, size::little-32, samples::binary,
          padding::binary>>

      :closed when riff_size == @open_length ->
        <<"RIFF", byte_size(audio) - 8::little-32, "WAVE", chunks::binary>>

      _ ->
        audio
    end
  end

  def finalize(audio), do: audio

  # RIFF chunk sizes exclude their alignment byte. An open data chunk spans
  # the bytes through EOF, as in the WAV returned by buffered speech providers.
  defp data_chunk(<<"data", @open_length::little-32, rest::binary>>, offset, true),
    do: {:open, offset + 4, rest}

  defp data_chunk(<<"data", size::little-32, rest::binary>>, _offset, true)
       when size + rem(size, 2) <= byte_size(rest),
       do: :closed

  defp data_chunk(<<name::binary-size(4), size::little-32, rest::binary>>, offset, fmt?)
       when name != "data" and size + rem(size, 2) <= byte_size(rest) do
    padded = size + rem(size, 2)
    <<_::binary-size(^padded), next::binary>> = rest
    data_chunk(next, offset + 8 + padded, fmt? or (name == "fmt " and size >= 16))
  end

  defp data_chunk(_, _, _), do: :unknown
end
