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

  defp pause(backend \\ :ets) do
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
      expires_at: nil,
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
