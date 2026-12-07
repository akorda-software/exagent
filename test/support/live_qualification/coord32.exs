Code.require_file("source.exs", __DIR__)
Code.require_file("coord32_transport.exs", __DIR__)

defmodule G3.Coord32.Actor do
  @behaviour ExAgent.Coordination.Actor
  @impl true
  def init(seed),
    do: %{key: seed, deliveries: [], parts: [], failures: 0, recovered: [], refusals: []}

  @impl true
  def handle_signal(:signal, %{data: make_work}, state),
    do: handle_signal(:work, make_work, state)

  def handle_signal(:work, make_work, state) do
    {work, opts} = make_work.(state.key)
    {state, [{:job, :work, "coord32", work, opts}]}
  end

  def handle_signal(:job_finished, %{job: job}, state) do
    result = Jason.decode!(job.result)
    failures = state.failures + Enum.count(result["tools"], &(&1 == "tool_error"))
    next = %{state | deliveries: [result | state.deliveries], failures: failures}
    send(G3.Coord32, {:delivered, state.key, next})

    directives =
      case state.key do
        {:team, _} -> [{:send, {:team, :lead}, {:part, {state.key, result["value"]}}}]
        :error when failures >= 1 -> [{:stop, {:max_errors, failures}}]
        _ -> []
      end

    {next, directives}
  end

  def handle_signal(:part, part, state) do
    send(G3.Coord32, {:part, part})
    {%{state | parts: [part | state.parts]}, []}
  end

  def handle_signal(:job_failed, %{job: job}, state) do
    send(G3.Coord32, {:job_failed, state.key, job.status})
    {state, []}
  end

  def handle_signal(:recovered, %{from: from}, state),
    do: {%{state | recovered: [from | state.recovered]}, []}

  def handle_signal(:batch, batch, state), do: {state, batch}

  def handle_signal(:directive_failed, %{reason: reason}, state),
    do: {%{state | refusals: [reason | state.refusals]}, []}

  def handle_signal(_, _, state), do: {state, []}
end

defmodule G3.Coord32.BoundaryStore do
  alias ExAgent.Store.ETS
  def capabilities(_), do: %{continuation: :atomic, durability: :ephemeral}
  def load_record(c, key), do: ETS.load_record(c.table, key)
  def scan_records(c, ns, query), do: ETS.scan_records(c.table, ns, query)

  def transition(c, key, revision, command) do
    result = ETS.transition(c.table, key, revision, command)

    if command["operation"] == "step_output" and :atomics.add_get(c.steps, 1, 1) == 1 do
      send(c.owner, {:committed, self()})

      receive do
        :release_writer -> :ok
      after
        10_000 -> raise "commit barrier expired"
      end
    end

    result
  end
end

defmodule G3.Coord32 do
  alias ExAgent.{Continuation, Jobs, Message, Store, Tool}
  alias ExAgent.Coordination.{Actors, Bus, Composition, Signal, ToolStep}
  alias ExAgent.Coordination.Actors.Topology
  alias G3.Coord32.{Actor, BoundaryStore, Transport}

  @plan [
    bus_actor_job: 2,
    topology_team: 2,
    composition_resume: 1,
    checkpoint_recovered: 1,
    team_fanout: 8,
    tool_error_recovery: 2,
    job_cancel_inflight: 1
  ]

  def main(argv) do
    {opts, []} =
      OptionParser.parse!(argv,
        strict: [live: :boolean, offline_check: :boolean, artifacts: :string, budget_usd: :string]
      )

    live = opts[:live] == true
    true = live != (opts[:offline_check] == true)
    {budget, ""} = Decimal.parse(Keyword.fetch!(opts, :budget_usd))
    count = Enum.sum(Keyword.values(@plan))
    reserve = Transport.reservation(count)
    true = Decimal.compare(budget, reserve) != :lt and Decimal.compare(budget, "10.00") != :gt
    dir = Keyword.fetch!(opts, :artifacts)
    :ok = File.mkdir(dir)
    :ok = File.chmod(dir, 0o700)
    Logger.configure(level: :none)
    source = G3.Source.fingerprint()
    "1.32.0" = version = to_string(Application.spec(:req_llm, :vsn))

    Transport.write(dir, "manifest.json", %{
      source: source,
      req_llm: version,
      model: Transport.spec(),
      live: live,
      limits: Transport.limits(),
      cases: Map.new(@plan),
      admissions_cap: count,
      max_concurrent_provider_requests: 1,
      budget_usd: Decimal.to_string(budget),
      reserved_usd: Decimal.to_string(reserve)
    })

    Process.register(self(), __MODULE__)

    runtime = %Actors{
      registry: __MODULE__.Registry,
      supervisor: __MODULE__.Actors,
      jobs: __MODULE__.Jobs,
      max_resources: 2,
      max_directives_per_signal: 1,
      checkpoint_store: Actors.CheckpointStore.store(:ets, namespace: "coord32")
    }

    {:ok, supervisor} =
      Supervisor.start_link(
        [
          {Jobs, name: runtime.jobs, max_running: 8},
          {Actors, runtime},
          {Bus, name: __MODULE__.Bus},
          {Store.ETS, name: __MODULE__.Workflow}
        ],
        strategy: :one_for_one
      )

    reports =
      Enum.map_reduce(@plan, true, fn {name, cap}, proceed ->
        report =
          if proceed do
            ctx = Transport.reserve(dir, name, cap, live)

            observation =
              try do
                checks = apply(__MODULE__, name, [Actors.partition(runtime, name), ctx])
                calls = Transport.state(ctx).calls

                checks =
                  Map.put(
                    checks,
                    :admissions_and_usage,
                    length(calls) == cap and
                      Enum.all?(calls, fn call ->
                        if name == :job_cancel_inflight,
                          do: is_nil(call.usd),
                          else: call.status == 200 and is_binary(call.usd)
                      end)
                  )

                %{
                  checks: checks,
                  accepted: Enum.all?(checks, fn {_, value} -> value === true end)
                }
              rescue
                e ->
                  [{m, f, _, loc} | _] = __STACKTRACE__

                  %{
                    checks: %{},
                    accepted: false,
                    error: inspect(e.__struct__),
                    at: "#{inspect(m)}.#{f}:#{loc[:line]}"
                  }
              catch
                {:probe, stage} -> %{checks: %{}, accepted: false, failed_stage: stage}
              end

            calls = Transport.state(ctx).calls
            Agent.stop(ctx.ledger)
            Map.merge(observation, %{calls: calls, status: :executed})
          else
            %{accepted: false, checks: %{}, calls: [], status: :skipped_after_failure}
          end

        report = Map.merge(report, %{case: name, live: live})
        Transport.write(dir, "#{name}.json", report)
        {report, proceed and report.accepted}
      end)
      |> elem(0)

    Supervisor.stop(supervisor)
    calls = if live, do: Enum.flat_map(reports, & &1.calls), else: []
    priced = for %{usd: usd} <- calls, is_binary(usd), do: usd
    subtotal = Enum.reduce(priced, Decimal.new(0), &Decimal.add/2)

    accepted =
      Enum.all?(reports, & &1.accepted) and source == G3.Source.fingerprint() and
        Decimal.compare(subtotal, reserve) != :gt

    summary = %{
      accepted: accepted,
      live: live,
      provider_admissions: length(calls),
      unpriced: length(calls) - length(priced),
      observed_subtotal_usd: if(priced != [], do: Decimal.to_string(subtotal, :normal)),
      invoice_usd: nil,
      cases:
        Map.new(
          reports,
          &{&1.case, Map.take(&1, [:accepted, :status, :failed_stage, :error, :at])}
        )
    }

    Transport.write(dir, "summary.json", summary)
    IO.puts(Jason.encode!(summary))
    unless accepted, do: System.halt(1)
  end

  defp tool(name, fun),
    do:
      Tool.new(
        name: name,
        description: "Read a local synthetic value.",
        takes_ctx: false,
        max_retries: 0,
        call: fun
      )

  defp work(ctx, tag, prompt, answer, tools \\ []) do
    fn _key ->
      {fn ->
         agent = Transport.agent(ctx, tag, answer, tools)

         case ExAgent.run(agent, prompt, stream_text: false) do
           {:ok, result} ->
             statuses =
               for %Message.Part.ToolReturn{status: status} <- Message.parts(result.messages),
                   do: status

             {:ok,
              Jason.encode!(%{
                value: String.trim(result.output),
                accepted: result.status == :succeeded,
                tools: statuses,
                usage_status: result.usage_status,
                requests: result.request_count
              })}

           {:error, _error} ->
             {:error, :agent_run_failed}
         end
       end, [id: tag]}
    end
  end

  defp await_delivery(key) do
    receive do
      {:delivered, ^key, state} -> state
      {:job_failed, ^key, status} -> throw({:probe, "job_#{status}"})
    after
      55_000 -> throw({:probe, :actor_delivery_timeout})
    end
  end

  defp snapshot(rt, key) do
    {:ok, %{data: data}} = Actors.snapshot(rt, key)
    data
  end

  defp subscribe(rt, type, key) do
    {:ok, _} =
      Bus.subscribe_actors(__MODULE__.Bus, type, runtime: rt, key: fn _ -> {:ok, key} end)
  end

  defp publish(type, work) do
    {:ok, %{deliveries: deliveries}} = Bus.publish(__MODULE__.Bus, Signal.new!(type, work))
    deliveries
  end

  def bus_actor_job(rt, ctx) do
    {:ok, _} = Actors.start(rt, "desk", Actor, "desk")
    subscribe(rt, "desk.lookup", "desk")
    effects = :atomics.new(1, [])

    lookup =
      tool("lookup_code", fn _ ->
        :atomics.add(effects, 1, 1)
        "MOSS-732"
      end)

    job =
      work(
        ctx,
        "desk-lookup",
        "Call lookup_code once. Reply with only the exact code it returns.",
        "MOSS-732",
        [lookup]
      )

    routes = publish("desk.lookup", job)
    await_delivery("desk")
    data = snapshot(rt, "desk")
    [result | _] = data.deliveries

    %{
      bus_accepted: match?([%{status: :accepted}], routes),
      tool_once: :atomics.get(effects, 1) == 1,
      receipt_succeeded: result["tools"] == ["succeeded"],
      exactly_one_delivery: length(data.deliveries) == 1,
      value: result["accepted"] and result["value"] == "MOSS-732",
      qualified_usage:
        result["usage_status"] == "complete" and result["requests"] == 2 and
          match?(
            [%{usd: a}, %{usd: b}] when is_binary(a) and is_binary(b),
            Transport.state(ctx).calls
          )
    }
  end

  def topology_team(rt, ctx) do
    parts = [
      red: {"What is 6 + 7? Reply with only the integer.", "13"},
      blue: {"What is 5 times 9? Reply with only the integer.", "45"}
    ]

    nodes = [
      [name: :lead, callback: Actor, input: :lead]
      | Enum.map(parts, fn {name, _} ->
          [name: name, callback: Actor, input: {:team, name}, owner: :lead]
        end)
    ]

    team = Topology.new!(nodes, revision: 1)
    {:ok, first} = Topology.reconcile(rt, :team, team, expected_revision: nil)
    status = Topology.status(rt, :team, team)
    identities = fn -> Map.new(Map.keys(status), &{&1, Actors.whereis(rt, {:team, &1})}) end
    before = identities.()

    workers =
      for {name, {prompt, answer}} <- parts do
        key = {:team, name}
        {:ok, _} = Actors.call(rt, key, :work, work(ctx, "team-#{name}", prompt, answer))
        await_delivery(key)

        receive do
          {:part, {^key, _}} -> :ok
        after
          5_000 -> throw({:probe, :aggregate_timeout})
        end

        match?([%{"accepted" => true, "value" => ^answer}], snapshot(rt, key).deliveries)
      end

    {:ok, second} = Topology.reconcile(rt, :team, team, expected_revision: 1)

    %{
      converged:
        first.applied_revision == 1 and status == %{lead: :running, red: :running, blue: :running},
      workers_accepted: Enum.all?(workers),
      aggregate:
        Enum.sort(snapshot(rt, {:team, :lead}).parts) == [
          {{:team, :blue}, "45"},
          {{:team, :red}, "13"}
        ],
      idempotent: second.steps == [] and identities.() == before and Actors.count(rt) == 3
    }
  end

  def composition_resume(_rt, ctx) do
    effects = :atomics.new(1, [])

    first =
      tool("increment", fn %{"n" => n} ->
        :atomics.add(effects, 1, 1)
        %{"n" => n + 1}
      end)

    ref = %{"id" => "coord32", "version" => "1"}

    steps = [
      ToolStep.new("increment", first, %{definition: ref, policy: ref}),
      %{
        id: "double",
        agent:
          Transport.agent(
            ctx,
            "double",
            "24",
            [],
            "Double the JSON field n. Reply with only the integer."
          ),
        definition: ref,
        policy: ref,
        output_ref: ref,
        model_ref: ref,
        model_codec: ExAgent.Models.ReqLLM.codec()
      }
    ]

    definition = Composition.new(id: "coord32", version: "1", steps: steps)

    store =
      Store.scoped(
        {BoundaryStore, %{table: __MODULE__.Workflow, steps: :atomics.new(1, []), owner: self()}},
        "coord32"
      )

    config = %{
      store: store,
      id: "sequence",
      policy: ref,
      durability: :ephemeral,
      lease_ms: 1000,
      expires_at: nil
    }

    {owner, mon} =
      spawn_monitor(fn -> Composition.run(definition, ~s({"n":11}), continuation: config) end)

    writer =
      receive do
        {:committed, writer} -> writer
        {:DOWN, ^mon, _, _, _} -> throw({:probe, :owner_exited_before_commit})
      after
        8_000 ->
          Process.exit(owner, :kill)
          throw({:probe, :commit_timeout})
      end

    writer_mon = Process.monitor(writer)
    Process.exit(owner, :kill)
    :killed = down(mon)
    down(writer_mon)
    {:ok, %{record: saved}} = Continuation.get(store, config.id, diagnostics: true)
    cursor = saved["execution"]["progress"]["runtime"]["cursor"]
    before = Transport.state(ctx).calls

    Process.sleep(
      max(0, saved["execution"]["lease_until"] - System.system_time(:millisecond) + 1)
    )

    {:ok, %{status: :ready, continuation: reference}} =
      Continuation.recover(store, config.id,
        record_id: saved["record_id"],
        revision: saved["revision"],
        operation_id: "recover",
        actor: :host,
        authorize: fn :host, :recover, _ -> {:ok, "coord32"} end
      )

    {:ok, result} = Composition.resume(definition, reference, continuation: config)
    [increment, double] = result.steps

    %{
      committed_boundary: cursor == "between_steps" and before == [],
      effect_once:
        :atomics.get(effects, 1) == 1 and Jason.decode!(increment.output) == %{"n" => 12},
      agent_accepted:
        double.status in [:succeeded, :completed] and length(Transport.state(ctx).calls) == 1,
      coherent_output: result.status == :succeeded and String.trim(result.output) == "24"
    }
  end

  defp down(ref) do
    receive do
      {:DOWN, ^ref, :process, _, reason} -> reason
    after
      5_000 -> throw({:probe, :process_did_not_exit})
    end
  end

  def checkpoint_recovered(rt, ctx) do
    {:ok, old} = Actors.get_or_start(rt, :record, Actor, :record, [])

    {:ok, _} =
      Actors.call(
        rt,
        :record,
        :work,
        work(ctx, "saved", "What is 12 + 19? Reply only with the integer.", "31")
      )

    await_delivery(:record)
    saved = snapshot(rt, :record).deliveries
    before = Transport.state(ctx).calls
    :ok = Actors.hibernate(rt, :record)
    {:ok, new} = Actors.get_or_start(rt, :record, Actor, :unused_seed, [])
    state = snapshot(rt, :record)

    %{
      new_incarnation: old != new and not Process.alive?(old),
      recovered: state.recovered == [:checkpoint],
      restored_result:
        match?([%{"accepted" => true, "value" => "31"}], saved) and state.deliveries == saved,
      no_new_admissions: length(before) == 1 and Transport.state(ctx).calls == before
    }
  end

  def team_fanout(rt, ctx) do
    keys = Enum.to_list(1..8)

    for key <- keys do
      {:ok, _} = Actors.start(rt, key, Actor, key)
      subscribe(rt, "fan.start", key)
    end

    # One live Jobs task per actor, all waiting before the first provider turn.
    routes =
      publish("fan.start", fn key ->
        {run, opts} =
          work(
            ctx,
            "fan-#{key}",
            "Reply with only #{key} plus 10, as an integer.",
            to_string(key + 10)
          ).(key)

        {fn ->
           send(ctx.owner, {:ready, key, self()})

           receive do
             :permit -> run.()
           after
             400_000 -> {:error, :permit_timeout}
           end
         end, opts}
      end)

    pending =
      Map.new(keys, fn key ->
        receive do
          {:ready, ^key, pid} -> {key, pid}
        after
          5_000 -> throw({:probe, :fanout_start_timeout})
        end
      end)

    for key <- keys do
      send(pending[key], :permit)
      await_delivery(key)
    end

    results =
      Enum.all?(keys, fn key ->
        expected = to_string(key + 10)
        match?([%{"value" => ^expected, "accepted" => true}], snapshot(rt, key).deliveries)
      end)

    {:ok, _} = Actors.call(rt, 1, :batch, [{:send, 2, {:noop, 0}}, {:send, 3, {:noop, 0}}])

    for tag <- [:a, :b, :c] do
      {:ok, _} = Actors.call(rt, 1, :batch, [{:spawn, tag, tag, Actor, tag, :stop, :temporary}])
    end

    refusals = snapshot(rt, 1).refusals
    resources_bounded = is_nil(Actors.whereis(rt, :c)) and Actors.count(rt) == 10
    for tag <- [:a, :b], do: {:ok, _} = Actors.call(rt, 1, :batch, [{:stop_child, tag}])
    before = Actors.count(rt)
    Enum.each(1..4, fn key -> :ok = Actors.stop(rt, key) end)

    %{
      all_routed: length(routes) == 8 and Enum.all?(routes, &(&1.status == :accepted)),
      eight_distinct_jobs: length(Enum.uniq(Map.values(pending))) == 8,
      exactly_once: results,
      directives_bounded: {:capacity, :directives, 2} in refusals,
      resources_bounded: resources_bounded and {:capacity, :resources, 3} in refusals,
      inventory: before == 8 and Actors.count(rt) == 4,
      budget: length(Transport.state(ctx).calls) == 8
    }
  end

  def tool_error_recovery(rt, ctx) do
    calls = :atomics.new(2, [])

    lookup =
      tool("lookup_code", fn _ ->
        if :atomics.add_get(calls, 1, 1) == 1,
          do: {:tool_error, "Unavailable"},
          else:
            (
              :atomics.add(calls, 2, 1)
              "unexpected"
            )
      end)

    {:ok, actor} = Actors.start(rt, :error, Actor, :error)
    mon = Process.monitor(actor)

    job =
      work(
        ctx,
        "handled-error",
        "Call lookup_code once. If it reports an error, reply only UNAVAILABLE. Otherwise return its code.",
        "UNAVAILABLE",
        [lookup]
      )

    {:ok, _} = Actors.call(rt, :error, :work, job)
    state = await_delivery(:error)
    [result] = state.deliveries
    reason = down(mon)

    %{
      honest_receipt: result["tools"] == ["tool_error"],
      agent_decision: result["accepted"] and result["value"] == "UNAVAILABLE",
      no_duplicate_effect: :atomics.get(calls, 1) == 1 and :atomics.get(calls, 2) == 0,
      stopped_at_threshold:
        reason == :normal and state.failures == 1 and Actors.count(rt) == 0 and
          length(Transport.state(ctx).calls) == 2
    }
  end

  def retire(_, _, %{actor_id: :cancel, outcome: outcome}, observer),
    do: send(observer, {:retired, outcome})

  def retire(_, _, _, _), do: :ok

  def job_cancel_inflight(rt, ctx) do
    {:ok, _} = Actors.start(rt, :cancel, Actor, :cancel)
    before = Process.list()
    handler = make_ref()
    receipt = make_ref()
    :ok = :telemetry.attach(receipt, [:exagent, :actor, :job_stop], &__MODULE__.retire/4, self())

    if ctx.live,
      do: :ok = :telemetry.attach(handler, [:finch, :recv, :start], &Transport.waiting/4, self())

    try do
      job = work(ctx, "interrupted", "Return the word ORANGE.", "ORANGE")

      {:ok, _} =
        Actors.call(rt, :cancel, :work, fn key ->
          {run, opts} = job.(key)

          {fn ->
             send(ctx.owner, {:job_task, self()})
             run.()
           end, opts}
        end)

      runner =
        receive do
          {:job_task, pid} -> pid
        after
          5000 -> throw({:probe, :job_missing})
        end

      reader =
        receive do
          {:awaiting_response, pid} -> pid
        after
          40_000 -> throw({:probe, :inflight_missing})
        end

      # Include born actor watchers and run tasks in addition to the job and HTTP reader.
      scoped =
        Task.Supervisor.children(Actors.task_supervisor(rt)) ++
          Task.Supervisor.children(ExAgent.TaskSupervisor)

      born = Enum.uniq([runner, reader | scoped] -- before)
      refs = Enum.map(born, &Process.monitor/1)
      :ok = Actors.stop(rt, :cancel)
      {:ok, _} = Actors.start(rt, :cancel, Actor, :cancel)
      {:ok, job} = Jobs.wait(rt.jobs, "interrupted", 3000)
      Enum.each(refs, &down/1)

      outcome =
        receive do
          {:retired, value} -> value
        after
          3000 -> :missing
        end

      %{
        delivery_retired: outcome == :actor_stopped,
        job_cancelled: job.status == :cancelled and job.diagnostic.type == "actor_stopped",
        tasks_reaped:
          runner in born and reader in born and Enum.all?(born, &(&1 not in Process.list())),
        new_incarnation_clean: snapshot(rt, :cancel).deliveries == [],
        interrupted_usage_unknown:
          job.usage_status == :unknown and
            match?(
              [%{status: nil, input_tokens: nil, output_tokens: nil, usd: nil}],
              Transport.state(ctx).calls
            )
      }
    after
      if ctx.live, do: :telemetry.detach(handler)
      :telemetry.detach(receipt)
    end
  end
end

G3.Coord32.main(System.argv())
