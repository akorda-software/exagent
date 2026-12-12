Code.require_file("ledger.exs", __DIR__)

defmodule Soak.Cluster do
  @moduledoc false
  alias Soak.{Host, Ledger}

  def begin!(pg, data, evidence) do
    {_, 0} = System.cmd("epmd", ["-daemon"])
    :ok = Application.put_env(:kernel, :inet_dist_use_interface, {127, 0, 0, 1}, persistent: true)
    {:ok, _} = Node.start(:"soak_#{System.pid()}@localhost", :shortnames)
    cookie = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    true = Node.set_cookie(String.to_atom(cookie))

    cluster = %{
      peers: :ets.new(__MODULE__, [:public, :set]),
      cookie: cookie,
      config: Config.Reader.read!("config/config.exs", env: :test, target: :host),
      pg: pg,
      data: data,
      evidence: evidence
    }

    cluster
  end

  def boot!(cluster, slot) do
    options = %{
      name: :peer.random_name(~c"exagent_soak_#{slot}"),
      host: ~c"localhost",
      connection: :standard_io,
      wait_boot: 30_000,
      args: [
        ~c"+S",
        ~c"4:4",
        ~c"-setcookie",
        String.to_charlist(cluster.cookie),
        ~c"-kernel",
        ~c"inet_dist_use_interface",
        ~c"{127,0,0,1}"
      ]
    }

    {:ok, control, peer} = :peer.start(options)
    true = Node.connect(peer)
    :ok = :peer.call(control, :code, :add_paths, [:code.get_path()])
    :ok = :peer.call(control, Host, :boot, [cluster.config, node()], 30_000)
    :ok = :global.sync()
    true = :ets.insert(cluster.peers, {slot, peer, control})
    :ok
  end

  def peers(cluster), do: Enum.sort(:ets.tab2list(cluster.peers))
  def stop(cluster), do: Enum.each(peers(cluster), fn {_, _, control} -> :peer.stop(control) end)

  def on(cluster, slot, operation, args) do
    case peers(cluster) do
      [] ->
        {:error, :no_live_nodes}

      peers ->
        {_, peer, _} = List.keyfind(peers, slot, 0, hd(peers))
        rpc(peer, operation, args)
    end
  end

  def rpc(peer, operation, args) do
    :erpc.call(peer, Host, :dispatch, [operation, args], 9_000)
  catch
    :error, {:erpc, reason} when reason in [:noconnection, :timeout] ->
      {:error, reason}
  end

  # A chat receipt or reserved job delivery can outlive an owner that
  # never created a run. Their admission tests interrupt that window.
  # Here each admitted turn needs a C7 record before the next crash.
  def admission_window(fun), do: :global.trans({__MODULE__, self()}, fun, [node()])

  def interrupt!(cluster, %{fault: :owner} = plan, id, caller) do
    owner = on(cluster, plan.slot, :owner, [id])
    true = is_pid(owner) and node(owner) == node(caller)
    monitor = Process.monitor(owner)
    true = Process.exit(owner, :kill)

    receive do
      {:DOWN, ^monitor, :process, ^owner, :killed} -> :ok
    after
      5_000 -> raise "Owner did not die"
    end

    fault(plan, %{node: node(owner)})
  end

  def interrupt!(cluster, %{fault: :node} = plan, _id, caller) do
    slot = admission_window(fn -> halt!(cluster, plan, caller) end)
    boot!(cluster, slot)
  end

  def interrupt!(cluster, %{fault: :postgres} = plan, _id, caller) do
    admission_window(fn -> pg!(cluster, ["-m", "immediate", "stop"]) end)

    try do
      fault(plan, %{outage_ms: 5_000})
      send(caller, {:release_after_write, plan.reference})
      Process.sleep(5_000)
    after
      pg!(cluster, ["-l", Path.join(cluster.evidence, "postgres.log"), "start"])
    end
  end

  defp halt!(cluster, plan, caller) do
    {slot, peer, control} = Enum.find(peers(cluster), &(elem(&1, 1) == node(caller)))
    true = :ets.delete(cluster.peers, slot)
    monitor = Process.monitor(control)
    :ok = :peer.cast(control, :erlang, :halt, [137])

    receive do
      {:DOWN, ^monitor, :process, ^control, _} -> :ok
    after
      10_000 -> raise "Peer did not halt"
    end

    fault(plan, %{node: peer, slot: slot})
    slot
  end

  defp fault(plan, fields) do
    Ledger.event(:fault, Map.merge(fields, Map.take(plan, [:reference, :fault, :gate])))
  end

  defp pg!(cluster, args) do
    case System.cmd(cluster.pg, ["-D", cluster.data, "-w", "-t", "20"] ++ args,
           stderr_to_stdout: true
         ) do
      {_output, 0} -> :ok
      {output, status} -> raise "PostgreSQL fault command exited #{status}: #{output}"
    end
  end
end

defmodule Soak.Workload do
  @moduledoc false
  alias ExAgent.Server
  alias Soak.{Cluster, Ledger}

  @retention_ms 60_000

  def run(cluster, plan) do
    Ledger.plan(plan)
    %{reference: reference, kind: kind, slot: slot, decision: decision} = plan
    id = await("open", fn -> accept(Cluster.on(cluster, slot, :open, [kind]), &is_binary/1) end)
    Ledger.event(:bound, %{reference: reference, id: id})
    admit(cluster, plan, id)

    if plan.gate == :model, do: interrupt(cluster, plan, id)

    if decision do
      pending = await_state(cluster, plan, id, :pending)
      Process.sleep(plan.delay_ms)

      await("review", fn ->
        case Cluster.on(cluster, slot, :review, [kind, id, decision]) do
          {:ok, _} ->
            {:done, :confirmed}

          _ ->
            # A busy or disconnected reviewer can lose her RPC reply.
            accept(observe(cluster, plan, id), fn result ->
              match?(
                {:ok, %{status: status}} when status in [:approved, :executing, :completed],
                result
              )
            end)
        end
      end)

      Ledger.event(:reviewed, Map.merge(pending, %{reference: reference, decision: decision}))
    end

    if plan.fault && plan.gate != :model, do: interrupt(cluster, plan, id)

    terminal(cluster, plan, id)
  rescue
    error -> Ledger.event(:issue, %{reference: plan.reference, error: Exception.message(error)})
  end

  defp admit(cluster, plan, id) do
    Cluster.admission_window(fn ->
      matches =
        case {plan.kind, submit(cluster, plan, id)} do
          {:job, {:ok, ^id}} ->
            &match?({:ok, %{job_status: {:ok, %{id: ^id}}}}, &1)

          {kind, {:ok, %{status: :admitted, run_id: run_id}}} when kind != :job ->
            &match?({:ok, %{run_id: ^run_id}}, &1)
        end

      {:ok, run} =
        await("initial record", fn ->
          result = Cluster.on(cluster, plan.slot, :observe, [plan.kind, id])
          accept(result, matches)
        end)

      Ledger.event(:started, %{
        reference: plan.reference,
        id: id,
        run_id: run.run_id,
        record_id: run.record_id
      })
    end)
  end

  defp submit(cluster, plan, id) do
    key = Server.new_admission_key(180_000)

    await("admission", fn ->
      args = [plan.kind, id, plan.reference, key]
      accept(Cluster.on(cluster, plan.slot, :submit, args), &match?({:ok, _}, &1))
    end)
  end

  defp interrupt(cluster, plan, id) do
    {_key, caller} =
      await("parked effect", fn -> accept(Ledger.parked(plan.reference), &is_tuple/1) end)

    Cluster.interrupt!(cluster, plan, id, caller)
  end

  defp terminal(cluster, plan, id) do
    observation =
      await("terminal or uncertain C7 state", fn ->
        case observe(cluster, plan, id) do
          {:open_job_model, receipt} ->
            {:done, {:open_job_model, receipt}}

          {:ok, %{status: :uncertain} = run} ->
            effect = Enum.find(run.effects, &(&1.state == :uncertain and &1.effect == :write))
            if effect, do: {:done, {run, effect}}, else: {:retry, run.status}

          {:ok, %{status: status} = run}
          when status in [:completed, :failed, :cancelled, :expired] ->
            {:done, {run, nil}}

          result ->
            {:retry, status(result)}
        end
      end)

    record_terminal(cluster, plan, id, observation)
  end

  defp record_terminal(_cluster, plan, _id, {:open_job_model, receipt}) do
    Ledger.event(:terminal, %{reference: plan.reference, status: :uncertain, open_model: receipt})
  end

  defp record_terminal(cluster, plan, id, {run, uncertain}) do
    if uncertain do
      Ledger.event(:uncertain, %{
        reference: plan.reference,
        key: uncertain.idempotency_key,
        effect_id: uncertain.effect_id,
        record_id: run.record_id,
        revision: run.revision,
        run_status: run.status,
        tool: uncertain.tool_name
      })

      case Ledger.lookup(uncertain.idempotency_key) do
        {:confirmed, _} when plan.kind != :job ->
          await("reconciliation", fn ->
            case Cluster.on(cluster, plan.slot, :reconcile, [plan.kind, id, run, uncertain]) do
              :ok -> {:done, :reconciled}
              other -> {:retry, other}
            end
          end)

          terminal(cluster, plan, id)

        _ ->
          Ledger.event(:terminal, %{reference: plan.reference, status: :uncertain})
      end
    else
      confirm_terminal!(plan, run)
      Ledger.event(:terminal, %{reference: plan.reference, status: run.status})
      Process.sleep(@retention_ms)

      await("retention", fn ->
        accept(Cluster.on(cluster, plan.slot, :erase, [plan.kind, id]), &(&1 == :ok))
      end)

      Ledger.event(:erased, %{reference: plan.reference})
    end
  end

  defp confirm_terminal!(plan, %{status: :completed, job_status: job_status}) do
    if plan.kind == :job and
         not match?({:ok, %{status: status}} when status in [:succeeded, :denied], job_status),
       do: raise("Unexpected durable job status: #{inspect(job_status, limit: 5)}")
  end

  defp confirm_terminal!(_plan, run), do: raise("Unexpected terminal status #{run.status}")

  defp await_state(cluster, plan, id, expected) do
    await("C7 #{expected}", fn ->
      case observe(cluster, plan, id) do
        {:ok, %{status: ^expected} = run} ->
          {:done, Map.take(run, [:record_id, :run_id, :revision])}

        result ->
          {:retry, status(result)}
      end
    end)
  end

  defp observe(cluster, plan, id) do
    result = Cluster.on(cluster, plan.slot, :observe, [plan.kind, id])

    with {:ok, %{status: :uncertain} = run} <- result,
         %{kind: :model} = effect <-
           Enum.find(run.effects, &(&1.state == :uncertain and &1.kind == :model)) do
      # An unrelated VM or SQL fault can interrupt a model either side of
      # the approval. Only a response actually seen by the controller counts.
      case Ledger.evidence({effect.run_id, effect.call_id}) do
        {:ok, evidence, digest} ->
          await("model reconciliation", fn ->
            args = [plan.kind, id, run, effect, evidence]
            accept(Cluster.on(cluster, plan.slot, :reconcile_model, args), &(&1 == :ok))
          end)

          Ledger.event(:model_reconciled, %{
            reference: plan.reference,
            record_id: run.record_id,
            revision: run.revision,
            effect_id: effect.effect_id,
            run_id: effect.run_id,
            call_id: effect.call_id,
            digest: digest
          })

          {:retry, :model_reconciled}

        :unknown when plan.kind == :job and plan.decision == :approve and is_nil(plan.fault) ->
          open_job_model(id, run, effect)

        missing ->
          {:error, {:unconfirmed_model_response, effect.call_id, missing}}
      end
    else
      _ -> result
    end
  end

  # Another turn can halt the peer between a confirmed write and the
  # final model answer. Keep the job open. The journal must also prove
  # the same peer died after the write and that no answer ever arrived.
  defp open_job_model(id, run, effect) do
    run_id = run.run_id

    with {:ok, %{id: ^id, status: :recovery_required}} <- run.job_status,
         true <- length(run.effects) == 3 and effect.run_id == run_id,
         [%{run_id: ^run_id, call_id: first, status: :succeeded}] <-
           Enum.filter(run.effects, &(&1.kind == :model and &1.state == :confirmed)),
         [%{run_id: ^run_id, idempotency_key: key, state: :confirmed, status: :succeeded}] <-
           Enum.filter(run.effects, &(&1.effect == :write)) do
      {:open_job_model,
       %{
         id: id,
         record_id: run.record_id,
         revision: run.revision,
         job_status: :recovery_required,
         run_id: run_id,
         first_call_id: first,
         call_id: effect.call_id,
         effect_id: effect.effect_id,
         key: key
       }}
    else
      _ -> {:error, {:unconfirmed_model_response, effect.call_id, :unknown}}
    end
  end

  defp status({:ok, %{status: status}}), do: status
  defp status(other), do: other

  defp accept(value, predicate),
    do: if(predicate.(value), do: {:done, value}, else: {:retry, value})

  defp await(label, fun), do: await(label, fun, System.monotonic_time(:millisecond) + 80_000)

  defp await(label, fun, deadline) do
    case fun.() do
      {:done, value} ->
        value

      {:retry, value} ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: raise("#{label}: #{inspect(value, limit: 8)}")

        Process.sleep(400)
        await(label, fun, deadline)
    end
  end
end

defmodule Soak.Runner do
  @moduledoc false
  alias Soak.{Cluster, Ledger, Workload}

  @minute 60_000
  @traffic_interval 4_000
  @fault_interval 85_000
  @faults [
    {:owner, :before},
    {:node, :after},
    {:postgres, :after},
    {:owner, :after},
    {:node, :before}
  ]
  @traffic [:chat, :review, :child, :job]

  def run(seed, seconds, evidence, pg, data) do
    :rand.seed(:exsss, {seed, seed + 41, seed + 8})
    faults = Enum.shuffle(@faults)
    traffic = Enum.shuffle(@traffic)
    {:ok, _} = Application.ensure_all_started(:jason)
    {:ok, _} = Ledger.start_link(Path.join(evidence, "effects.ndjson"))
    {:ok, tasks} = Task.Supervisor.start_link()
    cluster = Cluster.begin!(pg, data, evidence)

    try do
      for slot <- 0..2, do: Cluster.boot!(cluster, slot)
      start = now()
      last_minute = div(seconds, 60)
      # Exercise loss of the first background model ACK on every run. Do
      # not consume any random draws or delay the regular traffic schedule.
      model = %{
        reference: "#{seed}/model",
        slot: 0,
        kind: :job,
        delay_ms: 2_000,
        fault: if(rem(seed, 2) == 0, do: :postgres, else: :node),
        gate: :model,
        decision: :approve
      }

      dispatch(tasks, cluster, model)
      tick(cluster, tasks, seed, start, seconds * 1_000, traffic, faults, {0, 0, 0})
      drain(tasks, now() + 180_000)
      Ledger.event(:drained, %{last_minute: last_minute})
    after
      Cluster.stop(cluster)
    end
  end

  defp tick(cluster, tasks, seed, start, duration, traffic, faults, {index, fault_index, minute}) do
    elapsed = now() - start
    next_traffic = index * @traffic_interval
    next_fault = 12_000 + fault_index * @fault_interval
    next_sample = minute * @minute

    cond do
      elapsed >= next_sample and next_sample <= duration ->
        {:ok, _} = Task.Supervisor.start_child(tasks, fn -> sample(cluster, minute, start) end)

        tick(
          cluster,
          tasks,
          seed,
          start,
          duration,
          traffic,
          faults,
          {index, fault_index, minute + 1}
        )

      elapsed >= duration ->
        :ok

      elapsed >= next_fault ->
        {fault, gate} = Enum.at(faults, rem(fault_index, length(faults)))
        slot = rem(fault_index + seed, 3)
        plan = plan(seed, "fault-#{fault_index}", :review, slot, :approve, fault, gate)
        dispatch(tasks, cluster, plan)

        tick(
          cluster,
          tasks,
          seed,
          start,
          duration,
          traffic,
          faults,
          {index, fault_index + 1, minute}
        )

      elapsed >= next_traffic ->
        if index == 10 do
          # Interrupt the generated chat too, away from the periodic
          # faults and without changing the seeded traffic sequence.
          dispatch(tasks, cluster, %{
            reference: "#{seed}/review-model",
            slot: 1,
            kind: :review,
            delay_ms: 2_000,
            fault: if(rem(seed, 2) == 0, do: :node, else: :postgres),
            gate: :model,
            decision: :approve
          })
        end

        kind = Enum.at(traffic, rem(index, length(traffic)))
        decision = if kind != :chat, do: if(:rand.uniform(5) == 1, do: :deny, else: :approve)
        plan = plan(seed, "turn-#{index}", kind, rem(index, 3), decision, nil, nil)
        dispatch(tasks, cluster, plan)

        tick(
          cluster,
          tasks,
          seed,
          start,
          duration,
          traffic,
          faults,
          {index + 1, fault_index, minute}
        )

      true ->
        Process.sleep(
          max(1, Enum.min([duration, next_traffic, next_fault, next_sample]) - elapsed)
        )

        tick(cluster, tasks, seed, start, duration, traffic, faults, {index, fault_index, minute})
    end
  end

  defp plan(seed, serial, kind, slot, decision, fault, gate) do
    %{
      reference: "#{seed}/#{serial}",
      kind: kind,
      slot: slot,
      decision: decision,
      delay_ms: :rand.uniform(4_000) + 1_999,
      fault: fault,
      gate: gate
    }
  end

  defp dispatch(tasks, cluster, plan) do
    {:ok, _} = Task.Supervisor.start_child(tasks, fn -> Workload.run(cluster, plan) end)
  end

  defp sample(cluster, minute, start) do
    elapsed = now() - start

    nodes =
      for {{slot, peer, _control}, sample} <-
            parallel(Cluster.peers(cluster), fn {_, peer, _} -> Cluster.rpc(peer, :memory, []) end) do
        %{slot: slot, node: peer, sample: sample_or_error(sample)}
      end

    sql = cluster |> Cluster.on(0, :sql, []) |> sample_or_error()
    sample = %{minute: minute, elapsed_ms: elapsed, nodes: nodes, sql: sql}

    File.write!(Path.join(cluster.evidence, "samples.ndjson"), [Jason.encode!(sample), "\n"], [
      :append
    ])

    IO.puts(
      "minute #{minute}: #{length(nodes)} nodes, SQL #{if sql[:error], do: "unavailable", else: "sampled"}"
    )
  end

  defp parallel(items, fun) do
    items
    |> Task.async_stream(fn item -> {item, fun.(item)} end, timeout: 12_000)
    |> Enum.map(fn {:ok, result} -> result end)
  end

  defp sample_or_error({:error, reason}), do: %{error: inspect(reason)}
  defp sample_or_error(sample), do: sample

  defp drain(tasks, deadline) do
    case Task.Supervisor.children(tasks) do
      [] ->
        :ok

      remaining ->
        if now() >= deadline, do: raise("#{length(remaining)} unfinished tasks at drain deadline")
        Process.sleep(250)
        drain(tasks, deadline)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end

[seed, seconds, evidence, pg, data] = System.argv()
Soak.Runner.run(String.to_integer(seed), String.to_integer(seconds), evidence, pg, data)
