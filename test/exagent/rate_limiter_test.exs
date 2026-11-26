defmodule ExAgent.RateLimiterTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Jobs, Message, RateLimiter, RequestError, RunError, Server, Session}
  alias ExAgent.Message.{Response, Usage}
  alias ExAgent.Models.Fallback

  defmodule Model do
    defstruct [:name, :owner, :reply]
    def system(_), do: "provider"
    def model_name(model), do: model.name

    def validate_resume(%{name: "incompatible"}, _, _, _),
      do: {:error, RequestError.wrap({:continuation_mismatch, :target})}

    def validate_resume(%{name: "checked", owner: owner}, _, _, params) do
      send(owner, {:preflight, params.deadline})
      :ok
    end

    def validate_resume(_, _, _, _), do: :ok

    def request(model, _, _, %{rate_admission: nil}) do
      send(model.owner, {:io, model.name, self()})

      reply =
        if model.reply == :hold do
          receive do
            :release -> :ok
            {:release, result} -> result
          end
        else
          model.reply
        end

      case reply do
        %RequestError{} = error ->
          {:error, error}

        _ ->
          {:ok,
           %Response{
             finish_reason: :stop,
             parts: [%Message.Part.Text{content: "ok"}],
             usage: if(is_struct(reply, Usage), do: reply)
           }, model}
      end
    end

    def request_stream(model, m, s, p) do
      case request(model, m, s, p) do
        {:ok, r, updated} -> [{:text_delta, "ok"}, {:response, r, updated}]
        error -> [error]
      end
    end
  end

  setup do
    clock = :atomics.new(1, [])
    %{clock: clock}
  end

  defp start(clock, limits, opts \\ []) do
    start_supervised!(
      {RateLimiter,
       [name: __MODULE__, limits: limits, clock: fn -> :atomics.get(clock, 1) end] ++ opts}
    )
  end

  defp advance(clock, ms) do
    :atomics.add(clock, 1, ms)
    send(__MODULE__, :tick)
  end

  defp model(name, reply), do: %Model{name: name, owner: self(), reply: reply}

  defp agent(model),
    do: ExAgent.new(model: model, rate_limiter: __MODULE__, model_settings: [max_tokens: 20])

  defp run(agent, opts \\ []), do: ExAgent.run(agent, "x", opts)
  defp deadline, do: System.monotonic_time(:millisecond) + 5_000

  defp events,
    do:
      :telemetry_test.attach_event_handlers(
        self(),
        for(e <- [:wait, :reject, :cooldown], do: [:exagent, :rate_limiter, e])
      )

  test "validates keys, options, capacities and registered names at construction" do
    for limits <- [
          %{},
          %{"p" => []},
          %{"p" => [rpm: 0]},
          %{"p" => [x: 2]},
          %{"p" => [rpm: 1, rpm: 2]},
          %{"p" => [rpm: 1], {"p", "m"} => [rpm: 1]}
        ] do
      assert_raise ArgumentError, fn ->
        RateLimiter.child_spec(name: __MODULE__, limits: limits)
      end
    end

    for invalid <- [{:global, __MODULE__}, {:via, Registry, :invalid}, {:via, "registry", "a"}] do
      assert_raise ArgumentError, ~r/:rate_limiter/, fn ->
        ExAgent.new(model: "test", rate_limiter: invalid)
      end
    end

    assert_raise ArgumentError, ~r/:name/, fn ->
      RateLimiter.child_spec(name: self(), limits: %{"p" => [rpm: 1]})
    end

    assert {:error, %RunError{reason: :rate_limiter_unavailable, partial: %{request_count: 0}}} =
             run(agent(model("x", :ok)))

    refute_received {:io, _, _}
  end

  test "via names isolate tenant quotas and follow replacements while a PID selects one owner",
       %{clock: clock} do
    registry = __MODULE__.TenantRegistry
    start_supervised!({Registry, keys: :unique, name: registry})
    a = {:via, Registry, {registry, "tenant-a"}}
    b = {:via, Registry, {registry, "tenant-b"}}

    child = fn name ->
      {RateLimiter,
       name: name, limits: %{"provider" => [rpm: 1]}, clock: fn -> :atomics.get(clock, 1) end}
    end

    first = start_supervised!(child.(a))
    start_supervised!(child.(b))
    by_name = ExAgent.new(model: model("via", :ok), rate_limiter: a)
    by_pid = ExAgent.new(model: model("pid", :ok), rate_limiter: first)
    tenant_b = ExAgent.new(model: model("other", :ok), rate_limiter: b)

    assert {:ok, %{request_count: 1}} = run(by_name, stream_text: true)
    assert {:ok, %{request_count: 1}} = run(tenant_b)

    assert {:error, %{reason: {:rate_limited, "provider", 60_000}}} =
             run(by_pid, deadline: deadline())

    assert :ok = RateLimiter.reset_cooldown(a, "provider")
    assert {:error, :unknown_key} = RateLimiter.reset_cooldown(first, "other")
    stop_supervised!(a)

    assert {:error, :rate_limiter_unavailable} = RateLimiter.reset_cooldown(a, "provider")
    assert {:error, :rate_limiter_unavailable} = RateLimiter.reset_cooldown(first, "provider")
    assert {:error, %{reason: :rate_limiter_unavailable}} = run(by_name)
    assert {:error, %{reason: :rate_limiter_unavailable}} = run(by_pid)

    replacement = start_supervised!(child.(a))
    assert replacement != first
    assert {:ok, %{request_count: 1}} = run(by_name)
    assert {:error, %{reason: :rate_limiter_unavailable}} = run(by_pid)

    stop_supervised!(a)
    stop_supervised!(b)
    stop_supervised!(registry)
    assert {:error, :rate_limiter_unavailable} = RateLimiter.reset_cooldown(a, "provider")
    assert {:error, %{reason: :rate_limiter_unavailable}} = run(by_name)
  end

  test "fallback preserves the request deadline in preflight and reserves only the selected leaf",
       %{clock: clock} do
    start(clock, %{{"provider", "incompatible"} => [tpm: 1], {"provider", "checked"} => [rpm: 1]})

    group =
      Fallback.new(
        models: [Fallback.new(models: [model("incompatible", :ok)]), model("checked", :ok)]
      )

    limit = deadline()
    assert {:ok, %{request_count: 1}} = run(agent(group), deadline: limit)
    assert_receive {:preflight, ^limit}
    refute_received {:preflight, _}
    assert_receive {:io, "checked", _}
    refute_received {:io, "incompatible", _}
  end

  test "concurrent runs queue in order and release on owner death and stream terminal", %{
    clock: clock
  } do
    start(clock, %{"provider" => [concurrency: 1]})
    ref = events()
    agents = for i <- 1..4, do: agent(model(to_string(i), :hold))
    [first | others] = agents
    one = Task.async(fn -> run(first) end)
    assert_receive {:io, "1", _}

    tasks =
      for next <- others do
        task = Task.async(fn -> run(next, stream_text: true) end)
        assert_receive {[:exagent, :rate_limiter, :wait], ^ref, _, %{key: "provider"}}
        task
      end

    [two, three, four] = tasks
    Task.shutdown(two, :brutal_kill)
    Task.shutdown(one, :brutal_kill)
    assert_receive {:io, "3", pid}
    refute_received {:io, "4", _}
    send(pid, :release)
    assert {:ok, %{request_count: 1}} = Task.await(three)
    assert_receive {:io, "4", pid}
    send(pid, :release)
    assert {:ok, _} = Task.await(four)
    refute_received {:io, "2", _}
  end

  test "RPM blocks through the rolling minute and rejects a short deadline without IO", %{
    clock: clock
  } do
    start(clock, %{"provider" => [rpm: 1]})
    ref = events()
    a = agent(model("a", :ok))
    assert {:ok, _} = run(a)
    assert_receive {:io, "a", _}

    assert {:error,
            %RunError{reason: {:rate_limited, "provider", 60_000}, partial: %{request_count: 0}}} =
             run(a, deadline: deadline())

    [two, three] =
      for _ <- 1..2 do
        task = Task.async(fn -> run(a) end)
        assert_receive {[:exagent, :rate_limiter, :wait], ^ref, _, %{key: "provider"}}
        task
      end

    advance(clock, 59_999)
    :sys.get_state(__MODULE__)
    refute_received {:io, _, _}
    advance(clock, 1)
    assert {:ok, _} = Task.await(two)
    assert_receive {:io, "a", _}
    refute_received {:io, "a", _}
    advance(clock, 60_000)
    assert {:ok, _} = Task.await(three)
  end

  test "known input and output settle TPM down or up while unknown usage holds the estimate", %{
    clock: clock
  } do
    start(clock, %{"provider" => [tpm: 45]})
    cheap = agent(model("cheap", %Usage{input_tokens: 2, output_tokens: 1}))
    expensive = agent(model("expensive", %Usage{input_tokens: 35, output_tokens: 12}))
    unknown = agent(model("unknown", nil))
    assert {:ok, _} = run(cheap, stream_text: true)
    assert {:ok, _} = run(unknown)

    assert {:error, %RunError{reason: {:rate_limited, "provider", 60_000}}} =
             run(cheap, deadline: deadline())

    advance(clock, 60_000)
    assert {:ok, _} = run(expensive)

    assert {:error, %RunError{reason: {:rate_limited, "provider", 60_000}}} =
             run(cheap, deadline: deadline())
  end

  test "nested fallback charges individual candidates in buffered and streaming runs", %{
    clock: clock
  } do
    start(clock, %{{"provider", "primary"} => [rpm: 10], {"provider", "backup"} => [rpm: 1]})
    ref = events()
    err = %RequestError{provider: :provider, reason: :busy, status: 503, retry_after_ms: 75_000}
    primary = model("primary", err)
    backup = model("backup", :ok)
    group = Fallback.new(models: [Fallback.new(models: [primary, backup])])

    for stream <- [false, true] do
      assert {:ok, %{request_count: 1}} = run(agent(group), stream_text: stream)
      assert_receive {:io, "primary", _}
      assert_receive {:io, "backup", _}

      assert_receive {[:exagent, :rate_limiter, :cooldown], ^ref, %{wait_ms: 75_000},
                      %{key: {"provider", "primary"}}}

      assert {:error,
              %RunError{
                reason: {:rate_limited, {"provider", "primary"}, 75_000},
                partial: %{request_count: 0}
              }} = run(agent(group), deadline: deadline())

      assert {:error, %RunError{reason: {:rate_limited, {"provider", "backup"}, 60_000}}} =
               run(agent(backup), deadline: deadline())

      refute_received {:io, _, _}
      advance(clock, 75_000)
    end
  end

  test "opt-in skips refused and incompatible leaves, then returns the shortest refusal", %{
    clock: clock
  } do
    start(clock, %{
      {"provider", "primary"} => [tpm: 1],
      {"provider", "incompatible"} => [rpm: 1],
      {"provider", "backup"} => [rpm: 1]
    })

    usage = %Usage{input_tokens: 4, output_tokens: 3}

    group =
      Fallback.new(
        models: [
          Fallback.new(models: [model("primary", :ok), model("incompatible", :ok)]),
          model("backup", usage)
        ],
        fallback_on_quota_denial: true
      )

    for stream? <- [false, true] do
      opts = [stream_text: stream?, deadline: deadline()]
      assert {:ok, result} = run(agent(group), opts)
      assert result.request_count == 1
      assert result.usage_status == :complete
      assert Usage.available_measurements(result.usage) == %{input_tokens: 4, output_tokens: 3}
      assert_received {:io, "backup", _}

      assert {:error,
              %RunError{
                reason: {:rate_limited, {"provider", "backup"}, 60_000},
                partial: %{request_count: 0}
              }} = run(agent(group), opts)

      refute_received {:io, _, _}
      advance(clock, 60_000)
    end
  end

  for stream? <- [false, true] do
    @tag stream?: stream?
    test "local quota opt-in skips an exhausted primary without a deadline (stream: #{stream?})",
         %{clock: clock, stream?: stream?} do
      primary = {"provider", "primary"}
      backup = {"provider", "backup"}
      start(clock, %{primary => [rpm: 1], backup => [rpm: 1]})

      assert {:ok, _} = run(agent(model("primary", :ok)))
      assert_received {:io, "primary", _}
      advance(clock, 1000)

      group =
        Fallback.new(
          models: [Fallback.new(models: [model("primary", :ok)]), model("backup", :ok)],
          fallback_on_quota_denial: true
        )

      ref = events()
      opts = [stream_text: stream?]
      task = Task.async(fn -> run(agent(group), opts) end)

      assert {:ok, {:ok, %{request_count: 1}}} =
               Task.yield(task, 1_500) || Task.shutdown(task, :brutal_kill)

      assert_received {:io, "backup", _}

      assert_received {[:exagent, :rate_limiter, :reject], ^ref, %{wait_ms: 59_000},
                       %{key: ^primary}}

      refute_received {[:exagent, :rate_limiter, :wait], ^ref, _, _}
      refute_received {:io, "primary", _}

      task = Task.async(fn -> run(agent(group), opts) end)

      assert {:ok,
              {:error,
               %RunError{
                 reason: {:rate_limited, ^primary, 59_000},
                 partial: %{request_count: 0}
               }}} = Task.yield(task, 1_500) || Task.shutdown(task, :brutal_kill)

      refute_received {:io, _, _}
    end
  end

  test "TestModel identifies independent Fallback quota buckets", %{clock: clock} do
    primary = struct!(ExAgent.Models.Test, system: "primary", model_name: "small", label: "first")

    backup =
      struct!(ExAgent.Models.Test, system: "secondary", model_name: "large", label: "backup")

    model = Fallback.new(models: [primary, backup], fallback_on_quota_denial: true)
    start(clock, %{{"primary", "small"} => [rpm: 1], {"secondary", "large"} => [rpm: 1]})

    for stream? <- [false, true] do
      assert {:ok, %{output: "first", new_messages: [_, %Response{model_name: "small"}]}} =
               run(agent(model), stream_text: stream?)

      assert {:ok, %{output: "backup", new_messages: [_, %Response{model_name: "large"}]}} =
               run(agent(model), stream_text: stream?)

      assert {:error, %RunError{reason: {:rate_limited, _, 60_000}, partial: %{request_count: 0}}} =
               run(agent(model), stream_text: stream?)

      advance(clock, 60_000)
    end
  end

  test "a delegated agent inherits the root quota before IO", %{clock: clock} do
    start(clock, %{"provider" => [rpm: 1]})
    owner = self()
    child = ExAgent.new(model: model("child", :ok))

    validator = fn _, ctx ->
      send(owner, {:child, ExAgent.run_child(ctx, child, "x", deadline: deadline())})
      :ok
    end

    root =
      ExAgent.new(
        model: model("root", :ok),
        rate_limiter: __MODULE__,
        output_validators: [validator]
      )

    assert {:ok, %{request_count: 1}} = run(root)
    assert_receive {:child, {:error, %RunError{reason: {:rate_limited, "provider", 60_000}}}}
    refute_received {:io, "child", _}
  end

  test "queue capacity and an impossible token estimate refuse before dispatch", %{clock: clock} do
    start(clock, %{"provider" => [tpm: 50, concurrency: 1]}, max_queue: 1)
    a = agent(model("a", :hold))

    assert {:error,
            %RunError{
              reason: {:rate_limited, "provider", :infinity},
              partial: %{request_count: 0}
            }} =
             run(a, model_settings: [max_tokens: 100])

    ref = events()
    owner = Task.async(fn -> run(a) end)
    assert_receive {:io, "a", _}
    waiter = Task.async(fn -> run(a) end)
    assert_receive {[:exagent, :rate_limiter, :wait], ^ref, _, _}

    assert {:error,
            %RunError{
              reason: {:rate_limited, "provider", :queue_full},
              partial: %{request_count: 0}
            }} = run(a)

    refute_received {:io, _, _}
    Task.shutdown(waiter, :brutal_kill)
    Task.shutdown(owner, :brutal_kill)
  end

  defmodule RecoverSelection do
    use ExAgent.Capability

    def on_model_request_error(
          _,
          {:model_request_failed, %RequestError{reason: {:continuation_mismatch, :target}}},
          _,
          _
        ) do
      {:recover,
       %Response{finish_reason: :stop, parts: [%Message.Part.Text{content: "local answer"}]}}
    end
  end

  test "a fallback selection failure reaches error hooks without charging quota", %{clock: clock} do
    start(clock, %{"other" => [rpm: 1]})

    a =
      ExAgent.new(
        model: Fallback.new(models: [model("incompatible", :ok)]),
        capabilities: [RecoverSelection],
        rate_limiter: __MODULE__
      )

    for stream <- [false, true] do
      assert {:ok, %{output: "local answer", request_count: 0}} = run(a, stream_text: stream)
    end

    refute_received {:io, _, _}
  end

  test "a suspended limiter cannot retain a run waiting for its reservation", %{clock: clock} do
    pid = start(clock, %{"provider" => [rpm: 1, concurrency: 1]})
    a = agent(model("new", :ok))
    owner = self()
    :ok = :sys.suspend(pid)

    task =
      Task.async(fn ->
        send(owner, {:run_result, run(a, deadline: soon())})

        receive do
          :run_again -> run(a, deadline: deadline())
        end
      end)

    try do
      assert_receive {:run_result,
                      {:error,
                       %RunError{reason: :deadline_exceeded, partial: %{request_count: 0}}}},
                     2_000

      refute_received {:io, _, _}
    after
      :ok = :sys.resume(pid)
    end

    send(task.pid, :run_again)
    assert {:ok, %{request_count: 1}} = Task.await(task)
    assert_receive {:io, "new", _}
    refute_received {:io, _, _}
  end

  test "Server, Session and a background agent use their run deadline while quota is suspended",
       %{clock: clock} do
    pid = start(clock, %{"provider" => [concurrency: 1]})
    a = agent(model("new", :ok))
    server = start_supervised!({Server, agent: a})
    participant = Session.Participant.new(id: "agent", kind: :agent, ref: a)
    session = start_supervised!({Session, participants: [participant]})
    assert {:ok, "agent"} = Session.start(session)
    jobs = start_supervised!(Jobs)
    :ok = :sys.suspend(pid)

    try do
      server_turn = Task.async(fn -> Server.chat(server, "go", deadline: soon()) end)
      session_turn = Task.async(fn -> Session.chat(session, "agent", "go", deadline: soon()) end)

      tool =
        Jobs.agent_tool(
          jobs: jobs,
          name: "background",
          description: "Run the agent",
          agent: a,
          run_opts: fn _ -> [deadline: soon()] end
        )

      %{"job_id" => id} = tool.call.(%ExAgent.RunContext{}, %{"prompt" => "go"})

      for turn <- [server_turn, session_turn] do
        assert {:error, %RunError{reason: :deadline_exceeded, partial: %{request_count: 0}}} =
                 Task.await(turn, 2_000)
      end

      assert {:ok, %Jobs.Job{status: :failed, error: ":deadline_exceeded"}} =
               Jobs.wait(jobs, id, 1_000)

      refute_received {:io, _, _}
    after
      :ok = :sys.resume(pid)
    end

    assert {:ok, %{request_count: 1}} = run(a, deadline: deadline())
  end

  test "expiry while the quota ACK is held releases the quota before scope admission" do
    owner = self()

    clock = fn ->
      if Process.get(:clock_calls, 0) == 1 do
        send(owner, {:quota_ack, self()})

        receive do
          :release -> :ok
        end
      end

      Process.put(:clock_calls, Process.get(:clock_calls, 0) + 1)
      0
    end

    pid =
      start_supervised!(
        {RateLimiter, name: __MODULE__, limits: %{"provider" => [rpm: 1]}, clock: clock}
      )

    a = agent(model("a", :ok))
    task = Task.async(fn -> run(a, deadline: soon()) end)
    assert_receive {:quota_ack, ^pid}, 2_000

    try do
      assert {:error, %{reason: :deadline_exceeded, partial: %{request_count: 0}}} =
               Task.await(task, 2_000)
    after
      send(pid, :release)
    end

    refute_received {:io, _, _}
    assert {:ok, _} = run(a, deadline: deadline())
  end

  test "unused reserved and authorized permits expire with their owner still alive",
       %{clock: clock} do
    start(clock, %{"provider" => [rpm: 2, concurrency: 2]})
    limit = soon()
    assert {:ok, reserved} = RateLimiter.reserve(__MODULE__, {"provider", "a"}, 1, 1, limit)
    assert {:ok, authorized} = RateLimiter.reserve(__MODULE__, {"provider", "a"}, 1, 1, limit)
    assert :ok = RateLimiter.dispatch(authorized)
    Process.sleep(max(0, limit - System.monotonic_time(:millisecond)) + 1)

    for _ <- 1..2 do
      assert {:ok, _} = RateLimiter.reserve(__MODULE__, {"provider", "a"}, 1, 1, deadline())
    end

    assert {:error, :deadline_exceeded} = RateLimiter.dispatch(reserved)
    assert {:error, :deadline_exceeded} = RateLimiter.started(authorized)
  end

  test "the earliest deadline timer follows cancellation and ignores stale deliveries",
       %{clock: clock} do
    pid = start(clock, %{"provider" => [concurrency: 2]})
    identity = {"provider", "a"}
    later = System.monotonic_time(:millisecond) + 4_295_000_000
    assert {:ok, long} = RateLimiter.reserve(pid, identity, 1, 1, later)
    assert %{deadline_timer: {^later, long_timer}} = :sys.get_state(pid)

    earlier = deadline()
    assert {:ok, short} = RateLimiter.reserve(pid, identity, 1, 1, earlier)
    assert %{deadline_timer: {^earlier, short_timer}} = :sys.get_state(pid)
    assert Process.read_timer(long_timer) == false
    send(pid, {:timeout, long_timer, :expire})
    assert %{deadline_timer: {^earlier, ^short_timer}} = :sys.get_state(pid)

    assert :ok = RateLimiter.finish(short, :unused)
    assert %{deadline_timer: {^later, new_timer}} = :sys.get_state(pid)
    assert new_timer != long_timer
    send(pid, {:timeout, short_timer, :expire})

    assert :ok = RateLimiter.dispatch(long)
    assert :ok = RateLimiter.started(long)
    assert :ok = RateLimiter.finish(long, :unknown)
    assert %{deadline_timer: nil, deadlines: deadlines} = :sys.get_state(pid)
    assert :gb_trees.is_empty(deadlines)
  end

  test "delayed start and terminal survive an earlier expiry message for their permit", %{
    clock: clock
  } do
    pid = start(clock, %{"provider" => [rpm: 1, concurrency: 1]})
    limit = soon()

    assert {:ok, permit} =
             RateLimiter.reserve(__MODULE__, {"provider", "a"}, 1, 1, limit)

    assert :ok = RateLimiter.dispatch(permit)
    assert %{deadline_timer: {^limit, timer}} = :sys.get_state(pid)
    :ok = :sys.suspend(pid)

    try do
      # Force the expiry to be handled first when the limiter wakes after the deadline.
      send(pid, {:timeout, timer, :expire})
      assert :ok = RateLimiter.started(permit)
      assert {:error, :deadline_exceeded} = RateLimiter.finish(permit, :unknown)
    after
      :ok = :sys.resume(pid)
    end

    assert {:error, {:rate_limited, "provider", 60_000}} =
             RateLimiter.reserve(__MODULE__, {"provider", "a"}, 1, 1, deadline())
  end

  for {settlement, tokens} <- [before_down: 3, after_down: 40] do
    @tag settlement: settlement, charged_tokens: tokens
    test "settlement #{settlement} accounts once and releases exactly one slot",
         %{clock: clock, settlement: settlement, charged_tokens: tokens} do
      server = start(clock, %{"provider" => [tpm: 100, concurrency: 1]})
      identity = {"provider", "a"}
      parent = self()

      {holder, monitor} =
        spawn_monitor(fn ->
          {:ok, {^server, ref, _, _} = permit} = RateLimiter.reserve(server, identity, 40, 0, nil)
          :ok = RateLimiter.dispatch(permit)
          :ok = RateLimiter.started(permit)
          send(parent, {:permit, self(), permit})

          receive do
            :leave ->
              # The terminal is sent from the owner before its exit signal.
              if settlement == :before_down do
                :gen_server.send_request(server, {:finish, ref, {3, nil}})
              end
          end
        end)

      assert_receive {:permit, ^holder, permit}, 2_000
      :ok = :sys.suspend(server)

      waiter =
        try do
          waiter = :gen_server.send_request(server, {:reserve, identity, 1, 0, nil, :wait})
          send(holder, :leave)
          assert_receive {:DOWN, ^monitor, :process, ^holder, :normal}, 2_000
          waiter
        after
          :ok = :sys.resume(server)
        end

      assert {:reply, {:ok, next}} = :gen_server.receive_response(waiter, 2_000)
      assert :ok = RateLimiter.finish(permit, {99, nil})
      assert :ok = RateLimiter.finish(next, :unused)

      state = :sys.get_state(server)
      assert map_size(state.leases) == 0

      assert %{active: 0, pending_requests: 0, window: %{60_000 => {1, ^tokens}}} =
               state.buckets["provider"]

      assert {:monitors, []} = Process.info(server, :monitors)
    end
  end

  for mode <- [:buffered, :stream], known? <- [true, false] do
    @tag mode: mode, known?: known?
    test "#{mode} settlement reports the deadline and keeps dispatched usage (known: #{known?})",
         %{clock: clock, mode: mode, known?: known?} do
      pid = start(clock, %{"provider" => [tpm: 100, concurrency: 1]})
      a = agent(model("waiting", :hold))
      usage = if known?, do: %Usage{input_tokens: 2, output_tokens: 1}

      task =
        Task.async(fn ->
          if mode == :stream,
            do: a |> ExAgent.run_stream("x", deadline: soon()) |> Enum.to_list(),
            else: run(a, deadline: soon())
        end)

      assert_receive {:io, "waiting", provider}, 2_000
      :ok = :sys.suspend(pid)

      try do
        send(provider, {:release, usage})
        result = Task.await(task, 2_000)

        outcome =
          case result do
            events when is_list(events) ->
              assert {:text_delta, %{text: "ok"}} =
                       Enum.find(events, &(elem(&1, 0) == :text_delta))

              List.last(events)

            buffered ->
              buffered
          end

        assert {:error, %RunError{reason: :deadline_exceeded, partial: partial}} = outcome
        assert partial.request_count == 1

        assert %{finish_reason: :stop, parts: [%Message.Part.Text{content: "ok"}]} =
                 partial.pending_response

        refute Enum.any?(partial.messages, &is_struct(&1, Response))

        expected = if known?, do: {2, 1, :complete}, else: {nil, nil, :unknown}

        assert {partial.usage.input_tokens, partial.usage.output_tokens, partial.usage_status} ==
                 expected
      after
        :ok = :sys.resume(pid)
      end

      # Late settlement clears concurrency. TPM retains the bill or the estimate.
      {refused, accepted} = if known?, do: {98, 97}, else: {81, 1}

      assert {:error, {:rate_limited, "provider", 60_000}} =
               RateLimiter.reserve(__MODULE__, {"provider", "next"}, refused, 0, deadline())

      assert {:ok, _} =
               RateLimiter.reserve(__MODULE__, {"provider", "next"}, accepted, 0, deadline())
    end
  end

  for stream? <- [false, true] do
    @tag stream?: stream?
    test "a late backup reservation preserves both earlier attempts (stream: #{stream?})",
         %{clock: clock, stream?: stream?} do
      name = "primary-before-quota-deadline"
      pid = start(clock, %{{"provider", name} => [rpm: 2], {"provider", "backup"} => [rpm: 1]})
      owner = self()
      handler = make_ref()

      :ok =
        :telemetry.attach(
          handler,
          [:exagent, :model, :retry],
          fn
            _, _, %{model: ^name, fallback: true}, _ ->
              :ok = :sys.suspend(pid)
              send(owner, :backup_wait)

            _, _, _, _ ->
              :ok
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      bill = %Response{parts: [], usage: %Usage{input_tokens: 7, output_tokens: 3}}
      retry = %RequestError{provider: :provider, reason: :busy, status: 500}
      updated = model(name, %{retry | partial_response: bill})
      primary = model(name, %{retry | model: updated})
      backup = model("backup", :ok)
      group = Fallback.new(models: [primary, backup], max_retries: 1, backoff_ms: 0)
      task = Task.async(fn -> run(agent(group), stream_text: stream?, deadline: soon()) end)

      assert_receive {:io, ^name, _}, 2_000
      assert_receive {:io, ^name, _}, 2_000
      assert_receive :backup_wait, 2_000

      try do
        assert {:error, %RunError{reason: :deadline_exceeded, partial: partial}} =
                 Task.await(task, 2_000)

        assert partial.request_count == 1
        assert partial.usage_status == :partial
        assert %Usage{input_tokens: 7, output_tokens: 3} = partial.usage
        assert partial.usage.accounting["availability"]["input"] == "partial"
        refute_received {:io, "backup", _}
      after
        :ok = :sys.resume(pid)
      end

      assert {:error, {:rate_limited, {"provider", ^name}, 60_000}} =
               RateLimiter.reserve(__MODULE__, {"provider", name}, 1, 1, deadline())

      assert {:ok, %{request_count: 1}} = run(agent(backup), deadline: deadline())
      assert_receive {:io, "backup", _}
      refute_received {:io, _, _}
    end
  end

  test "an unschedulable provider cooldown fails immediately until its key is reset", %{
    clock: clock
  } do
    start(clock, %{"provider" => [rpm: 1], "other" => [rpm: 1]})
    hint = ExAgent.Models.RetryAfter.from_headers(%{"retry-after" => String.duplicate("9", 30)})
    busy = %RequestError{provider: :provider, reason: :busy, status: 429, retry_after_ms: hint}
    assert {:error, %{reason: {:model_request_failed, ^busy}}} = run(agent(model("a", busy)))
    a = agent(model("a", :ok))
    task = Task.async(fn -> run(a) end)
    assert {:error, %{reason: {:rate_limited, "provider", :infinity}}} = Task.await(task, 1_000)
    assert :ok = RateLimiter.reset_cooldown(__MODULE__, "other")

    assert {:error, %{reason: {:rate_limited, "provider", :infinity}}} =
             run(a, deadline: deadline())

    assert :ok = RateLimiter.reset_cooldown(__MODULE__, "provider")
    assert {:error, %{reason: {:rate_limited, "provider", 60_000}}} = run(a, deadline: deadline())
    advance(clock, 60_000)
    assert {:ok, _} = run(a)
  end

  test "an undelivered cooldown reset is distinct from an unconfirmed acknowledgement", %{
    clock: clock
  } do
    assert {:error, :rate_limiter_unavailable} =
             RateLimiter.reset_cooldown(__MODULE__, "provider", timeout: 10)

    pid = start(clock, %{"provider" => [rpm: 1], "other" => [rpm: 1]})

    assert {:error, :unknown_key} =
             RateLimiter.reset_cooldown(__MODULE__, "missing", timeout: 1_000)

    for opts <- [[timeout: nil], [timeout: -1], [timeout: 1, timeout: 2], [deadline: 1]] do
      assert_raise ArgumentError, fn ->
        RateLimiter.reset_cooldown(__MODULE__, "provider", opts)
      end
    end

    :sys.replace_state(pid, fn state ->
      state
      |> put_in([:buckets, "provider", :cooldown], :infinity)
      |> put_in([:buckets, "other", :cooldown], :infinity)
    end)

    :ok = :sys.suspend(pid)

    try do
      assert {:error, :result_unconfirmed} =
               RateLimiter.reset_cooldown(__MODULE__, "provider", timeout: 10)
    after
      :ok = :sys.resume(pid)
    end

    assert %{buckets: %{"provider" => %{cooldown: nil}, "other" => %{cooldown: :infinity}}} =
             :sys.get_state(pid)
  end

  test "RetryInfo parsing bounds bytes and details, requires a typed Google quota error and respects both hints" do
    alias ExAgent.Models.RetryAfter

    detail = %{
      "@type" => "type.googleapis.com/google.rpc.RetryInfo",
      "retryDelay" => "1.000000001s"
    }

    body = fn details -> %{"error" => %{"details" => details}} end
    err = %{response_body: Jason.encode!(body.([detail])), headers: %{"retry-after" => ["2"]}}
    assert RetryAfter.from_error(err, :google, 429) == 2000
    err = %{err | headers: nil}
    assert RetryAfter.from_error(err, :google, 503) == 1001
    assert RetryAfter.from_error(err, :openai, 429) == nil
    assert RetryAfter.from_error(err, :google, 400) == nil

    for invalid <- [
          String.duplicate(" ", 16_385) <> err.response_body,
          body.(List.duplicate(%{}, 32) ++ [detail]),
          body.([Map.delete(detail, "@type")]),
          body.([%{detail | "retryDelay" => "-3s"}])
        ] do
      assert RetryAfter.from_error(%{err | response_body: invalid}, :google, 429) == nil
    end
  end

  @tag :tmp_dir
  test "replay and record_missing hits bypass even an unavailable limiter", %{tmp_dir: dir} do
    path = Path.join(dir, "recording.json")
    plain = ExAgent.new(model: "test")
    assert {:ok, fixture} = ExAgent.Fixture.open(path, mode: :record)
    assert {:ok, %{output: out}} = run(plain, fixture: fixture)
    assert {:ok, _} = ExAgent.Fixture.close(fixture)

    for mode <- [:replay, :record_missing] do
      assert {:ok, fixture} = ExAgent.Fixture.open(path, mode: mode)
      assert {:ok, %{output: ^out}} = run(%{plain | rate_limiter: __MODULE__}, fixture: fixture)
      assert {:ok, %{hits: 1}} = ExAgent.Fixture.close(fixture)
    end
  end

  test "a short-deadline follower exits while an earlier waiter remains queued", %{clock: clock} do
    start(clock, %{"provider" => [concurrency: 1]})
    a = agent(model("a", :hold))
    ref = events()
    one = Task.async(fn -> run(a) end)
    assert_receive {:io, "a", pid}
    two = Task.async(fn -> run(a) end)
    assert_receive {[:exagent, :rate_limiter, :wait], ^ref, _, _}

    assert {:error, %RunError{reason: :deadline_exceeded, partial: %{request_count: 0}}} =
             run(a, deadline: System.monotonic_time(:millisecond) + 300)

    refute_received {:io, _, _}
    send(pid, :release)
    assert {:ok, _} = Task.await(one)
    assert_receive {:io, "a", pid}
    send(pid, :release)
    assert {:ok, _} = Task.await(two)
  end

  test "an expired follower frees a queue slot and live followers cannot bypass the head",
       %{clock: clock} do
    server = start(clock, %{"provider" => [tpm: 10]}, max_queue: 3)
    identity = {"provider", "a"}
    assert {:ok, held} = RateLimiter.reserve(server, identity, 5, 0, nil)
    first = :gen_server.send_request(server, {:reserve, identity, 8, 0, nil, :wait})
    expired = :gen_server.send_request(server, {:reserve, identity, 4, 0, soon(), :wait})
    second = :gen_server.send_request(server, {:reserve, identity, 5, 0, deadline(), :wait})

    assert {:error, {:rate_limited, "provider", :queue_full}} =
             RateLimiter.reserve(server, identity, 1, 0, nil)

    assert {:reply, {:error, :deadline_exceeded}} = :gen_server.receive_response(expired, 2_000)

    assert {:error, {:rate_limited, "provider", :unknown}} =
             RateLimiter.reserve(server, identity, 1, 0, deadline(), :immediate)

    last = :gen_server.send_request(server, {:reserve, identity, 6, 0, nil, :wait})

    assert :ok = RateLimiter.finish(held, :unused)
    assert {:reply, {:ok, permit}} = :gen_server.receive_response(first, 2_000)
    assert :timeout = :gen_server.wait_response(second, 0)
    assert :timeout = :gen_server.wait_response(last, 0)
    assert :ok = RateLimiter.finish(permit, :unused)
    assert {:reply, {:ok, permit}} = :gen_server.receive_response(second, 2_000)
    assert :timeout = :gen_server.wait_response(last, 0)
    assert :ok = RateLimiter.finish(permit, :unused)
    assert {:reply, {:ok, permit}} = :gen_server.receive_response(last, 2_000)
    assert :ok = RateLimiter.finish(permit, :unused)
  end

  defp soon, do: System.monotonic_time(:millisecond) + 600
end
