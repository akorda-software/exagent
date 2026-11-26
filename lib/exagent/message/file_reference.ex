defmodule ExAgent.Message.FileReference do
  @moduledoc false

  alias ExAgent.Message.{Part, Request}

  # The declared size stays exact in JSON consumers that use IEEE 754 numbers.
  @max_size_bytes 9_007_199_254_740_991

  def new(provider, file_id, media_type, size_bytes) do
    provider = provider_name(provider)

    cond do
      not provider?(provider) ->
        {:error, :provider}

      not file_id?(file_id) ->
        {:error, :file_id}

      not media_type?(media_type) ->
        {:error, :media_type}

      not (is_integer(size_bytes) and size_bytes in 1..@max_size_bytes) ->
        {:error, :size_bytes}

      true ->
        {:ok,
         %{
           "type" => "file_reference",
           "version" => 1,
           "provider" => provider,
           "file_id" => file_id,
           "media_type" => String.downcase(media_type, :ascii),
           "size_bytes" => size_bytes
         }}
    end
  end

  def normalize(part) when is_non_struct_map(part) and map_size(part) == 6 do
    with true <- Enum.all?(Map.keys(part), &(is_atom(&1) or is_binary(&1))),
         %{
           "type" => type,
           "version" => 1,
           "provider" => provider,
           "file_id" => file_id,
           "media_type" => media_type,
           "size_bytes" => size_bytes
         } <- Map.new(part, fn {key, value} -> {to_string(key), value} end),
         true <- type in [:file_reference, "file_reference"],
         {:ok, reference} <- new(provider, file_id, media_type, size_bytes) do
      {:ok, reference}
    else
      _ -> :error
    end
  end

  def normalize(_), do: :error

  def part?(part) when is_non_struct_map(part),
    do:
      part[:type] in [:file_reference, "file_reference"] or
        part["type"] in [:file_reference, "file_reference"]

  def part?(_), do: false

  def parts(content) when is_list(content) do
    if List.improper?(content), do: [], else: Enum.filter(content, &part?/1)
  end

  def parts(_), do: []

  def requirements(messages) do
    references =
      for %Request{parts: items} when is_list(items) <- messages,
          %Part.User{content: content} <- items,
          part <- parts(content),
          do: part

    Enum.reduce_while(references, {:ok, []}, fn part, {:ok, acc} ->
      case normalize(part) do
        {:ok, %{"provider" => provider, "media_type" => media_type}} ->
          {:cont, {:ok, [{provider, media_type} | acc]}}

        :error ->
          {:halt, :error}
      end
    end)
  end

  def check_requirements(requirements, provider, supported) do
    cond do
      Enum.any?(requirements, fn {owner, _} -> owner != provider end) ->
        {:error, :file_reference_provider_mismatch}

      Enum.all?(requirements, &(&1 in supported)) ->
        :ok

      true ->
        {:error, {:unsupported, :file_reference}}
    end
  end

  defp provider_name(value) when is_atom(value) and value not in [nil, true, false],
    do: Atom.to_string(value)

  defp provider_name(value), do: value

  defp provider?(value),
    do:
      is_binary(value) and byte_size(value) in 1..64 and
        Regex.match?(~r/\A[a-z][a-z0-9_-]*\z/, value)

  defp file_id?(value),
    do:
      is_binary(value) and byte_size(value) in 1..2048 and String.valid?(value) and
        not Regex.match?(~r/[\x00-\x20\x7f]/, value)

  defp media_type?(value),
    do:
      is_binary(value) and byte_size(value) in 3..127 and
        Regex.match?(~r/\A[A-Za-z0-9!#$&^_.+-]+\/[A-Za-z0-9!#$&^_.+-]+\z/, value)
end
