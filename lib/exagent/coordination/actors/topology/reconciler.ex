defmodule ExAgent.Coordination.Actors.Topology.Reconciler do
  @moduledoc false

  alias ExAgent.{CallTimeout, Options, Telemetry}
  alias ExAgent.Coordination.Actors
  alias ExAgent.Coordination.Actors.{Lifecycle, Ownership, Topology}
  alias Topology.{Planner, Store}

  def status(runtime, root, topology) do
    runtime = Actors.resolve(runtime)
    deadline = CallTimeout.deadline(runtime.timeout)

    with {:ok, entry} <- Store.read(runtime, root, deadline),
         {:ok, raw} <- observe(runtime, root, [topology], entry.effects, deadline) do
      {entry, _} = settle_observed(entry, raw)
      Map.merge(states(topology, root, raw), uncertain_states(entry))
    end
  end

  def run(runtime, root, topology, mode, opts) do
    runtime = Actors.resolve(runtime)

    for {_, node} <- topology.nodes,
        do: Lifecycle.require_store!(lifecycle(node), runtime)

    allowed = if mode == :reconcile, do: [:previous], else: []
    opts = Options.validate!(opts, "topology operation", [:expected_revision, :timeout | allowed])
    expected = opts[:expected_revision]

    Options.check!(
      is_nil(expected) or is_integer(expected) or (is_binary(expected) and expected != ""),
      "topology operation",
      :expected_revision,
      "nil, an integer or a non-empty binary"
    )

    Options.check!(
      is_nil(opts[:previous]) or match?(%Topology{}, opts[:previous]),
      "topology operation",
      :previous,
      "a topology or nil"
    )

    timeout = Keyword.get(opts, :timeout, runtime.timeout)

    Options.check!(
      timeout in 1..4_294_967_295,
      "topology operation",
      :timeout,
      "positive milliseconds"
    )

    deadline = CallTimeout.deadline(timeout)
    started_at = System.monotonic_time()

    result =
      with {:ok, required} <- required(topology, mode),
           {:ok, lease, entry} <- Store.checkout(runtime, root, topology, opts, mode, deadline) do
        try do
          ctx = %{
            runtime: runtime,
            root: root,
            topology: topology,
            mode: mode,
            lease: lease,
            deadline: deadline,
            required: required
          }

          reconcile(ctx, entry)
        after
          Store.release(runtime, lease)
        end
      end

    emit(runtime, root, mode, result, started_at)
    result
  end

  # One event per call that reached the planner or the revision check.
  defp emit(runtime, root, mode, result, started_at) do
    {outcome, report} =
      case result do
        {:ok, report} -> {:converged, report}
        {:error, %{steps: _} = report} -> {:partial, report}
        {:error, {:conflict, _}} -> {:conflict, nil}
        {:error, _} -> {:error, nil}
      end

    steps = if report, do: report.steps, else: []

    Telemetry.execute(
      [:actor, :topology, :reconcile],
      %{
        duration: System.monotonic_time() - started_at,
        started: Enum.count(steps, &match?({:start, _}, &1)),
        stopped: Enum.count(steps, &match?({:stop, _}, &1)),
        pending: if(report, do: length(report.pending), else: 0),
        uncertain: if(report, do: map_size(report.uncertain), else: 0),
        conflicts: if(report, do: map_size(report.conflicts), else: 0)
      },
      %{
        root_id: root,
        partition: runtime.partition,
        mode: if(mode == :reconcile, do: :reconcile, else: :ensure),
        outcome: outcome
      }
    )
  end

  defp required(topology, :reconcile) do
    {:ok, for({name, %{activation: :eager}} <- topology.nodes, do: name)}
  end

  defp required(topology, {:ensure, name}) do
    if Map.has_key?(topology.nodes, name),
      do: {:ok, Planner.transitive_closure(topology.nodes, [name])},
      else: {:error, {:unknown_node, %{node: name}}}
  end

  defp reconcile(ctx, entry) do
    %{runtime: runtime, root: root, topology: topology, deadline: deadline} = ctx
    previous = if ctx.mode == :reconcile, do: entry.previous

    with {:ok, raw} <- observe(runtime, root, [previous, topology], entry.effects, deadline) do
      {entry, recovered} = settle_observed(entry, raw)
      if recovered != [], do: Store.checkpoint(runtime, ctx.lease, entry)
      current = states(topology, root, raw)
      old = states(previous, root, raw)
      # Once its old incarnation has been stopped, a logical name may already
      # designate a confirmed replacement from a partially completed revision.
      old = Map.merge(old, Map.new(entry.stopped, &{&1, :absent}))
      observed = current |> Map.merge(old) |> Map.merge(uncertain_states(entry))
      plan = plan(ctx, observed, previous)
      removed = Map.keys(old) -- Map.keys(topology.nodes)
      stops = List.flatten(plan.stop_waves)

      wanted =
        Enum.uniq(
          ctx.required ++ removed ++ stops ++ Map.keys(plan.conflicts) ++ Map.keys(plan.uncertain)
        )

      confirmed =
        Enum.filter(wanted, fn n ->
          n not in stops and (current[n] == :running or (n in removed and old[n] == :absent))
        end)

      report = %{
        revision: topology.revision,
        applied_revision: entry.applied && entry.applied.revision,
        confirmed: confirmed,
        pending: wanted -- confirmed,
        uncertain: plan.uncertain,
        conflicts: plan.conflicts,
        failures: %{},
        steps: recovered
      }

      cond do
        map_size(entry.effects) > 0 or map_size(plan.uncertain) > 0 ->
          partial(report)

        plan.stop_waves != [] and map_size(plan.conflicts) > 0 ->
          # Stopping a foreign child's actual owner could implicitly tear it down.
          partial(report)

        true ->
          with {:ok, entry, report} <-
                 waves(ctx, entry, report, :stop, plan.stop_waves, previous, raw) do
            start_nodes(ctx, entry, report, plan.conflicts)
          end
      end
    end
  end

  defp start_nodes(ctx, entry, report, conflicts) do
    %{runtime: runtime, root: root, topology: topology, deadline: deadline} = ctx

    case observe(runtime, root, [topology], %{}, deadline) do
      {:ok, next} ->
        current = states(topology, root, next)
        # A conflict at an old address must also fence the new address.
        blocked = Map.new(conflicts, fn {n, info} -> {n, {:owner_conflict, info}} end)
        starts = plan(ctx, Map.merge(current, blocked), nil)

        report = %{
          report
          | conflicts: Map.merge(report.conflicts, starts.conflicts),
            uncertain: starts.uncertain
        }

        live = Enum.filter(ctx.required, &(current[&1] == :running))

        report = %{
          report
          | confirmed: Enum.uniq(report.confirmed ++ live),
            pending: Enum.uniq((report.pending -- live) ++ List.flatten(starts.start_waves))
        }

        with {:ok, entry, report} <-
               waves(ctx, entry, report, :start, starts.start_waves, topology, next) do
          finish(ctx, entry, report)
        end

      {:error, reason} ->
        partial(report, reason)
    end
  end

  defp plan(%{topology: topology, mode: :reconcile}, observed, previous),
    do: Topology.plan(topology, observed, previous: previous)

  defp plan(%{topology: topology, mode: {:ensure, name}}, observed, _) do
    {:ok, plan} = Topology.plan_ensure(topology, name, observed)
    plan
  end

  defp observe(runtime, root, specs, effects, deadline) do
    ids = for spec <- specs, spec != nil, {_, node} <- spec.nodes, do: {root, node.key}
    ids = Enum.uniq(ids ++ Enum.map(effects, fn {_, effect} -> effect.id end))
    {:ok, Ownership.observe(runtime, ids, CallTimeout.remaining(deadline))}
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :runtime_unavailable}
  end

  defp states(nil, _, _), do: %{}

  defp states(topology, root, raw) do
    Map.new(topology.nodes, fn {name, node} ->
      {name, classify(raw[{root, node.key}], expect(topology, root, node))}
    end)
  end

  defp owner(_, _, %{owner: :root}), do: :root

  defp owner(topology, root, node),
    do: {{root, Map.fetch!(topology.nodes, node.owner).key}, {:topology, node.name}}

  defp expect(topology, root, node) do
    %{owner: owner(topology, root, node), callback: node.callback, lifecycle: lifecycle(node)}
  end

  defp lifecycle(node) do
    {config, nil} = Lifecycle.parse!(node.opts)
    config
  end

  # A live key matches only with the declared owner, callback and lifecycle.
  defp classify({:live, _, owner, info}, %{owner: owner} = expected) do
    cond do
      info.callback != expected.callback ->
        conflict({:callback, expected.callback}, {:callback, info.callback})

      info.lifecycle != expected.lifecycle ->
        conflict({:lifecycle, options(expected.lifecycle)}, {:lifecycle, options(info.lifecycle)})

      true ->
        :running
    end
  end

  defp classify({:live, _, other, _}, expected), do: conflict(expected.owner, other)
  defp classify(state, _), do: state

  defp conflict(expected, observed),
    do: {:owner_conflict, %{expected: expected, observed: observed}}

  defp options(%Lifecycle{} = config),
    do: [
      restart: config.restart,
      idle_timeout: config.idle_timeout,
      max_restarts: config.max_restarts,
      max_seconds: config.max_seconds
    ]

  defp uncertain_states(entry),
    do: Map.new(entry.effects, fn {name, e} -> {name, {:uncertain, {e.action, e.reason}}} end)

  defp settle_observed(entry, raw) do
    Enum.reduce(entry.effects, {entry, []}, fn {name, e}, {acc, steps} ->
      proven =
        case e.action do
          :start -> classify(raw[e.id], e.expect) == :running
          _stop_or_withdraw -> not Process.alive?(e.pid)
        end

      cond do
        not proven -> {acc, steps}
        # A withdrawn start is not a step of the plan: it only stops blocking.
        e.action == :withdraw -> {%{acc | effects: Map.delete(acc.effects, name)}, steps}
        true -> {confirmed(acc, name, e.action), [{e.action, name} | steps]}
      end
    end)
  end

  defp waves(ctx, entry, report, action, waves, topology, raw) do
    Enum.reduce_while(waves, {:ok, entry, report}, fn names, {:ok, entry, report} ->
      effects =
        Map.new(names, fn name ->
          node = Map.fetch!(topology.nodes, name)
          id = {ctx.root, node.key}
          pid = if action == :stop, do: elem(Map.fetch!(raw, id), 1)

          {name,
           %{
             action: action,
             id: id,
             pid: pid,
             owner: owner(topology, ctx.root, node),
             expect: expect(topology, ctx.root, node),
             reason: :unconfirmed
           }}
        end)

      staged = %{entry | effects: effects, target: ctx.topology, mode: ctx.mode}

      # Persist intent before dispatch so caller death cannot turn an issued
      # activation or stop into a fresh effect on the next reconcile.
      case Store.save(ctx.runtime, ctx.lease, staged, ctx.deadline) do
        :ok ->
          results =
            Task.async_stream(
              names,
              fn n ->
                perform(ctx, Map.fetch!(topology.nodes, n), effects[n])
              end,
              max_concurrency: ctx.topology.max_concurrency,
              ordered: true,
              timeout: CallTimeout.remaining(ctx.deadline),
              on_timeout: :kill_task
            )

          known_conflicts = report.conflicts

          {entry, report} =
            Enum.zip(names, results)
            |> Enum.reduce({staged, report}, fn {n, result}, {acc, rep} ->
              record(acc, rep, ctx.required, n, action, result)
            end)

          Store.checkpoint(ctx.runtime, ctx.lease, entry)

          if report.failures == %{} and report.uncertain == %{} and
               report.conflicts == known_conflicts,
             do: {:cont, {:ok, entry, report}},
             else: {:halt, partial(report)}

        {:error, reason} ->
          # A late staging reply cannot have dispatched any work in this caller.
          Store.checkpoint(ctx.runtime, ctx.lease, entry)
          {:halt, partial(report, reason)}
      end
    end)
  end

  defp perform(ctx, _, %{action: :stop, id: id, pid: pid, owner: owner}) do
    with {:ok, ^pid} <-
           Ownership.stop_observed(ctx.runtime, id, {:live, pid, owner}, ctx.deadline) do
      GenServer.stop(pid, :normal, CallTimeout.remaining(ctx.deadline))
    end
  catch
    :exit, _ -> {:uncertain, :stop_unconfirmed}
  end

  defp perform(ctx, node, %{action: :start, id: id, expect: expect}) do
    if CallTimeout.remaining(ctx.deadline) == 0 do
      {:error, :timeout}
    else
      case Actors.get_or_start(ctx.runtime, id, node.callback, node.input, node.opts) do
        {:ok, pid} -> attach(ctx, id, pid, node, expect)
        {:error, :activation_unconfirmed} -> {:uncertain, :activation_unconfirmed}
        {:error, _} = error -> error
      end
    end
  catch
    :exit, _ -> {:uncertain, :start_unconfirmed}
  end

  defp attach(ctx, id, pid, node, expect) do
    case observe_one(ctx, id) do
      {:live, ^pid, :root, info} when expect.owner != :root ->
        case classify({:live, pid, expect.owner, info}, expect) do
          :running -> adopt(ctx, id, pid, node, expect)
          conflict -> conflict
        end

      {:live, _, _, _} = observed ->
        if classify(observed, expect) == :running and elem(observed, 1) == pid,
          do: :ok,
          else: conflict_or_uncertain(classify(observed, expect))

      _ ->
        {:uncertain, :activation_unconfirmed}
    end
  end

  defp conflict_or_uncertain({:owner_conflict, _} = conflict), do: conflict
  defp conflict_or_uncertain(_), do: {:uncertain, :activation_unconfirmed}

  defp observe_one(ctx, id),
    do: Ownership.observe(ctx.runtime, [id], CallTimeout.remaining(ctx.deadline))[id]

  defp adopt(ctx, id, pid, node, expect) do
    {owner_id, tag} = expect.owner

    result =
      case Actors.whereis(ctx.runtime, owner_id) do
        nil ->
          {:error, :parent_gone}

        parent ->
          try do
            GenServer.call(
              parent,
              {:adopt_child, tag, id, pid, node.parent_policy, ctx.deadline},
              CallTimeout.remaining(ctx.deadline)
            )
          catch
            :exit, _ -> {:error, :adoption_unconfirmed}
          end
      end

    case result do
      :ok -> :ok
      {:error, reason} -> withdraw(ctx, id, pid, expect, reason)
    end
  end

  # A node this call started but could not adopt is stopped before the report,
  # so it never remains a root that blocks the same intent. Compensation runs
  # even when the deadline has passed; only its confirmation is bounded by it.
  defp withdraw(ctx, id, pid, expect, reason) do
    case Ownership.withdraw(ctx.runtime, id, pid, CallTimeout.deadline(ctx.runtime.timeout)) do
      {:ok, ^pid} -> stop_withdrawn(ctx, pid, reason)
      {:error, _} -> after_refused_withdraw(ctx, id, pid, expect, reason)
    end
  catch
    :exit, _ -> {:withdraw_unconfirmed, pid, reason}
  end

  defp stop_withdrawn(ctx, pid, reason) do
    task =
      Task.Supervisor.async_nolink(Actors.task_supervisor(ctx.runtime), fn ->
        GenServer.stop(pid, :normal, :infinity)
      end)

    case Task.yield(task, CallTimeout.remaining(ctx.deadline)) do
      nil ->
        Task.ignore(task)
        {:withdraw_unconfirmed, pid, reason}

      _ ->
        if Process.alive?(pid), do: {:withdraw_unconfirmed, pid, reason}, else: {:error, reason}
    end
  end

  # Not ours to stop: adopted after all, retired, or started by another caller.
  defp after_refused_withdraw(ctx, id, pid, expect, reason) do
    case observe_one(ctx, id) do
      {:live, ^pid, _, _} = observed ->
        if classify(observed, expect) == :running, do: :ok, else: {:error, reason}

      _ ->
        {:error, reason}
    end
  catch
    :exit, _ -> {:uncertain, :adoption_unconfirmed}
  end

  defp confirmed(entry, name, action) do
    stopped = if action == :stop, do: MapSet.put(entry.stopped, name), else: entry.stopped
    %{entry | effects: Map.delete(entry.effects, name), stopped: stopped}
  end

  defp record(entry, report, required, n, action, {:ok, :ok}) do
    report = %{report | steps: report.steps ++ [{action, n}]}

    report =
      if action == :start or n not in required,
        do: %{report | confirmed: [n | report.confirmed], pending: List.delete(report.pending, n)},
        else: report

    {confirmed(entry, n, action), report}
  end

  defp record(entry, report, _, n, _, {:ok, {:error, reason}}),
    do: {%{entry | effects: Map.delete(entry.effects, n)}, put_in(report.failures[n], reason)}

  defp record(entry, report, _, n, _, {:ok, {:owner_conflict, info}}),
    do: {%{entry | effects: Map.delete(entry.effects, n)}, put_in(report.conflicts[n], info)}

  # The failed node may still be alive: it blocks only until its PID exits.
  defp record(entry, report, _, n, _, {:ok, {:withdraw_unconfirmed, pid, reason}}) do
    effect = %{entry.effects[n] | action: :withdraw, pid: pid, reason: :stop_unconfirmed}
    report = put_in(report.failures[n], reason)

    {put_in(entry.effects[n], effect),
     put_in(report.uncertain[n], {:withdraw, :stop_unconfirmed})}
  end

  defp record(entry, report, _, n, action, result) do
    reason =
      case result do
        {:exit, reason} -> reason
        {:ok, {:uncertain, reason}} -> reason
      end

    {put_in(entry.effects[n].reason, reason), put_in(report.uncertain[n], {action, reason})}
  end

  defp finish(ctx, entry, report) do
    if report.pending == [] and report.conflicts == %{} and report.uncertain == %{} do
      applied = if ctx.mode == :reconcile, do: ctx.topology, else: entry.applied
      # A team reconciled to no nodes has nothing left to remember.
      applied = if applied && map_size(applied.nodes) == 0, do: nil, else: applied
      next = %Store{applied: applied}

      case Store.save(ctx.runtime, ctx.lease, next, ctx.deadline) do
        :ok -> {:ok, tidy(%{report | applied_revision: applied && applied.revision})}
        {:error, _} -> partial(%{report | applied_revision: :uncertain}, :revision_unconfirmed)
      end
    else
      partial(report)
    end
  end

  defp partial(report), do: {:error, tidy(report)}
  defp partial(report, reason), do: {:error, Map.put(tidy(report), :reason, reason)}

  defp tidy(report) do
    uncertain = Map.keys(report.uncertain)

    pending =
      (Enum.uniq(report.pending ++ Map.keys(report.conflicts)) -- uncertain) |> Enum.sort()

    %{
      report
      | confirmed: (Enum.uniq(report.confirmed) -- (uncertain ++ pending)) |> Enum.sort(),
        pending: pending
    }
  end
end
