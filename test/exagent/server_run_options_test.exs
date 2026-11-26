defmodule ExAgent.ServerRunOptionsTest do
  use ExUnit.Case, async: true
  import ExAgent.TestSupport.Read, only: [read_ok!: 1]

  alias ExAgent.{Event, Message, Models.Test, Permissions, PubSub, Server, Tool}
  alias ExAgent.Message.Part

  @resume_ref %{version: 1, id: "conversation", record_id: "record", run_id: "run", revision: 1}

  test "an invalid chat wait cannot enqueue a turn" do
    owner = self()

    respond = fn ->
      send(owner, :called)
      "ok"
    end

    model = %Test{script: [respond]}
    server = start_supervised!({Server, agent: ExAgent.new(model: model)})
    message = "call timeout must be :infinity or an integer in 0..4294967295 milliseconds"
    :ok = :sys.suspend(server)

    try do
      for timeout <- [4_294_967_296, -1, nil, 1.0] do
        assert_raise ArgumentError, message, fn ->
          Server.chat(server, "invalid", timeout: timeout)
        end
      end

      {:messages, messages} = Process.info(server, :messages)
      refute Enum.any?(messages, &match?({:"$gen_call", _, {:chat, _, _}}, &1))
    after
      :sys.resume(server)
    end

    assert {:ok, []} = Server.history(server)
    refute_received :called
    assert {:ok, %{output: "ok"}} = Server.chat(server, "valid", timeout: 4_294_967_295)
    assert_received :called
  end

  test "a malformed history override leaves the confirmed conversation available to the next chat" do
    agent = ExAgent.new(model: %Test{script: ["first", "second"]})
    server = start_supervised!({Server, agent: agent})
    assert {:ok, first} = Server.chat(server, "start")
    raw = first.messages |> Message.to_json() |> Jason.decode!()

    assert_raise ArgumentError, ~r/:message_history/, fn ->
      Server.chat(server, "invalid", message_history: raw)
    end

    assert Server.history(server) == {:ok, first.messages}
    assert {:ok, next} = Server.chat(server, "continue", message_history: nil)
    assert next.output == "second"
    assert next.messages == first.messages ++ next.new_messages
  end

  for {action, approval, executed?} <- [
        {:deny, nil, false},
        {:ask, nil, false},
        {:ask, :deny, false},
        {:ask, :approve, true}
      ] do
    test "chat forwards permissions #{action} and approval #{inspect(approval)}" do
      parent = self()
      server = start_supervised!({Server, agent: tool_agent(parent)})
      approve = approval_callback(parent, unquote(approval))

      assert {:ok, result} =
               Server.chat(server, "go",
                 permissions: Permissions.new!(default: unquote(action)),
                 approve: approve
               )

      returns =
        for %Message.Request{parts: parts} <- result.messages,
            %Part.ToolReturn{} = part <- parts,
            do: part.content

      if unquote(executed?) do
        assert "executed" in returns
        assert_receive :executed
      else
        assert Enum.any?(returns, &String.contains?(&1, "not permitted"))
        refute_received :executed
      end

      if unquote(approval != nil), do: assert_receive({:approval, "write"})
    end
  end

  test "cost estimator reaches the budget guard" do
    parent = self()

    # Estimates describe observed request usage, not a prediction on empty usage.
    # The first response spends the budget; no subsequent tool/request may run.
    agent = %{tool_agent(parent) | usage_limits: %ExAgent.UsageLimits{max_budget_cents: 1}}

    server = start_supervised!({Server, agent: agent})

    assert {:error, %ExAgent.RunError{reason: {:usage_limit_exceeded, :budget_cents, 2}}} =
             Server.chat(server, "go",
               estimate_cost: fn usage ->
                 send(parent, {:estimated, usage})
                 2
               end
             )

    assert_receive {:estimated, %Message.Usage{input_tokens: 1, output_tokens: 1}}
    refute_received :executed
  end

  test "request functions reject malformed options before contacting the Server" do
    server = __MODULE__.Unregistered
    assert Process.whereis(server) == nil
    opts = [{"deadline", System.monotonic_time(:millisecond) - 1}, {:deps, "private value"}]

    for request <- [
          fn -> Server.chat(server, "go", opts) end,
          fn -> Server.send_message(server, "go", opts) end,
          fn -> Server.steer(server, "go", opts) end,
          fn -> Server.resume(server, @resume_ref, opts) end
        ] do
      assert_raise ArgumentError, "run options must be a keyword list", request
    end
  end

  test "each request function accepts only the options that apply to it" do
    server = __MODULE__.Unregistered

    for {request, key} <- [
          {fn -> Server.steer(server, "go", queue: false) end, :queue},
          {fn -> Server.resume(server, @resume_ref, request_id: "caller") end, :request_id},
          {fn -> Server.resume(server, @resume_ref, message_history: []) end, :message_history},
          {fn -> Server.abort(server, request_id: "caller") end, :request_id},
          {fn -> Server.reset(server, timeout: 1, timeout: 2) end, :timeout}
        ] do
      assert_raise ArgumentError, ~r/options: \[#{inspect(key)}\]$/, request
    end

    for request <- [
          fn -> Server.abort(server, timeout: -1) end,
          fn -> Server.set_model(server, "test", timeout: nil) end,
          fn -> Server.checkpoint(server, timeout: 1.5) end
        ] do
      assert_raise ArgumentError, ~r/^call timeout/, request
    end

    assert {:error, :unavailable} = Server.abort(server, timeout: 10)
    assert {:error, :unavailable} = Server.resume(server, @resume_ref, timeout: 10)
    assert {:error, :unavailable} = Server.send_message(server, "go", timeout: 10)
  end

  test "turn limits only tighten the definition and stay attached to a keyed receipt" do
    owner = self()
    agent = %{tool_agent(owner) | usage_limits: %ExAgent.UsageLimits{request_limit: 1}}
    server = start_supervised!({Server, agent: agent})
    key = Server.new_admission_key()
    limits = %ExAgent.UsageLimits{request_limit: 0}

    assert_raise ArgumentError, ~r/usage_limits/, fn ->
      Server.send_message(server, "invalid", usage_limits: %{request_limit: 1})
    end

    assert {:ok, receipt} =
             Server.send_message(server, "reserved", usage_limits: limits, idempotency_key: key)

    assert {:ok, ^receipt} =
             Server.send_message(server, "reserved", usage_limits: limits, idempotency_key: key)

    assert {:error, :idempotency_conflict} =
             Server.send_message(server, "reserved",
               usage_limits: %{limits | request_limit: 3},
               idempotency_key: key
             )

    other = start_supervised!({Server, agent: agent}, id: :definition_cap)

    assert {:error, %ExAgent.RunError{reason: {:usage_limit_exceeded, :request_limit, 1}}} =
             Server.chat(other, "use definition cap", usage_limits: %{limits | request_limit: 3})

    assert {:error, %ExAgent.RunError{reason: {:usage_limit_exceeded, :request_limit, 0}}} =
             Server.chat(other, "refuse before model", usage_limits: limits)
  end

  test "HTTP admission keys round-trip with original identity and expiry" do
    for key <- [
          Server.new_admission_key(),
          {9_223_372_036_854_775_807, String.duplicate("ñ", 256)}
        ] do
      encoded = Server.encode_admission_key(key)
      assert encoded =~ ~r/\A[A-Za-z0-9_-]+\z/
      assert {:ok, ^key} = Server.decode_admission_key(encoded)
      assert {:error, :invalid_admission_key} = Server.decode_admission_key(encoded <> "=")
    end

    for invalid <- [nil, "", "ak1_", "ak1_" <> String.duplicate("A", 695)] do
      assert {:error, :invalid_admission_key} = Server.decode_admission_key(invalid)
    end
  end

  test "a persisted turn cap survives a resumed attempt" do
    alias ExAgent.{Continuation, Store, UsageLimits}

    agent = tool_agent(self())
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "budgets")
    ref = %{"id" => "budget-test", "version" => "1"}

    config = %{
      id: "budget",
      store: store,
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: %{
        dump: fn model -> {:ok, model.index} end,
        load: fn model, index -> {:ok, %{model | index: index}} end
      }
    }

    server =
      start_supervised!(
        {Server,
         agent: agent,
         agent_id: config.id,
         namespace: "budgets",
         store: store,
         continuation: Map.drop(config, [:id, :store])}
      )

    assert {:ok, %{status: :paused}} =
             Server.chat(server, "go",
               usage_limits: %UsageLimits{request_limit: 1, accounting: :estimated},
               permissions: Permissions.new!(default: :ask)
             )

    assert {:ok, [approval]} = Continuation.pending(store, config.id)

    assert {:ok, %{continuation: reference}} =
             Continuation.decide(store, approval, :approve,
               actor: :operator,
               authorize: fn :operator, :approve, _ -> {:ok, "operator"} end
             )

    assert {:error, %ExAgent.RunError{reason: {:usage_limit_exceeded, :request_limit, 1}}} =
             Server.resume(server, reference,
               usage_limits: %UsageLimits{request_limit: 3, accounting: :estimated}
             )

    assert_received :executed
    refute_received :executed
  end

  test "an IO control waits only for its own timeout" do
    server = start_supervised!({Server, agent: ExAgent.new(model: %Test{})})
    :ok = :sys.suspend(server)

    try do
      started = System.monotonic_time(:millisecond)
      assert {:error, :result_unconfirmed} = Server.reset(server, timeout: 50)
      assert {:error, :result_unconfirmed} = Server.abort(server, timeout: 50)
      assert System.monotonic_time(:millisecond) - started < 2_000
    after
      :sys.resume(server)
    end

    assert :ok = Server.reset(server, timeout: :infinity)
  end

  test "queued send_message and steer retain per-run options" do
    parent = self()

    blocking = %Test{
      script: [
        fn ->
          send(parent, {:blocked, self()})

          receive do
            :go -> "done"
          end
        end
      ]
    }

    server = start_supervised!({Server, agent: tool_agent(parent, blocking), pubsub: :local})

    :ok =
      PubSub.subscribe(
        {ExAgent.PubSub.Local, []},
        Event.agent_topic(:sys.get_state(server).agent_id)
      )

    assert {:ok, %{request_id: first}} = Server.send_message(server, "block")
    assert_receive {:blocked, worker}, 1000
    before = Map.take(read_ok!(Server.health(server)), [:pending, :pending_bytes])

    assert_raise ArgumentError, "run options must be a keyword list", fn ->
      Server.send_message(server, "invalid", [{"deadline", 0}])
    end

    allow = Permissions.new!(default: :allow)
    deny = Permissions.new!(default: :deny)

    assert_raise ArgumentError,
                 "unknown or duplicate Server request options: [:permission]",
                 fn ->
                   Server.send_message(server, "invalid", permission: deny)
                 end

    assert_raise ArgumentError,
                 "unknown or duplicate Server request options: [:permissions]",
                 fn ->
                   Server.steer(server, "invalid", permissions: allow, permissions: deny)
                 end

    assert {:error, {:invalid_prompt_part, 0}} = Server.steer(server, [%{type: :video}])
    assert before == %{pending: 0, pending_bytes: 0}
    assert Map.take(read_ok!(Server.health(server)), [:pending, :pending_bytes]) == before
    assert {:ok, %{request_id: queued}} = Server.send_message(server, "queued", permissions: deny)
    assert {:ok, %{request_id: steered}} = Server.steer(server, "steered", permissions: deny)
    send(worker, :go)

    finished =
      for _ <- 1..3 do
        assert_receive {:exagent_event, %Event{type: :run_finished, request_id: id}}, 1000
        id
      end

    assert finished == [first, steered, queued]

    prompts =
      for %Message.Request{parts: parts} <- read_ok!(Server.history(server)),
          %Part.User{content: prompt} <- parts,
          do: prompt

    assert prompts == ["block", "steered", "queued"]
    refute_received :executed

    returns =
      for %Message.Request{parts: parts} <- read_ok!(Server.history(server)),
          %Part.ToolReturn{} = part <- parts,
          do: part.content

    assert length(returns) == 2
    assert Enum.all?(returns, &String.contains?(&1, "not permitted"))
  end

  test "an expired negative absolute deadline is forwarded before any model request" do
    parent = self()

    model = %Test{
      script: [
        fn ->
          send(parent, :unexpected_model_request)
          "too late"
        end
      ]
    }

    server = start_supervised!({Server, agent: ExAgent.new(model: model)})
    deadline = min(-1, System.monotonic_time(:millisecond) - 1)

    assert {:error, %ExAgent.RunError{reason: :deadline_exceeded}} =
             Server.chat(server, "go", deadline: deadline)

    refute_received :unexpected_model_request
  end

  test "an invalid run value raises in the caller before any model request" do
    parent = self()

    model = %Test{
      script: [
        fn ->
          send(parent, :unexpected_model_request)
          "unbounded"
        end
      ]
    }

    server = start_supervised!({Server, agent: ExAgent.new(model: model)})

    for request <- [
          fn -> Server.chat(server, "go", max_concurrent_requests: 0) end,
          fn -> Server.send_message(server, "go", stream_text: :yes) end,
          fn -> Server.resume(server, @resume_ref, permissions: :allow) end
        ] do
      assert_raise ArgumentError, ~r/^invalid run option :/, request
    end

    assert read_ok!(Server.health(server)).status == :idle
    refute_received :unexpected_model_request
  end

  test "model-aware arity-two pricing survives the Server boundary" do
    parent = self()

    server =
      start_supervised!(
        {Server,
         agent:
           ExAgent.new(
             model: %Test{
               usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
               label: "priced"
             }
           )}
      )

    estimator = fn identity, usage ->
      send(parent, {:model_priced, identity, usage})
      if (usage.input_tokens || 0) + (usage.output_tokens || 0) == 0, do: 0, else: 2
    end

    assert {:ok, result} =
             Server.chat(server, "go",
               estimate_cost: estimator,
               deadline: System.monotonic_time(:millisecond) + 30_000,
               max_concurrent_requests: 1
             )

    assert_receive {:model_priced, _identity, %Message.Usage{}}
    assert result.cost_cents == 2
    assert result.cost_status == :known
  end

  test "explicit history stays supported and internal event/run options cannot be replaced" do
    parent = self()
    agent = ExAgent.new(model: %Test{label: "ok"}, instructions: "system")
    server = start_supervised!({Server, agent: agent, pubsub: :local})

    :ok =
      PubSub.subscribe(
        {ExAgent.PubSub.Local, []},
        Event.agent_topic(:sys.get_state(server).agent_id)
      )

    opts = [
      run_id: "injected",
      root_run_id: "injected-root",
      parent_run_id: "injected-parent",
      model_request_id: "injected-request",
      execution_scope: self(),
      parent_context: %{execution_scope: self()},
      on_progress: fn _ -> send(parent, :injected_progress) end,
      on_event: fn e -> send(parent, {:injected, e}) end,
      prepend_instructions: false
    ]

    for {key, _} = option <- opts do
      assert_raise ArgumentError,
                   "unknown or duplicate Server request options: #{inspect([key])}",
                   fn ->
                     Server.chat(server, "invalid", [option])
                   end
    end

    assert Server.history(server) == {:ok, []}
    assert {:ok, first} = Server.chat(server, "first")
    assert %Message.Request{parts: [%Part.System{}, %Part.User{}]} = hd(first.messages)
    assert_receive {:exagent_event, %Event{type: :run_started, run_id: id}}
    refute id == "injected"
    assert first.root_run_id == first.run_id
    assert first.parent_run_id == nil
    refute first.model_request_id == "injected-request"
    refute_received :injected_progress
    refute_received {:injected, _}
    history = [Message.new_request([%Part.User{content: "shared"}])]
    assert {:ok, result} = Server.chat(server, "next", message_history: history)
    assert Enum.take(result.messages, 1) == history
    assert length(result.messages) == 3
    assert {:ok, fresh} = Server.chat(server, "fresh", message_history: [])
    assert length(fresh.messages) == 2
    assert %Message.Request{parts: [%Part.System{}, %Part.User{}]} = hd(fresh.messages)
  end

  defp approval_callback(_parent, nil), do: nil

  defp approval_callback(parent, approval) do
    fn call ->
      send(parent, {:approval, call.tool_name})
      approval
    end
  end

  defp tool_agent(parent, initial_model \\ nil) do
    tool =
      Tool.new(
        name: "write",
        takes_ctx: false,
        call: fn _ ->
          send(parent, :executed)
          {:ok, "executed"}
        end
      )

    call = {:tool_calls, [%Part.ToolCall{tool_name: "write", args: %{}}]}
    script = if(initial_model, do: initial_model.script, else: []) ++ [call, "done", call, "done"]

    ExAgent.new(
      model: %Test{
        usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
        script: script
      },
      tools: [tool]
    )
  end
end
