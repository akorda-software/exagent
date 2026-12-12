defmodule ExAgent.Run.OutputPreview do
  @moduledoc false
  # Parses application JSON from normalized model events. Nothing here feeds
  # the model response, validators, tool execution, history or journal.
  alias ExAgent.{Output, OutputRepair, Retention, Run}
  alias ExAgent.OutputSchema.{Adapter, Streaming}
  alias ExAgent.Run.OutputPreview.Text
  alias ExAgent.Tool.Validator

  @max_bytes 65_536
  defstruct [
    :mode,
    :branch,
    :index,
    :name,
    :codec,
    :limit,
    :last,
    lenient?: false,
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
    preview = %__MODULE__{
      mode: params.output_mode,
      limit: min(limit, @max_bytes),
      lenient?: params.output_mode == :prompted and Map.get(agent, :output_repair) == :lenient
    }

    opts = Map.get(agent, :output_stream)

    case params.output_mode do
      :tool ->
        offered = Map.new(params.output_tools, &{&1.name, &1.parameters_json_schema})

        branches =
          for b <- Output.branches!(agent.output),
              is_map_key(offered, b.name),
              into: %{},
              do: {b.name, branch(b.module, offered[b.name], opts)}

        if map_size(branches) > 0, do: %{preview | branches: branches}

      :prompted when is_map_key(params.output_object, :branches) ->
        branches =
          Map.new(
            params.output_object.branches,
            &{&1.name, branch(&1.module || &1.json_schema, &1.json_schema, opts)}
          )

        %{preview | branches: branches}

      mode when mode in [:native, :prompted] ->
        %{preview | branch: branch(agent.output, params.output_object.json_schema, opts)}
    end
  end

  def text(%{mode: mode} = p, chunk, state) when mode in [:native, :prompted],
    do: append(p, chunk, state)

  def text(p, _, _), do: p

  # The terminal resolves the first output call; preview only a single
  # branch and index. Interleaved function calls must never supply fields.
  def tool(%{mode: :tool, index: nil} = p, %{index: i, name: name} = delta, state)
      when is_integer(i) and i >= 0 and is_map_key(p.branches, name) do
    p = %{
      p
      | branch: p.branches[name],
        index: i,
        name: Retention.detach_binary(name),
        codec: if(delta[:arguments_codec] == :arguments_envelope, do: :arguments_envelope)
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

      if p.fragments == 1 or rem(p.fragments, 16) == 0 or bytes - p.sampled >= 1024 or
           branch_key_chunk?(p, chunk),
         do: sample(p, state),
         else: p
    end
  end

  defp branch_key_chunk?(%{mode: :prompted, name: nil, branches: branches}, chunk)
       when map_size(branches) > 0,
       do: :binary.match(chunk, "\"") != :nomatch

  defp branch_key_chunk?(_, _), do: false

  def flush(%{bytes: bytes, sampled: sampled} = p, state) when bytes > sampled,
    do: sample(p, state)

  def flush(p, _), do: p

  defp sample(p, state) do
    bytes = p.chunks |> Enum.reverse() |> IO.iodata_to_binary()
    {p, object} = preview_object(bytes, %{p | sampled: p.bytes, chunks: [bytes]})

    with %{caster: caster, text: text, not_null: not_null} <- p.branch,
         <<?{, _::binary>> <- object,
         {input, partial} = Text.split(object, text),
         {:ok, attrs} <- members(input),
         true <- non_null?(attrs, not_null),
         {:ok, attrs} when map_size(attrs) > 0 <- include_partial(attrs, partial),
         {:ok, output} <- caster.(attrs),
         true <- cast_non_null?(output, not_null),
         true <- output !== p.last and Retention.bytes(output) <= p.limit,
         {:ok, payload} <- ExAgent.Event.preview_payload(state.run_step, output, p.limit) do
      Run.emit(state, :output_partial, %{output: output, payload: payload})
      ExAgent.Telemetry.execute([:output, :partial], %{count: 1}, %{mode: p.mode})
      if p.emitted + 1 < 32, do: %{p | last: output, emitted: p.emitted + 1}
    else
      _ -> p
    end
  end

  defp non_null?(attrs, fields), do: Enum.all?(fields, &(not is_nil(Map.get(attrs, &1))))

  defp cast_non_null?(%_{} = output, fields) do
    Enum.all?(fields, fn key -> not is_nil(Map.get(output, String.to_existing_atom(key))) end)
  end

  defp cast_non_null?(_output, _fields), do: true

  defp include_partial(attrs, nil), do: {:ok, attrs}

  defp include_partial(attrs, {name, text}) do
    if Map.has_key?(attrs, name), do: :error, else: {:ok, Map.put(attrs, name, text)}
  end

  defp branch(output, schema, opts) do
    {text, not_null} = Streaming.for_schema(opts, schema)
    %{caster: caster(output, schema), text: text, not_null: not_null}
  end

  defp preview_object(bytes, %{mode: :prompted} = p) do
    case prompted_prefix(bytes, p.lenient?) do
      {:ok, object} when map_size(p.branches) > 0 -> select_prompted_branch(object, p)
      {:ok, object} -> {p, object}
      :error -> {p, nil}
    end
  end

  defp preview_object(bytes, %{codec: :arguments_envelope} = p) do
    # Read the outer key with OTP's JSON decoder (including escaped keys).
    object =
      with {"arguments", tail} <- outer_member(String.trim_leading(bytes)),
           ":" <> object <- String.trim_leading(tail),
           do: String.trim_leading(object)

    {p, object}
  catch
    _, _ -> {p, nil}
  end

  defp preview_object(bytes, p), do: {p, String.trim_leading(bytes)}

  defp prompted_prefix(bytes, true), do: OutputRepair.preview_prefix(bytes)

  defp prompted_prefix(bytes, false) do
    object = Regex.replace(~r/\A\s*```(?:json)?[ \t]*\r?\n\s*/i, bytes, "")
    {:ok, String.trim_leading(object)}
  end

  defp select_prompted_branch(object, p) do
    case outer_member(object) do
      {name, tail} ->
        case Map.fetch(p.branches, name) do
          {:ok, branch} ->
            inner =
              case String.trim_leading(tail) do
                ":" <> object -> String.trim_leading(object)
                _ -> nil
              end

            {%{p | branch: branch, name: name}, inner}

          :error ->
            {%{p | branch: nil, branches: %{}}, nil}
        end

      _ ->
        {p, nil}
    end
  catch
    _, _ -> {p, nil}
  end

  defp caster(schema, offered) when is_map(schema) do
    {:ok, validator} = Validator.prepare_partial_output(offered)
    fn attrs -> Validator.validate(attrs, validator) end
  end

  defp caster(module, schema) do
    {:ok, json} = ExAgent.Tool.JSON.normalize(schema)
    props = Map.fetch!(json, "properties")
    adapter = Adapter.implementation!()
    fn attrs -> adapter.cast_partial(module, props, attrs) end
  end

  defp outer_member("{" <> rest) do
    case :json.decode_start(String.trim_leading(rest), nil, %{}) do
      {name, nil, tail} when is_binary(name) -> {name, tail}
      _ -> nil
    end
  end

  defp outer_member(_), do: nil

  defp members(object) do
    # OTP exposes completed members via object_push even when the next value
    # is incomplete. The scratch slot lives only for this decode, including
    # on malformed input. Nested arrays and objects use normal JSON values.
    ref = make_ref()

    try do
      decoders = %{
        null: nil,
        float: &ExAgent.Tool.JSON.checked_float!/1,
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
      {:ok, Process.get(ref, %{})}
    catch
      _, _ -> nil
    after
      Process.delete(ref)
    end
  end
end
