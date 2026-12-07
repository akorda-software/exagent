defmodule ExAgent.CoordinationRecipesBurstTest do
  # Recipe "Burst LLM work from many actors" (E-o2, G2 area 1).
  use ExUnit.Case, async: true

  alias ExAgent.{Jobs, RateLimiter, RunError}
  alias ExAgent.Coordination.Actors
  alias ExAgent.Models.Test, as: TestModel

  @actors 16
  @cap 4

  defmodule Asker do
    @behaviour ExAgent.Coordination.Actor
    # The observer PID is test plumbing; the recipe keeps only the agent.
    def init({agent, observer}), do: %{agent: agent, observer: observer}

    def handle_signal(:ask, question, data) do
      # Return the output text: a job keeps bounded text, not the whole Result.
      ask = fn ->
        with {:ok, result} <- ExAgent.run(data.agent, question), do: {:ok, result.output}
      end

      {data, [{:job, :answer, "answer", ask, []}]}
    end

    def handle_signal(:job_finished, %{tag: :answer, job: job}, data),
      do: reply(data, {:answered, job.result})

    def handle_signal(:job_failed, %{tag: :answer, job: job}, data),
      do: reply(data, {:failed, job.error})

    def handle_signal(:directive_failed, %{target: {:job, :answer}, reason: reason}, data),
      do: reply(data, {:refused, reason})

    def handle_signal(_, _, data), do: {data, []}

    defp reply(data, message) do
      send(data.observer, {self(), message})
      {data, []}
    end
  end

  defmodule SharedCap do
    @behaviour ExAgent.RateLimiter.Adapter
    # A stand-in for the PostgreSQL adapter: a cross-replica concurrency cap.
    def acquire(%{held: held, cap: cap}, _request, _timeout) do
      if :atomics.add_get(held, 1, 1) <= cap do
        :ok
      else
        :atomics.sub(held, 1, 1)
        {:deny, 50}
      end
    end

    def settle(%{held: held}, _key, _id, _outcome, _timeout) do
      :atomics.sub(held, 1, 1)
      :ok
    end

    def reset_cooldown(_, _, _), do: :ok
  end

  setup do
    gauge = :atomics.new(3, [])
    name = fn suffix -> :"#{__MODULE__}.#{suffix}.#{System.unique_integer([:positive])}" end
    %{gauge: gauge, name: name}
  end

  # The model records the peak of concurrent calls. With `gate: true` it
  # waits until the test opens the gate, so admission is decided first.
  defp model(gauge, gate \\ false) do
    call = fn _messages, _params ->
      now = :atomics.add_get(gauge, 1, 1)
      peak(gauge, now)
      if gate, do: wait_gate(gauge), else: Process.sleep(20)
      :atomics.sub(gauge, 1, 1)
      "answer"
    end

    %TestModel{system: "anthropic", model_name: "burst", script: List.duplicate(call, 64)}
  end

  defp peak(gauge, now) do
    max = :atomics.get(gauge, 2)
    if now > max and :atomics.compare_exchange(gauge, 2, max, now) != :ok, do: peak(gauge, now)
  end

  defp wait_gate(gauge) do
    if :atomics.get(gauge, 3) == 0 do
      Process.sleep(5)
      wait_gate(gauge)
    end
  end

  defp runtime(name, jobs) do
    runtime = %Actors{registry: name.(:registry), supervisor: name.(:actors), jobs: jobs}
    start_supervised!({Actors, runtime})
    runtime
  end

  defp ask_all(runtime, agent) do
    for i <- 1..@actors do
      {:ok, pid} = Actors.start(runtime, {:asker, i}, Asker, {agent, self()})
      :ok = Actors.dispatch(runtime, {:asker, i}, :ask, "question #{i}")
      pid
    end
  end

  defp collect(pids) do
    for pid <- pids do
      assert_receive {^pid, message}, 5_000
      message
    end
  end

  test "E-o2: Jobs max_running as the gate refuses the burst with :busy instead of queuing", %{
    gauge: gauge,
    name: name
  } do
    jobs = start_supervised!({Jobs, name: name.(:jobs), max_running: @cap})
    runtime = runtime(name, jobs)
    agent = ExAgent.new(model: model(gauge, true))
    pids = ask_all(runtime, agent)

    refused =
      for _ <- 1..(@actors - @cap) do
        assert_receive {_, {:refused, reason}}, 5_000
        reason
      end

    assert refused == List.duplicate(:busy, @actors - @cap)
    :atomics.put(gauge, 3, 1)

    answered = for _ <- 1..@cap, do: assert_receive({_, {:answered, _}}, 5_000)
    assert length(answered) == @cap
    refute_receive {_, _}, 50
    assert length(pids) == @actors
  end

  test "recipe: Jobs sized to the burst and RateLimiter concurrency queue every model call", %{
    gauge: gauge,
    name: name
  } do
    jobs = start_supervised!({Jobs, name: name.(:jobs), max_running: @actors})
    quota = name.(:quota)
    start_supervised!({RateLimiter, name: quota, limits: %{"anthropic" => [concurrency: @cap]}})
    runtime = runtime(name, jobs)
    agent = ExAgent.new(model: model(gauge), rate_limiter: quota)

    messages = runtime |> ask_all(agent) |> collect()

    assert messages == List.duplicate({:answered, "answer"}, @actors)
    assert :atomics.get(gauge, 2) <= @cap
  end

  test "multi-replica: a shared limiter refuses beyond the cap instead of queuing", %{
    gauge: gauge,
    name: name
  } do
    quota = name.(:shared)
    handle = %{held: :atomics.new(1, []), cap: @cap}

    start_supervised!(
      {RateLimiter,
       name: quota,
       limits: %{"anthropic" => [concurrency: @cap]},
       shared: [adapter: {SharedCap, handle}]}
    )

    agent = ExAgent.new(model: model(gauge, true), rate_limiter: quota)
    tasks = for i <- 1..@actors, do: Task.async(fn -> ExAgent.run(agent, "q#{i}") end)

    refusals =
      for {task, {:ok, {:error, %RunError{reason: {:rate_limited, "anthropic", 50}}}}} <-
            Task.yield_many(tasks, 2_000),
          do: task

    assert length(refusals) == @actors - @cap
    :atomics.put(gauge, 3, 1)
    results = Task.await_many(tasks -- refusals, 5_000)
    assert Enum.all?(results, &match?({:ok, %{output: "answer"}}, &1))
    assert :atomics.get(gauge, 2) <= @cap
  end
end
