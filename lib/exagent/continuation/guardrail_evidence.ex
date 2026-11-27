defmodule ExAgent.Continuation.GuardrailEvidence do
  @moduledoc false

  alias ExAgent.{Guardrail, Message}
  alias ExAgent.Continuation.{Approval, Deferral, Frame, HandoffJournal, Outcome, Record}
  alias ExAgent.Continuation.Capabilities, as: DurableCapabilities
  alias ExAgent.Message.Part.ToolReturn
  alias ExAgent.Run.Capabilities
  alias ExAgent.Store.FollowUps

  @late_stages [:stream, :tool_input, :tool_output, :output]
  @stream_veto %{"status" => "failed", "data" => %{"local_guardrail" => "stream"}}
  @tool_stages [:tool_input, :tool_output]
  @changed {:error, :continuation_guardrail_policy_changed}
  @invalid {:error, :invalid_continuation_guardrail_evidence}

  def support(agent, rules, config) do
    support(agent, rules, nil, config, 16)
  end

  defp support(agent, rules, inherited, config, remaining) do
    classifier = Enum.find(rules, &is_struct(&1, ExAgent.Classifier.Guard))
    tool_rule = inherited || Enum.find(rules, &(&1.stage in @tool_stages))

    cond do
      classifier ->
        DurableCapabilities.check(:classifier_guard, :agent, classifier.stage)

      tool_rule && Enum.any?(agent.tools, & &1.delegation) ->
        DurableCapabilities.check(:guarded_delegation, :agent, tool_rule.stage)

      tool_rule && config[:rehydrate_tools] ->
        DurableCapabilities.check(:guarded_rehydration, :agent, tool_rule.stage)

      remaining == 0 and agent.handoffs != [] ->
        DurableCapabilities.reject(:handoff)

      true ->
        with :ok <- DurableCapabilities.guardrails(rules, :agent) do
          Enum.reduce_while(agent.handoffs, :ok, fn %{agent: child}, :ok ->
            child_rules = Capabilities.guardrails!(child.capabilities)

            case support(child, child_rules, tool_rule, config, remaining - 1) do
              :ok -> {:cont, :ok}
              error -> {:halt, error}
            end
          end)
        end
    end
  end

  def guarded?(rules), do: Enum.any?(rules, &(&1.stage in @late_stages))

  # The host's existing versioned policy reference covers code and captured
  # configuration. The ordered names/stages also catch inventory changes.
  def bind(rules, policy) do
    if guarded?(rules) do
      inventory = inventory(rules)
      {:ok, fingerprint} = Record.digest([1, policy, inventory])
      %{"version" => 1, "rules" => inventory, "fingerprint" => fingerprint}
    end
  end

  def destination([], _policy), do: nil
  def destination(rules, policy), do: %{"policy" => policy, "rules" => inventory(rules)}

  defp inventory(rules) do
    Enum.map(rules, fn
      %{stage: :stream, name: name, window: %{max_bytes: bytes, max_ms: ms}} ->
        ["stream", name, bytes, ms]

      rule ->
        [Atom.to_string(rule.stage), rule.name]
    end)
  end

  def destination?(descriptor) do
    Record.exact?(descriptor, ~w(policy rules)) and Record.reference?(descriptor["policy"]) and
      descriptor["rules"] != [] and rules?(descriptor["rules"])
  end

  # Previous stream, tool and output checks remain in order. Input is checked only
  # when entering the phase that declared it.
  def bind_destination(%{"guardrail_policy" => descriptor} = transfer, previous) do
    inherited = Enum.reject(previous["rules"] || [], &(hd(&1) == "input"))

    {:ok, fingerprint} =
      Record.digest([2, previous["fingerprint"], transfer["fingerprint"], descriptor])

    %{"rules" => inherited ++ descriptor["rules"], "fingerprint" => fingerprint}
  end

  def bind_destination(_, previous), do: previous

  def active_binding(frame) do
    Enum.reduce(
      frame["handoff"]["transfers"] || [],
      frame["guardrail_policy"],
      &bind_destination/2
    )
  end

  def verify(rules, policy, frame) do
    binding = bind(rules, policy)
    if binding === frame["guardrail_policy"], do: {:ok, binding}, else: @changed
  end

  def put(frame, nil), do: frame
  def put(frame, binding), do: Map.put(frame, "guardrail_policy", binding)

  def active?(%{continuation_guardrail_policy: binding}, stage), do: stage?(binding, stage)
  def stage?(nil, _stage), do: false
  def stage?(%{"rules" => rules}, stage), do: Enum.any?(rules, &(hd(&1) == Atom.to_string(stage)))

  def unreviewed_reconciled_response?(record) do
    frame = record["execution"]["progress"]["runtime"]
    binding = active_binding(frame)

    frame["cursor"] == "response" and
      (stage?(binding, :stream) or stage?(binding, :output)) and
      reconciled_response?(record)
  end

  # At the root response cursor, the last outcome write supplied the current
  # response. A later claim or recovery can leave that cursor unchanged.
  defp reconciled_response?(record) do
    run_id = record["execution"]["run_id"]

    latest =
      record["receipts"]
      |> Map.values()
      |> Enum.filter(&(&1["run_id"] == run_id and &1["operation"] in ~w(outcome reconcile_model)))
      |> Enum.max_by(& &1["revision"], fn -> nil end)

    match?(%{"operation" => "reconcile_model"}, latest)
  end

  def frame?(%{"guardrail_policy" => binding, "children" => _}),
    do: binding?(binding)

  def frame?(frame), do: not Map.has_key?(frame, "guardrail_policy")

  defp binding?(binding) do
    Record.exact?(binding, ~w(version rules fingerprint)) and
      binding["version"] === 1 and Outcome.hash?(binding["fingerprint"]) and
      rules?(binding["rules"]) and
      Enum.any?(binding["rules"], &(hd(&1) != "input"))
  end

  defp rules?(rules) do
    is_list(rules) and
      Enum.all?(rules, fn
        ["stream", name, bytes, ms] ->
          Guardrail.identifier?(name) and Guardrail.stream_limits?(bytes, ms)

        [stage, name] ->
          stage in ~w(input tool_input tool_output output) and Guardrail.identifier?(name)

        _ ->
          false
      end)
  end

  def preserve(_, :delete, _), do: :ok
  def preserve(_, _, "start"), do: :ok

  def preserve(previous, current, operation) do
    before = previous["execution"]["progress"]
    after_progress = current["execution"]["progress"]

    if before["runtime"]["guardrail_policy"] === after_progress["runtime"]["guardrail_policy"] and
         (operation == "finish" or
            (before["guardrail_terminal"] === after_progress["guardrail_terminal"] and
               before["turn_failure"] === after_progress["turn_failure"])),
       do: :ok,
       else: @invalid
  end

  def certificate(binding, stage, hash, :ok),
    do: certificate(binding, stage, hash, %{"decision" => "allow"})

  def certificate(binding, stage, hash, {:error, {:guardrail_tripped, name, stage, info}}),
    do:
      certificate(binding, stage, hash, %{
        "decision" => "tripwire",
        "name" => name,
        "info" => info
      })

  def certificate(binding, stage, hash, {:error, {:capability_failed, Guardrail, stage, _}}),
    do: certificate(binding, stage, hash, %{"decision" => "check_failed"})

  def certificate(
        binding,
        :tool_output,
        hash,
        {:error, :continuation_guardrail_control_unconfirmed}
      ),
      do: certificate(binding, :tool_output, hash, %{"decision" => "unconfirmed"})

  def certificate(binding, :tool_output, hash, :omitted),
    do: certificate(binding, :tool_output, hash, %{"decision" => "omitted"})

  def certificate(binding, stage, hash, %{"decision" => _} = verdict) do
    Map.merge(verdict, %{
      "stage" => Atom.to_string(stage),
      "policy_hash" => binding["fingerprint"],
      "value_hash" => hash
    })
  end

  def certificate(_binding, _stage, _hash, _other), do: nil

  def failure(%{"decision" => "tripwire", "name" => name, "info" => info, "stage" => stage}),
    do: {:guardrail_tripped, name, stage_atom(stage), info}

  def failure(%{"decision" => "check_failed", "stage" => stage}),
    do: {:capability_failed, Guardrail, stage_atom(stage), :guardrail_check_failed}

  def failure(%{"decision" => "unconfirmed"}), do: :continuation_guardrail_control_unconfirmed
  def failure(_), do: nil

  defp effect_failure(effect) do
    case effect["outcome"]["data"] do
      %{"guardrail" => cert} -> failure(cert)
      _ -> nil
    end
  end

  def dispatch_allowed?(execution) do
    is_nil(HandoffJournal.input_failure(execution["progress"]["runtime"]["handoff"])) and
      not Enum.any?(execution["effects"], fn {_, effect} -> effect_failure(effect) end)
  end

  defp stage_atom("input"), do: :input
  defp stage_atom("stream"), do: :stream
  defp stage_atom("tool_input"), do: :tool_input
  defp stage_atom("tool_output"), do: :tool_output
  defp stage_atom("output"), do: :output

  defp certificate?(cert, binding, stage) do
    fields = ~w(stage policy_hash value_hash decision)

    stage?(binding, stage) and is_map(cert) and cert["stage"] == Atom.to_string(stage) and
      cert["policy_hash"] === binding["fingerprint"] and Outcome.hash?(cert["value_hash"]) and
      case cert["decision"] do
        "tripwire" ->
          Record.exact?(cert, fields ++ ~w(name info)) and
            named_rule?(binding["rules"], cert["stage"], cert["name"]) and
            (is_nil(cert["info"]) or Guardrail.identifier?(cert["info"]))

        decision ->
          Record.exact?(cert, fields) and
            (decision in ~w(allow check_failed) or
               (stage == :tool_output and decision in ~w(unconfirmed omitted)))
      end
  end

  defp named_rule?(rules, stage, name),
    do: Enum.any?(rules, &match?([^stage, ^name | _], &1))

  def argument_certificate?(cert, binding, args) do
    certificate?(cert, binding, :tool_input) and Record.digest(args) == {:ok, cert["value_hash"]}
  end

  def handoff_input_certificate?(cert, binding, view_hash),
    do: certificate?(cert, binding, :input) and cert["value_hash"] === view_hash

  def tool_certificate(state, stage, part, decision) do
    {:ok, hash} = Outcome.hash(part)
    certificate(state.continuation_guardrail_policy, stage, hash, decision)
  end

  def unchecked_return(state, part, raw_hash) do
    decision =
      if part.payload_omitted,
        do: :omitted,
        else: {:error, :continuation_guardrail_control_unconfirmed}

    certificate(state.continuation_guardrail_policy, :tool_output, raw_hash, decision)
  end

  # Earlier Frame3 records used a fixed notice without the flag and mapped a
  # withheld success to tool_error. Keep accepting their original evidence.
  defp withheld?(%ToolReturn{content_withheld: false, status: status} = part) do
    status != :succeeded and %{ToolReturn.withhold(part) | content_withheld: false} === part
  end

  defp withheld?(%ToolReturn{} = part), do: ToolReturn.withhold(part) === part

  def reconciled_phase(execution),
    do:
      if(stage?(active_binding(execution["progress"]["runtime"]), :tool_output),
        do: "raw",
        else: "final"
      )

  def valid_execution?(execution) do
    progress = execution["progress"]
    frame = progress["runtime"]
    origin = frame["guardrail_policy"]
    terminal = progress["guardrail_terminal"]

    cond do
      origin || frame["handoff"]["guardrail_catalog"] ->
        Frame.validate(frame) == :ok and
          valid_origin?(execution, origin) and
          rejected_handoff_position?(execution, frame) and
          valid_effects?(execution, frame, origin) and
          terminal?(execution, terminal, active_binding(frame))

      true ->
        not (is_map(frame) and Map.has_key?(frame, "guardrail_policy")) and
          terminal?(execution, nil, nil) and not Map.has_key?(progress, "guardrail_terminal") and
          Enum.all?(execution["effects"], fn {_, effect} -> unbound_effect?(effect) end)
    end
  end

  defp valid_origin?(_, nil), do: true

  defp valid_origin?(execution, binding),
    do: Record.digest([1, execution["policy"], binding["rules"]]) == {:ok, binding["fingerprint"]}

  defp rejected_handoff_position?(execution, frame) do
    journal = frame["handoff"]

    if HandoffJournal.input_failure(journal) do
      step = List.last(journal["transfers"])["step"]

      frame["run_step"] === step and is_nil(frame["model_request_id"]) and
        frame["cursor"] in ~w(request finish) and
        Enum.all?(execution["effects"], fn
          {_, %{"intent" => %{"kind" => "model", "payload" => %{"step" => request_step}}}} ->
            Record.positive?(request_step) and request_step <= step

          _ ->
            true
        end)
    else
      true
    end
  end

  defp valid_effects?(execution, frame, origin) do
    phases =
      Enum.reduce(frame["handoff"]["transfers"] || [], [], fn
        %{"guardrail_policy" => _} = entry, phases ->
          previous = if phases == [], do: origin, else: elem(hd(phases), 1)
          [{entry["step"], bind_destination(entry, previous)} | phases]

        _, phases ->
          phases
      end)

    steps =
      if phases != [] do
        for {_, %{"intent" => %{"kind" => "model", "call_id" => id, "payload" => payload}}} <-
              execution["effects"],
            into: %{},
            do: {{payload["run_id"], id}, payload["step"]}
      end

    Enum.all?(execution["effects"], fn
      {id, %{"outcome" => @stream_veto}} ->
        request = frame["model_request_id"]

        is_binary(request) and id == model_effect_id(frame) and
          match?(
            %{"stream" => _, "request_id" => ^request},
            execution["progress"]["guardrail_terminal"]
          )

      {_, %{"intent" => %{"kind" => "tool", "payload" => payload}} = effect} when phases != [] ->
        step = steps[{payload["run_id"], payload["model_request_id"]}]

        Record.positive?(step) and step <= frame["run_step"] and
          effect?(
            execution,
            effect,
            Enum.find_value(phases, origin, fn {boundary, binding} ->
              if step > boundary, do: binding
            end)
          )

      {_, effect} ->
        effect?(execution, effect, origin)
    end)
  end

  defp unbound_effect?(effect) do
    not Map.has_key?(effect["intent"]["payload"], "guardrail_input") and
      effect["outcome"] != @stream_veto and
      not match?(%{"guardrail" => _}, effect["outcome"]["data"])
  end

  defp effect?(_, effect, nil), do: unbound_effect?(effect)

  defp effect?(
         execution,
         %{"intent" => %{"kind" => "tool", "payload" => payload} = intent} = effect,
         binding
       ) do
    data = effect["outcome"]["data"]
    cert = data["guardrail"]

    case payload["phase"] do
      "dispatch" ->
        input = payload["guardrail_input"]

        input_ok =
          if stage?(binding, :tool_input) do
            argument_certificate?(input, binding, payload["args"]) and
              input["decision"] == "allow" and
              approved?(execution, intent, input)
          else
            is_nil(input)
          end

        input_ok and valid_dispatch_outcome?(effect, data) and
          if data["phase"] == "final" and stage?(binding, :tool_output),
            do: certified_outcome?(data, binding, :tool_output),
            else: is_nil(cert)

      "pre_dispatch" ->
        is_nil(payload["guardrail_input"]) and
          (is_nil(cert) or
             (certified_outcome?(data, binding, :tool_input) and not is_nil(failure(cert)) and
                approved?(execution, intent, cert)))

      _ ->
        false
    end
  end

  defp effect?(_, %{"intent" => %{"kind" => "model", "payload" => payload}} = effect, _) do
    not Map.has_key?(payload, "guardrail_input") and
      (is_nil(effect["outcome"]) or Outcome.model_valid?(effect["outcome"]["data"]))
  end

  defp valid_dispatch_outcome?(%{"state" => "running", "outcome" => nil}, _), do: true

  defp valid_dispatch_outcome?(_, data),
    do: Outcome.valid?(data) or Outcome.deferred?(data) or Outcome.supplied?(data)

  defp certified_outcome?(data, binding, stage) do
    cert = data["guardrail"]
    control = data["control"]

    certificate?(cert, binding, stage) and is_map(control) and
      (is_nil(failure(cert)) or control === %{"retry" => false, "fatal" => true})
  end

  defp approved?(execution, intent, cert) do
    payload = intent["payload"]
    run = payload["run_id"]
    request = payload["model_request_id"]
    {:ok, hash} = Record.digest([run, request, "approval", intent["call_id"]])

    case execution["progress"]["approvals"]["approval-" <> hash] do
      nil ->
        true

      approval ->
        Approval.approved?(approval) and
          Record.digest(Approval.approved_args(approval)) == {:ok, cert["value_hash"]}
    end
  end

  def finalize?(previous, outcome, part) do
    case outcome["data"]["guardrail"] do
      nil ->
        true

      %{"stage" => "tool_output"} = cert ->
        match?(%ToolReturn{}, part) and Atom.to_string(part.status) === outcome["status"] and
          Outcome.hash(part) == {:ok, outcome["data"]["result_hash"]} and
          case cert["decision"] do
            "allow" ->
              true

            "omitted" ->
              not is_nil(part.payload_omitted) and is_nil(part.content)

            "unconfirmed" ->
              withheld?(part) and cert["value_hash"] === previous["data"]["raw_hash"]

            _ ->
              withheld?(part)
          end

      _ ->
        false
    end
  end

  def reject_call?(outcome, intent, frame) do
    case outcome["data"]["guardrail"] do
      nil ->
        true

      %{"stage" => "tool_input"} ->
        part = Frame.outcome(Frame.node(frame, intent["payload"]["run_id"]), intent["call_id"])

        match?(%ToolReturn{status: :not_executed}, part) and
          Outcome.hash(part) == {:ok, outcome["data"]["result_hash"]}

      _ ->
        false
    end
  end

  def output_hash(value) do
    :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  def output_terminal(execution, verdict) do
    frame = execution["progress"]["runtime"]
    data = model_outcome(execution, frame)

    %{
      "output" => verdict,
      "request_id" => frame["model_request_id"],
      "response_hash" => data["response_hash"]
    }
  end

  def handoff_input_terminal(execution) do
    journal = execution["progress"]["runtime"]["handoff"]

    if HandoffJournal.input_failure(journal),
      do: %{"handoff_input" => List.last(journal["transfers"])["request_id"]}
  end

  def tool_failure(execution, run, request) do
    execution["effects"]
    |> Enum.filter(fn {_, effect} ->
      intent = effect["intent"]["payload"]

      intent["run_id"] == run and intent["model_request_id"] == request and
        not is_nil(effect_failure(effect))
    end)
    |> Enum.min_by(&elem(&1, 0), fn -> nil end)
    |> case do
      nil -> nil
      {id, _} -> %{"effect_id" => id}
    end
  end

  # A tripwire stops a locally owned request. Settle only that open model
  # intent in the same CAS that records the failure and refunds the budget.
  def settle_stream(record, %{
        "guardrail_terminal" => %{"stream" => _, "request_id" => request},
        "runtime" => frame
      })
      when is_map(frame) do
    before = record["execution"]["progress"]["runtime"]
    id = model_effect_id(before)
    effect = record["execution"]["effects"][id]

    if before["model_request_id"] === request and
         frame === %{before | "cursor" => "finish", "scope" => frame["scope"]} do
      cond do
        before["cursor"] == "request" and effect["state"] == "running" ->
          settled = %{effect | "state" => "confirmed", "outcome" => @stream_veto}
          {:ok, put_in(record, ["execution", "effects", id], settled)}

        unreviewed_reconciled_response?(record) and confirmed_model_response?(effect) ->
          {:ok, record}

        true ->
          @invalid
      end
    else
      @invalid
    end
  end

  def settle_stream(record, _progress), do: {:ok, record}

  def finish_state(record, progress, snapshot) do
    execution = record["execution"]
    binding = active_binding(progress["runtime"])
    terminal = progress["guardrail_terminal"]

    state =
      case {terminal, progress["turn_failure"]} do
        {%{"output" => %{"decision" => "allow"}}, nil} ->
          "completed"

        {nil, nil} ->
          "completed"

        _ ->
          "failed"
      end

    if terminal?(%{execution | "state" => state, "progress" => progress}, terminal, binding) and
         (state != "completed" or dispatch_allowed?(execution)) and
         (state != "failed" or
            rejected_snapshot?(record["snapshot"], snapshot, progress["runtime"])) do
      {:ok, state}
    else
      @invalid
    end
  end

  defp terminal?(%{"progress" => %{"turn_failure" => "settled", "runtime" => frame}} = e, nil, _) do
    e["state"] == "failed" and frame["frame_version"] == 3 and frame["cursor"] == "finish" and
      can_settle_failed_turn?(e)
  end

  defp terminal?(execution, nil, binding) do
    execution["state"] != "failed" and
      not Map.has_key?(execution["progress"], "turn_failure") and
      (execution["state"] != "completed" or
         (not stage?(binding, :output) and is_nil(handoff_input_terminal(execution))))
  end

  defp terminal?(execution, terminal, binding) do
    frame = execution["progress"]["runtime"]

    frame["cursor"] == "finish" and not is_nil(binding) and
      not Map.has_key?(execution["progress"], "turn_failure") and
      execution["state"] in ~w(completed failed) and Deferral.count(execution) == 0 and
      case terminal do
        %{"stream" => cert, "request_id" => request} ->
          effect = execution["effects"][model_effect_id(frame)]
          payload = effect["intent"]["payload"]

          Record.exact?(terminal, ~w(stream request_id)) and execution["state"] == "failed" and
            certificate?(cert, binding, :stream) and not is_nil(failure(cert)) and
            request === frame["model_request_id"] and effect["intent"]["call_id"] === request and
            effect["intent"]["kind"] == "model" and payload["run_id"] === frame["run_id"] and
            payload["step"] === frame["run_step"] and effect["state"] == "confirmed" and
            (effect["outcome"] === @stream_veto or confirmed_model_response?(effect))

        %{"output" => cert, "request_id" => id, "response_hash" => hash} ->
          data = model_outcome(execution, frame)

          Record.exact?(terminal, ~w(output request_id response_hash)) and
            certificate?(cert, binding, :output) and id === frame["model_request_id"] and
            Outcome.hash?(hash) and hash === data["response_hash"] and
            data["state_available"] === true and
            execution["state"] == "completed" == (cert["decision"] == "allow")

        %{"effect_id" => id} ->
          effect = execution["effects"][id]
          payload = effect["intent"]["payload"]

          Record.exact?(terminal, ~w(effect_id)) and execution["state"] == "failed" and
            effect["state"] == "confirmed" and payload["run_id"] === frame["run_id"] and
            payload["model_request_id"] === frame["model_request_id"] and
            not is_nil(effect_failure(effect))

        %{"handoff_input" => _} ->
          execution["state"] == "failed" and terminal === handoff_input_terminal(execution)

        _ ->
          false
      end
  end

  defp model_outcome(execution, frame) do
    execution["effects"][model_effect_id(frame)]["outcome"]["data"]
  end

  defp confirmed_model_response?(%{
         "state" => "confirmed",
         "outcome" => %{"status" => "succeeded", "data" => %{"state_available" => true} = data}
       }),
       do: Outcome.model_valid?(data)

  defp confirmed_model_response?(_), do: false

  defp model_effect_id(frame) do
    run = frame["run_id"]
    request = frame["model_request_id"]
    {:ok, hash} = Record.digest([run, request, "model", request])
    "model-" <> hash
  end

  def can_settle_failed_turn?(%{"effects" => effects} = e) do
    # A consumed follow-up can fail before the first request is admitted.
    ref = FollowUps.from_run_id(e["run_id"])

    (map_size(effects) > 0 or (is_binary(ref) and ref == e["request_id"])) and
      not Record.unresolved?(e) and Deferral.count(e) == 0
  end

  defp rejected_snapshot?(previous, current, frame) do
    with {:ok, original} <- Message.from_json(previous["message_history"]),
         {:ok, saved} <- Message.from_json(current["message_history"]),
         true <- saved === Enum.take(original, frame["first_new_message_index"]) do
      MapSet.subset?(
        MapSet.new(current["accepted_rows"] || []),
        MapSet.new(previous["accepted_rows"] || [])
      )
    else
      _ -> false
    end
  end
end
