defmodule ExAgent.Models.ReqLLM.ReasoningPrefix do
  @moduledoc false

  alias ExAgent.Message.Response
  alias ReqLLM.Message, as: BackendMessage

  @key "exagent_reasoning_prefix"
  @anthropic ~w(claude-fable-5-1 claude-fable-5-2 claude-mythos-5-1 claude-mythos-5-2
    claude-opus-5-5 claude-sonnet-5-5 claude-haiku-5-5)

  def binding(profile, model) when profile in [:anthropic_messages_v1, "anthropic_messages_v1"] do
    if Enum.any?(@anthropic, &(model == &1 or String.starts_with?(model, &1 <> "-"))),
      do: :prefix,
      else: :none
  end

  def binding(profile, model) when profile in [:openai_responses_v1, "openai_responses_v1"] do
    case Regex.run(~r/\Agpt-(\d+)(?:\.(\d+))?(?:-|\z)/, model, capture: :all_but_first) do
      [major, minor] when minor != "" ->
        if {String.to_integer(major), String.to_integer(minor)} >= {6, 2},
          do: :prefix,
          else: :none

      [major | _] ->
        if String.to_integer(major) > 6, do: :prefix, else: :none

      _ ->
        :none
    end
  end

  def binding(_, _), do: :none

  def drop_witness(metadata), do: Map.delete(metadata, @key)

  # Fingerprint the typed input to the stock codec, including the order of
  # tool declarations and the actual schema settings. Anthropic promotes all
  # system messages to the header. Responses encodes them in input order.
  # Excluding usage, cache markers, callbacks, and credentials keeps this a
  # witness of the request content and allows JSON history round trips.
  def project(entries, %{reasoning_binding: :prefix, profile: profile} = target, options) do
    system =
      if profile == :anthropic_messages_v1 do
        for {messages, _} <- entries,
            %BackendMessage{role: :system, content: content} <- messages,
            do: content
      end

    tools =
      for tool <- Keyword.get(options, :tools, []),
          do: Map.take(tool, [:name, :description, :parameter_schema, :strict])

    tools = if Map.get(target, :strict_tools) == true, do: {tools, :strict_tools}, else: tools

    provider = Keyword.get(options, :provider_options, [])
    format = get_in(provider, [:output_config, :format]) || provider[:response_format]

    prefix = %{
      "version" => 1,
      "system" => digest(system),
      "tools" => digest(tools),
      "format" => digest(format),
      "history" => digest([]),
      "chain" => nil
    }

    initial = %{prefix: prefix, cutoff: -1, reasons: MapSet.new()}
    entries = Enum.with_index(entries)

    result =
      Enum.reduce(entries, initial, fn {{messages, origin}, index}, acc ->
        acc = verify(origin, index, acc)
        update_in(acc.prefix["history"], &extend_history(&1, messages, profile))
      end)

    {messages, resets} =
      Enum.flat_map_reduce(entries, {0, MapSet.new()}, fn
        {{messages, {:native, continuation}}, index}, losses when index <= result.cutoff ->
          items = items(continuation)
          messages = if items == [], do: messages, else: Enum.flat_map(messages, &strip/1)
          {messages, add_loss(losses, result.reasons, length(items))}

        {{messages, origin}, _}, losses ->
          {messages, add_foreign_loss(losses, origin, :prefix)}
      end)

    prefix =
      if result.cutoff >= 0 and is_nil(result.prefix["chain"]),
        do: Map.put(result.prefix, "reset", true),
        else: result.prefix

    {messages, prefix, resets}
  end

  def project(entries, _, _) do
    {messages, losses} = foreign_resets(entries)
    {messages, nil, losses}
  end

  defp foreign_resets(entries) do
    Enum.flat_map_reduce(entries, {0, MapSet.new()}, fn {messages, origin}, losses ->
      {messages, add_foreign_loss(losses, origin, :none)}
    end)
  end

  defp add_foreign_loss(losses, {{:foreign, _}, continuation}, binding) do
    removed = if binding == :prefix, do: items(continuation), else: bound_items(continuation)
    add_loss(losses, MapSet.new([:foreign_history]), length(removed))
  end

  defp add_foreign_loss(losses, _, _), do: losses

  defp add_loss(losses, _, 0), do: losses
  defp add_loss({count, reasons}, why, n), do: {count + n, MapSet.union(reasons, why)}

  defp verify({:native, continuation}, index, state) do
    witness = get_in(continuation, ["message_metadata", @key])

    case items(continuation) do
      [] ->
        # A response may complete a reset without producing any new reasoning.
        # Keep earlier blocks retired if that response is saved and replayed.
        if match?(%{"version" => 1, "reset" => true}, witness) and state.prefix["chain"] != nil,
          do: reset(state, index - 1, :reasoning_chain_changed),
          else: state

      items ->
        case compare(witness, state.prefix, items) do
          :keep ->
            join(state, items)

          :start_chain ->
            state |> reset(index - 1, :reasoning_chain_changed) |> join(items)

          reason ->
            reset(state, index, reason)
        end
    end
  end

  defp verify(_, _, state), do: state

  defp compare(witness, prefix, items) do
    cond do
      not match?(%{"version" => 1, "blocks" => _, "chain" => _}, witness) -> :unverified_history
      not Enum.all?(items, &replayable?/1) -> :unreplayable_reasoning
      witness["system"] != prefix["system"] -> :system_changed
      witness["tools"] != prefix["tools"] -> :tools_changed
      witness["format"] != prefix["format"] -> :output_format_changed
      witness["history"] != prefix["history"] -> :history_changed
      witness["blocks"] != digest(items) -> :reasoning_chain_changed
      witness["chain"] == prefix["chain"] -> :keep
      is_nil(witness["chain"]) -> :start_chain
      true -> :reasoning_chain_changed
    end
  end

  defp join(state, items),
    do: update_in(state.prefix["chain"], &digest({&1, digest(items)}))

  defp reset(state, index, reason) do
    %{
      state
      | cutoff: index,
        prefix: Map.put(state.prefix, "chain", nil),
        reasons: MapSet.put(state.reasons, reason)
    }
  end

  defp extend_history(digest, messages, profile) do
    Enum.reduce(messages, digest, fn
      %BackendMessage{role: :system}, acc when profile == :anthropic_messages_v1 ->
        acc

      message, acc ->
        case strip(message) do
          [plain] -> digest({acc, plain})
          [] -> acc
        end
    end)
  end

  defp strip(%BackendMessage{role: :assistant, content: [], tool_calls: calls})
       when calls in [nil, []],
       do: []

  defp strip(message), do: [%{message | reasoning_details: nil}]

  def bind_response(%Response{continuation: continuation} = response, prefix)
      when is_map(prefix) do
    items = items(continuation)

    if items != [] or prefix["reset"] do
      witness = Map.put(prefix, "blocks", digest(items))
      continuation = put_in(continuation["message_metadata"][@key], witness)
      %{response | continuation: continuation}
    else
      response
    end
  end

  def bind_response(response, _), do: response

  # Stock Responses exposes the transformation on buffered and SSE terminals.
  # If the provider removed an item, we cannot attest the reasoning context
  # that actually reached the model. Retire that chain before it can be reused.
  def provider_result(
        %{provider_meta: %{"input_transformations" => changes}},
        prefix,
        model,
        observation
      )
      when is_list(changes) and is_map(prefix) and model.provider == :openai do
    count =
      Enum.count(
        changes,
        &match?(
          %{"type" => "reasoning", "action" => "removed", "reason" => "prefix_mismatch"},
          &1
        )
      )

    if count > 0 do
      report({count, MapSet.new([:provider_prefix_mismatch])}, model, observation)
      %{"version" => 1, "reset" => true}
    else
      prefix
    end
  end

  def provider_result(_, prefix, _, _), do: prefix

  defp items(%{"profile" => profile, "reasoning" => items})
       when profile in ["anthropic_messages_v1", "openai_responses_v1"],
       do: items

  defp items(_), do: []

  defp bound_items(%{"profile" => profile, "model" => model} = continuation) do
    if match?(%{"version" => 1}, get_in(continuation, ["message_metadata", @key])) or
         binding(profile, model) == :prefix,
       do: items(continuation),
       else: []
  end

  defp bound_items(_), do: []

  defp replayable?(%{"kind" => "anthropic_thinking", "signature" => value}),
    do: nonempty?(value)

  defp replayable?(%{"kind" => "anthropic_redacted", "data" => value}), do: nonempty?(value)

  defp replayable?(%{"kind" => "responses_reasoning", "encrypted_content" => value}),
    do: nonempty?(value)

  defp replayable?(_), do: false
  defp nonempty?(value), do: is_binary(value) and value != ""

  # An idempotent retry cannot reuse its key with a body that may differ from
  # a pre-upgrade dispatch. A witnessed reset is reproducible from its history.
  def retry_safe?(_resets, nil), do: true
  def retry_safe?({_count, reasons}, _key), do: not MapSet.member?(reasons, :unverified_history)

  def report({count, reasons}, model, observation) when count > 0 do
    metadata =
      if observation, do: Map.take(observation.metadata, [:run_id, :model_request_id]), else: %{}

    emit(
      count,
      MapSet.to_list(reasons),
      Map.merge(metadata, %{
        provider: Atom.to_string(model.provider),
        model: ExAgent.Observability.OpenTelemetry.label(model.id) || "other"
      })
    )
  end

  def report(_, _, _), do: :ok

  # A capability may remove a response entirely. The adapter can report only
  # reasoning that reached it, so the logical request also checks that loss.
  def report_projection(history, projected, metadata) when history !== projected do
    original = frequencies(history)
    sent = frequencies(projected)

    removed =
      Enum.reduce(original, 0, fn {item, count}, acc ->
        acc + max(count - Map.get(sent, item, 0), 0)
      end)

    if removed > 0, do: emit(removed, [:projection_removed], metadata)
  end

  def report_projection(_, _, _), do: :ok

  defp frequencies(messages) do
    messages
    |> Enum.flat_map(fn
      %Response{continuation: continuation} -> bound_items(continuation)
      _ -> []
    end)
    |> Enum.frequencies()
  end

  defp emit(count, reasons, metadata) do
    ExAgent.Telemetry.execute(
      [:model, :reasoning_prefix, :reset],
      %{dropped_blocks: count},
      metadata
      |> Map.take([:run_id, :model_request_id, :model, :provider])
      |> Map.put(:reasons, Enum.sort(reasons))
    )
  end

  defp digest(term) do
    :sha256
    |> :crypto.hash(:erlang.term_to_iovec(term, [:deterministic]))
    |> Base.encode16(case: :lower)
  end
end
