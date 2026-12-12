defmodule ExAgent.Tool.JSON do
  @moduledoc false

  def normalize(value), do: normalize(value, [])

  # Persisted records must already be plain JSON data. Jason checks UTF-8
  # while escaping, so there is no need to normalize and copy the whole tree.
  def encode_plain(value) do
    if plain_json?(value), do: Jason.encode(value), else: {:error, :invalid_json_data}
  end

  defp plain_json?(value)
       when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value),
       do: true

  defp plain_json?(map) when is_map(map) do
    :maps.fold(
      fn key, value, valid? -> valid? and is_binary(key) and plain_json?(value) end,
      true,
      map
    )
  end

  defp plain_json?([]), do: true
  defp plain_json?([head | tail]), do: plain_json?(head) and plain_array_tail?(tail)
  defp plain_json?(_), do: false

  defp plain_array_tail?([]), do: true
  defp plain_array_tail?([head | tail]), do: plain_json?(head) and plain_array_tail?(tail)
  defp plain_array_tail?(_), do: false

  def decode_unique(data) do
    with {:ok, decoded} <- Jason.decode(data, objects: :ordered_objects, floats: :decimals),
         do: unique_value(decoded)
  rescue
    error in ArgumentError ->
      if error.message == "decimal library not found, :decimals option not available" do
        error("", "jason_decimal", decimal_decoder_repair())
      else
        reraise error, __STACKTRACE__
      end
  catch
    :inexact_json_number -> error("", "number", "JSON number exceeds supported precision")
  end

  def decimal_decoder?, do: decode_unique("0.5") == {:ok, 0.5}

  def decimal_decoder_repair do
    "Jason was compiled without Decimal support. Run `mix deps.compile jason --force` " <>
      "after compiling Decimal in the affected build environment."
  end

  def unique_encoded?(data) do
    case decode_ordered(data) do
      {:ok, decoded} -> unique_objects?(decoded)
      {:error, _} -> false
    end
  end

  # Ordered objects retain duplicate keys, including equivalent JSON escapes.
  @doc false
  def decode_ordered(data), do: Jason.decode(data, objects: :ordered_objects)

  @doc false
  def unique_keys?(pairs), do: map_size(Map.new(pairs)) == length(pairs)

  @doc false
  def unique_value(decoded) do
    if unique_objects?(decoded),
      do: {:ok, plain(decoded)},
      else: error("", "uniqueKeys", "JSON objects must have unique keys")
  end

  # Built-in tools read JSON object fields by their wire names. Host callbacks
  # receive their original arguments, including when they run in a background job.
  def with_string_keys(call) when is_function(call, 1) do
    fn args -> with {:ok, args} <- normalize(args), do: call.(args) end
  end

  def with_string_keys(call) when is_function(call, 2) do
    fn ctx, args -> with {:ok, args} <- normalize(args), do: call.(ctx, args) end
  end

  def encoded_result(value) when is_binary(value) do
    if String.valid?(value, :fast_ascii), do: {:ok, value}, else: result_error()
  end

  def encoded_result(value) do
    with {:ok, encoded} <- Jason.encode(value, maps: :strict),
         true <- unique_encoded?(encoded) do
      {:ok, value}
    else
      _ -> result_error()
    end
  rescue
    _ -> result_error()
  catch
    _, _ -> result_error()
  end

  # Validate what the encoder presents as JSON, including custom encoders.
  def result_data(value) do
    with {:ok, encoded} <- Jason.encode(value, maps: :strict),
         {:ok, data} <- decode_unique(encoded) do
      {:ok, data}
    else
      {:error, [%{keyword: "jason_decimal"}]} = error -> error
      _ -> result_error()
    end
  rescue
    _ -> result_error()
  catch
    _, _ -> result_error()
  end

  defp unique_objects?(%Jason.OrderedObject{values: pairs}) do
    unique_keys?(pairs) and Enum.all?(pairs, fn {_, value} -> unique_objects?(value) end)
  end

  defp unique_objects?(list) when is_list(list), do: Enum.all?(list, &unique_objects?/1)
  defp unique_objects?(_), do: true

  defp plain(%Jason.OrderedObject{values: pairs}),
    do: Map.new(pairs, fn {key, value} -> {key, plain(value)} end)

  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(%Decimal{} = decimal), do: checked_float!(decimal)
  defp plain(value), do: value

  # Keep the same numeric domain for partial and final application JSON. The
  # shortest decimal must round-trip. For integral floats JSV also compares
  # against exact BEAM integers, so check the actual integer value as well.
  def checked_float!(token) when is_binary(token), do: checked_float!(Decimal.new(token))

  def checked_float!(decimal) do
    with {float, ""} <- Float.parse(Decimal.to_string(decimal, :scientific)),
         true <- Decimal.equal?(decimal, Decimal.from_float(float)),
         true <- float != trunc(float) or Decimal.equal?(decimal, Decimal.new(trunc(float))) do
      float
    else
      _ -> throw(:inexact_json_number)
    end
  rescue
    _ in [ArgumentError, Decimal.Error] -> throw(:inexact_json_number)
  end

  defp result_error,
    do: error("", "json", "Tool result must encode valid JSON with unique object keys")

  defp normalize(value, _) when is_boolean(value) or is_nil(value) or is_number(value),
    do: {:ok, value}

  defp normalize(value, path) when is_binary(value) do
    if String.valid?(value, :fast_ascii),
      do: {:ok, value},
      else: normalization_error(path, "json", "Expected valid UTF-8")
  end

  defp normalize(value, path) when is_struct(value),
    do: normalization_error(path, "json", "Expected JSON data, not a struct")

  defp normalize(value, path) when is_map(value) do
    Enum.reduce_while(value, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      with {:ok, key} <- normalize_key(key, path),
           child = [key | path],
           :ok <- unique_key(acc, key, child),
           {:ok, value} <- normalize(value, child) do
        {:cont, {:ok, Map.put(acc, key, value)}}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp normalize(value, path) when is_list(value), do: normalize_list(value, path, 0, [])
  defp normalize(_, path), do: normalization_error(path, "json", "Expected a JSON value")

  defp normalize_list([], _, _, acc), do: {:ok, Enum.reverse(acc)}

  defp normalize_list([value | rest], path, index, acc) do
    case normalize(value, [Integer.to_string(index) | path]) do
      {:ok, value} -> normalize_list(rest, path, index + 1, [value | acc])
      {:error, _} = error -> error
    end
  end

  defp normalize_list(_, path, _, _),
    do: normalization_error(path, "json", "Expected a proper JSON array")

  defp normalize_key(key, path) when is_atom(key), do: normalize(Atom.to_string(key), path)
  defp normalize_key(key, path) when is_binary(key), do: normalize(key, path)

  defp normalize_key(_, path),
    do: normalization_error(path, "json", "Expected a string or atom object key")

  defp unique_key(map, key, path) do
    if Map.has_key?(map, key),
      do: normalization_error(path, "uniqueKeys", "Object keys collide in JSON"),
      else: :ok
  end

  def pointer(path, key),
    do: path <> "/" <> (key |> String.replace("~", "~0") |> String.replace("/", "~1"))

  # Successful normalization does not need an escaped JSON Pointer for every
  # visited value. Retain segments and materialize only the diagnostic path.
  defp normalization_error(path, keyword, message),
    do: error(Enum.reduce(Enum.reverse(path), "", &pointer(&2, &1)), keyword, message)

  def error(path, keyword, message),
    do: {:error, [%{path: path, keyword: keyword, message: message}]}
end
