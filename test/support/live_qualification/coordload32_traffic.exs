defmodule G3.CoordLoad.Traffic do
  alias G3.CoordLoad.{Probe, Transport}
  alias G3.Stress32.Transport, as: Ledger
  alias ExAgent.{Jobs, Tool}
  alias ExAgent.Coordination.{Actors, Bus, Signal}
  @bus G3.CoordLoad.Bus
  @seed {32, 50, 550}

  def fanout_64(rt, ctx) do
    keys = Enum.to_list(1..64)

    for k <- keys do
      {:ok, _} = Probe.start(rt, k)
      {:ok, _} = Bus.subscribe_actors(@bus, "load.fan", runtime: rt, key: fn _ -> {:ok, k} end)
    end

    build = fn k ->
      Probe.work(ctx, "fan-#{k}", "#{1000 + k}", gate_job: true, effect: true).(k)
    end

    {:ok, %{deliveries: routes}} = Bus.publish(@bus, Signal.new!("load.fan", build))

    for batch <- Enum.chunk_every(keys, 16) do
      ready = for k <- batch, tag = "fan-#{k}", do: {Probe.boundary(tag, :job_ready), tag}
      Enum.each(ready, fn {pid, tag} -> send(pid, {:proceed, tag}) end)
      for k <- batch, do: Probe.delivery(k, "fan-#{k}")
    end

    calls = Ledger.calls(ctx)

    rows =
      for k <- keys do
        tag = "fan-#{k}"
        [call] = Enum.filter(calls, &(&1.tag == tag))
        [row] = Probe.data(rt, k).deliveries
        effects = Transport.count(ctx.table, {:effect, tag})

        good =
          case call.status do
            200 ->
              row.status == :succeeded and row.value == "#{k + 1000}" and effects == 1

            s when s in [429, 529] ->
              row.status == :failed and is_nil(row.value) and effects == 0 and
                Transport.count(ctx.table, {:error, tag}) == s and
                String.contains?(row.error, "#{s}")

            _ ->
              false
          end

        %{
          id: k,
          status: call.status,
          matched: row.tag == tag and good,
          input: row.input,
          output: row.output,
          qualified: row.usage_status,
          effects: effects,
          usage_matches: row.input == call.input and row.output == call.output,
          from_us: Transport.count(ctx.table, {:recv, :start, tag}),
          to_us: Transport.count(ctx.table, {:recv, :stop, tag}),
          latency_ms: call.elapsed_ms
        }
      end

    points = Enum.flat_map(rows, &[{&1.from_us, 1}, {&1.to_us, -1}])
    peak = points |> Enum.sort() |> Enum.scan(0, fn {_, d}, n -> n + d end) |> Enum.max()
    latency = Enum.sort(Enum.map(rows, & &1.latency_ms))

    sum = fn list, k ->
      list |> Enum.map(&Map.fetch!(&1, k)) |> Enum.filter(&is_integer/1) |> Enum.sum()
    end

    {:ok, _} = Actors.call(rt, 1, :batch, [{:send, 1, {:marker, 1}}, {:send, 1, {:marker, 2}}])

    refused =
      receive do
        {:directive_failed, 1, {:capacity, :directives, 2}} -> true
      after
        1000 -> false
      end

    {%{
       routes: length(routes) == 64 and Enum.all?(routes, &(&1.status == :accepted)),
       matched_once: Enum.all?(rows, & &1.matched) and Enum.any?(rows, &(&1.status == 200)),
       usage:
         Enum.all?(rows, &(&1.usage_matches and (&1.status != 200 or &1.qualified == :complete))) and
           Enum.all?([:input, :output], &(sum.(rows, &1) == sum.(calls, &1))),
       wire_concurrency:
         peak == 16 and Enum.all?(rows, &(&1.from_us != 0 and &1.to_us > &1.from_us)),
       actor_budget: refused and Probe.data(rt, 1).events == [],
       inventory: Actors.count(rt) == 64
     },
     %{
       peak: peak,
       latency_p50_ms: Enum.at(latency, 31),
       latency_p95_ms: Enum.at(latency, 60),
       status_counts: Enum.frequencies_by(rows, & &1.status),
       rows: rows
     }}
  end

  def cancel_race_x50(rt, ctx) do
    :rand.seed(:exsss, @seed)
    # Stratify the four real boundaries, then randomize trial order and the
    # offset inside each held boundary. Every trial reuses the same actor ID.
    phases = [:before_send, :during_send, :await_response, :during_tool]
    schedule = phases |> Stream.cycle() |> Enum.take(50) |> Enum.shuffle()

    handler = make_ref()

    :ok =
      :telemetry.attach(handler, [:exagent, :actor, :job_stop], &__MODULE__.retired/4, ctx.table)

    rows =
      try do
        for {phase, i} <- Enum.with_index(schedule, 1) do
          row = cancel(rt, ctx, "cut-#{i}", phase, :rand.uniform(21) - 1)
          Ledger.write(ctx.dir, "cancel-trial-#{i}.json", row)
          row
        end
      after
        :telemetry.detach(handler)
      end

    checks = Map.new(Map.keys(hd(rows).checks), fn k -> {k, Enum.all?(rows, & &1.checks[k])} end)
    {checks, %{seed: Tuple.to_list(@seed), algorithm: :exsss, trials: rows}}
  end

  def retired(_, _, %{actor_id: :cancel, job_id: tag, outcome: outcome}, table),
    do: Transport.bump(table, {:retired, tag, outcome})

  def retired(_, _, _, _), do: :ok

  defp cancel(rt, ctx, tag, phase, jitter) do
    {:ok, old} = Probe.start(rt, :cancel)
    before = MapSet.new(Process.list())
    sockets = Transport.sockets()

    run_opts =
      if phase == :during_tool do
        tool =
          Tool.new(
            name: "stamp",
            description: "Register one synthetic stamp.",
            takes_ctx: false,
            max_retries: 0,
            call: fn _ ->
              Transport.bump(ctx.table, {:effect, tag})
              Transport.gate(ctx, tag, phase)
              "stamped"
            end
          )

        [tools: [tool], prompt: "Call stamp now, exactly once with empty arguments."]
      else
        []
      end

    work = Probe.work(ctx, tag, "OK", [phase: phase, observe_job: true] ++ run_opts)
    {:ok, _} = Actors.call(rt, :cancel, :work, work)

    runner =
      receive do
        {:job_task, ^tag, pid} -> pid
      after
        5000 -> raise "missing job task"
      end

    cutter = Probe.boundary(tag, phase)
    targets = [Actors.task_supervisor(rt), ExAgent.TaskSupervisor, ReqLLM.TaskSupervisor]

    tasks =
      targets
      |> Enum.flat_map(&Task.Supervisor.children/1)
      |> Enum.reject(&MapSet.member?(before, &1))
      |> Kernel.++([runner, cutter])
      |> Enum.uniq()

    handles = MapSet.difference(Transport.sockets(), sockets)
    Process.sleep(jitter)
    :ok = Actors.stop(rt, :cancel)
    zero = Actors.count(rt)
    {:ok, fresh} = Probe.start(rt, :cancel)
    {:ok, job} = Jobs.wait(rt.jobs, tag, 4000)

    clean =
      Probe.until(fn ->
        Enum.all?(tasks, &(not Process.alive?(&1))) and
          MapSet.subset?(Transport.sockets(), sockets)
      end)

    calls = Ledger.calls(ctx, tag)

    accounted =
      case {phase, calls} do
        {:before_send, []} ->
          true

        {:during_tool, [%{status: 200, nano_usd: n}]} ->
          is_integer(n)

        {p, [%{status: nil, input: nil, output: nil, nano_usd: nil}]} ->
          p in [:during_send, :await_response]

        _ ->
          false
      end

    checks = %{
      delivery_retired: Transport.count(ctx.table, {:retired, tag, :actor_stopped}) == 1,
      cancelled:
        job.status == :cancelled and job.diagnostic == %{type: "actor_stopped", effect: :unknown},
      tasks_and_sockets_closed:
        clean and
          (not ctx.live or phase not in [:during_send, :await_response] or
             MapSet.size(handles) == 1),
      new_incarnation: fresh != old and Probe.data(rt, :cancel).deliveries == [],
      usage_unknown:
        job.usage_status == :unknown and job.usage == nil and job.cost_cents == nil and accounted,
      effects:
        Transport.count(ctx.table, {:effect, tag}) == if(phase == :during_tool, do: 1, else: 0),
      inventory: zero == 0 and Actors.count(rt) == 1
    }

    :ok = Actors.stop(rt, :cancel)

    %{
      tag: tag,
      phase: phase,
      jitter_ms: jitter,
      tasks_at_cut: length(tasks),
      sockets_at_cut: MapSet.size(handles),
      job_usage: job.usage_status,
      checks: checks
    }
  end

  def live_process_relay(rt, ctx) do
    owner = :feed
    {:ok, old} = Probe.start(rt, owner)
    {first, stale} = arm(rt, owner)
    work = fn i -> {"event-#{i}", Probe.work(ctx, "event-#{i}", "#{i}", effect: true)} end

    deliver = fn pid, i ->
      {tag, build} = work.(i)
      :ok = GenServer.call(pid, {:event, {i, build}})
      Probe.delivery(owner, tag)
    end

    before = for i <- 1..4, do: deliver.(first, i)
    old_events = Probe.data(rt, owner).events
    :ok = Actors.stop(rt, owner)
    {:ok, fresh} = Probe.start(rt, owner)
    {second, _} = arm(rt, owner)
    {lost, blocked} = work.(5)
    rejection = Actors.relay(stale, {:sample, {5, blocked}})
    later = for i <- 6..9, do: deliver.(second, i)
    new_events = Probe.data(rt, owner).events
    :ok = Actors.stop(rt, owner)
    rows = before ++ later

    {%{
       retired_handle: rejection == {:error, :source_retired} and Ledger.calls(ctx, lost) == [],
       classified_once:
         old_events == [4, 3, 2, 1] and new_events == [9, 8, 7, 6] and
           Enum.all?(
             rows,
             &(&1.status == :succeeded and &1.tag == "event-#{&1.value}" and
                 Transport.count(ctx.table, {:effect, &1.tag}) == 1)
           ) and length(Ledger.calls(ctx)) == 8,
       children_retired:
         old != fresh and first != second and
           Enum.all?([old, fresh, first, second], &(not Process.alive?(&1))) and
           Actors.count(rt) == 0
     }, %{processed: Enum.map(rows, & &1.tag), lost: [%{id: lost, reason: elem(rejection, 1)}]}}
  end

  defp arm(rt, key) do
    {:ok, _} = Actors.call(rt, key, :arm, nil)

    receive do
      {:feed, pid, handle} -> {pid, handle}
    after
      3000 -> raise "feed start timeout"
    end
  end
end
