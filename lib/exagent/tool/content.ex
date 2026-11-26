defmodule ExAgent.Tool.Content do
  @moduledoc stability: :candidate
  @moduledoc """
  Model-visible image output from a tool declared with `result_mode: :multimodal`.

  **Stability — Candidate.**

  Return `{:content, parts}`. Each part is a string-keyed map with either
  `"type" => "text"` and UTF-8 `"text"`, or `"type" => "image"`,
  `"media_type"` (PNG, JPEG or WebP) and padded base64 `"data"` with the
  corresponding image signature.
  At least one image is required. The content struct must fit within 1 MiB
  measured as an Erlang external term before base64 decoding. The run's
  reservation for the entire return also applies. Guardrails and result hooks
  receive this struct as the successful tool return's content.
  """
  @enforce_keys [:parts]
  @derive {Inspect, only: []}
  defstruct [:parts]
  @type t :: %__MODULE__{parts: [ExAgent.Message.Part.User.content_part()]}
  @max_bytes 1_048_576

  @doc false
  def validate(%__MODULE__{parts: parts} = content) do
    if is_list(parts) and :erlang.external_size(content) <= @max_bytes and
         not List.improper?(parts) and Enum.all?(parts, &valid_part?/1) and
         Enum.any?(parts, &(&1["type"] == "image")) and map_size(content) == 2 do
      {:ok, content}
    else
      ExAgent.Tool.JSON.error("", "content", "Invalid or oversized multimodal tool result")
    end
  end

  defp valid_part?(%{"type" => "text", "text" => text} = p),
    do: map_size(p) == 2 and is_binary(text) and String.valid?(text)

  defp valid_part?(%{"type" => "image", "media_type" => mime, "data" => data} = p),
    do:
      map_size(p) == 3 and mime in ~w(image/png image/jpeg image/webp) and
        is_binary(data) and matches_media_type?(mime, Base.decode64(data))

  defp valid_part?(_), do: false

  defp matches_media_type?("image/png", {:ok, <<137, "PNG", 13, 10, 26, 10, _::binary>>}),
    do: true

  defp matches_media_type?("image/jpeg", {:ok, <<255, 216, 255, _::binary>>}), do: true

  defp matches_media_type?("image/webp", {:ok, <<"RIFF", _size::32, "WEBP", _::binary>>}),
    do: true

  defp matches_media_type?(_, _), do: false

  @doc false
  def preview(%__MODULE__{parts: parts}) do
    count = Enum.count(parts, &(&1["type"] == "image"))

    if count == 1,
      do: "[1 image omitted from tool result]",
      else: "[#{count} images omitted from tool result]"
  end

  def preview(value), do: value
end
