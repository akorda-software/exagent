defmodule ExAgent.Test.WAV do
  @moduledoc false

  # Unsigned 8-bit mono PCM at 8 kHz, with a pad byte after odd-sized data.
  def mono(samples) do
    size = byte_size(samples)
    padding = rem(size, 2)

    <<"RIFF", 36 + size + padding::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
      1::little-16, 8_000::little-32, 8_000::little-32, 1::little-16, 8::little-16, "data",
      size::little-32, samples::binary, 0::size(8 * padding)>>
  end
end
