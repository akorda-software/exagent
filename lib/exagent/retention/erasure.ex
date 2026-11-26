defmodule ExAgent.Retention.Erasure do
  @moduledoc false

  alias ExAgent.{CallTimeout, Jobs, Memory, Options, RuntimeIdentity, Store}
  alias ExAgent.Retention.Subject
  alias ExAgent.Runtime.Index
  alias ExAgent.Store.Scope

  @label "Retention.erase"
  @stores [result_store: :erase_run, memory: :erase_scope, jobs: :erase_job]

  def erase(raw_store, id, opts) do
    opts =
      Options.validate!(opts, @label,
        owners: [],
        timeout: CallTimeout.default(),
        result_store: [],
        memory: [],
        jobs: []
      )

    store = Store.normalize(raw_store)
    Options.check!(match?(%Scope{}, store), @label, :store, "a scoped ExAgent.Store")

    Options.check!(
      RuntimeIdentity.validate(store.namespace, id) == :ok,
      @label,
      :id,
      "a subject ID"
    )

    timeout = CallTimeout.validate!(opts[:timeout])
    owners = opts[:owners]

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

    {core, events, tombstone} = erase_subject(store, id, owners, timeout)

    jobs = Enum.map(targets.jobs, &erase_target(&1, core))
    content_gate = content_gate(core, jobs)

    {:ok,
     %{
       snapshot: core,
       journal: core,
       admission_receipts: core,
       event_buffer: events,
       tombstone: tombstone,
       jobs: jobs,
       memory: Enum.map(targets.memory, &erase_target(&1, content_gate)),
       result_store: Enum.map(targets.result_store, &erase_target(&1, content_gate))
     }}
  end

  defp content_gate(:deleted, jobs) do
    Enum.find_value(jobs, :deleted, fn
      {:retained, _} = retained -> retained
      :unsupported -> {:retained, :job_erasure_unconfirmed}
      :deleted -> nil
    end)
  end

  defp content_gate(core, _), do: core

  defp erase_subject(store, id, owners, timeout) do
    case Subject.access(store, id, :fence) do
      {:ok, phase} when phase in [:closing, :sealed] ->
        case drain_owners(store, id, owners, CallTimeout.deadline(timeout)) do
          :ok ->
            case Subject.access(store, id, :erase) do
              {:ok, %{outcome: outcome, phase: final}} when final in [:closing, :sealed] ->
                {normalize(outcome), :deleted, final}

              _ ->
                {{:retained, :unconfirmed}, :deleted, phase}
            end

          {:retained, _} = outcome ->
            {outcome, outcome, phase}
        end

      {:error, :unsupported_store_capability} ->
        {:unsupported, {:retained, :fence_unconfirmed}, :unsupported}

      _ ->
        outcome = {:retained, :fence_unconfirmed}
        {outcome, outcome, outcome}
    end
  end

  defp drain_owners(store, id, explicit, deadline) do
    owners = Enum.uniq(explicit ++ Index.server_owners(store.namespace, id))

    Enum.reduce(owners, :ok, fn pid, result ->
      case drain_owner(pid, store, id, deadline) do
        :ok -> result
        :different_owner -> if(pid in explicit, do: {:retained, :drain_unconfirmed}, else: result)
        _ -> {:retained, :drain_unconfirmed}
      end
    end)
  rescue
    ArgumentError -> {:retained, :drain_unconfirmed}
  end

  defp drain_owner(pid, store, id, deadline) do
    ref = Process.monitor(pid)

    try do
      case GenServer.call(pid, {:retention_drain, store, id}, CallTimeout.remaining(deadline)) do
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
