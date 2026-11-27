defmodule ExAgent.Continuation.Transition.WorkflowTools do
  @moduledoc false

  import ExAgent.Continuation.Transition.WorkflowScope,
    only: [
      ancestors10: 2,
      count10: 4,
      put_root10: 2,
      resources10: 3,
      root10: 1,
      tool_contribution10: 4
    ]

  alias ExAgent.Continuation.{Approval, Frame, Outcome, Record, Retry, ToolEvidence}

  def mutate10(r, "begin_effect", %{"call_id" => _} = p, _now) do
    root = root10(r)
    call = call10(root, p)
    true = call["state"] == "prepared" and root["frontier"]["state"] in ~w(open draining)

    descriptor =
      Frame.request_data10(r, p["run_id"], p["request_id"])["tool_descriptors"][
        call["binding"]["tool_name"]
      ]

    false = Map.has_key?(descriptor, "delegation")
    canonical = ToolEvidence.effect_id(p["run_id"], p["request_id"], p["call_id"])
    id = Retry.active_id(r["execution"], canonical)
    false = Map.has_key?(r["execution"]["effects"], id)
    retry = Retry.incoming(r["execution"], id)
    :ok = resources10(root, p["run_id"], if(retry, do: {:batch, 1}, else: :reserved))

    payload =
      r
      |> Frame.dispatch_binding10(p["run_id"], p["request_id"], p["call_id"], call["binding"])
      |> Map.merge(
        ToolEvidence.dispatch_controls(descriptor, p["run_id"], p["request_id"], p["call_id"])
      )
      |> Map.merge(%{
        "run_id" => p["run_id"],
        "model_request_id" => p["request_id"],
        "phase" => "dispatch"
      })

    {root, payload} = retry_dispatch10(root, payload, p, id, retry)
    intent = %{"kind" => "tool", "call_id" => p["call_id"], "payload" => payload}

    root =
      put_call10(root, p, %{
        call
        | "state" => "dispatching",
          "source" => %{"kind" => "effect", "id" => id}
      })

    {:ok,
     r
     |> put_root10(root)
     |> put_in(["execution", "effects", id], %{
       "intent" => intent,
       "state" => "running",
       "outcome" => nil
     })}
  end

  def mutate10(r, "outcome", %{"call_id" => _} = p, _now) do
    root = root10(r)
    call = call10(root, p)
    true = call["state"] == "dispatching" and is_nil(call["raw"])
    part = part10(p["result"])
    true = is_nil(part.usage)
    {:ok, outcome} = Outcome.new(part, "raw")
    call = %{call | "raw" => %{"result" => p["result"], "control" => p["control"]}}
    root = root |> put_call10(p, call) |> observe10(p, p["result"])

    {:ok,
     r
     |> put_root10(root)
     |> put_in(["execution", "effects", call["source"]["id"], "outcome"], outcome)
     |> put_in(["execution", "effects", call["source"]["id"], "state"], "confirmed")}
  end

  def mutate10(r, "batch_begin", p, _now) do
    root = root10(r)
    node = root["children"][p["run_id"]]

    true =
      (root["frontier"]["state"] == "open" or
         (root["frame_version"] == 11 and root["frontier"]["state"] == "draining" and
            root["frontier"]["reason"] == "approval")) and node["status"] == "running" and
        node["frame"]["cursor"] == "response"

    true = node["frame"]["model_request_id"] == p["request_id"]
    key = batch_key10(p)
    false = Map.has_key?(root["tool_batches"], key)
    {:ok, messages} = ExAgent.Message.from_json(node["snapshot"]["message_history"])
    calls = ExAgent.Message.Response.tool_calls(List.last(messages))
    :ok = resources10(root, p["run_id"], {:batch, length(calls)})
    data = Frame.request_data10(r, p["run_id"], p["request_id"])

    limits =
      Map.new(calls, fn call ->
        {call.tool_name,
         %{
           "schema_hash" => data["tools"][call.tool_name],
           "max_retries" =>
             get_in(data, ["tool_descriptors", call.tool_name, "max_retries"]) ||
               ExAgent.Continuation.ToolEvidence.unknown_tool_retries()
         }}
      end)

    batch = %{
      "run_id" => p["run_id"],
      "request_id" => p["request_id"],
      "limits" => limits,
      "calls" =>
        Map.new(
          calls,
          &{&1.tool_call_id,
           %{
             "state" => "queued",
             "binding" => nil,
             "source" => nil,
             "raw" => nil,
             "result" => nil,
             "control" => nil,
             "blocked_by" => nil
           }}
        ),
      "observations" => %{},
      "resolution" => nil,
      "consumption" => nil
    }

    scope =
      root["scope"]
      |> update_in(
        ["batches"],
        &(&1 ++ [%{"id" => p["request_id"], "run_id" => p["run_id"], "count" => length(calls)}])
      )
      |> count10(ancestors10(root["scope"], p["run_id"]), "tools", length(calls))

    root =
      root
      |> put_in(["tool_batches", key], batch)
      |> put_in(["children", p["run_id"], "frame", "cursor"], "batch")
      |> Frame.with_scope(scope)

    {:ok, put_root10(r, root)}
  end

  def mutate10(r, operation, p, _now)
      when operation in ~w(call_prepare call_prepared call_wait call_wrap call_settle) do
    root = root10(r)
    call = call10(root, p)
    true = root["children"][p["run_id"]]["status"] == "running"

    {call, root, r} =
      case operation do
        "call_prepare" ->
          true = call["state"] == "queued"
          {%{call | "state" => "preparing"}, root, r}

        "call_prepared" ->
          true =
            call["state"] == "preparing" or
              (call["state"] == "approval" and
                 (root["frontier"]["state"] == "open" or
                    (root["frame_version"] == 11 and
                       root["frontier"]["state"] == "draining" and
                       root["frontier"]["reason"] == "approval" and
                       is_nil(root["frontier"]["fatal"]))) and
                 Frame.authorized10?(
                   r,
                   p["run_id"],
                   p["request_id"],
                   p["call_id"],
                   call["binding"]
                 ))

          batch = root["tool_batches"][batch_key10(p)]

          original =
            Enum.find(
              ExAgent.Continuation.ToolEvidence.calls(r, batch),
              &(&1.tool_call_id == p["call_id"])
            )

          binding = %{
            "tool_name" => original.tool_name,
            "args" => p["args"],
            "schema_hash" => batch["limits"][original.tool_name]["schema_hash"],
            "call_hash" => elem(Outcome.call_hash(original), 1)
          }

          true = call["state"] != "approval" or binding === call["binding"]

          {%{call | "state" => "prepared", "binding" => binding}, root, r}

        "call_wait" ->
          true = call["state"] == "prepared"

          {:ask, _} = Frame.permission10(r, p["run_id"], p["request_id"], call["binding"])

          frontier =
            if root["frontier"]["state"] == "open",
              do: %{
                "epoch" => root["frontier"]["epoch"] + 1,
                "state" => "draining",
                "reason" => "approval",
                "fatal" => nil
              },
              else: root["frontier"]

          {%{call | "state" => "approval"}, Map.put(root, "frontier", frontier), r}

        "call_wrap" ->
          true = call["state"] in ~w(dispatching child) and not is_nil(call["raw"])
          {%{call | "state" => "wrapping"}, root, r}

        "call_settle" ->
          true = call["state"] == "wrapping" and not is_nil(call["raw"])
          part = part10(p["result"])
          true = is_nil(part.usage) and part.status != :unknown
          {:ok, raw_hash} = Outcome.hash(call["raw"]["result"])
          {:ok, outcome} = Outcome.new(part, "final", raw_hash)
          true = call["source"]["kind"] in ~w(effect child)

          r =
            if call["source"]["kind"] == "effect",
              do: put_in(r, ["execution", "effects", call["source"]["id"], "outcome"], outcome),
              else: r

          root =
            put_in(
              root,
              ["children", p["run_id"], "frame", "outcomes", p["call_id"]],
              p["result"]
            )

          {%{call | "state" => "settled", "result" => p["result"], "control" => p["control"]},
           root, r}
      end

    {:ok, put_root10(r, put_call10(root, p, call))}
  end

  def mutate10(r, "call_reject", p, _now) do
    root = root10(r)
    call = call10(root, p)
    batch = root["tool_batches"][batch_key10(p)]

    original =
      Enum.find(
        ExAgent.Continuation.ToolEvidence.calls(r, batch),
        &(&1.tool_call_id == p["call_id"])
      )

    prepared = p["reason"] in ~w(permission_denied admission_error reviewer_denied)
    denial = reviewer_denial10(r, p, call)

    allowed? =
      p["reason"] == "permission_denied" and
        match?({:allow, _}, Frame.permission10(r, p["run_id"], p["request_id"], call["binding"]))

    true =
      (call["state"] == if(prepared, do: "prepared", else: "preparing") and
         p["reason"] != "reviewer_denied") or
        (call["state"] == "approval" and p["reason"] == "permission_denied" and
           not allowed?) or
        (call["state"] == "approval" and p["reason"] == "reviewer_denied" and
           is_nil(p["error"]) and not is_nil(denial))

    data = Frame.request_data10(r, p["run_id"], p["request_id"])
    true = p["reason"] != "unknown_tool" or is_nil(data["tool_descriptors"][original.tool_name])

    false = allowed?

    {:ok, raw} =
      if p["reason"] == "reviewer_denied",
        do: {:ok, ExAgent.Continuation.ToolEvidence.reviewer_raw10(original, denial)},
        else: ExAgent.Continuation.ToolEvidence.host_raw10(p["reason"], original, p["error"])

    source =
      if prepared,
        do: %{"kind" => "host", "reason" => p["reason"]},
        else: %{
          "kind" => "host",
          "phase" => "unprepared",
          "reason" => p["reason"],
          "tool_name" => original.tool_name,
          "call_hash" => elem(Outcome.call_hash(original), 1)
        }

    call = %{
      call
      | "state" => "settled",
        "source" => source,
        "raw" => raw,
        "result" => raw["result"],
        "control" => raw["control"]
    }

    id = ExAgent.Continuation.ToolEvidence.effect_id(p["run_id"], p["request_id"], p["call_id"])

    root =
      root
      |> put_call10(p, call)
      |> put_in(
        ["tool_batches", batch_key10(p), "observations", id],
        ExAgent.Continuation.ToolEvidence.pre_dispatch()
      )
      |> put_in(["children", p["run_id"], "frame", "outcomes", p["call_id"]], raw["result"])

    {:ok, put_root10(r, root)}
  end

  def mutate10(r, "tool_resolution", p, _now) do
    root = root10(r)
    batch = root["tool_batches"][batch_key10(p)]

    true =
      is_nil(batch["resolution"]) and
        Enum.all?(batch["calls"], fn {_, c} -> c["state"] == "settled" end)

    calls = ExAgent.Continuation.ToolEvidence.calls(r, batch)

    controls =
      Enum.map(calls, fn call ->
        c = batch["calls"][call.tool_call_id]
        {call.tool_name, part10(c["result"]).status, c["control"]["retry"], c["control"]["error"]}
      end)

    {counts, error} =
      ExAgent.Continuation.ToolEvidence.reduce(
        controls,
        root["children"][p["run_id"]]["frame"]["tool_retries"],
        batch["limits"]
      )

    true = root["frame_version"] == 11 or is_nil(error)

    root =
      root
      |> put_in(["tool_batches", batch_key10(p), "resolution"], %{
        "tool_retries" => counts,
        "error" =>
          if(is_map(error), do: error, else: ExAgent.Continuation.ToolEvidence.error(error))
      })
      |> put_in(["children", p["run_id"], "frame", "tool_retries"], counts)

    {:ok, put_root10(r, root)}
  end

  def mutate10(r, "batch_consume", p, _now) do
    root = root10(r)
    batch = root["tool_batches"][batch_key10(p)]

    true =
      not is_nil(batch["resolution"]) and is_nil(batch["resolution"]["error"]) and
        is_nil(batch["consumption"])

    calls = ExAgent.Continuation.ToolEvidence.calls(r, batch)
    parts = Enum.map(calls, &part10(batch["calls"][&1.tool_call_id]["result"]))
    request = %ExAgent.Message.Request{parts: parts}
    node = root["children"][p["run_id"]]
    {:ok, messages} = ExAgent.Message.from_json(node["snapshot"]["message_history"])

    consumption = %{
      "history_index" => length(messages),
      "returns_hash" => elem(Outcome.hash(ExAgent.Message.to_json([request])), 1)
    }

    node =
      node
      |> put_in(["snapshot", "message_history"], ExAgent.Message.to_json(messages ++ [request]))
      |> put_in(["frame", "cursor"], "request")
      |> put_in(["frame", "outcomes"], %{})

    root =
      root
      |> put_in(["tool_batches", batch_key10(p), "consumption"], consumption)
      |> put_in(["children", p["run_id"]], node)

    {:ok, put_root10(r, root)}
  end

  # The persisted denial of the call's exact binding, or nil.
  defp reviewer_denial10(r, p, call) do
    {:ok, hash} = Record.digest([p["run_id"], p["request_id"], "approval", p["call_id"]])
    approval = get_in(r, ["execution", "progress", "approvals", "approval-" <> hash])

    if Approval.denied?(approval) and
         Map.take(approval, ~w(tool_name args schema_hash)) ===
           Map.take(call["binding"] || %{}, ~w(tool_name args schema_hash)),
       do: approval
  end

  defp retry_dispatch10(root, payload, _, _, nil), do: {root, payload}

  defp retry_dispatch10(root, payload, p, id, %{"accept_duplicate_risk" => false} = plan) do
    run = p["run_id"]
    request = p["request_id"]
    original = plan["original_effect_id"]
    true = payload["effect"] == "read" and payload["idempotency_key"] === plan["idempotency_key"]
    usage = ExAgent.Message.Usage.qualify(nil)
    operation = tool_contribution10(root, p, original, usage)

    scope =
      root["scope"]
      |> update_in(["operations"], &(&1 ++ [operation]))
      |> update_in(
        ["retry_batches"],
        &(&1 ++ [%{"id" => id, "run_id" => run, "request_id" => request}])
      )
      |> count10(ancestors10(root["scope"], run), "tools", 1)

    {Map.put(root, "scope", scope), Map.put(payload, "retry_of", original)}
  end

  def batch_key10(p), do: ExAgent.Continuation.ToolEvidence.key(p["run_id"], p["request_id"])
  def call10(root, p), do: root["tool_batches"][batch_key10(p)]["calls"][p["call_id"]]

  def put_call10(root, p, call),
    do: put_in(root, ["tool_batches", batch_key10(p), "calls", p["call_id"]], call)

  defp part10(bytes) do
    {:ok, [%ExAgent.Message.Request{parts: [%ExAgent.Message.Part.ToolReturn{} = part]}]} =
      ExAgent.Message.from_json(bytes)

    true = Outcome.encode(part) === bytes
    part
  end

  def observe10(root, p, bytes) do
    id = ExAgent.Continuation.ToolEvidence.effect_id(p["run_id"], p["request_id"], p["call_id"])
    # ToolReturn history deliberately omits usage. The fenced outcome command
    # carries the independent input observation; no wrapper or replay reapplies it.
    {observation, usage} =
      if Map.has_key?(p, "observation") do
        observation = p["observation"]
        true = is_nil(p["usage"])
        true = ExAgent.Continuation.ToolEvidence.observation?(observation)
        true = observation["origin"] == "tool_return"
        true = observation["application"]["status"] == "rejected"
        true = p["control"]["retry"] === false
        true = p["control"]["error"]["code"] == "invalid_tool_result"
        {observation, nil}
      else
        input = if is_nil(p["usage"]), do: nil, else: ExAgent.Message.Usage.from_map!(p["usage"])
        {observation, usage, nil} = ExAgent.Continuation.ToolEvidence.observe(input)
        {observation, usage}
      end

    {root, observation} =
      if is_nil(usage) do
        {root, observation}
      else
        source = call10(root, p)["source"]
        effect = if source["kind"] == "effect", do: source["id"]
        operation = tool_contribution10(root, p, effect, usage)

        root = update_in(root, ["scope", "operations"], &(&1 ++ [operation]))

        application = %{
          "status" => "contributed",
          "complete" => operation["complete"],
          "ancestors" => operation["ancestors"]
        }

        {root, Map.put(observation, "application", application)}
      end

    root
    |> put_in(
      ["tool_batches", batch_key10(p), "observations", id],
      observation
    )
    |> put_in(["children", p["run_id"], "frame", "outcomes", p["call_id"]], bytes)
  end
end
