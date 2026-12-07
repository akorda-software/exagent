defmodule G3.CoordLoad.Recovery.BoundaryStore do
  alias ExAgent.Store.ETS
  def capabilities(_), do: %{continuation: :atomic, durability: :ephemeral}
  def load_record(c, key), do: ETS.load_record(c.table, key)
  def scan_records(c, ns, q), do: ETS.scan_records(c.table, ns, q)

  def transition(c, key, revision, command) do
    result = ETS.transition(c.table, key, revision, command)

    if command["operation"] == "step_output" do
      n = :atomics.add_get(c.steps, 1, 1)

      if n in [2, 5, 10] do
        send(c.owner, {:step_saved, n, self()})

        receive do
          :release -> :ok
        after
          60_000 -> raise "commit barrier expired"
        end
      end
    end

    result
  end
end

defmodule G3.CoordLoad.Recovery.Repo do
  use Ecto.Repo, otp_app: :exagent, adapter: Ecto.Adapters.Postgres
end

defmodule G3.CoordLoad.Recovery.Migration do
  use Ecto.Migration
  def up, do: ExAgent.Migration.up(version: 2)
end

defmodule G3.CoordLoad.Recovery do
  alias ExAgent.{Continuation, Store, Tool}

  alias ExAgent.Coordination.{
    Actors,
    Actors.CheckpointStore,
    Actors.Topology,
    Composition,
    ToolStep
  }

  alias G3.CoordLoad.{Actor, Probe, Transport}
  alias G3.CoordLoad.Recovery.{BoundaryStore, Migration, Repo}
  alias G3.Stress32.Transport, as: Ledger

  def topology_crash_pg(_, ctx) do
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    socket = System.fetch_env!("COORDLOAD_SOCKET")

    {:ok, repo} =
      Repo.start_link(
        socket_dir: socket,
        database: "qualification",
        username: System.fetch_env!("COORDLOAD_PG_USER"),
        port: 5432,
        pool_size: 4,
        log: false
      )

    try do
      :ok = Ecto.Migrator.up(Repo, 2, Migration, log: false)

      [[version, "", ^socket, "5s"]] =
        Repo.query!(
          "SELECT version(), current_setting('listen_addresses'), current_setting('unix_socket_directories'), current_setting('statement_timeout')"
        ).rows

      store = CheckpointStore.store({Store.Postgres, Repo}, namespace: "coordload32")

      rt = %Actors{
        registry: __MODULE__.R1,
        supervisor: __MODULE__.A1,
        jobs: G3.CoordLoad.Jobs,
        checkpoint_store: store
      }

      peer = %{rt | registry: __MODULE__.R2, supervisor: __MODULE__.A2}
      {:ok, sup} = Supervisor.start_link([{Actors, rt}, {Actors, peer}], strategy: :one_for_one)

      try do
        {checks, observed} = team(rt, ctx)
        {Map.merge(checks, fence(rt, peer, store)), Map.put(observed, :server, version)}
      after
        Supervisor.stop(sup)
      end
    after
      Supervisor.stop(repo)
    end
  end

  defp team(rt, ctx) do
    # Independent transient roots let each participant hibernate, claim its
    # own checkpoint and restart without removing the other four participants.
    nodes =
      for name <- [:lead, :one, :two, :three, :four] do
        [
          name: name,
          callback: Actor,
          input: {:team, name},
          opts: [restart: :transient],
          depends_on: if(name == :lead, do: [], else: [:lead])
        ]
      end

    defn = Topology.new!(nodes, revision: 1)
    {:ok, %{applied_revision: 1}} = Topology.reconcile(rt, :team, defn, expected_revision: nil)
    {:error, {:conflict, _}} = Topology.reconcile(rt, :team, defn, expected_revision: nil)

    work = fn key, tag, answer, opts ->
      {:ok, _} =
        Actors.call(rt, {:team, key}, :work, Probe.work(ctx, tag, answer, [effect: true] ++ opts))
    end

    work.(:one, "part-a", "11", [])
    work.(:two, "part-b", "22", [])
    for {role, tag} <- [one: "part-a", two: "part-b"], do: Probe.delivery({:team, role}, tag)
    lead = {:team, :lead}
    one = {:team, :one}
    true = Probe.until(fn -> length(Probe.data(rt, lead).parts) == 2 end)
    before = Enum.sort(Probe.data(rt, lead).parts)
    :ok = Actors.hibernate(rt, one)
    :ok = Actors.hibernate(rt, lead)
    {:ok, _} = Topology.reconcile(rt, :team, defn, expected_revision: 1)
    work.(:one, "part-c", "33", phase: :await_response)
    job = Probe.boundary("part-c", :await_response)
    olds = Map.new([one, lead], &{&1, Actors.whereis(rt, &1)})
    Enum.each([lead, one], &Probe.kill(olds[&1]))

    true =
      Probe.until(fn ->
        Enum.all?(olds, fn {k, p} ->
          is_pid(Actors.whereis(rt, k)) and Actors.whereis(rt, k) != p
        end)
      end)

    restored =
      Probe.data(rt, lead).recovered == 1 and Probe.data(rt, one).recovered == 1 and
        Enum.sort(Probe.data(rt, lead).parts) == before and
        Enum.map(Probe.data(rt, one).deliveries, & &1.tag) == ["part-a"]

    send(job, {:proceed, "part-c"})
    work.(:three, "part-d", "44", [])
    work.(:four, "part-e", "55", [])

    for {role, tag} <- [one: "part-c", three: "part-d", four: "part-e"],
        do: Probe.delivery({:team, role}, tag)

    true = Probe.until(fn -> length(Probe.data(rt, lead).parts) >= 5 end)
    parts = Enum.sort(Probe.data(rt, lead).parts)
    expected = Enum.zip(~w(part-a part-b part-c part-d part-e), ~w(11 22 33 44 55))
    calls = Ledger.calls(ctx)

    {%{
       recovered: restored,
       team_result: parts == expected and Actors.count(rt) == 5,
       no_replay:
         Enum.sort(Enum.map(calls, & &1.tag)) == Enum.map(expected, &elem(&1, 0)) and
           Enum.all?(expected, fn {tag, _} -> Transport.count(ctx.table, {:effect, tag}) == 1 end)
     },
     %{
       confirmed_before_crash: Map.new(before),
       assembled: Map.new(parts),
       killed: ["lead", "one"],
       stale_topology_revision: :conflict
     }}
  end

  defp fence(a, b, store) do
    key = {nil, :fence}
    :ok = store.save.(key, %{version: 1, calendar: [], data: Actor.init(:fence)})
    {:ok, cp} = store.load.(key)

    writes =
      for i <- 1..2,
          do:
            Task.async(fn ->
              receive do
                :go -> store.save.(key, %{cp | data: %{cp.data | events: [i]}})
              end
            end)

    Enum.each(writes, &send(&1.pid, :go))
    results = Task.await_many(writes)
    {:ok, stale} = Actors.get_or_start(a, :fence, Actor, :fence, restart: :transient)
    mon = Process.monitor(stale)
    {:ok, _} = Actors.get_or_start(b, :fence, Actor, :fence)
    {:ok, _} = Actors.call(b, :fence, :marker, :winner)
    :ok = Actors.hibernate(b, :fence)
    {:ok, _} = Actors.call(a, :fence, :marker, :stale)
    ack = Actors.hibernate(a, :fence)

    retired =
      receive do
        {:DOWN, ^mon, :process, ^stale, {:shutdown, :checkpoint_conflict}} -> true
      after
        2000 -> false
      end

    {:ok, saved} = store.load.(key)

    %{
      cas: Enum.sort(results) == Enum.sort([:ok, {:error, :conflict}]),
      fencing:
        retired and ack == {:error, :conflict} and hd(saved.data.events) == :winner and
          :stale not in saved.data.events and Actors.whereis(a, :fence) == nil
    }
  end

  def composition_long(_, ctx) do
    ref = %{"id" => "load", "version" => "1"}

    steps =
      for n <- 1..12 do
        id = "step-#{n}"

        if rem(n, 2) == 1 do
          tool =
            Tool.new(
              name: "increment",
              description: "Increment the input.",
              takes_ctx: false,
              max_retries: 0,
              call: fn %{"n" => value} ->
                Transport.bump(ctx.table, {:effect, id})
                %{"n" => value + 1}
              end
            )

          ToolStep.new(id, tool, %{definition: ref, policy: ref})
        else
          %{
            id: id,
            agent:
              Transport.agent(ctx, id, Jason.encode!(%{n: n}),
                instructions:
                  "Add one to the JSON field n. Return only the resulting JSON object with the integer field n."
              ),
            definition: ref,
            policy: ref,
            output_ref: ref,
            model_ref: ref,
            model_codec: ExAgent.Models.ReqLLM.codec()
          }
        end
      end

    defn = Composition.new(id: "long", version: "1", steps: steps)
    conf = %{table: G3.CoordLoad.Workflow, steps: :atomics.new(1, []), owner: self()}
    store = Store.scoped({BoundaryStore, conf}, "load")

    config = %{
      store: store,
      id: "sequence",
      policy: ref,
      durability: :ephemeral,
      lease_ms: 1000,
      expires_at: nil
    }

    parent = self()
    initial = fn -> Composition.run(defn, ~s({"n":0}), continuation: config) end
    launch = fn fun -> spawn_monitor(fn -> send(parent, {:sequence_done, self(), fun.()}) end) end

    {cuts, {last, _}} =
      Enum.map_reduce([2, 5, 10], launch.(initial), fn cut, {owner, mon} ->
        writer =
          receive do
            {:step_saved, ^cut, w} -> w
            {:sequence_done, ^owner, _} -> raise "workflow ended before cut #{cut}"
            {:DOWN, ^mon, _, _, _} -> raise "workflow owner exited before cut #{cut}"
          after
            90_000 ->
              Process.exit(owner, :kill)
              raise "workflow cut timeout"
          end

        Probe.kill(owner)
        Process.demonitor(mon, [:flush])
        true = Probe.until(fn -> not Process.alive?(writer) end)
        {:ok, %{record: saved}} = Continuation.get(store, config.id, diagnostics: true)
        cursor = get_in(saved, ["execution", "progress", "runtime", "cursor"])
        prefix = Enum.map(Ledger.calls(ctx), & &1.tag)

        Process.sleep(
          max(0, saved["execution"]["lease_until"] - System.system_time(:millisecond) + 1)
        )

        {:ok, %{status: :ready, continuation: reference}} =
          Continuation.recover(store, config.id,
            record_id: saved["record_id"],
            revision: saved["revision"],
            operation_id: "recover-#{cut}",
            actor: :host,
            authorize: fn :host, :recover, _ -> {:ok, "coordload32"} end
          )

        {%{cut: cut, cursor: cursor, confirmed_model_tags: prefix},
         launch.(fn -> Composition.resume(defn, reference, continuation: config) end)}
      end)

    result =
      receive do
        {:sequence_done, ^last, {:ok, r}} -> r
        {:sequence_done, ^last, _} -> raise "final resume failed"
      after
        90_000 ->
          Process.exit(last, :kill)
          raise "final resume timeout"
      end

    outputs = Enum.map(result.steps, &Jason.decode!(&1.output)["n"])
    tags = Enum.map(Ledger.calls(ctx), & &1.tag)
    expected = for i <- 2..12//2, do: "step-#{i}"

    {%{
       committed_cuts:
         Enum.all?(
           cuts,
           &(&1.cursor == "between_steps" and
               &1.confirmed_model_tags == Enum.take(expected, div(&1.cut, 2)))
         ),
       no_replay: tags == expected,
       effects_once:
         Enum.all?(1..11//2, &(Transport.count(ctx.table, {:effect, "step-#{&1}"}) == 1)),
       final:
         result.status == :succeeded and outputs == Enum.to_list(1..12) and
           Jason.decode!(result.output) == %{"n" => 12}
     }, %{cuts: cuts, outputs: outputs, admissions: tags}}
  end
end
