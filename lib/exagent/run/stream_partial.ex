defmodule ExAgent.Run.StreamPartial do
  @moduledoc false

  alias ExAgent.Message.{Part, Response}

  def new, do: %{parts: %{}, usage: nil}

  def append(partial, {:usage, usage}, _mode), do: %{partial | usage: usage}

  def append(%{parts: parts} = partial, {type, chunk}, :iodata) do
    %{partial | parts: Map.put(parts, type, [chunk | Map.get(parts, type, [])])}
  end

  # Callers that receive a full snapshot at every delta need binaries. Extend
  # just the changed part and let the VM share or copy its prefix as needed.
  def append(partial, {type, chunk}, :binary) do
    content =
      case Map.fetch(partial.parts, type) do
        {:ok, prefix} -> <<prefix::binary, chunk::binary>>
        :error -> chunk
      end

    %{partial | parts: Map.put(partial.parts, type, content)}
  end

  def response(%{parts: parts, usage: nil}, previous) when map_size(parts) == 0, do: previous

  def response(%{parts: parts, usage: usage}, _previous) do
    response_parts =
      for type <- [:commentary_delta, :text_delta, :thinking_delta],
          Map.has_key?(parts, type) or
            (type == :text_delta and not Map.has_key?(parts, :commentary_delta)) do
        content = content(Map.get(parts, type, ""))

        case type do
          :commentary_delta -> %Part.Text{content: content, phase: :commentary}
          :text_delta -> %Part.Text{content: content}
          :thinking_delta -> %Part.Thinking{content: content}
        end
      end

    %Response{parts: response_parts, usage: usage}
  end

  defp content(binary) when is_binary(binary), do: binary
  defp content(reversed), do: reversed |> :lists.reverse() |> IO.iodata_to_binary()
end
