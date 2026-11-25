defmodule ExAgent.Run.OutputPreview do
  @moduledoc false
  # Parses application JSON from normalized model events. Nothing here feeds
  # the model response, validators, tool execution, history or journal.
  alias ExAgent.{Output, Retention, Run}
  alias ExAgent.OutputSchema.Adapter

  @max_bytes 65_536
  defstruct [
    :mode,
    :schema,
    :properties,
    :index,
    :name,
    :codec,
    :limit,
    :last,
    branches: %{},
    chunks: [],
    bytes: 0,
    fragments: 0,
    sampled: 0,
    emitted: 0
  ]

  def new(%{on_event: nil}), do: nil
  def new(%{params: %{output_mode: :text}}), do: nil

  def new(%{params: params, agent: agent, max_payload_bytes: limit}) do
    preview = %__MODULE__{mode: params.output_mode, limit: min(limit, @max_bytes)}

    case params.output_mode do
      :tool ->
        offered = Map.new(params.output_tools, &{&1.name, &1.parameters_json_schema})

        branches =
          for b <- Output.branches!(agent.output),
              is_map_key(offered, b.name),
              into: %{},
              do: {b.name, {b.module, properties(offered[b.name])}}

        if map_size(branches) > 0, do: %{preview | branches: branches}

      mode when mode in [:native, :prompted] ->
        %{
          preview
          | schema: agent.output,
            properties: properties(params.output_object.json_schema)
        }
    end
  end

  def text(%{mode: mode} = p, chunk, state) when mode in [:native, :prompted],
    do: append(p, chunk, state)

  def text(p, _, _), do: p

  # The terminal resolves the first output call; preview only a single
  # branch and index. Interleaved function calls must never supply fields.
  def tool(%{mode: :tool, index: nil} = p, %{index: i, name: name} = delta, state)
      when is_integer(i) and i >= 0 and is_map_key(p.branches, name) do
    {module, props} = p.branches[name]

    p = %{
      p
      | schema: module,
        properties: props,
        index: i,
        name: Retention.detach_binary(name),
        codec: delta[:arguments_codec]
    }

    append(p, delta.fragment, state)
  end

  def tool(%{mode: :tool, index: i} = p, %{index: i} = delta, state) when is_integer(i) do
    if is_nil(delta[:name]) or delta.name == p.name,
      do: append(p, delta.fragment, state)
  end

  def tool(p, _, _), do: p

  defp append(p, "", _state), do: p

  defp append(p, chunk, state) do
    bytes = p.bytes + byte_size(chunk)

    if bytes <= p.limit and p.fragments < 4096 do
      p = %{
        p
        | chunks: [Retention.detach_binary(chunk) | p.chunks],
          bytes: bytes,
          fragments: p.fragments + 1
      }

      if p.fragments == 1 or rem(p.fragments, 16) == 0 or bytes - p.sampled >= 1024,
        do: sample(p, state),
        else: p
    end
  end

  def flush(%{bytes: bytes, sampled: sampled} = p, state) when bytes > sampled,
    do: sample(p, state)

  def flush(p, _), do: p

  defp sample(p, state) do
    bytes = p.chunks |> Enum.reverse() |> IO.iodata_to_binary()
    p = %{p | sampled: p.bytes, chunks: [bytes]}

    with {:ok, attrs} <- members(bytes, p),
         {:ok, output} <- Adapter.implementation!().cast_partial(p.schema, p.properties, attrs),
         true <- output !== p.last and Retention.bytes(output) <= p.limit,
         {:ok, payload} <- ExAgent.Event.preview_payload(state.run_step, output, p.limit) do
      Run.emit(state, :output_partial, %{output: output, payload: payload})
      ExAgent.Telemetry.execute([:output, :partial], %{count: 1}, %{mode: p.mode})
      if p.emitted + 1 < 32, do: %{p | last: output, emitted: p.emitted + 1}
    else
      _ -> p
    end
  end

  defp properties(schema) do
    {:ok, json} = ExAgent.Tool.JSON.normalize(schema)
    Map.fetch!(json, "properties")
  end

  defp object_input(bytes, %{codec: :arguments_envelope}) do
    # Read the outer key with OTP's JSON decoder (including escaped keys).
    with "{" <> rest <- String.trim_leading(bytes),
         {"arguments", nil, tail} <- :json.decode_start(String.trim_leading(rest), nil, %{}),
         ":" <> object <- String.trim_leading(tail),
         do: String.trim_leading(object)
  end

  defp object_input(bytes, %{mode: :prompted}) do
    Regex.replace(~r/\A\s*```(?:json)?[ \t]*\r?\n\s*/i, bytes, "") |> String.trim_leading()
  end

  defp object_input(bytes, _), do: String.trim_leading(bytes)

  defp members(bytes, preview) do
    # OTP exposes completed members via object_push even when the next value
    # is incomplete. The scratch slot lives only for this decode, including
    # on malformed input. Nested arrays and objects use normal JSON values.
    ref = make_ref()

    try do
      with "{" <> _ = object <- object_input(bytes, preview) do
        decoders = %{
          null: nil,
          string: &Retention.detach_binary/1,
          object_start: fn parent -> {parent == :root, %{}} end,
          object_push: fn key, value, {root?, map} ->
            if Map.has_key?(map, key), do: throw(:duplicate)
            map = Map.put(map, key, value)
            if root?, do: Process.put(ref, map)
            {root?, map}
          end,
          object_finish: fn {_, map}, parent -> {map, parent} end
        }

        :json.decode_start(object, :root, decoders)
        if attrs = Process.get(ref), do: {:ok, attrs}
      end
    catch
      _, _ -> nil
    after
      Process.delete(ref)
    end
  end
end
