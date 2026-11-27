defmodule ExAgent.Chat.Reasoning do
  @moduledoc false

  @input_bytes 65_536
  @output_bytes 4096

  def summary(items, redact) do
    fragments =
      for %{"kind" => "responses_reasoning", "summary" => parts} <- items,
          is_list(parts),
          %{"type" => "summary_text", "text" => text} <- parts,
          is_binary(text) and text != "",
          do: text

    summary = Enum.intersperse(fragments, "\n\n")

    with size when size in 1..@input_bytes <- IO.iodata_length(summary),
         text = IO.iodata_to_binary(summary),
         true <- String.valid?(text),
         {:ok, safe} when is_binary(safe) and byte_size(safe) in 1..@output_bytes <-
           redact.(:reasoning_summary, text),
         true <- String.valid?(safe),
         {:ok, json} when byte_size(json) <= @output_bytes <- Jason.encode(safe) do
      safe
    else
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end
end
