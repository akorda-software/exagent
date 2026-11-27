defmodule ExAgent.Retention.Erasure do
  @moduledoc false

  alias ExAgent.{CallTimeout, Jobs, Memory, Options, Store}
  alias ExAgent.Retention.{Inventory, Subject}
  alias ExAgent.Runtime.Index

  @label "Retention.erase"
  @stores [result_store: :erase_run, memory: :erase_scope, jobs: :erase_job, eval: :erase_run]
  @options [
    kind: :agent,
    owners: [],
    timeout: CallTimeout.default(),
    tombstone_ttl: :infinity,
    result_store: [],
    memory: [],
    jobs: [],
    eval: [],
    provider_copies: []
  ]
  @moduledoc validated_option_keys: @options

  def erase(raw_store, id, opts) do
    opts = Options.validate!(opts, @label, @options)
    {store, kind, id} = Subject.validate!(raw_store, opts[:kind], id, @label)
    timeout = CallTimeout.validate!(opts[:timeout])
    owners = opts[:owners]
    ttl = opts[:tombstone_ttl]

    Options.check!(
      Subject.valid_ttl?(ttl),
      @label,
      :tombstone_ttl,
      ":infinity or 1..4294967295 ms"
    )

    Options.check!(
      proper_list?(owners) and Enum.all?(owners, &is_pid/1),
      @label,
      :owners,
      "a list of PIDs"
    )

    targets =
      for {name, callback} <- @stores, into: %{} do
        descriptors = opts[name]
        Options.check!(proper_list?(descriptors), @label, name, "a list of store and key pairs")
        {name, Enum.map(descriptors, &target!(&1, name, callback))}
      end

    given = provider_copies!(opts[:provider_copies])
    subject = {store, kind, id}

    {core, events, tombstone, seal, discovered, follow_ups} =
      erase_subject(subject, owners, timeout, ttl)

    jobs = Enum.map(targets.jobs, &erase_target(&1, core))
    eval = Enum.map(targets.eval, &erase_target(&1, core))
    content_gate = content_gate(core, jobs ++ eval)
    memory = Enum.map(targets.memory, &erase_target(&1, content_gate))
    results = Enum.map(targets.result_store, &erase_target(&1, content_gate))
    tombstone = arm(subject, core, jobs ++ eval ++ memory ++ results, tombstone, seal, ttl)

    {:ok,
     [
       snapshot: core,
       journal: core,
       admission_receipts: core,
       event_buffer: events,
       jobs: jobs,
       follow_ups: follow_ups,
       memory: memory,
       result_store: results,
       eval: eval,
       provider_copies: provider_receipts(discovered, given),
       tombstone: tombstone
     ]}
  end

  defp provider_copies!(copies) do
    Options.check!(proper_list?(copies), @label, :provider_copies, "a list of copy references")

    Enum.map(copies, fn copy ->
      case Inventory.normalize_copy(copy) do
        {:ok, copy} ->
          copy

        _ ->
          Options.invalid!(
            @label,
            :provider_copies,
            "expected %{kind: :file or :response, provider: name, id: id}"
          )
      end
    end)
  end

  defp provider_receipts({:ok, found}, given) do
    for copy <- Enum.sort(Enum.uniq(found ++ given)), do: {{:retained, :provider_copy}, copy}
  end

  defp provider_receipts(:unconfirmed, given),
    do: [{:retained, :provider_inventory_unconfirmed} | provider_receipts({:ok, []}, given)]

  defp arm({store, kind, id}, :deleted, outcomes, phase, seal, ttl)
       when is_binary(seal) and is_integer(ttl) do
    if Enum.all?(outcomes, &(&1 == :deleted)) do
      case Subject.access(store, kind, id, {:arm, seal, ttl}) do
        {:ok, :sealed} -> :sealed
        _ -> {:retained, :tombstone_expiry_unconfirmed}
      end
    else
      phase
    end
  end

  defp arm(_, _, _, phase, _, _), do: phase

  defp content_gate(:deleted, jobs) do
    Enum.find_value(jobs, :deleted, fn
      {:retained, _} = retained -> retained
      :unsupported -> {:retained, :job_erasure_unconfirmed}
      :deleted -> nil
    end)
  end

  defp content_gate(core, _), do: core

  defp erase_subject({store, kind, id}, owners, timeout, ttl) do
    case Subject.access(store, kind, id, :fence) do
      {:ok, %{phase: phase, fence: fence} = subject} when phase in [:closing, :sealed] ->
        members = Map.get(subject, :members, [id])
        follow_ups = Map.get(subject, :follow_ups, :unsupported)

        case drain_owners(store, kind, members, fence, owners, CallTimeout.deadline(timeout)) do
          :ok ->
            case Subject.access(store, kind, id, {:erase, fence, is_integer(ttl)}) do
              {:ok, %{outcome: outcome, phase: final, provider_copies: copies, seal: seal}}
              when final in [:closing, :sealed] and is_list(copies) ->
                {normalize(outcome), :deleted, final, seal, {:ok, copies}, follow_ups}

              _ ->
                {{:retained, :unconfirmed}, :deleted, phase, nil, :unconfirmed, follow_ups}
            end

          {:retained, _} = outcome ->
            {outcome, outcome, phase, nil, read_provider_copies(store, kind, id, fence),
             follow_ups}
        end

      {:error, :unsupported_store_capability} ->
        {:unsupported, {:retained, :fence_unconfirmed}, :unsupported, nil, :unconfirmed,
         :unsupported}

      {:error, :subject_kind_mismatch} ->
        outcome = {:retained, :subject_kind_mismatch}
        {outcome, outcome, outcome, nil, :unconfirmed, outcome}

      _ ->
        outcome = {:retained, :fence_unconfirmed}
        {outcome, outcome, outcome, nil, :unconfirmed, outcome}
    end
  end

  defp read_provider_copies(store, kind, id, fence) do
    with {:ok, entries} when is_list(entries) <- Subject.access(store, kind, id, :inventory),
         true <- Subject.current_fence?(store, kind, id, fence) do
      {:ok, for({:provider_copy, copy} <- entries, do: copy)}
    else
      _ -> :unconfirmed
    end
  end

  defp drain_owners(store, kind, members, fence, explicit, deadline) do
    local =
      for id <- members,
          pid <- Index.retention_owners(kind, Store.namespace(store), id),
          into: %{},
          do: {pid, id}

    Enum.reduce(Enum.uniq(explicit ++ Map.keys(local)), :ok, fn pid, result ->
      ids = if Map.has_key?(local, pid), do: [Map.fetch!(local, pid)], else: members

      reply =
        Enum.reduce_while(ids, :different_owner, fn id, _ ->
          case drain_owner(pid, store, kind, id, fence, deadline) do
            :different_owner -> {:cont, :different_owner}
            response -> {:halt, response}
          end
        end)

      case reply do
        :ok -> result
        :different_owner -> if(pid in explicit, do: {:retained, :drain_unconfirmed}, else: result)
        _ -> {:retained, :drain_unconfirmed}
      end
    end)
  rescue
    ArgumentError -> {:retained, :drain_unconfirmed}
  end

  defp drain_owner(pid, store, kind, id, fence, deadline) do
    ref = Process.monitor(pid)

    try do
      case GenServer.call(
             pid,
             {:retention_drain, kind, store, id, fence},
             CallTimeout.remaining(deadline)
           ) do
        :ok ->
          receive do
            {:DOWN, ^ref, :process, ^pid, {:shutdown, :drained}} -> :ok
            {:DOWN, ^ref, :process, ^pid, _} -> :unconfirmed
          after
            CallTimeout.remaining(deadline) -> :unconfirmed
          end

        reply ->
          reply
      end
    catch
      :exit, {:noproc, _} -> :ok
      :exit, {{:restore_failed, :subject_erased}, _} -> :ok
      :exit, _ -> :unconfirmed
    after
      Process.demonitor(ref, [:flush])
    end
  end

  defp target!({:ets, key}, :memory, callback),
    do: target!({{Memory.ETS, Memory.ETS}, key}, :memory, callback)

  defp target!({{:volatile, server}, key}, :jobs, callback),
    do: target!({{Jobs, server}, key}, :jobs, callback)

  defp target!({{ExAgent.Eval.Online.Durable = module, config}, key}, :eval, callback) do
    :ok = module.validate_erasure!(config, key)
    {module, config, callback, key}
  end

  defp target!({{module, config}, key}, name, callback)
       when is_atom(module) and module not in [nil, true, false] and is_binary(key) do
    Options.check!(key != "" and String.valid?(key), @label, name, "a nonempty UTF-8 key")
    {module, config, callback, key}
  end

  defp target!(_, name, _),
    do: Options.invalid!(@label, name, "expected a {store, key} pair")

  defp erase_target({module, config, callback, key}, core) do
    cond do
      not (Code.ensure_loaded?(module) and function_exported?(module, callback, 2)) ->
        :unsupported

      core == :deleted ->
        operation = fn -> {:ok, apply(module, callback, [config, key])} end

        case Store.protect(operation, :load) do
          {:ok, reply} -> normalize(reply)
          _ -> {:retained, :unconfirmed}
        end

      core == :unsupported ->
        {:retained, :fence_unconfirmed}

      true ->
        core
    end
  end

  defp normalize(outcome) when outcome in [:ok, :deleted], do: :deleted
  defp normalize(:unsupported), do: :unsupported
  defp normalize({:error, :unsupported_store_capability}), do: :unsupported

  defp normalize({:retained, reason} = outcome) when is_atom(reason) and not is_nil(reason),
    do: outcome

  defp normalize(_), do: {:retained, :unconfirmed}

  defp proper_list?(value), do: is_list(value) and not List.improper?(value)
end
