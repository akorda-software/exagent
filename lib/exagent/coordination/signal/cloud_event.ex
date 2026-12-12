defmodule ExAgent.Coordination.Signal.CloudEvent do
  @moduledoc false
  alias ExAgent.Coordination.Signal
  alias ExAgent.Options
  alias ExAgent.Tool.JSON

  @core ~w(specversion id type source subject time data datacontenttype dataschema data_base64)
  @reserved @core ++ ~w(correlationid causationid exagentmetadata exagentnativetrace)

  def encode(signal, opts) do
    limit = limit!(opts)

    with :ok <- attributes(signal),
         {:ok, time} <- format_time(signal.time),
         {:ok, extensions} <- extensions(signal.metadata) do
      event =
        %{
          "specversion" => "1.0",
          "id" => signal.id,
          "type" => signal.type,
          "source" => signal.source,
          "subject" => signal.subject,
          "time" => time,
          "correlationid" => signal.correlation_id,
          "causationid" => signal.causation_id,
          "datacontenttype" => "application/json"
        }
        |> Map.reject(fn {_, value} -> is_nil(value) end)
        |> Map.put("data", signal.data)
        |> Map.merge(extensions)

      check_size(event, limit)
    end
  end

  def decode(input, opts) do
    limit = limit!(opts)

    with {:ok, event} when is_map(event) <- read(input, limit),
         :ok <- version(event),
         :ok <- content(event),
         {:ok, time} <- timestamp(event["time"]),
         {:ok, metadata} <- metadata(event) do
      signal = %Signal{
        id: event["id"],
        type: event["type"],
        source: event["source"],
        subject: event["subject"],
        time: time,
        data: event["data"],
        correlation_id: event["correlationid"],
        causation_id: event["causationid"],
        metadata: metadata
      }

      with :ok <- attributes(signal), do: {:ok, signal}
    else
      {:ok, _} -> {:error, :invalid_attribute}
      error -> error
    end
  end

  defp limit!(opts) do
    [max_bytes: max] = Options.validate!(opts, "CloudEvent", max_bytes: 1_048_576)
    Options.check!(is_integer(max) and max > 0, "CloudEvent", :max_bytes, "a positive integer")
    max
  end

  defp read(bytes, limit) when is_binary(bytes) and byte_size(bytes) > limit,
    do: {:error, :too_large}

  defp read(bytes, _) when is_binary(bytes), do: parse_json(bytes)
  defp read(map, limit) when is_map(map), do: check_size(map, limit)
  defp read(_, _), do: {:error, :invalid_attribute}

  defp parse_json(bytes) do
    with {:ok, ordered} <- JSON.decode_ordered(bytes),
         {:ok, _} = result <- JSON.unique_value(ordered) do
      result
    else
      _ -> {:error, :invalid_json}
    end
  end

  defp check_size(event, limit) do
    case JSON.encode_plain(event) do
      {:ok, bytes} when byte_size(bytes) <= limit -> {:ok, event}
      {:ok, _} -> {:error, :too_large}
      _ -> {:error, :unrepresentable}
    end
  end

  defp attributes(%Signal{} = signal) do
    if Signal.valid?(signal) and text?(signal.source) and match?({:ok, _}, URI.new(signal.source)) and
         Enum.all?(
           [signal.id, signal.subject, signal.correlation_id, signal.causation_id],
           &(is_nil(&1) or text?(&1))
         ),
       do: :ok,
       else: {:error, :invalid_attribute}
  end

  defp attributes(_), do: {:error, :invalid_attribute}

  defp text?(s),
    do: is_binary(s) and String.valid?(s) and not Regex.match?(~r/[\x00-\x1f\x7f-\x9f]/u, s)

  defp version(%{"specversion" => v}) when is_binary(v) do
    if Regex.match?(~r/\A1\.0(?:\.[0-9]+)?\z/, v), do: :ok, else: {:error, :unsupported_version}
  end

  defp version(_), do: {:error, :unsupported_version}

  defp content(event) do
    if event["datacontenttype"] in [nil, "application/json"] and is_nil(event["dataschema"]) and
         not Map.has_key?(event, "data_base64"), do: :ok, else: {:error, :unsupported_content}
  end

  defp timestamp(s) when is_binary(s) do
    # DateTime silently truncates fractional seconds above microsecond precision.
    with false <- Regex.match?(~r/[.,]\d{7}/, s),
         {:ok, time, _offset} <- DateTime.from_iso8601(s) do
      {:ok, time}
    else
      _ -> {:error, :invalid_attribute}
    end
  end

  defp timestamp(_), do: {:error, :invalid_attribute}

  defp format_time(%DateTime{calendar: Calendar.ISO} = time) do
    iso = DateTime.to_iso8601(time)
    if timestamp(iso) == {:ok, time}, do: {:ok, iso}, else: {:error, :invalid_attribute}
  rescue
    _ -> {:error, :invalid_attribute}
  end

  defp format_time(_), do: {:error, :invalid_attribute}

  defp extensions(metadata) do
    {trace, fields} = Map.pop(metadata, :traceparent)
    native? = Map.has_key?(metadata, :traceparent)

    {flat, extra} =
      Map.split_with(fields, fn {k, v} ->
        extension?(k, v) and k not in @reserved and not (native? and k == "traceparent")
      end)

    with {:ok, fields} <- pack(extra) do
      cond do
        not native? ->
          {:ok, Map.merge(flat, fields)}

        text?(trace) and trace != "" ->
          {:ok,
           Map.merge(
             flat,
             Map.merge(fields, %{"traceparent" => trace, "exagentnativetrace" => true})
           )}

        true ->
          {:error, :unrepresentable}
      end
    end
  end

  defp extension?(k, v) do
    is_binary(k) and Regex.match?(~r/\A[a-z0-9]+\z/, k) and
      (is_boolean(v) or (is_integer(v) and v in -2_147_483_648..2_147_483_647) or text?(v))
  end

  defp pack(extra) when map_size(extra) == 0, do: {:ok, %{}}

  defp pack(extra) do
    case JSON.encode_plain(extra) do
      {:ok, bytes} -> {:ok, %{"exagentmetadata" => bytes}}
      _ -> {:error, :unrepresentable}
    end
  end

  defp metadata(event) do
    flat = Map.drop(event, @reserved)

    with {:ok, flat} <- restore_trace(flat, Map.fetch(event, "exagentnativetrace")),
         {:ok, extra} <- unpack(Map.fetch(event, "exagentmetadata")),
         false <- Enum.any?(extra, fn {key, _} -> Map.has_key?(flat, key) end) do
      {:ok, Map.merge(flat, extra)}
    else
      _ -> {:error, :invalid_attribute}
    end
  end

  defp restore_trace(flat, :error), do: {:ok, flat}

  defp restore_trace(%{"traceparent" => trace} = flat, {:ok, true}) do
    if text?(trace) and trace != "",
      do: {:ok, Map.put(Map.delete(flat, "traceparent"), :traceparent, trace)},
      else: :error
  end

  defp restore_trace(_, _), do: :error

  defp unpack(:error), do: {:ok, %{}}

  defp unpack({:ok, bytes}) when is_binary(bytes) do
    case parse_json(bytes) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> :error
    end
  end

  defp unpack(_), do: :error
end
