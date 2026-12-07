defmodule ExAgent.Continuation.Retry do
  @moduledoc false
  require Logger

  alias ExAgent.Continuation.{
    Capabilities,
    Deferral,
    Frame,
    Outcome,
    Record,
    ToolEvidence,
    Transition
  }

  alias ExAgent.MCP.Input

  @fields ~w(retry_version original_effect_id new_effect_id node_id kind request_id new_request_id idempotency_key intent_hash actor_id at operation_id authorized_revision)
  @input_fields ~w(deferred_hash input_responses) ++ @fields
  @binding ~w(version record_id revision run_id node_id effect_id intent_hash)

  def plans(execution), do: Map.get(execution["progress"], "effect_retries", %{})
  def key?(key), do: Record.text?(key) and Regex.match?(~r/\A[\x21-\x7e]+\z/, key)

  def literal_uncertain?(effect),
    do:
      is_map(effect) and
        (effect["state"] == "running" or effect["outcome"]["status"] == "unknown")

  def retired?(execution, id), do: Map.has_key?(plans(execution), id)

  def active_uncertain?(execution, id, effect),
    do: literal_uncertain?(effect) and not retired?(execution, id)

  def active_id(execution, id) do
    case plans(execution)[id] do
      nil -> id
      plan -> active_id(execution, plan["new_effect_id"])
    end
  end

  def canonical_id(execution, id) do
    case Enum.find(plans(execution), fn {_, plan} -> plan["new_effect_id"] == id end) do
      nil -> id
      {original, _} -> canonical_id(execution, original)
    end
  end

  def incoming(execution, id) do
    Enum.find_value(plans(execution), fn {_, plan} -> if plan["new_effect_id"] == id, do: plan end)
  end

  def binding(record, id) do
    with {:ok, node, _} <- location(record["execution"], id),
         {:ok, hash} <- Record.digest(record["execution"]["effects"][id]["intent"]) do
      {:ok,
       %{
         version: 1,
         record_id: record["record_id"],
         revision: record["revision"],
         run_id: record["execution"]["run_id"],
         node_id: node,
         effect_id: id,
         intent_hash: hash
       }}
    end
  end

  # A run a cancel or expire closed takes evidence, never a new attempt.
  def bindings(record) do
    if Record.closing(record) do
      []
    else
      for {id, effect} <- record["execution"]["effects"],
          supported(record, effect) == :ok,
          retryable?(record["execution"], id, effect),
          {:ok, binding} <- [binding(record, id)],
          do: binding
    end
  end

  defp retryable?(execution, id, effect) do
    execution["state"] == "uncertain" and active_uncertain?(execution, id, effect) and
      not reconcile_only?(effect) and retry_position?(execution, id, effect) and
      (effect["intent"]["kind"] != "model" or request_available?(execution, effect))
  end

  defp supported(record, %{"intent" => %{"kind" => "model"}}),
    do: Capabilities.check(:model_retry, Capabilities.record_frame(record))

  # Structural journals certify read retry only at a pending dispatch. Frame 3
  # can also retry a recorded unknown read return in the normal manual path.
  defp supported(record, %{
         "state" => "running",
         "intent" => %{"kind" => "tool", "payload" => %{"effect" => "read"}}
       }),
       do: Capabilities.check(:read_retry, Capabilities.record_frame(record))

  defp supported(record, _),
    do: Capabilities.check(:write_retry, Capabilities.record_frame(record))

  defp retry_position?(
         execution,
         id,
         %{
           "intent" => %{
             "call_id" => call,
             "payload" =>
               %{"effect" => "read", "run_id" => run, "model_request_id" => request} = payload
           }
         } = effect
       ) do
    root = execution["progress"]["runtime"]
    frame = Frame.node(root, run)

    read_dispatch?(effect) and frame["cursor"] == "batch" and
      frame["model_request_id"] == request and
      frame["selected_tools"][payload["tool_name"]] === payload["schema_hash"] and
      if root["frame_version"] in [10, 11] do
        batch = root["tool_batches"][ToolEvidence.key(run, request)]

        root["children"][run]["status"] == "running" and
          root["frontier"]["reason"] != "fatal" and
          not Map.has_key?(root["flow"]["failures"] || %{}, Frame.branch_id11(root, run)) and
          match?(%{"state" => "dispatching", "source" => %{"id" => ^id}}, batch["calls"][call])
      else
        true
      end
  end

  defp retry_position?(
         %{"progress" => %{"runtime" => %{"frame_version" => 11} = root}},
         _id,
         %{"intent" => %{"call_id" => request, "payload" => %{"run_id" => run}}}
       ) do
    root["flow"]["phase"] == "running" and
      root["frontier"]["reason"] != "fatal" and
      not Map.has_key?(root["flow"]["failures"], Frame.branch_id11(root, run)) and
      match?(
        %{
          "status" => "running",
          "frame" => %{"cursor" => "request", "model_request_id" => ^request}
        },
        root["children"][run]
      )
  end

  defp retry_position?(_, _, _), do: true

  defp reconcile_only?(effect) do
    payload = effect["intent"]["payload"]
    payload["reconcile_only"] === true or payload["reconcile"] === true
  end

  defp read_dispatch?(effect) do
    intent = effect["intent"]

    intent["kind"] == "tool" and intent["payload"]["phase"] == "dispatch" and
      ToolEvidence.effect_class(intent["payload"]) == :read and not Deferral.deferred?(effect)
  end

  defp retry_mode(effect, accepted?) when accepted? in [nil, false, true] do
    cond do
      read_dispatch?(effect) -> {:ok, false}
      accepted? === true -> {:ok, true}
      true -> {:error, :invalid_effect_retry}
    end
  end

  defp retry_mode(_, _), do: {:error, :invalid_effect_retry}

  defp retry_mode_valid?(effect, false), do: read_dispatch?(effect)
  defp retry_mode_valid?(effect, true), do: not read_dispatch?(effect)
  defp retry_mode_valid?(_, _), do: false

  # Each refusal keeps the public {:error, :invalid_effect_retry}. The first
  # failed check is logged at debug level with a fixed reason, never a value.
  def command_payload(record, binding, key, operation_id, accepted?) do
    with {:ok, binding} <- ExAgent.Tool.JSON.normalize(binding),
         {:binding, true} <-
           {:binding, Record.exact?(binding, @binding) and binding["version"] == 1},
         {:binding, true} <-
           {:binding,
            binding["record_id"] == record["record_id"] and
              binding["run_id"] == record["execution"]["run_id"]},
         {:effect, effect} when is_map(effect) <-
           {:effect, record["execution"]["effects"][binding["effect_id"]]},
         :ok <- supported(record, effect),
         {:accept_duplicate_risk, {:ok, accepts_risk}} <-
           {:accept_duplicate_risk, retry_mode(effect, accepted?)},
         {:ok, node, request} <- location(record["execution"], binding["effect_id"]),
         {:binding, true} <- {:binding, node == binding["node_id"]},
         {:reconcile_only, false} <- {:reconcile_only, reconcile_only?(effect)},
         {:intent, true} <-
           {:intent, Record.digest(effect["intent"]) == {:ok, binding["intent_hash"]}},
         original_key = effect["intent"]["payload"]["idempotency_key"],
         key = if(is_nil(key), do: original_key, else: key),
         {:idempotency_key, true} <- {:idempotency_key, key?(key)},
         {:idempotency_key_mismatch, true} <-
           {:idempotency_key_mismatch,
            is_nil(original_key) or original_key === key or
              Map.has_key?(record["receipts"], operation_id)},
         {:ok, digest} <- Record.digest([record["record_id"], binding["effect_id"], operation_id]),
         kind = effect["intent"]["kind"],
         new_request = if(kind == "model", do: "model-retry-" <> digest),
         {:ok, model_hash} <- Record.digest([node, new_request, "model", new_request]) do
      {:ok,
       %{
         "binding" => binding,
         "accept_duplicate_risk" => accepts_risk,
         "idempotency_key" => key,
         "request_id" => request,
         "new_request_id" => new_request,
         "new_effect_id" =>
           if(kind == "model", do: "model-" <> model_hash, else: "tool-retry-" <> digest)
       }}
    else
      {:error, :unsupported_operation} = error -> error
      {check, _} when is_atom(check) -> refuse(check)
      _ -> refuse(:binding)
    end
  end

  @refusals %{
    binding: "the binding does not match a retryable effect of this record",
    effect: "the binding names no recorded effect",
    accept_duplicate_risk:
      "a model effect or an unconfirmed write requires accept_duplicate_risk: true",
    reconcile_only: "the effect can only be reconciled",
    intent: "the effect intent changed since the binding was read",
    idempotency_key:
      ":idempotency_key is missing or malformed; when the original attempt recorded no key, " <>
        "pass a nonsecret visible-ASCII key of at most 512 bytes",
    idempotency_key_mismatch: "the supplied :idempotency_key differs from the recorded key"
  }

  @doc false
  def refusals, do: Map.keys(@refusals)

  @doc false
  def refuse(check) do
    reason = Map.get(@refusals, check, @refusals.binding)
    Logger.debug("ExAgent.Continuation.retry_effect/4 refused: " <> reason)
    {:error, :invalid_effect_retry}
  end

  def preflight(%{"key" => [_, "agent", id]} = record, command, opts, store) do
    binding = command["payload"]["binding"]

    case record["execution"]["effects"][binding["effect_id"]] do
      %{"intent" => %{"kind" => "model"}} ->
        preflight_model(record, command, binding, opts, store, id)

      _ ->
        :ok
    end
  end

  defp preflight_model(record, command, binding, opts, store, id) do
    key = {store.namespace, :agent, id}

    # Restore the exact projected retry, including its plan and receipt. Use
    # the last confirmed Store time here; the CAS supplies the live time.
    with {:ok, %{record: candidate, replayed: false}} <-
           Transition.apply(record, key, binding["revision"], command, record["updated_at"]),
         {:ok, agent, config} <-
           ExAgent.Continuation.effect_binding(record, binding["effect_id"], opts, store),
         :ok <- request_headroom(record["execution"]["progress"]["runtime"], binding["node_id"]) do
      ExAgent.Run.Restore.validate_model_retry(
        agent,
        candidate,
        config,
        binding["node_id"],
        binding["effect_id"]
      )
    else
      {:ok, %{replayed: true}} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :invalid_effect_retry}
    end
  end

  defp request_headroom(frame, run_id) do
    scope = frame["scope"]
    %{request_count: count} = ExAgent.Continuation.ScopeLedger.counts(scope, run_id)
    node = Frame.node(frame, run_id)
    usage = node["limits"]["usage"] || frame["authority"][run_id]["usage"]
    limit = usage["request_limit"]
    parent = scope["nodes"][run_id]["parent_run_id"]

    cond do
      is_integer(limit) and count >= limit -> {:error, {:usage_limit_exceeded, :requests, count}}
      parent -> request_headroom(frame, parent)
      true -> :ok
    end
  end

  def authorize(record, payload, actor, now, operation_id) do
    binding = payload["binding"]
    effect = record["execution"]["effects"][binding["effect_id"]]

    with true <-
           Record.exact?(
             payload,
             ~w(binding accept_duplicate_risk idempotency_key request_id new_request_id new_effect_id)
           ),
         true <- Record.exact?(binding, @binding) and binding["version"] == 1,
         true <-
           binding["record_id"] == record["record_id"] and
             binding["revision"] == record["revision"] and
             binding["run_id"] == record["execution"]["run_id"],
         :ok <- supported(record, effect),
         true <- retryable?(record["execution"], binding["effect_id"], effect),
         true <-
           retry_mode_valid?(effect, payload["accept_duplicate_risk"]) and
             key?(payload["idempotency_key"]),
         {:ok, node, request} <- location(record["execution"], binding["effect_id"]),
         true <- node == binding["node_id"] and request == payload["request_id"],
         true <- Record.digest(effect["intent"]) == {:ok, binding["intent_hash"]},
         true <- not Map.has_key?(record["execution"]["effects"], payload["new_effect_id"]) do
      plan = %{
        "retry_version" => 1,
        "original_effect_id" => binding["effect_id"],
        "new_effect_id" => payload["new_effect_id"],
        "node_id" => node,
        "kind" => effect["intent"]["kind"],
        "request_id" => request,
        "new_request_id" => payload["new_request_id"],
        "idempotency_key" => payload["idempotency_key"],
        "intent_hash" => binding["intent_hash"],
        "actor_id" => actor,
        "at" => now,
        "operation_id" => operation_id,
        "authorized_revision" => record["revision"]
      }

      plan =
        if payload["accept_duplicate_risk"],
          do: plan,
          else: Map.put(plan, "accept_duplicate_risk", false)

      execution =
        put_in(
          record["execution"],
          ["progress", "effect_retries"],
          Map.put(plans(record["execution"]), binding["effect_id"], plan)
        )

      if valid?(execution), do: {:ok, execution}, else: {:error, :invalid_effect_retry}
    else
      {:error, :unsupported_operation} = error -> error
      _ -> {:error, :invalid_effect_retry}
    end
  rescue
    _ -> {:error, :invalid_effect_retry}
  end

  # A confirmed intermediate response authorizes a new round. Its original
  # outcome remains in the journal, while the next intent gets a distinct ID.
  def authorize_input(record, payload, actor, now, operation_id) do
    e = record["execution"]
    id = payload["effect_id"]
    effect = e["effects"][id]

    with true <- Record.exact?(payload, ~w(effect_id deferred_hash input_responses)),
         false <- retired?(e, id),
         true <- Deferral.mcp_input?(effect),
         {:ok, hash} <- Deferral.hash(effect),
         true <- hash === payload["deferred_hash"],
         {:ok, responses} <-
           Input.answers(effect["outcome"]["data"]["meta"], payload["input_responses"]),
         {:ok, node, request} <- location(e, id),
         %{"cursor" => "batch", "model_request_id" => ^request, "outcomes" => outcomes} <-
           Frame.node(e["progress"]["runtime"], node),
         false <- Map.has_key?(outcomes, effect["intent"]["call_id"]),
         {:ok, intent_hash} <- Record.digest(effect["intent"]),
         {:ok, digest} <- Record.digest([record["record_id"], id, operation_id]) do
      plan = %{
        "retry_version" => 2,
        "original_effect_id" => id,
        "new_effect_id" => "tool-retry-" <> digest,
        "node_id" => node,
        "kind" => "tool",
        "request_id" => request,
        "new_request_id" => nil,
        "idempotency_key" => effect["intent"]["payload"]["idempotency_key"],
        "intent_hash" => intent_hash,
        "actor_id" => actor,
        "at" => now,
        "operation_id" => operation_id,
        "authorized_revision" => record["revision"],
        "deferred_hash" => hash,
        "input_responses" => responses
      }

      e = put_in(e, ["progress", "effect_retries"], Map.put(plans(e), id, plan))
      if valid?(e), do: {:ok, e}, else: {:error, :invalid_mcp_input}
    else
      _ -> {:error, :invalid_mcp_input}
    end
  end

  def valid?(execution) do
    links = plans(execution)

    is_map(links) and map_size(links) <= 256 and
      length(Enum.uniq(Enum.map(links, fn {_, p} -> p["new_effect_id"] end))) == map_size(links) and
      Enum.all?(links, fn {id, plan} ->
        effect = execution["effects"][id]

        valid_mode?(execution, plan, effect) and
          plan["original_effect_id"] == id and
          Record.text?(plan["new_effect_id"]) and Record.text?(plan["actor_id"]) and
          Record.text?(plan["operation_id"]) and Record.positive?(plan["authorized_revision"]) and
          Record.timestamp?(plan["at"]) and
          key?(plan["idempotency_key"]) and
          location(execution, id) == {:ok, plan["node_id"], plan["request_id"]} and
          effect["intent"]["kind"] == plan["kind"] and
          Record.digest(effect["intent"]) == {:ok, plan["intent_hash"]} and
          (is_nil(effect["intent"]["payload"]["idempotency_key"]) or
             effect["intent"]["payload"]["idempotency_key"] === plan["idempotency_key"]) and
          ((plan["kind"] == "model" and Record.text?(plan["new_request_id"])) or
             (plan["kind"] == "tool" and is_nil(plan["new_request_id"]))) and
          new_id_valid?(plan) and
          path_valid?(links, id, MapSet.new()) and
          new_intent_valid?(execution["effects"][plan["new_effect_id"]], effect, plan)
      end)
  rescue
    _ -> false
  end

  defp valid_mode?(%{"execution_version" => 1}, %{"retry_version" => 2} = plan, effect) do
    Record.exact?(plan, @input_fields) and Deferral.mcp_input?(effect) and
      Deferral.hash(effect) == {:ok, plan["deferred_hash"]} and
      Outcome.meta?(plan["input_responses"])
  end

  defp valid_mode?(execution, %{"retry_version" => 1} = plan, effect) do
    accepted_risk = Map.get(plan, "accept_duplicate_risk", true)
    fields = if accepted_risk, do: @fields, else: ["accept_duplicate_risk" | @fields]

    Record.exact?(plan, fields) and not reconcile_only?(effect) and
      retry_mode_valid?(effect, accepted_risk) and
      (execution["execution_version"] != 2 or
         (effect["state"] == "running" and (plan["kind"] == "model" or accepted_risk === false)))
  end

  defp valid_mode?(_, _, _), do: false

  defp path_valid?(links, id, seen) do
    not MapSet.member?(seen, id) and
      (not Map.has_key?(links, id) or
         path_valid?(links, links[id]["new_effect_id"], MapSet.put(seen, id)))
  end

  defp new_intent_valid?(nil, _, _), do: true

  defp new_intent_valid?(%{"intent" => intent}, original, plan) do
    payload = intent["payload"]

    intent["kind"] == plan["kind"] and payload["run_id"] == plan["node_id"] and
      payload["retry_of"] == plan["original_effect_id"] and
      payload["idempotency_key"] === plan["idempotency_key"] and
      if plan["kind"] == "tool" do
        intent["call_id"] == original["intent"]["call_id"] and
          payload["phase"] == "dispatch" and payload["model_request_id"] == plan["request_id"] and
          ToolEvidence.same_tool_intent?(payload, original["intent"]["payload"]) and
          (plan["retry_version"] != 2 or
             (payload["reconcile_only"] === true and
                payload["mcp_input"] === original["intent"]["payload"]["mcp_input"]))
      else
        intent["call_id"] == plan["new_request_id"] and
          payload["phase"] == "model_dispatch" and
          payload["step"] == original["intent"]["payload"]["step"] + 1 and
          payload["history_index"] == original["intent"]["payload"]["history_index"] and
          payload["request_data"] === original["intent"]["payload"]["request_data"]
      end
  end

  defp new_id_valid?(%{"kind" => "model"} = plan) do
    {:ok, hash} =
      Record.digest([plan["node_id"], plan["new_request_id"], "model", plan["new_request_id"]])

    plan["new_effect_id"] == "model-" <> hash and plan["new_request_id"] != plan["request_id"]
  end

  defp new_id_valid?(%{"kind" => "tool"} = plan),
    do: Regex.match?(~r/\Atool-retry-[0-9a-f]{64}\z/, plan["new_effect_id"])

  def location(execution, id) do
    effect = execution["effects"][id]

    case effect do
      %{
        "intent" => %{
          "kind" => "model",
          "call_id" => request,
          "payload" => %{"phase" => "model_dispatch", "run_id" => node}
        }
      } ->
        {:ok, node, request}

      %{
        "intent" => %{
          "kind" => "tool",
          "payload" => %{"phase" => "dispatch", "run_id" => node, "model_request_id" => request}
        }
      } ->
        {:ok, node, request}

      %{"intent" => %{"kind" => "tool", "call_id" => call, "payload" => %{"phase" => "dispatch"}}} ->
        Enum.find_value(execution["effects"], {:error, :invalid_retry_binding}, fn
          {_,
           %{
             "intent" => %{
               "kind" => "model",
               "call_id" => request,
               "payload" => %{"run_id" => node}
             }
           }} ->
            {:ok, hash} = Record.digest([node, request, "tool", call])
            if id == "tool-" <> hash, do: {:ok, node, request}

          _ ->
            nil
        end)

      _ ->
        {:error, :invalid_retry_binding}
    end
  end

  def request_available?(_execution, effect) do
    is_map(effect["intent"]["payload"]["request_data"])
  end

  def model_plan(execution, frame) do
    plans = plans(execution)

    if frame["cursor"] == "request" and map_size(plans) > 0 do
      request = frame["model_request_id"]
      {:ok, hash} = Record.digest([frame["run_id"], request, "model", request])

      case plans["model-" <> hash] do
        %{"kind" => "model"} = plan ->
          original = execution["effects"][plan["original_effect_id"]]

          if not Map.has_key?(execution["effects"], plan["new_effect_id"]) and
               request_available?(execution, original),
             do: %{
               "plan" => plan,
               "data" => original["intent"]["payload"]["request_data"]
             }

        _ ->
          nil
      end
    end
  end

  def pending_receipts(execution) do
    Enum.reduce(plans(execution), 0, fn {_, plan}, total ->
      if Map.has_key?(execution["effects"], plan["new_effect_id"]),
        do: total,
        else: total + if(plan["kind"] == "tool", do: 3, else: 2)
    end)
  end

  def pending_slots(execution),
    do:
      Enum.count(plans(execution), fn {_, plan} ->
        not Map.has_key?(execution["effects"], plan["new_effect_id"])
      end)

  def summary(execution) do
    entries =
      for {id, plan} <- plans(execution),
          literal_uncertain?(execution["effects"][id]),
          do: {id, plan, execution["effects"][id]}

    if entries == [] do
      nil
    else
      {:ok, hash} =
        Record.digest(
          Enum.map(Enum.sort(entries), fn {id, plan, effect} ->
            %{"effect_id" => id, "retry" => plan, "original" => effect}
          end)
        )

      %{
        version: 1,
        count: length(entries),
        evidence_hash: hash,
        retention_acknowledged:
          get_in(execution, ["progress", "historical_retention_ack", "evidence_hash"]) === hash
      }
    end
  end

  def retention_blocked?(execution) do
    case summary(execution) do
      nil -> false
      %{retention_acknowledged: acknowledged} -> not acknowledged
    end
  end

  def authorizations_valid?(record) do
    [namespace, "agent", id] = record["key"]

    Enum.all?(plans(record["execution"]), fn {original, plan} ->
      command = authorization_command(record, original, plan)
      receipt = record["receipts"][plan["operation_id"]]

      is_map(receipt) and receipt["operation"] == command["operation"] and
        receipt["revision"] === plan["authorized_revision"] + 1 and
        receipt["actor_id"] === plan["actor_id"] and
        receipt["run_id"] === record["execution"]["run_id"] and
        ExAgent.Continuation.Transition.digest(
          {namespace, :agent, id},
          plan["authorized_revision"],
          command
        ) == {:ok, receipt["digest"]}
    end)
  rescue
    _ -> false
  end

  defp authorization_command(record, original, %{"retry_version" => 2} = plan) do
    {:ok, digest} = Record.digest([record["record_id"], original, plan["operation_id"]])
    true = plan["new_effect_id"] === "tool-retry-" <> digest

    authorization_command(record, plan, "supply_input", %{
      "effect_id" => original,
      "deferred_hash" => plan["deferred_hash"],
      "input_responses" => plan["input_responses"]
    })
  end

  defp authorization_command(record, original, %{"retry_version" => 1} = plan) do
    binding = %{
      "version" => 1,
      "record_id" => record["record_id"],
      "revision" => plan["authorized_revision"],
      "run_id" => record["execution"]["run_id"],
      "node_id" => plan["node_id"],
      "effect_id" => original,
      "intent_hash" => plan["intent_hash"]
    }

    authorization_command(record, plan, "retry_effect", %{
      "binding" => binding,
      "accept_duplicate_risk" => Map.get(plan, "accept_duplicate_risk", true),
      "idempotency_key" => plan["idempotency_key"],
      "request_id" => plan["request_id"],
      "new_request_id" => plan["new_request_id"],
      "new_effect_id" => plan["new_effect_id"]
    })
  end

  defp authorization_command(record, plan, operation, payload) do
    %{
      "record_id" => record["record_id"],
      "operation" => operation,
      "operation_id" => plan["operation_id"],
      "actor_id" => plan["actor_id"],
      "payload" => payload
    }
  end
end
