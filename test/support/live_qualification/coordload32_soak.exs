defmodule G3.CoordLoad.Soak do
  alias G3.CoordLoad.{Actor, Probe, Transport}
  alias G3.Stress32.Transport, as: Ledger
  alias ExAgent.Coordination.{Actors, Bus, Signal}
  @bus G3.CoordLoad.Bus
  @memory_bound 24 * 1024 * 1024
  @process_bound 16

  def event(
        [:exagent, :actor, :signal],
        %{count: 1},
        %{partition: :soak_10min, actor_id: id, outcome: outcome},
        table
      ),
      do: Transport.bump(table, {:signal, id, outcome})

  def event([:exagent, :job, stage], _, %{job_id: "soak-" <> _ = tag}, table),
    do: Transport.bump(table, {:job, stage, tag})

  def event([:exagent, :coordination, :bus, :publish], %{deliveries: 1}, _, table),
    do: Transport.bump(table, :published)

  def event(_, _, _, _), do: :ok

  def soak_10min(rt, ctx) do
    interval = if ctx.live, do: 10_000, else: 100

    events = [
      [:exagent, :actor, :signal],
      [:exagent, :job, :start],
      [:exagent, :job, :stop],
      [:exagent, :coordination, :bus, :publish]
    ]

    handler = make_ref()
    :ok = :telemetry.attach_many(handler, events, &__MODULE__.event/4, ctx.table)

    {:ok, sub} =
      Bus.subscribe_actors(@bus, "soak.work", runtime: rt, key: fn s -> {:ok, s.subject} end)

    try do
      # Warm the same HTTP pool and first-use OTP, TLS and application caches.
      warm = cycle(rt, ctx, 0)
      started = System.monotonic_time(:millisecond)
      base = sample(started)
      tables = MapSet.new(:ets.all())
      registry = entries(rt)

      rows =
        for i <- 1..60 do
          due = started + (i - 1) * interval
          Process.sleep(max(0, due - System.monotonic_time(:millisecond)))
          row = Map.merge(cycle(rt, ctx, i), sample(started))
          Ledger.write(ctx.dir, "soak-latest.json", %{completed: i, sample: row})
          row
        end

      Process.sleep(max(0, started + 60 * interval - System.monotonic_time(:millisecond)))
      final = sample(started)
      samples = [final | rows]
      mem = Enum.map(samples, &(&1.memory_bytes - base.memory_bytes))
      procs = Enum.map(samples, &(&1.processes - base.processes))
      table_delta = MapSet.difference(MapSet.new(:ets.all()), tables)

      {%{
         duration: final.elapsed_ms >= interval * 60,
         mixed_traffic: warm.ok and Enum.all?(rows, & &1.ok),
         memory: Enum.max(mem) <= @memory_bound,
         processes: Enum.max(procs) <= @process_bound,
         telemetry:
           Enum.all?([warm | rows], & &1.telemetry) and
             Transport.count(ctx.table, :published) == 11,
         no_registry_leak: entries(rt) == registry and Actors.count(rt) == 0,
         no_ets_leak: MapSet.size(table_delta) == 0
       },
       %{
         interval_ms: interval,
         elapsed_ms: final.elapsed_ms,
         baseline: base,
         final: final,
         samples: rows,
         process_delta_range: [Enum.min(procs), Enum.max(procs)],
         memory_delta_range_bytes: [Enum.min(mem), Enum.max(mem)],
         process_bound: @process_bound,
         memory_bound_bytes: @memory_bound,
         new_ets_tables: Enum.map(table_delta, &inspect(:ets.info(&1, :name))),
         registry_size: length(registry)
       }}
    after
      :telemetry.detach(handler)
      Bus.unsubscribe(@bus, sub)
    end
  end

  defp sample(started),
    do: %{
      elapsed_ms: System.monotonic_time(:millisecond) - started,
      memory_bytes: :erlang.memory(:total),
      processes: :erlang.system_info(:process_count)
    }

  defp entries(rt),
    do:
      Registry.select(rt.registry, [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}]) |> Enum.sort()

  defp cycle(rt, ctx, i) do
    key = "soak-#{i}"
    {:ok, _} = Actors.get_or_start(rt, key, Actor, key)
    {:ok, _} = Actors.call(rt, key, :marker, i)
    model = rem(i, 3) == 0

    ok =
      cond do
        model ->
          work = Probe.work(ctx, key, "#{2000 + i}")

          if rem(i, 6) == 0 do
            {:ok, %{deliveries: [%{status: :accepted}]}} =
              Bus.publish(@bus, Signal.new!("soak.work", work, subject: key))
          else
            {:ok, _} = Actors.call(rt, key, :work, work)
          end

          r = Probe.delivery(key, key)
          r.status == :succeeded and r.value == "#{2000 + i}"

        rem(i, 3) == 1 ->
          :ok = Actors.hibernate(rt, key)
          {:ok, _} = Actors.get_or_start(rt, key, Actor, key)
          data = Probe.data(rt, key)
          data.events == [i] and data.recovered == 1

        true ->
          Probe.data(rt, key).events == [i]
      end

    :ok = Actors.stop(rt, key)
    signals = Transport.count(ctx.table, {:signal, key, :accepted})
    starts = Transport.count(ctx.table, {:job, :start, key})
    stops = Transport.count(ctx.table, {:job, :stop, key})

    %{
      iteration: i,
      ok: ok,
      signals: signals,
      starts: starts,
      stops: stops,
      telemetry:
        signals == if(model, do: 2, else: 1) and starts == stops and
          starts == if(model, do: 1, else: 0)
    }
  end
end
