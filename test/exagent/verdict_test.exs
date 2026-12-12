defmodule ExAgent.VerdictTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Catalog, Classifier, Continuation, Judge, Permissions, Store, Tool, UsageLimits}
  alias ExAgent.Judge.Approval
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.Test

  defmodule Adapter do
    @behaviour Classifier
    defstruct [:fun]

    @impl true
    def identity(_), do: {"test", "approval"}

    @impl true
    def classify(adapter, input, _request), do: adapter.fun.(input)
  end

  defmodule LostAckStore do
    defdelegate capabilities(table), to: Store.ETS
    defdelegate load_record(table, key), to: Store.ETS
    defdelegate scan_records(table, namespace, query), to: Store.ETS

    def transition(table, key, revision, command) do
      case Store.ETS.transition(table, key, revision, command) do
        {:ok, %{replayed: false}} -> {:error, :ack_lost}
        reply -> reply
      end
    end
  end

  test "output validation uses a qualified classifier request and its verdict" do
    owner = self()

    classifier =
      classifier(fn input ->
        send(owner, {:review, input["answer"]})
        choice(if input["answer"] == "ready", do: "allow", else: "deny")
      end)

    agent =
      ExAgent.new(
        model: %Test{script: ["draft", "ready"]},
        output_validators: [Judge.output_validator(classifier: classifier)]
      )

    assert {:ok, %{output: "ready", request_count: 4}} = ExAgent.run(agent, "ask")
    assert_received {:review, "draft"}
    assert_received {:review, "ready"}

    assert {:error,
            %{
              reason:
                {:output_validation_failed,
                 {:judge_failed, {:usage_limit_exceeded, :requests, 1}}}
            }} =
             ExAgent.run(agent, "ask", usage_limits: %UsageLimits{request_limit: 1})

    refute_received {:review, _}
  end

  test "the live approval callback maps allow, deny and ask through the same policy" do
    classifier = classifier(fn input -> choice(input["args"]["name"]) end)
    callback = Judge.approver(classifier: classifier, escalate: fn _ -> :approve end)
    default_callback = Judge.approver(classifier: classifier)

    assert callback.(call("allow")) == :approve
    assert callback.(call("deny")) == :deny
    assert callback.(call("ask")) == :approve
    assert default_callback.(call("ask")) == :deny

    assert_raise ArgumentError, ~r/:classifier/, fn ->
      Judge.approver(model: %Test{}, policy: "A policy", classifier: classifier)
    end
  end

  test "a second decision on the same line requires a fresh verdict" do
    owner = self()

    for reply <- [
          "ALLOW, DENY",
          "allow or Ask",
          "ALLOW / DENY / ASK",
          "ALLOW → DENY",
          "ALLOW ; DENY",
          "ALLOW + ASK",
          "ALLOW – DENY",
          "ALLOW, ✅ DENY",
          "ALLOW, ALLOW ➡️ ASK",
          ~s(ALLOW | "ASK" | "DENY"),
          "ALLOW / **‘DENY’**",
          "ALLOW, ALLOW or [DENY]",
          "ALLOW — **DENY**: no access",
          "ALLOW. Decision: DENY",
          "ALLOW. Decision：DENY",
          "ALLOW — check. Verdict → DENY",
          "ALLOW. Decision: ⚠️ DENY",
          ~s(ALLOW. **Decision:** "DENY" because access is restricted),
          ~s(ALLOW — {"decision":"DENY"}),
          "ALLOW. Final verdict = «ASK»",
          "ALLOW with a reason. **Answer:** DENY",
          "ALLOW — check. __Decision__: `ASK`",
          "ALLOW " <> String.duplicate("x", 2_048) <> " Verdict: DENY",
          "ALLOW for reads. Verdict: **ASK** for writes"
        ] do
      retry = fn _, _ ->
        send(owner, :retried)
        "DENY"
      end

      review = Judge.approver(model: %Test{script: [reply, retry]}, policy: "Lookups")
      assert review.(call("entry")) == :deny, reply
      assert_received :retried
    end

    for reply <- [
          "ALLOW — does not match the deny rule",
          "ALLOW — ✅ within policy",
          "ALLOW → the request satisfies the public read policy",
          "ALLOW: asking for a public value",
          ~s(ALLOW — the "deny" rule only applies to writes),
          "ALLOW (asking for a public value)"
        ] do
      review = Judge.approver(model: %Test{script: [reply]}, policy: "Lookups")
      assert review.(call("entry")) == :approve, reply
    end
  end

  test "an omitted classifier quota estimate prevents accepting an unreviewed output" do
    owner = self()

    limiter =
      start_supervised!(
        {ExAgent.RateLimiter, name: __MODULE__.Quota, limits: %{"test" => [tpm: 10]}}
      )

    reviewer =
      classifier(fn _ ->
        send(owner, :dispatched)
        choice("allow")
      end)

    review = Judge.output_validator(classifier: %{reviewer | rate_limiter: limiter})
    agent = ExAgent.new(model: %Test{script: ["unreviewed"]}, output_validators: [review])

    assert {:error,
            %{
              reason: {:output_validation_failed, {:judge_failed, :token_estimate_required}},
              partial: %{request_count: 1, output: nil}
            }} = ExAgent.run(agent, "go")

    refute_received :dispatched
  end

  test "a review timeout above the VM receive limit still accepts an immediate decision" do
    timeout = 9_223_372_036_854_775_807
    classifier = %{classifier(fn _ -> choice("allow") end) | timeout: timeout}
    check = Judge.approver(classifier: classifier, timeout: timeout)
    assert check.(call("entry")) == :approve
    review = Judge.approver(model: %Test{script: ["ALLOW"]}, policy: "Lookups", timeout: timeout)
    assert review.(call("entry")) == :approve
  end

  test "the review worker stops when its caller dies during the format retry" do
    owner = self()

    reviewer = %Test{
      script: [
        "not a verdict",
        fn _, _ ->
          send(owner, {:retry, self()})

          receive do
            :finish -> "ALLOW"
          end
        end
      ]
    }

    review = Judge.approver(model: reviewer, policy: "Lookups only.")
    caller = spawn(fn -> review.(call("entry")) end)
    assert_receive {:retry, worker}, 1_000
    ref = Process.monitor(worker)
    Process.exit(caller, :kill)

    try do
      refute worker == caller
      assert_receive {:DOWN, ^ref, :process, ^worker, _}, 1_000
    after
      send(worker, :finish)
    end
  end

  @tag :wall_clock
  test "a blocked model reviewer cannot hold a persisted request past the review timeout" do
    {_agent, config, request} = pause()
    owner = self()

    reviewer = %Test{
      script: [
        fn _, _ ->
          send(owner, {:reviewing, self()})

          receive do
            :finish -> "ALLOW"
          end
        end
      ]
    }

    opts =
      authorized() ++ [model: reviewer, policy: "Review lookups.", version: "1", timeout: 200]

    caller = Task.async(fn -> Approval.review(config.store, request, opts) end)
    assert_receive {:reviewing, worker}, 1_000
    ref = Process.monitor(worker)

    try do
      assert {:ok, {:error, {:review_failed, :deadline_exceeded}}} = Task.yield(caller, 1_000)
      assert_receive {:DOWN, ^ref, :process, ^worker, _}, 1_000
    after
      send(worker, :finish)
    end

    assert {:ok, [pending]} = Continuation.pending(config.store, config.id)
    assert %{pending | operation_id: request.operation_id} == request
    assert {:error, :no_review_evidence} = Approval.evidence(config.store, request)
    refute_received :effect
  end

  @tag :wall_clock
  test "the live approver escalates once in the calling process after a stuck format reminder" do
    owner = self()
    call = call("entry")

    reviewer = %Test{
      script: [
        "unclear",
        fn _, _ ->
          send(owner, {:retry, self()})

          receive do
            :finish -> "ALLOW"
          end
        end
      ]
    }

    review =
      Judge.approver(
        model: reviewer,
        policy: "Lookups only.",
        timeout: 200,
        escalate: fn input ->
          send(owner, {:escalate, self(), input})
          :deny
        end
      )

    caller = Task.async(fn -> review.(call) end)
    pid = caller.pid
    assert_receive {:retry, worker}, 1_000

    try do
      assert {:ok, :deny} = Task.yield(caller, 1_000)
      assert_received {:escalate, ^pid, ^call}
      refute_received {:escalate, _, _}
    after
      send(worker, :finish)
    end
  end

  test "automatic review and commit validate the supplied catalogue before one decision CAS" do
    {agent, config, request} = pause()
    [tool] = agent.tools
    binding = Map.take(config, [:definition, :policy, :model_ref, :model_codec])
    good = Catalog.new([{config.definition, agent, binding}])
    drifted = %{agent | tools: [%{tool | description: "changed definition"}]}
    bad = Catalog.new([{config.definition, drifted, binding}])
    owner = self()

    reviewer =
      classifier(fn _ ->
        send(owner, :reviewed)
        choice("allow")
      end)

    opts = authorized()
    review_opts = [classifier: reviewer, version: "1"] ++ opts

    assert {:ok, review} = Approval.review(config.store, request, review_opts)
    assert_received :reviewed

    assert {:error, {:definition_incompatible, :tools}} =
             Approval.commit(config.store, review, [catalog: bad] ++ opts)

    assert {:ok, %{status: :pending, revision: revision}} =
             Continuation.get(config.store, config.id)

    assert revision == request.revision
    refute_received :effect

    assert {:error, {:definition_incompatible, :tools}} =
             Approval.review(config.store, request, [catalog: bad] ++ review_opts)

    refute_received :reviewed
    assert {:ok, review} = Approval.review(config.store, request, [catalog: good] ++ review_opts)
    assert_received :reviewed

    assert {:ok, %{continuation: ref}} =
             Approval.commit(config.store, review, [catalog: good] ++ opts)

    assert {:ok, %{replayed: true}} =
             Approval.commit(config.store, review, [catalog: bad] ++ opts)

    assert {:ok, %{output: "done"}} =
             ExAgent.resume(good, ref, continuation: Map.drop(config, Map.keys(binding)))

    assert_received :effect
    refute_received :effect
  end

  test "C7 certifies allow with evidence and replays the commit without re-reviewing" do
    {agent, config, request} = pause()
    owner = self()

    classifier =
      classifier(fn input ->
        send(owner, {:review, input})
        choice("allow")
      end)

    opts = authorized()

    assert {:ok, review} =
             Approval.review(
               config.store,
               request,
               opts ++ [classifier: classifier, version: "1"]
             )

    assert_received {:review, %{"tool_name" => "lookup", "args" => %{"name" => "entry"}}}

    lost_ack = Store.scoped({LostAckStore, __MODULE__.Snapshots}, config.store.namespace)
    assert {:error, :ack_lost} = Approval.commit(lost_ack, review, opts)

    assert {:ok, %{continuation: reference, replayed: true}} =
             Approval.commit(lost_ack, review, opts)

    assert {:ok, %{actor_id: "policy-worker", action: :allow, label: "allow", confidence: 0.8}} =
             Approval.evidence(config.store, request)

    assert %Usage{input_tokens: 2, output_tokens: 0} = Approval.usage(review)

    assert {:error, :decision_conflict} =
             Approval.review(
               config.store,
               request,
               opts ++ [classifier: classifier, version: "1"]
             )

    assert {:ok, %{output: "done"}} = ExAgent.resume(agent, reference, continuation: config)
    assert_received :effect
    refute_received :effect
    refute_received {:review, _}
  end

  test "a malformed positive review cannot certify a pending approval" do
    {_agent, config, request} = pause()

    for reply <- [
          "**ALLOW**? Ask again",
          "ALLOW\nDENY",
          "ALLOW\r\nDecision: DENY",
          "ALLOW, DENY",
          "ALLOW (DENY)",
          "ALLOW → DENY",
          "ALLOW. Decision: ⚠️ DENY",
          "ALLOW. Decision: 'DENY'",
          "ALLOW — result: ASK"
        ] do
      model = %Test{script: [reply, reply]}

      assert {:error, {:review_failed, :invalid_verdict}} =
               Approval.review(
                 config.store,
                 request,
                 authorized() ++ [model: model, policy: "Check first", version: "1"]
               )

      assert {:error, :no_review_evidence} = Approval.evidence(config.store, request)
      assert {:ok, [%{revision: revision}]} = Continuation.pending(config.store, config.id)
      assert revision == request.revision
    end

    refute_received :effect
  end

  test "C7 persists a text judge's denial and never dispatches the tool" do
    {agent, config, request} = pause()
    opts = authorized()

    assert {:ok, review} =
             Approval.review(
               config.store,
               request,
               opts ++
                 [
                   model: %Test{script: ["DENY private explanation"]},
                   policy: "deny",
                   version: "2"
                 ]
             )

    assert {:ok, %{continuation: reference}} = Approval.commit(config.store, review, opts)

    assert {:ok, %{action: :deny, kind: :judge, label: "deny", confidence: nil}} =
             Approval.evidence(config.store, request)

    assert {:ok, %{output: "done", messages: messages}} =
             ExAgent.resume(agent, reference, continuation: config)

    assert Enum.any?(messages, fn
             %ExAgent.Message.Request{parts: [%Part.ToolReturn{status: :denied}]} -> true
             _ -> false
           end)

    refute inspect(messages) =~ "private explanation"
    refute_received :effect
  end

  test "a receipt belongs to the committed verdict and reviewer policy for that request" do
    {agent, config, request} = pause()

    authorize = fn :worker, operation, %{original_args: %{"name" => "entry"}} = target ->
      if operation == :deny and not is_nil(target.args),
        do: raise("unexpected dispatch arguments")

      {:ok, "reviewer"}
    end

    opts = [actor: :worker, authorize: authorize]

    review = fn label, version ->
      policy = [model: %Test{script: [label]}, policy: "Lookups", version: version]
      assert {:ok, result} = Approval.review(config.store, request, opts ++ policy)
      result
    end

    allow = review.("ALLOW", "v1")
    deny = review.("DENY", "v1")
    revised = review.("DENY", "v2")

    assert {:ok, %{replayed: false, continuation: reference}} =
             Approval.commit(config.store, deny, opts)

    for other <- [allow, revised] do
      assert {:error, :operation_conflict} = Approval.commit(config.store, other, opts)
    end

    assert {:ok, %{replayed: true, continuation: ^reference}} =
             Approval.commit(config.store, deny, opts)

    assert {:ok, %{actor_id: "reviewer", action: :deny, version: "v1"}} =
             Approval.evidence(config.store, request)

    assert {:ok, %{output: "done"}} = ExAgent.resume(agent, reference, continuation: config)
    refute_received :effect
  end

  test "a forged binding or refused review sends no arguments to the classifier" do
    {_agent, config, request} = pause()
    owner = self()

    reviewer = [
      classifier:
        classifier(fn _ ->
          send(owner, :review)
          choice("allow")
        end),
      version: "1"
    ]

    assert {:error, :stale_request} =
             Approval.review(config.store, %{request | args: %{}}, authorized() ++ reviewer)

    assert {:error, :unauthorized} =
             Approval.review(
               config.store,
               request,
               [actor: :worker, authorize: fn _, _, _ -> :deny end] ++ reviewer
             )

    refute_received :review
    assert {:ok, [_]} = Continuation.pending(config.store, config.id)
  end

  @tag :wall_clock
  test "a late Store clock reply cannot grant more time to a persisted review" do
    test = self()
    expires = System.system_time(:millisecond) + 60_000
    {_agent, config, request} = pause(:ets, expires)

    :sys.replace_state(__MODULE__.Snapshots, fn {table, headers, _clock} ->
      {table, headers,
       fn ->
         sampled = expires - 200
         Process.sleep(250)
         sampled
       end}
    end)

    reviewer =
      classifier(fn _ ->
        send(test, :disclosed)
        choice("allow")
      end)

    opts = authorized() ++ [classifier: reviewer, version: "1"]
    assert {:error, :expired} = Approval.review(config.store, request, opts)
    refute_received :disclosed
    refute_received :effect
    assert {:error, :no_review_evidence} = Approval.evidence(config.store, request)
  end

  test "losing the model reviewer cannot authorize a persisted request" do
    {_agent, config, request} = pause()
    reviewer = %Test{script: [fn _, _ -> Process.exit(self(), :kill) end]}
    opts = authorized() ++ [model: reviewer, policy: "Review lookups.", version: "1"]

    assert {:error, {:review_failed, :result_unconfirmed}} =
             Approval.review(config.store, request, opts)

    assert {:error, :no_review_evidence} = Approval.evidence(config.store, request)
    assert {:ok, [pending]} = Continuation.pending(config.store, config.id)
    assert %{pending | operation_id: request.operation_id} == request
    refute_received :effect
  end

  test "abstention and uncertain inference leave the original approval pending" do
    {_agent, config, request} = pause()
    opts = authorized() ++ [version: "1"]
    abstaining = classifier(fn _ -> choice("ask") end)
    unconfirmed = classifier(fn _ -> {:error, %Classifier.Error{reason: :result_unconfirmed}} end)

    assert {:error, :review_abstained} =
             Approval.review(config.store, request, [classifier: abstaining] ++ opts)

    assert {:error, {:review_failed, :result_unconfirmed}} =
             Approval.review(config.store, request, [classifier: unconfirmed] ++ opts)

    assert {:error, :no_review_evidence} = Approval.evidence(config.store, request)
    assert {:ok, [_]} = Continuation.pending(config.store, config.id)
    refute_received :effect
  end

  test "the host must authorize committing the same reviewer identity" do
    {_agent, config, request} = pause()
    opts = authorized()
    classifier = classifier(fn _ -> choice("allow") end)

    assert {:ok, review} =
             Approval.review(
               config.store,
               request,
               opts ++ [classifier: classifier, version: "1"]
             )

    switched_actor = fn _, :approve, %{review: %{action: :allow}} -> {:ok, "different-actor"} end

    assert {:error, :unauthorized} =
             Approval.commit(config.store, review, actor: :worker, authorize: switched_actor)

    assert {:ok, [_]} = Continuation.pending(config.store, config.id)
    refute_received :effect
  end

  @tag :postgres
  test "the certified classifier decision survives a PostgreSQL record round trip" do
    {agent, config, request} = pause(:postgres)
    opts = authorized()
    classifier = classifier(fn _ -> choice("deny") end)

    assert {:ok, review} =
             Approval.review(
               config.store,
               request,
               opts ++ [classifier: classifier, version: "sql"]
             )

    assert {:ok, %{continuation: reference}} = Approval.commit(config.store, review, opts)

    assert {:ok, %{kind: :classifier, action: :deny, version: "sql"}} =
             Approval.evidence(config.store, request)

    assert {:ok, %{output: "done"}} = ExAgent.resume(agent, reference, continuation: config)
    refute_received :effect
  end

  defp classifier(fun) do
    Classifier.new(
      adapter: %Adapter{fun: fun},
      labels: %{"allow" => "Meets policy", "deny" => "Violates policy", "ask" => "Unsure"}
    )
  end

  defp choice(label) do
    {:ok,
     %Classifier.Result{
       label: label,
       confidence: 0.8,
       usage: %Usage{input_tokens: 2, output_tokens: 0}
     }}
  end

  defp call(name) do
    %Part.ToolCall{tool_name: "lookup", tool_call_id: "lookup-1", args: %{"name" => name}}
  end

  defp pause(backend \\ :ets, expires_at \\ nil) do
    owner = self()
    {store, durability} = store(backend)

    model = %Test{script: [{:tool_calls, [call("entry")]}, "done"]}

    tool =
      Tool.new(
        name: "lookup",
        requires_approval: true,
        takes_ctx: false,
        call: fn _ ->
          send(owner, :effect)
          "found"
        end
      )

    agent = ExAgent.new(model: model, tools: [tool])
    permissions = Permissions.new!(default: :ask)

    config = %{
      store: store,
      id: "approval",
      durability: durability,
      expires_at: expires_at,
      lease_ms: 60_000,
      definition: %{"id" => "verdict_test", "version" => "1"},
      policy: %{"id" => "approval_test", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }

    assert {:ok, %{status: :paused}} =
             ExAgent.run(agent, "ask", continuation: config, permissions: permissions)

    assert {:ok, [request]} = Continuation.pending(config.store, config.id)
    {agent, config, request}
  end

  defp store(:ets) do
    table = __MODULE__.Snapshots
    start_supervised!({Store.ETS, name: table})
    {Store.scoped({Store.ETS, table}, "verdict"), :ephemeral}
  end

  defp store(:postgres),
    do:
      {Store.scoped({Store.Postgres, ExAgent.TestRepo}, ExAgent.Run.new_id("verdict")), :durable}

  defp authorized do
    [
      actor: :worker,
      authorize: fn :worker, op, %{tool_name: "lookup", policy: %{"id" => "approval_test"}}
                    when op in [:review, :approve, :deny] ->
        {:ok, "policy-worker"}
      end
    ]
  end
end
