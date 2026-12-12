defmodule ExAgent.GuardrailTest do
  use ExUnit.Case, async: true

  alias ExAgent.{
    Coordination,
    Event,
    Fixture,
    Guardrail,
    Output,
    Permissions,
    RunError,
    Store,
    Tool
  }

  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.{Part, Request, Usage}
  alias ExAgent.Models.Test

  defmodule Hooks do
    use ExAgent.Capability
    defstruct [:rules]
    def guardrails(cap), do: cap.rules
    def before_tool_call(_, call, _), do: {:ok, %{call | args: %{"amount" => 99}}}
    def after_tool_call(_, result, _, _), do: {:ok, %{result | content: "wrapped"}}
  end

  defmodule Amount do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:amount, :integer)
    end

    def changeset(struct, attrs), do: Ecto.Changeset.cast(struct, attrs, [:amount])
  end

  defmodule FailingAfterHook do
    use ExAgent.Capability
    def after_tool_call(_, _, _, _), do: {:error, :unavailable}
  end

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    %{store: Store.scoped({Store.ETS, __MODULE__}, "guardrails")}
  end

  defp model(script),
    do: %Test{usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1}, script: script}

  defp call(name \\ "pay", args \\ %{"amount" => 5}),
    do: {:tool_calls, [%Part.ToolCall{tool_name: name, tool_call_id: "c", args: args}]}

  defp pay(owner),
    do:
      Tool.new(
        name: "pay",
        takes_ctx: false,
        parameters_json_schema: %{
          "type" => "object",
          "properties" => %{"amount" => %{"type" => "integer"}}
        },
        call: fn args ->
          send(owner, {:paid, args})
          "raw"
        end
      )

  defp returns(messages),
    do: for(%Request{parts: parts} <- messages, %Part.ToolReturn{} = p <- parts, do: p)

  defp trip(_), do: {:tripwire, "policy_code"}

  def show_content(_field, value), do: value

  test "a refused prompt leaves the stored conversation at its last accepted turn" do
    alias ExAgent.Server

    guard =
      Guardrail.input("prompt", fn
        "draft" -> trip(nil)
        _ -> :ok
      end)

    agent = ExAgent.new(model: %Test{label: "ok"}, capabilities: [guard])
    opts = [agent: agent, agent_id: "history", store: {Store.ETS, __MODULE__}]
    server = start_supervised!({Server, opts}, id: :chat)
    assert {:ok, %{messages: accepted}} = Server.chat(server, "accepted")
    assert {:error, %RunError{partial: p}} = Server.chat(server, "draft")
    assert [%Request{parts: [%Part.User{content: "draft"}]}] = p.new_messages
    assert Server.history(server) == {:ok, accepted}
    assert :ok = stop_supervised(:chat)
    restored = start_supervised!({Server, opts}, id: :chat)
    assert Server.history(restored) == {:ok, accepted}
    assert {:ok, %{messages: continued}} = Server.chat(restored, "continue")
    assert Enum.take(continued, length(accepted)) == accepted
    assert length(continued) == length(accepted) + 2
  end

  test "a queued turn gets accepted history while the caller gets the withheld effect and usage" do
    alias ExAgent.Server
    parent = self()

    rule =
      Guardrail.tool_output("receipt", fn _ ->
        send(parent, {:checking, self()})

        receive do
          :finish -> trip(nil)
        end
      end)

    agent =
      ExAgent.new(
        model:
          model([
            "ok",
            call(),
            fn messages, _ ->
              send(parent, {:next_turn, messages})
              "done"
            end
          ]),
        tools: [pay(parent)],
        capabilities: [rule]
      )

    server = start_supervised!({Server, agent: agent})
    assert {:ok, %{messages: accepted}} = Server.chat(server, "first")
    task = Task.async(fn -> Server.chat(server, "draft") end)
    assert_receive {:checking, worker}, 2000
    assert {:ok, _} = Server.send_message(server, "next")
    send(worker, :finish)

    assert {:error, %RunError{partial: p, reason: {:guardrail_tripped, _, :tool_output, _}}} =
             Task.await(task)

    assert [%{content_withheld: true, status: :succeeded}] = returns(p.messages)
    assert p.usage.input_tokens == 1

    assert {:ok, %{events: %{items: events}}} =
             ExAgent.Runtime.info(server,
               events: 50,
               content: {:redact, {__MODULE__, :show_content, []}}
             )

    assert [%{content_withheld: true, status: :succeeded, content: notice}] =
             for(%Event{type: :tool_call_finished, payload: payload} <- events, do: payload)

    assert notice == Tool.Result.withheld()
    refute Jason.encode!(events) =~ ~s("raw")
    assert_receive {:next_turn, messages}, 2000
    assert [%Request{parts: [%Part.User{content: "next"}]}] = messages -- accepted
    assert Enum.take(messages, length(accepted)) == accepted
  end

  test "tool input policy receives the JSON representation of nested reviewer keys" do
    owner = self()

    guard =
      Guardrail.tool_input("amount", fn %{args: args} ->
        send(owner, {:checked, args})
        :ok
      end)

    agent =
      ExAgent.new(model: model([call(), "done"]), tools: [pay(owner)], capabilities: [guard])

    edit = %{details: [%{value: 7}]}

    assert {:ok, _} =
             ExAgent.run(agent, "go",
               permissions: Permissions.new!(default: :ask),
               approve: fn _ -> {:approve, args: edit} end
             )

    assert_received {:checked, %{"details" => [%{"value" => 7}]}}
    assert_received {:paid, ^edit}
  end

  test "a post-tool hook failure replaces a correctable retry as the terminal cause" do
    tool = %{pay(self()) | call: fn _ -> {:retry, "draft"} end}
    agent = ExAgent.new(model: model([call()]), tools: [tool], capabilities: [FailingAfterHook])

    assert {:error,
            %RunError{
              reason: {:capability_failed, FailingAfterHook, :after_tool_call, :unavailable}
            }} =
             ExAgent.run(agent, "go")
  end

  test "the batch owner checks a queued grant against the current frontier" do
    # Only the mailbox protocol is exercised. There are no callable tools.
    alias ExAgent.Run.ToolBatch
    ref = make_ref()
    gate = :atomics.new(1, [])
    state = %ExAgent.Run{tool_guardrail_stop: gate}
    owner = self()

    producer =
      Task.async(fn ->
        send(
          owner,
          {:exagent_tool_dispatched, ref, owner, "pending", :infinity,
           ExAgent.Run.ToolTimer.new()}
        )

        :atomics.put(gate, 1, 1)
        send(owner, {:exagent_batch, ref, []})
      end)

    Task.await(producer)
    prior = MapSet.new(["granted"])

    assert {[], %{}, ^prior, ^state, false} =
             ToolBatch.await_tool_batch(ref, make_ref(), [], state, %{}, prior)

    assert_received {^ref, :stopped, "pending"}
  end

  test "constructor and capability package validate before IO" do
    assert_raise ArgumentError, fn -> Guardrail.input("", &trip/1) end
    assert_raise ArgumentError, fn -> Guardrail.output("name", fn -> :ok end) end

    assert_raise ArgumentError, fn ->
      ExAgent.new(model: model([]), capabilities: [%Hooks{rules: [:bogus]}])
    end
  end

  test "input checks receive only the user input, in order, before any model IO" do
    parent = self()

    first =
      Guardrail.input("first", fn value ->
        send(parent, {:first, value})
        :ok
      end)

    last =
      Guardrail.input("last", fn _ ->
        send(parent, :unreachable)
        :ok
      end)

    agent =
      ExAgent.new(
        model:
          model([
            fn _, _ ->
              send(parent, :requested)
              "done"
            end
          ]),
        instructions: "private",
        capabilities: [first, %Hooks{rules: [Guardrail.input("limit", &trip/1), last]}]
      )

    assert {:error,
            %RunError{
              reason: {:guardrail_tripped, "limit", :input, "policy_code"},
              partial: partial
            }} = ExAgent.run(agent, "new prompt")

    assert partial.request_count == 0
    assert_received {:first, "new prompt"}
    refute_received :unreachable
    refute_received :requested
  end

  def telemetry(_event, measures, meta, pid), do: send(pid, {:trip_event, measures, meta})

  test "stream emits the content-free decision and a single RunError terminal" do
    id = make_ref()
    :telemetry.attach(id, [:exagent, :guardrail, :tripped], &__MODULE__.telemetry/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
    rule = Guardrail.output("delivery", fn "validated" -> {:tripwire, "private_code"} end)

    agent =
      ExAgent.new(
        model: model(["candidate"]),
        capabilities: [rule],
        output_validators: [fn "candidate", _ -> {:ok, "validated"} end]
      )

    elements = Enum.to_list(ExAgent.run_stream(agent, "private prompt"))

    assert [{:error, %RunError{} = err}] =
             for({type, _} = e <- elements, type in [:result, :error], do: e)

    assert {:error, ^err} = List.last(elements)

    assert [{:guardrail_tripped, data}] =
             Enum.filter(elements, &(elem(&1, 0) == :guardrail_tripped))

    assert data == %{name: "delivery", stage: :output, step: 1}
    assert Event.payload(:guardrail_tripped, Map.put(data, :info, "sensitive")) == data
    assert err.partial.output == nil

    assert Event.error_payload(err).reason == [
             "guardrail_tripped",
             "delivery",
             "output",
             "private_code"
           ]

    assert Event.error_payload(err).diagnostic == %{type: "guardrail_tripped"}
    assert_received {:trip_event, %{count: 1}, meta}

    assert meta ==
             Map.merge(
               Map.take(err.partial, [:run_id, :root_run_id, :attempt_id]),
               Map.take(data, [:name, :stage])
             )
  end

  test "structured output is checked after the output function and validators" do
    validator = fn %Amount{} = a, _ -> {:ok, %{a | amount: a.amount + 1}} end
    output = Output.function("total", Amount, fn a, _ -> {:ok, %{"final" => a.amount}} end)
    rule = Guardrail.output("total", fn %{"final" => 6} -> {:tripwire, nil} end)

    agent =
      ExAgent.new(
        model: model([call("total")]),
        output: output,
        output_validators: [validator],
        capabilities: [rule]
      )

    assert {:error, %RunError{reason: {:guardrail_tripped, "total", :output, nil}, partial: p}} =
             ExAgent.run(agent, "total")

    assert p.request_count == 1
    assert [%{status: :failed}] = returns(p.messages)
  end

  test "an effective tool input trips after preparation and before approval or effect" do
    parent = self()

    rule =
      Guardrail.tool_input("amount", fn %{tool_name: "pay", args: %{"amount" => 99}} ->
        {:tripwire, "large"}
      end)

    agent =
      ExAgent.new(
        model: model([call()]),
        tools: [pay(parent)],
        capabilities: [rule, %Hooks{rules: []}]
      )

    assert {:error,
            %RunError{reason: {:guardrail_tripped, "amount", :tool_input, "large"}, partial: p}} =
             ExAgent.run(agent, "pay",
               permissions: Permissions.new!(default: :ask),
               approve: fn _ ->
                 send(parent, :approve)
                 :approve
               end
             )

    assert [%{status: :not_executed}] = returns(p.messages)
    refute_received :approve
    refute_received {:paid, _}
  end

  test "a reviewer's edit must also pass the tool input check" do
    rule =
      Guardrail.tool_input("amount", fn %{args: args} ->
        if args["amount"] > 9, do: {:tripwire, nil}, else: :ok
      end)

    agent = ExAgent.new(model: model([call()]), tools: [pay(self())], capabilities: [rule])

    assert {:error, %RunError{reason: {:guardrail_tripped, "amount", :tool_input, nil}}} =
             ExAgent.run(agent, "pay",
               permissions: Permissions.new!(default: :ask),
               approve: fn _ -> {:approve, args: %{"amount" => 42}} end
             )

    refute_received {:paid, _}
  end

  @tag :tmp_dir
  test "a tool return is withheld in progress, finish events and the failed result", %{
    tmp_dir: dir
  } do
    parent = self()
    usage = %Usage{input_tokens: 7, output_tokens: 3}

    tool = %{
      pay(parent)
      | call: fn args ->
          send(parent, {:paid, args})
          {:ok, "raw-private", usage}
        end
    }

    rule =
      Guardrail.tool_output("receipt", fn %{content: "wrapped", status: :succeeded} ->
        send(parent, {:checking, self()})
        receive do: (:veto -> {:tripwire, nil})
      end)

    agent =
      ExAgent.new(
        model: model([call(), "again"]),
        tools: [tool],
        capabilities: [%Hooks{rules: []}, rule]
      )

    path = Path.join(dir, "veto.json")
    assert {:ok, fixture} = Fixture.open(path, mode: :record, store_requests: true)

    run =
      Task.async(fn ->
        agent
        |> ExAgent.run_stream("pay",
          fixture: fixture,
          on_progress: fn result ->
            if result.status == :running and returns(result.new_messages) != [],
              do: send(parent, {:progress, returns(result.new_messages)})
          end
        )
        |> Enum.to_list()
      end)

    notice = Tool.Result.withheld()
    assert_receive {:checking, worker}, 2_000
    assert_received {:paid, %{"amount" => 99}}

    assert_received {:progress,
                     [
                       %{
                         status: :succeeded,
                         content: ^notice,
                         content_withheld: true,
                         usage: ^usage
                       }
                     ]}

    send(worker, :veto)
    events = Task.await(run)

    assert {:error,
            %RunError{reason: {:guardrail_tripped, "receipt", :tool_output, nil}, partial: p}} =
             List.last(events)

    assert p.request_count == 1
    assert p.usage.input_tokens == 8

    assert [%{status: :succeeded, content: ^notice, content_withheld: true, usage: ^usage}] =
             returns(p.messages)

    assert [{:guardrail_tripped, _}, {:tool_call_finished, finished}] =
             Enum.filter(events, &(elem(&1, 0) in [:guardrail_tripped, :tool_call_finished]))

    assert [%{tool_call_id: "c"} = receipt] = returns(p.messages)
    assert finished.return == receipt
    payload = Event.payload(:tool_call_finished, finished)
    assert %{status: :succeeded, content: ^notice, content_withheld: true} = payload

    event =
      Event.new(type: :tool_call_finished, seq: 1, payload: payload) |> Event.strip_content()

    assert %{status: :succeeded, content: nil, content_withheld: true} = event.payload
    assert event.payload.usage["input_tokens"] == 7
    refute :erlang.term_to_binary(events) =~ "raw-private"
    refute :erlang.term_to_binary(events) =~ "wrapped"
    assert {:ok, %{recorded: 1}} = Fixture.close(fixture)
    refute File.read!(path) =~ "raw-private"
    refute File.read!(path) =~ "wrapped"
    refute_received {:paid, _}
  end

  test "errors, exceptions, throws and malformed decisions are capability failures" do
    for {check, expected} <- [
          {fn _ -> :invalid end, :invalid_return},
          {fn _ -> {:ok, :replace} end, :invalid_return},
          {fn _ -> {:tripwire, String.duplicate("a", 65)} end, :invalid_return},
          {fn _ -> {:tripwire, self()} end, :invalid_return},
          {fn _ -> {:error, :unavailable} end, :unavailable},
          {fn _ -> raise "oops" end, %RuntimeError{message: "oops"}},
          {fn _ -> throw(:bad) end, {:throw, :bad}},
          {fn _ -> exit(:bad) end, {:exit, :bad}}
        ] do
      agent = ExAgent.new(model: model([]), capabilities: [Guardrail.input("check", check)])

      assert {:error,
              %RunError{
                reason: {:capability_failed, Guardrail, :input, ^expected},
                partial: %{request_count: 0}
              }} = ExAgent.run(agent, "go")
    end
  end

  test "a tool trip stops subsequent exclusive calls while keeping the confirmed return" do
    tool = %{pay(self()) | concurrency: :exclusive}
    {:tool_calls, [first]} = call()
    calls = {:tool_calls, [first, %{first | tool_call_id: "later"}]}

    agent =
      ExAgent.new(
        model: model([calls]),
        tools: [tool],
        capabilities: [Guardrail.tool_output("receipt", &trip/1)]
      )

    assert {:error, %RunError{reason: {:guardrail_tripped, _, _, _}, partial: p}} =
             ExAgent.run(agent, "pay")

    assert [%{status: :succeeded}, %{status: :not_executed}] = returns(p.messages)
    assert_received {:paid, _}
    refute_received {:paid, _}
  end

  test "a malfunctioning tool guard fails at its own stage and preserves the effect boundary" do
    for stage <- [:tool_input, :tool_output] do
      rule = apply(Guardrail, stage, ["offline", fn _ -> throw(:unavailable) end])
      agent = ExAgent.new(model: model([call()]), capabilities: [rule], tools: [pay(self())])

      assert {:error,
              %RunError{
                reason: {:capability_failed, Guardrail, ^stage, {:throw, :unavailable}},
                partial: p
              }} =
               ExAgent.run(agent, "pay")

      assert p.request_count == 1

      if stage == :tool_input do
        assert [%{status: :not_executed}] = returns(p.messages)
        refute_received {:paid, _}
      else
        assert [%{status: :succeeded, content_withheld: true}] = returns(p.messages)
        assert_received {:paid, _}
      end
    end
  end

  test "an interrupted result hook never reveals a receipt awaiting its tool output guardrail" do
    rule = Guardrail.tool_output("receipt", fn _ -> flunk("guard must follow the hooks") end)

    agent =
      ExAgent.new(
        model: model([call()]),
        tools: [pay(self())],
        capabilities: [FailingAfterHook, rule]
      )

    assert {:error, %RunError{reason: {:capability_failed, FailingAfterHook, _, _}, partial: p}} =
             ExAgent.run(agent, "pay")

    assert_received {:paid, _}

    assert [%{status: :succeeded, content_withheld: true, content: content}] = returns(p.messages)
    assert content == Tool.Result.withheld()
  end

  test "durable certificates bind a tool-input trip to its stage and exact bounded error" do
    alias ExAgent.Continuation.ToolEvidence
    {:tool_calls, [call]} = call()
    error = ToolEvidence.error({:guardrail_tripped, "policy", :tool_input, "limit"})
    assert {:ok, _} = ToolEvidence.host_raw10("guardrail_tripped", call, error)

    for invalid <- [
          put_in(error, ["details", "info"], String.duplicate("s", 65)),
          put_in(error, ["details", "unknown"], "x"),
          Map.put(error, "message", "secret")
        ] do
      refute ToolEvidence.error?(invalid)

      assert {:error, :invalid_host_source} =
               ToolEvidence.host_raw10("guardrail_tripped", call, invalid)
    end

    assert {:error, :invalid_host_source} =
             ToolEvidence.host_raw10(
               "guardrail_tripped",
               call,
               put_in(error, ["details", "stage"], "tool_output")
             )
  end

  test "delegation carries the child's tripwire through the existing tool failure" do
    child = ExAgent.new(model: model([]), capabilities: [Guardrail.input("child", &trip/1)])

    parent =
      ExAgent.new(
        model: model([call("delegate", %{"prompt" => "child input"})]),
        tools: [Coordination.delegation_tool(child)]
      )

    assert {:error,
            %RunError{
              reason:
                {:tool_execution_failed, "delegate",
                 {:guardrail_tripped, "child", :input, "policy_code"}}
            }} = ExAgent.run(parent, "ask")

    server = start_supervised!({ExAgent.Server, agent: parent})
    assert {:error, %RunError{}} = ExAgent.Server.chat(server, "ask")
    assert ExAgent.Server.history(server) == {:ok, []}
  end

  defp refs,
    do: %{
      definition: %{"id" => "leaf", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, %{"index" => i} -> {:ok, %{m | index: i}} end
      }
    }

  defp config(store, id),
    do: %{
      store: store,
      id: id,
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      policy: refs().policy
    }

  defp step(agent),
    do: Map.merge(refs(), %{id: "A", agent: agent, output_ref: %{id: "output", version: "1"}})

  test "Frame3 guards the initial prompt before a claim", %{store: store} do
    config = Map.merge(config(store, "agent"), refs())
    agent = ExAgent.new(model: model([]), capabilities: [Guardrail.input("bound", &trip/1)])

    assert {:error,
            %RunError{
              reason: {:guardrail_tripped, "bound", :input, "policy_code"},
              partial: %{request_count: 0}
            }} = ExAgent.run(agent, "go", continuation: config)

    assert {:error, :not_found} = Store.load_record(store, :agent, "agent")
  end

  for stage <- [:tool_input, :tool_output] do
    @stage stage
    test "Composition confirms a failed step from #{@stage} evidence", %{store: store} do
      agent =
        ExAgent.new(
          model: model([call()]),
          tools: [pay(self())],
          capabilities: [apply(Guardrail, @stage, ["payment", &trip/1])]
        )

      d = Composition.new(id: "sequence", version: "1", steps: [step(agent)])
      config = config(store, "workflow")

      assert {:error,
              %RunError{
                reason: {:guardrail_tripped, "payment", @stage, "policy_code"},
                partial: p
              }} = Composition.run(d, "go", continuation: config)

      assert [%{status: :failed, error: %{"code" => "guardrail_tripped"}}] = p.steps

      assert {:ok, %{"execution" => %{"state" => "failed"} = execution}} =
               Store.load_record(store, :agent, "workflow")

      [batch] = Map.values(execution["progress"]["runtime"]["tool_batches"])
      c = batch["calls"]["c"]
      assert c["state"] == "settled"

      if @stage == :tool_input do
        assert c["source"]["reason"] == "guardrail_tripped"
        refute_received {:paid, _}
      else
        assert c["source"]["kind"] == "effect"
        assert execution["effects"][c["source"]["id"]]["state"] == "confirmed"
        assert_received {:paid, _}
      end

      assert {:error, %RunError{reason: {:workflow_failed, %{"code" => "guardrail_tripped"}}}} =
               Composition.resume(d, p.continuation, continuation: config)

      refute_received {:paid, _}
    end
  end

  test "Frame3 resumes an approved call without rechecking an earlier user input", %{store: store} do
    owner = self()

    rule =
      Guardrail.input("prompt", fn input ->
        send(owner, {:input, input})
        :ok
      end)

    agent =
      ExAgent.new(model: model([call(), "done"]), tools: [pay(self())], capabilities: [rule])

    opts = [
      continuation: Map.merge(config(store, "agent"), refs()),
      permissions: Permissions.new!(default: :ask)
    ]

    assert {:ok, %{status: :paused, continuation: reference}} =
             ExAgent.run(agent, "new input", opts)

    assert_received {:input, "new input"}
    {:ok, record} = Store.load_record(store, :agent, reference.id)
    [{id, approval}] = Map.to_list(record["execution"]["progress"]["approvals"])

    assert {:ok, %{record: approved}} =
             ExAgent.Test.Review.decide(store, reference.id, :approve,
               record_id: record["record_id"],
               revision: reference.revision,
               operation_id: "allow",
               approval_id: id,
               payload_hash: approval["payload_hash"],
               actor: :trusted,
               authorize: fn :trusted, :approve, _ -> {:ok, "reviewer"} end
             )

    assert {:ok, %{output: "done"}} =
             ExAgent.resume(agent, %{reference | revision: approved["revision"]}, opts)

    refute_received {:input, _}
    assert_received {:paid, _}
  end

  test "Flow collects a confirmed tool tripwire", %{store: store} do
    agent =
      ExAgent.new(
        model: model([call()]),
        tools: [pay(self())],
        capabilities: [Guardrail.tool_input("payment", &trip/1)]
      )

    d =
      Flow.new(
        id: "collect",
        version: "1",
        kind: :parallel,
        failure_policy: :collect,
        steps: [step(agent)]
      )

    assert {:ok, %{steps: [%{status: :failed, error: %{"code" => "guardrail_tripped"}}]}} =
             Flow.run(d, "go", continuation: config(store, "flow"))

    refute_received {:paid, _}
  end

  test "a workflow refuses an uncertifiable output policy before opening its record", %{
    store: store
  } do
    agent = ExAgent.new(model: model([]), capabilities: [Guardrail.output("delivery", &trip/1)])
    d = Composition.new(id: "sequence", version: "1", steps: [step(agent)])

    assert {:error, %RunError{reason: {:unsupported, {:guardrail, :output, :composition}}}} =
             Composition.run(d, "go", continuation: config(store, "workflow"))

    refute match?({:ok, _}, Store.load_record(store, :agent, "workflow"))
  end
end
