defmodule ExAgent.RateLimiterTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Message, RateLimiter, RequestError, RunError}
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

    assert_raise ArgumentError, fn -> ExAgent.new(model: "test", rate_limiter: self()) end

    assert {:error, %RunError{reason: :rate_limiter_unavailable, partial: %{request_count: 0}}} =
             run(agent(model("x", :ok)))

    refute_received {:io, _, _}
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
    limit = System.monotonic_time(:millisecond) + 500
    task = Task.async(fn -> run(a, deadline: limit) end)
    assert_receive {:quota_ack, ^pid}, 2_000
    Process.sleep(max(0, limit - System.monotonic_time(:millisecond)) + 1)
    send(pid, :release)

    assert {:error, %{reason: :deadline_exceeded, partial: %{request_count: 0}}} =
             Task.await(task)

    refute_received {:io, _, _}
    assert {:ok, _} = run(a, deadline: deadline())
  end

  test "an expired reservation cannot start its rolling window", %{clock: clock} do
    start(clock, %{"provider" => [rpm: 1]})
    limit = System.monotonic_time(:millisecond) + 200
    assert {:ok, permit} = RateLimiter.reserve(__MODULE__, {"provider", "a"}, 1, 1, limit)
    Process.sleep(max(0, limit - System.monotonic_time(:millisecond)) + 1)
    assert {:error, :deadline_exceeded} = RateLimiter.dispatch(permit)
    assert {:ok, _} = run(agent(model("new", :ok)), deadline: deadline())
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

    assert {:error,
            %RunError{reason: {:rate_limited, "provider", :unknown}, partial: %{request_count: 0}}} =
             run(a, deadline: System.monotonic_time(:millisecond) + 300)

    refute_received {:io, _, _}
    send(pid, :release)
    assert {:ok, _} = Task.await(one)
    assert_receive {:io, "a", pid}
    send(pid, :release)
    assert {:ok, _} = Task.await(two)
  end
end
