defmodule ExAgent.Run.Handoff do
  @moduledoc false

  alias ExAgent.{ExecutionScope, Handoff, Model, ModelProfile, Retention, Run}
  alias ExAgent.Continuation.{GuardrailEvidence, HandoffJournal, Record, Writer}
  alias ExAgent.Continuation.Capabilities, as: DurableCapabilities
  alias ExAgent.Message.{FileReference, Part, Request, Response, Transcript}
  alias ExAgent.Run.{Capabilities, Config, Loop}
  alias ExAgent.Tool.{Content, Identity}

  # The current model and its hooks see only this phase's history. Keep the
  # confirmed prefix for the host, with no duplicate synthetic seed in Result.
  defstruct [
    :prefix,
    :origin_index,
    :history_limit,
    :origin_model,
    :origin_agent,
    :origin_guardrail_policy
  ]

  def check_durable(%ExAgent{handoffs: [_ | _]}, frame),
    do: DurableCapabilities.check(:handoff, frame)

  def check_durable(%ExAgent{tools: tools}, frame) do
    Enum.reduce_while(tools, :ok, fn
      %{delegation: %ExAgent.Continuation.Delegation{delegate: %ExAgent{} = agent}}, :ok ->
        case check_durable(agent, frame) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end

      _, :ok ->
        {:cont, :ok}
    end)
  end

  def destination(%{prepared_tools: tools, agent: agent}, name) do
    if is_map_key(tools, name), do: Enum.find(agent.handoffs, &(Handoff.tool_name(&1) == name))
  end

  def conflict?(%{agent: %{handoffs: []}}, _calls), do: false

  def conflict?(state, calls),
    do: Enum.count_until(calls, &destination(state, &1.tool_name), 2) == 2

  def incomplete?(state, finish, calls) when finish not in [:stop, :tool_calls],
    do: Enum.any?(calls, &destination(state, &1.tool_name))

  def incomplete?(_state, _finish, _calls), do: false

  def capture(
        %Handoff{id: id},
        call,
        {%Part.ToolReturn{status: :succeeded, payload_omitted: nil}, false, nil} = outcome
      ) do
    note = Map.get(call.args, "note", Map.get(call.args, :note, ""))
    {outcome, {id, note, call.tool_call_id}}
  end

  def capture(_destination, _call, outcome), do: outcome

  def outcome({outcome, _transfer}), do: outcome
  def outcome(outcome), do: outcome

  def transfer({_outcome, transfer}), do: transfer
  def transfer(_outcome), do: nil

  def retain({outcome, transfer}, limit),
    do: {Retention.tool_outcome(outcome, limit), transfer}

  def retain(outcome, limit), do: Retention.tool_outcome(outcome, limit)

  # A fresh turn starts on the configured agent. When opting into handoffs,
  # send older turns as text so another provider's signed replies never get
  # replayed on that agent. The original history is still returned to the host.
  def prepare_history(%{handoff_history: %__MODULE__{}} = state), do: {:ok, state}

  def prepare_history(
        %{agent: %{handoffs: catalog}, on_handoff: route, first_new_message_index: count} = state
      )
      when count > 0 and (catalog != [] or not is_nil(route)) do
    {prefix, current} = Enum.split(state.messages, count)
    presentation = presentation(state, prefix)
    limit = remaining(presentation)
    text = transcript(prefix, min(65_536, max(0, div(limit, 2))))
    seed = seed(state.agent, text, state.run_id)

    with :ok <- Retention.check([seed | current], limit, :projection) do
      {:ok, set_history(state, presentation, limit, [seed | current])}
    end
  end

  def prepare_history(state), do: {:ok, state}

  def continue(state, nil, _returns) do
    Run.finish_step(state, :continued)
    {:next_step, state}
  end

  def continue(state, {id, args, call_id}, returns) when is_map(args),
    do: transfer(state, id, args["note"] || "", call_id, returns)

  def continue(state, {id, note, call_id}, returns),
    do: transfer(state, id, note, call_id, returns)

  defp transfer(state, id, note, call_id, returns) do
    target = Enum.find(state.agent.handoffs, &(&1.id == id))

    data = %{
      from: state.handoff_target,
      to: id,
      call_ref: Identity.call_ref(state.run_id, state.model_request_id, call_id)
    }

    with :ok <- supported(state),
         :ok <- available_step(state),
         :ok <- ExAgent.RunStream.check_cancellation(),
         :ok <- ExecutionScope.check_request(state.execution_scope),
         {:ok, next, guards} <- successor(state, target, note, returns),
         :ok <- ExecutionScope.restrict_usage(next.execution_scope, target.agent.usage_limits),
         :ok <- ExecutionScope.check_request(next.execution_scope),
         :ok <- authorize_host(state, target, data),
         {:ok, next, input} <- commit(state, next, target, call_id, guards) do
      Run.finish_step(state, :continued)
      Run.emit(state, :run_handoff, data)

      enter(next, guards, input)
    else
      {:error, reason} -> Run.fail(state, reason)
    end
  end

  defp enter(state, guards, :volatile) do
    case check_input(state, guards) do
      :ok -> {:handoff, state}
      {:error, reason} -> Run.fail(state, reason)
    end
  end

  defp enter(state, _guards, :ok), do: {:handoff, state}

  defp enter(state, _guards, {:error, reason}),
    do: Run.fail_guardrail(state, reason, :handoff_input)

  defp commit(%{continuation: nil}, next, _target, _call, _guards), do: {:ok, next, :volatile}

  defp commit(state, next, target, call, guards) do
    target = HandoffJournal.target(state, Handoff.tool_name(target))

    with {:ok, cert, decision} <- certify_input(next, guards, target),
         {:ok, journal} <- Writer.handoff(state.continuation, next, target, call, cert),
         do: {:ok, %{next | handoff_journal: journal}, decision}
  end

  defp certify_input(state, guards, target) do
    if GuardrailEvidence.stage?(target["guardrail_policy"], :input) do
      decision = check_input(state, guards)

      with {:ok, hash} <- Record.digest(state.prompt),
           %{} = cert <-
             GuardrailEvidence.certificate(
               state.continuation_guardrail_policy,
               :input,
               hash,
               decision
             ) do
        {:ok, cert, decision}
      else
        nil -> decision
        error -> error
      end
    else
      {:ok, nil, :ok}
    end
  end

  defp check_input(state, guards),
    do: Capabilities.check_guardrails(%{state | guardrails: guards}, :input, state.prompt)

  defp supported(%{handoff_journal: %{}, continuation: pid}) when is_pid(pid), do: :ok

  defp supported(%{continuation: nil, execution_scope: scope}) do
    if ExecutionScope.durable?(scope),
      do: DurableCapabilities.reject(:handoff),
      else: :ok
  end

  defp supported(_), do: DurableCapabilities.reject(:handoff)

  defp available_step(%{run_step: step, max_steps: limit}) when step >= limit,
    do: {:error, {:max_steps_exceeded, limit}}

  defp available_step(_state), do: :ok

  defp authorize_host(%{on_handoff: nil}, _target, _data), do: :ok

  defp authorize_host(state, target, data),
    do: state.on_handoff.(target, Map.put(data, :run_id, state.run_id))

  defp successor(state, target, note, returns) do
    {next, guards} = activate(state, target)
    prefix = messages(state)
    presentation = presentation(state, prefix)
    presentation = %{presentation | origin_model: presentation.origin_model || state.model}

    limit =
      min(remaining(presentation), min(state.max_history_bytes, next.agent.max_history_bytes))

    view_limit = min(target.max_history_bytes, min(next.max_payload_bytes, div(limit, 2)))
    view = view(state, target, next.model, note, returns, view_limit)
    seed = seed(next.agent, view, state.run_id)

    with :ok <- Retention.check([seed], limit, :projection),
         :ok <- Retention.check(view, view_limit, :projection) do
      {:ok, set_history(%{next | prompt: view}, presentation, limit, [seed]), guards}
    end
  end

  # Also used to reconstruct the phase policies from sealed transfers. The
  # active agent runs its output validators before previous phases' policies.
  def activate(state, target) do
    agent = Config.definition!(target.agent)
    catalog = if state.handoff_journal, do: state.handoff_catalog.targets[target.id]
    guards = if catalog, do: catalog.rules, else: Capabilities.guardrails!(agent.capabilities)
    max_steps = min(state.max_steps, state.run_step + agent.max_steps)

    on_max_steps =
      if max_steps == state.max_steps and state.agent.on_max_steps == :final,
        do: :final,
        else: agent.on_max_steps

    agent = %{
      agent
      | output_validators: agent.output_validators ++ state.agent.output_validators,
        on_max_steps: on_max_steps
    }

    next = %{
      state
      | agent: agent,
        model: agent.model,
        settings: agent.model_settings,
        base_settings: agent.model_settings,
        tool_timeout: agent.tool_timeout,
        max_steps: max_steps,
        max_payload_bytes: min(state.max_payload_bytes, agent.max_payload_bytes),
        capabilities: agent.capabilities,
        attempt_context: nil,
        guardrails: state.guardrails ++ guards,
        tool_guardrail_stop: nil,
        model_request: nil,
        model_request_id: nil,
        request_messages: nil,
        prepared_tools: %{},
        prepared_output: nil,
        params: Loop.parameters(agent, []),
        pending_response: nil,
        output_name: nil,
        output_retries_used: 0,
        tool_retries: %{},
        handoff_target: target.id
    }

    next =
      if catalog do
        binding =
          GuardrailEvidence.bind_destination(
            HandoffJournal.target_data(target.id, catalog),
            state.continuation_guardrail_policy
          )

        %{
          next
          | handoff_catalog: catalog,
            continuation_guardrail_policy: binding,
            handoff_usage_limits: state.handoff_usage_limits ++ List.wrap(agent.usage_limits)
        }
      else
        %{next | usage_limits: agent.usage_limits}
      end

    {next, guards}
  end

  def restore_history(source, next, model, index, phase_limit) do
    {prefix, tail} = Enum.split(source.messages, index)
    presentation = %{presentation(source, prefix) | origin_model: model}
    limit = min(remaining(presentation), min(next.agent.max_history_bytes, phase_limit))
    view = next.handoff_journal["view"]
    messages = [seed(next.agent, view, source.run_id) | tail]

    with :ok <- Retention.check(messages, limit, :projection),
         do: {:ok, set_history(%{next | prompt: view}, presentation, limit, messages)}
  end

  defp presentation(%{handoff_history: nil} = state, prefix) do
    %__MODULE__{
      prefix: prefix,
      origin_index: state.first_new_message_index,
      history_limit: state.max_history_bytes,
      origin_agent: state.agent,
      origin_guardrail_policy: state.continuation_guardrail_policy
    }
  end

  defp presentation(state, prefix), do: %{state.handoff_history | prefix: prefix}

  defp remaining(presentation),
    do: max(0, presentation.history_limit - Retention.history_bytes(presentation.prefix))

  defp set_history(state, presentation, limit, messages) do
    %{
      state
      | handoff_history: presentation,
        max_history_bytes: limit,
        messages: messages,
        first_new_message_index: 1
    }
  end

  defp seed(agent, view, run_id) do
    %Request{
      run_id: run_id,
      parts: Config.static_instructions(agent.instructions) ++ [%Part.User{content: view}]
    }
  end

  def messages(%{handoff_history: nil, messages: messages}), do: messages
  def messages(state), do: state.handoff_history.prefix ++ tl(state.messages)

  def origin_index(%{handoff_history: nil} = state), do: state.first_new_message_index
  def origin_index(state), do: state.handoff_history.origin_index

  def history_limit(%{handoff_history: nil} = state), do: state.max_history_bytes
  def history_limit(state), do: state.handoff_history.history_limit

  def model(%{handoff_history: %{origin_model: %_{} = model}}), do: model
  def model(state), do: state.model

  def agent(%{handoff_history: %{origin_agent: %ExAgent{} = agent}}), do: agent
  def agent(state), do: state.agent

  def origin_guardrail_policy(%{handoff_history: %__MODULE__{} = history}),
    do: history.origin_guardrail_policy

  def origin_guardrail_policy(state), do: state.continuation_guardrail_policy

  # Hook projections can change the destination model. Check the actual model
  # before sending any attachments handed over to this phase.
  def check_images(%{handoff_target: nil}, _messages, _model), do: :ok

  def check_images(_state, messages, model) do
    if supports_images?(model) or not contains_user_part?(messages, &image?/1),
      do: :ok,
      else: {:error, {:unsupported, :handoff_image_input}}
  end

  def check_audio_input(%{handoff_target: nil}), do: :ok

  def check_audio_input(state) do
    messages = state.request_messages || state.messages

    if contains_user_part?(messages, &audio?/1) and
         not match?(%ModelProfile{supports_audio_input: true}, Model.profile(state.model)),
       do: {:error, {:unsupported, :handoff_audio_input}},
       else: :ok
  end

  defp view(state, target, model, note, returns, limit) do
    project_view(state.messages, target, model, returns, limit, 0, fn messages, text_bytes ->
      note =
        if note == "",
          do: "",
          else: "\n\nTransfer note: " <> String.byte_slice(note, 0, max(0, div(text_bytes, 4)))

      history = transcript(messages, max(0, text_bytes - byte_size(note)))
      String.byte_slice(history <> note, 0, max(0, text_bytes))
    end)
  end

  def delegation_prompt(messages, sharing, model, prompt) do
    limit = sharing.max_history_bytes

    if Retention.bytes(prompt) >= limit do
      prompt
    else
      # The parent has already appended the response that requested this call.
      messages =
        if is_struct(List.last(messages), Response), do: Enum.drop(messages, -1), else: messages

      view =
        project_view(messages, sharing, model, [], limit, byte_size(prompt), fn messages, bytes ->
          delegation_text(messages, sharing.history, prompt, bytes)
        end)

      if Retention.bytes(view) <= limit, do: view, else: prompt
    end
  end

  defp delegation_text(_messages, :none, prompt, _bytes), do: prompt

  defp delegation_text(messages, :transcript, prompt, bytes) do
    heading = "Conversation transcript\n"
    task = "\n\nSubtask\n"
    remaining = bytes - byte_size(heading) - byte_size(task) - byte_size(prompt)

    case transcript(messages, max(0, remaining)) do
      "" -> prompt
      history -> heading <> history <> task <> prompt
    end
  end

  defp project_view(messages, target, model, returns, limit, reserved, render_text) do
    user_parts =
      if Handoff.shares_attachments?(target),
        do: latest_user_parts(messages),
        else: []

    images =
      if target.share_images and supports_images?(model),
        do: Enum.filter(user_parts, &image?/1) ++ tool_images(returns),
        else: []

    audio = if target.share_audio, do: forwardable_audio(user_parts), else: []
    references = if target.share_file_references, do: FileReference.parts(user_parts), else: []
    attachments = take_attachments(images ++ audio ++ references, div(limit - reserved, 2))

    text_bytes =
      case attachments do
        [] -> limit - Retention.bytes("")
        _ -> limit - Retention.bytes([%{"type" => "text", "text" => ""} | attachments])
      end

    text = render_text.(messages, text_bytes)

    if attachments == [], do: text, else: [%{"type" => "text", "text" => text} | attachments]
  end

  defp transcript(_messages, 0), do: ""

  defp transcript(messages, limit) do
    messages
    |> Enum.map(fn
      %Response{} = response ->
        %{response | parts: Enum.reject(response.parts, &is_struct(&1, Part.ToolCall))}

      %Request{parts: parts} = request ->
        %{request | parts: Enum.map(parts, &transcript_part/1)}
    end)
    |> Transcript.render(max(256, limit))
    |> String.replace_invalid()
    |> String.byte_slice(0, limit)
  end

  defp transcript_part(%Part.ToolReturn{status: status} = part)
       when status not in [nil, :succeeded] do
    notice =
      case status do
        :validation_error -> "The tool arguments were rejected."
        :denied -> "The call was denied."
        :not_executed -> "The call did not run."
        :unknown -> "The call outcome is unknown."
        :deferred -> "The call is waiting for a result."
        :pending -> "The call is waiting for approval."
        _ -> "The call returned an error."
      end

    %{part | content: notice}
  end

  defp transcript_part(%Part.ToolReturn{content: %Content{parts: parts} = value} = part) do
    text = for %{"type" => "text", "text" => text} <- parts, do: text
    %{part | content: Enum.join(text ++ [Content.preview(value)], "\n")}
  end

  defp transcript_part(%Part.Retry{} = part),
    do: %{part | content: "The model was asked to correct its response."}

  defp transcript_part(%Part.User{content: parts} = user) when is_list(parts) do
    parts =
      Enum.map(parts, fn part ->
        if audio?(part), do: %{"type" => "text", "text" => "[audio attachment]"}, else: part
      end)

    %{user | content: parts}
  end

  defp transcript_part(part), do: part

  def latest_user_parts(messages) do
    user =
      messages
      |> Enum.reverse()
      |> Enum.find_value(fn
        %Request{parts: parts} -> Enum.find(Enum.reverse(parts), &Part.turn_input?/1)
        _ -> nil
      end)

    case user do
      %Part.User{content: items} when is_list(items) -> items
      _ -> []
    end
  end

  def audio_parts(content) when is_list(content), do: Enum.filter(content, &audio?/1)
  def audio_parts(_), do: []

  def forwardable_audio(content) do
    Enum.map(audio_parts(content), &Map.drop(&1, ["filename", :filename]))
  end

  defp audio?(part) when is_map(part) and not is_struct(part) do
    case {part["type"] || part[:type], part["media_type"] || part[:media_type]} do
      {type, <<prefix::binary-size(6), _::binary>>} when type in ["file", :file] ->
        String.downcase(prefix, :ascii) == "audio/"

      _ ->
        false
    end
  end

  defp audio?(_), do: false

  defp contains_user_part?(messages, match?) do
    Enum.any?(messages, fn
      %Request{parts: parts} ->
        Enum.any?(parts, fn
          %Part.User{content: items} when is_list(items) -> Enum.any?(items, match?)
          _ -> false
        end)

      _ ->
        false
    end)
  end

  defp tool_images(returns) do
    for %Part.ToolReturn{
          status: :succeeded,
          payload_omitted: nil,
          content: %Content{parts: parts}
        } <-
          returns,
        image <- parts,
        image?(image),
        do: image
  end

  defp image?(%{"type" => type}), do: type in ["image", "image_url"]
  defp image?(%{type: type}), do: type in [:image, :image_url, "image", "image_url"]
  defp image?(_), do: false

  defp take_attachments(attachments, budget) do
    {selected, _remaining} =
      Enum.reduce(attachments, {[], budget}, fn attachment, {selected, remaining} ->
        size = Retention.bytes(attachment)

        if size <= remaining,
          do: {[attachment | selected], remaining - size},
          else: {selected, remaining}
      end)

    Enum.reverse(selected)
  end

  defp supports_images?(model),
    do: match?(%ModelProfile{supports_image_input: true}, Model.profile(model))
end
