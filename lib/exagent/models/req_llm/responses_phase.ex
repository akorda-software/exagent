defmodule ExAgent.Models.ReqLLM.ResponsesPhase do
  @moduledoc false
  alias ExAgent.Message.Part.Text

  def phase(metadata) when is_map(metadata) do
    case Map.get(metadata, :phase, Map.get(metadata, "phase")) do
      "commentary" -> :commentary
      "final_answer" -> :final_answer
      _ -> nil
    end
  end

  def phase(_), do: nil

  # Stock normally stamps content chunks before materializing parts. If the
  # phase arrives only at completion, use the normalized message metadata it
  # exposes there. A list of phase items can replace a flat run of text only
  # when the bytes match exactly in order.
  def terminal(parts, metadata) do
    if Enum.any?(parts, &match?(%Text{phase: nil}, &1)),
      do: late_phase(parts, metadata),
      else: parts
  end

  defp late_phase(parts, %{phase_items: [_ | _] = items}) do
    {leading, rest} = Enum.split_while(parts, &(not is_struct(&1, Text)))
    {text, trailing} = Enum.split_while(rest, &is_struct(&1, Text))
    projected = Enum.map(items, &phase_item/1)

    if Enum.all?(projected, &is_struct(&1, Text)) and
         Enum.all?(trailing, &(not is_struct(&1, Text))) and
         Enum.map_join(text, & &1.content) == Enum.map_join(projected, & &1.content) do
      leading ++ projected ++ trailing
    else
      parts
    end
  end

  defp late_phase(parts, metadata) do
    case phase(metadata) do
      phase when phase in [:commentary, :final_answer] ->
        if Enum.any?(parts, &match?(%Text{phase: known} when not is_nil(known), &1)) do
          parts
        else
          Enum.map(parts, fn
            %Text{} = part -> %{part | phase: phase}
            part -> part
          end)
        end

      nil ->
        parts
    end
  end

  # This is ReqLLM's normalized phase_items metadata, also used by its encoder.
  defp phase_item(%{"content" => blocks} = item) when is_list(blocks) do
    with phase when not is_nil(phase) <- phase(item),
         true <-
           Enum.all?(
             blocks,
             &match?(%{"type" => "output_text", "text" => s} when is_binary(s), &1)
           ) do
      %Text{content: Enum.map_join(blocks, &Map.fetch!(&1, "text")), phase: phase}
    else
      _ -> nil
    end
  end

  defp phase_item(_), do: nil
end
