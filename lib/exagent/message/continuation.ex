defmodule ExAgent.Message.Continuation do
  @moduledoc false

  # Portable data only. No term serialization, module names or dynamic atoms.
  def json!(value) do
    case ExAgent.Tool.JSON.normalize(value) do
      {:ok, value} -> value
      {:error, _} -> raise ArgumentError, "continuation must contain portable JSON data"
    end
  end

  def metadata!(value) when is_map(value) and not is_struct(value), do: json!(value)
  def metadata!(_), do: raise(ArgumentError, "invalid message metadata")

  def validate!(nil), do: nil

  def validate!(value) do
    value = metadata!(value)

    case value do
      %{"version" => 5} ->
        validate_v5!(value)

      %{
        "version" => 4,
        "reasoning_mode" => mode,
        "routing" => routing,
        "provider" => "openrouter",
        "arguments_codec" => "exagent.arguments/1"
      }
      when mode in ["disabled", "none", "enabled"] and is_map(routing) ->
        routing!(routing)
        value |> Map.drop(["routing", "reasoning_mode"]) |> Map.put("version", 2) |> validate!()
        value

      %{"version" => 3, "reasoning_mode" => "none", "arguments_codec" => "exagent.arguments/1"} ->
        value |> Map.delete("reasoning_mode") |> Map.put("version", 2) |> validate!()
        value

      %{"version" => 2, "arguments_codec" => "exagent.arguments/1"} ->
        value |> Map.delete("arguments_codec") |> Map.put("version", 1) |> validate!()
        value

      _ ->
        validate_v1!(value)
    end
  end

  @profiles ~w(text_v1 chat_tools_v1 openrouter_chat_tools_v1 openai_responses_v1 anthropic_messages_v1 gemini_v1)
  @v5_keys Enum.sort(
             ~w(version profile provider model endpoint reasoning_mode reasoning_effort routing arguments_codec message_metadata reasoning_details reasoning)
           )

  @doc false
  def profiles, do: @profiles

  # The identity a response continuation binds, in the v5 vocabulary. Versions
  # 1-4 are the 2.x writers: v1 the text profile, v2 and v3 the OpenAI Chat
  # tool profile (v3 its reasoning-none mode) and v4 OpenRouter. 2.x never bound
  # the reasoning effort, so a legacy identity leaves it unbound.
  def identity(%{"version" => 5} = value) do
    value
    |> Map.take(~w(profile provider model endpoint routing reasoning_mode reasoning_effort))
  end

  def identity(%{"version" => version} = value) when version in 1..4 do
    profile =
      case version do
        1 -> "text_v1"
        4 -> "openrouter_chat_tools_v1"
        _ -> "chat_tools_v1"
      end

    # 2.x text never bound a mode. The 2.x Chat modes `disabled` (no control,
    # catalogue without reasoning) and `none` (off control on a reasoning model)
    # are both `disabled` now, but stay bound to the catalogue fact they used.
    {mode, legacy} =
      case {version, value["reasoning_mode"]} do
        {1, _} -> {:unbound, nil}
        {2, _} -> {"disabled", false}
        {_, "enabled"} -> {"enabled", nil}
        {_, "none"} -> {"disabled", true}
        {_, _} -> {"disabled", false}
      end

    value
    |> Map.take(~w(provider model endpoint))
    |> Map.merge(%{
      "profile" => profile,
      "routing" => value["routing"],
      "reasoning_mode" => mode,
      "reasoning_effort" => :unbound,
      "legacy_reasoning" => legacy
    })
  end

  defp validate_v5!(value) do
    case value do
      %{
        "profile" => profile,
        "provider" => provider,
        "model" => model,
        "endpoint" => endpoint,
        "reasoning_mode" => mode,
        "reasoning_effort" => effort,
        "routing" => routing,
        "arguments_codec" => codec,
        "message_metadata" => metadata,
        "reasoning_details" => details,
        "reasoning" => items
      }
      when profile in @profiles and is_binary(provider) and is_binary(model) and
             (is_binary(endpoint) or is_nil(endpoint)) and mode in ["disabled", "enabled"] and
             (is_nil(effort) or (is_binary(effort) and byte_size(effort) in 1..64)) and
             (is_nil(routing) or is_map(routing)) and
             codec in [nil, "exagent.arguments/1"] and is_map(metadata) and is_list(details) and
             is_list(items) ->
        if Enum.sort(Map.keys(value)) != @v5_keys,
          do: raise(ArgumentError, "unknown continuation fields")

        if routing, do: validate_routing!(provider, routing)
        Enum.each(details, &reasoning!/1)
        Enum.each(items, &item!/1)
        value

      _ ->
        raise ArgumentError, "invalid continuation v5"
    end
  end

  # Provider reasoning a profile replays unchanged: signatures, redacted and
  # encrypted payloads are opaque and compared byte for byte.
  def item!(%{"kind" => "anthropic_thinking", "text" => text, "signature" => signature} = item)
      when is_binary(text) and (is_binary(signature) or is_nil(signature)) and
             map_size(item) == 3,
      do: item

  def item!(%{"kind" => "anthropic_redacted", "data" => data} = item)
      when is_binary(data) and map_size(item) == 2,
      do: item

  def item!(
        %{
          "kind" => "responses_reasoning",
          "id" => id,
          "encrypted_content" => encrypted,
          "summary" => summary
        } = item
      )
      when (is_binary(id) or is_nil(id)) and (is_binary(encrypted) or is_nil(encrypted)) and
             is_list(summary) and map_size(item) == 4 do
    unless Enum.all?(summary, &(is_map(&1) and not is_struct(&1))),
      do: raise(ArgumentError, "invalid reasoning summary")

    item
  end

  def item!(
        %{
          "kind" => "gemini_signature",
          "part_index" => index,
          "thought_signature" => sig,
          "content_sha256" => digest
        } = item
      )
      when is_integer(index) and index >= 0 and is_binary(sig) and
             (is_nil(digest) or (is_binary(digest) and byte_size(digest) == 64)) and
             map_size(item) == 4,
      do: item

  def item!(_), do: raise(ArgumentError, "invalid reasoning continuation item")

  def routing!(routing) when is_map(routing) do
    routing = metadata!(routing)

    unless map_size(routing) <= 5 and
             Enum.all?(routing, fn
               {key, values} when key in ["order", "only", "ignore"] ->
                 is_list(values) and length(values) in 1..32 and
                   Enum.all?(values, fn value ->
                     is_binary(value) and byte_size(value) in 1..128 and
                       Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9_.\/-]*\z/, value)
                   end)

               {key, value} when key in ["allow_fallbacks", "require_parameters"] ->
                 is_boolean(value)

               _ ->
                 false
             end),
           do: raise(ArgumentError, "invalid bounded OpenRouter routing")

    routing
  end

  def routing!(_), do: raise(ArgumentError, "invalid bounded OpenRouter routing")

  defp validate_routing!(
         "azure",
         %{"deployment" => deployment, "api_version" => version, "api_model" => model} = routing
       )
       when map_size(routing) == 3 do
    route_segments!([deployment, model])
    if not is_nil(version), do: route_segments!([version])
  end

  defp validate_routing!(
         "google_vertex",
         %{"project_id" => project, "region" => region, "api_model" => model} = routing
       )
       when map_size(routing) == 3,
       do: route_segments!([project, region, model])

  defp validate_routing!(provider, _routing) when provider in ["azure", "google_vertex"],
    do: raise(ArgumentError, "invalid regional or deployment routing")

  defp validate_routing!(_provider, routing), do: routing!(routing)

  defp route_segments!(segments) do
    unless Enum.all?(segments, &route_segment?/1),
      do: raise(ArgumentError, "invalid route segment")
  end

  def route_segment?(value) when is_binary(value) and byte_size(value) in 1..256,
    do: Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.:@-]*\z/, value)

  def route_segment?(_), do: false

  defp validate_v1!(value) do
    case value do
      %{
        "version" => 1,
        "provider" => provider,
        "model" => model,
        "endpoint" => endpoint,
        "message_metadata" => metadata,
        "reasoning_details" => details
      }
      when is_binary(provider) and is_binary(model) and
             (is_binary(endpoint) or is_nil(endpoint)) and is_map(metadata) and is_list(details) ->
        if Enum.sort(Map.keys(value)) !=
             Enum.sort(~w(version provider model endpoint message_metadata reasoning_details)),
           do: raise(ArgumentError, "unknown continuation fields")

        Enum.each(details, &reasoning!/1)
        value

      _ ->
        raise ArgumentError, "invalid or unsupported continuation version"
    end
  end

  def reasoning!(
        %{
          "text" => text,
          "signature" => signature,
          "encrypted" => encrypted,
          "provider" => provider,
          "format" => format,
          "index" => index,
          "provider_data" => data
        } = value
      )
      when (is_binary(text) or is_nil(text)) and (is_binary(signature) or is_nil(signature)) and
             is_boolean(encrypted) and (is_binary(provider) or is_nil(provider)) and
             (is_binary(format) or is_nil(format)) and is_integer(index) and index >= 0 and
             is_map(data) do
    if map_size(value) != 7, do: raise(ArgumentError, "unknown reasoning fields")
    json!(value)
  end

  def reasoning!(_), do: raise(ArgumentError, "invalid reasoning continuation")
end
