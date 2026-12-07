defmodule ExAgent.Coordination.Actors.LiveProcess do
  @moduledoc false
  use Supervisor

  alias ExAgent.Coordination.Actors

  def supervisor(nil, runtime) do
    spec = Supervisor.child_spec({__MODULE__, self()}, restart: :temporary)
    DynamicSupervisor.start_child(Actors.process_supervisors(runtime), spec)
  end

  def supervisor(pid, _runtime), do: {:ok, pid}

  def start_link(owner), do: Supervisor.start_link(__MODULE__, owner)

  @impl true
  def init(owner) do
    # Owner death triggers OTP auto-shutdown, even on :kill. The runtime
    # also awaits this whole subtree if an actor exceeds its shutdown budget.
    watch = fn ->
      ref = Process.monitor(owner)

      receive do
        {:DOWN, ^ref, :process, ^owner, _} -> :ok
      end
    end

    child = Supervisor.child_spec({Task, watch}, restart: :temporary, significant: true)
    Supervisor.init([child], strategy: :one_for_one, auto_shutdown: :any_significant)
  end

  def start(supervisor, generation, input, handle, timeout) do
    with {:ok, spec} <- child_spec(input, handle, timeout) do
      {callback, _, _} = spec.start
      owner = self()
      ticket = make_ref()
      start = {__MODULE__, :start_observed, [spec.start, owner, ticket, timeout]}

      task =
        Task.async(fn ->
          result =
            try do
              Supervisor.start_child(
                supervisor,
                Map.merge(spec, %{id: generation, start: start, significant: false})
              )
            catch
              :exit, reason -> {:error, reason}
            end

          unless match?({:ok, _, _}, result), do: send(owner, {ticket, :failed})
          result
        end)

      receive do
        {^ticket, pid} when is_pid(pid) ->
          ref = Process.monitor(pid)
          send(supervisor, {ticket, Process.alive?(pid)})

          case Task.await(task, :infinity) do
            {:ok, ^pid, {:exited, reason}} ->
              # Substitute the supervisor's actual link reason if the actor
              # installed its monitor after the child had already exited.
              receive do
                {:DOWN, ^ref, :process, ^pid, _} ->
                  send(owner, {:DOWN, ref, :process, pid, reason})
              end

            {:ok, ^pid, :observed} ->
              :ok
          end

          {:ok, pid, ref}

        {^ticket, :failed} ->
          reason =
            case Task.await(task, :infinity) do
              {:error, {reason, child}} when is_tuple(child) and elem(child, 0) == :child ->
                reason

              {:error, reason} ->
                reason

              _ignored ->
                :ignore
            end

          {:error, Actors.start_failure(callback, reason)}
      end
    end
  end

  # Runs in the OTP supervisor. It owns the link from the moment start_link
  # runs, including a Task that exits before its start result reaches the actor.
  def start_observed({m, f, a}, owner, ticket, timeout) do
    case apply(m, f, a) do
      {:ok, pid} when is_pid(pid) -> observe(pid, owner, ticket, timeout)
      {:ok, pid, _info} when is_pid(pid) -> observe(pid, owner, ticket, timeout)
      other -> other
    end
  catch
    :error, reason -> {:error, {reason, __STACKTRACE__}}
    :throw, value -> {:error, {{:nocatch, value}, __STACKTRACE__}}
    :exit, reason -> {:error, reason}
  end

  defp observe(pid, owner, ticket, timeout) do
    monitor = Process.monitor(owner)
    send(owner, {ticket, pid})

    observation =
      receive do
        {^ticket, true} -> :observed
        {^ticket, false} -> early_exit(pid, timeout)
        {:DOWN, ^monitor, :process, ^owner, _} -> :observed
      end

    Process.demonitor(monitor, [:flush])
    {:ok, pid, observation}
  end

  defp early_exit(pid, timeout) do
    receive do
      {:EXIT, ^pid, reason} = exit ->
        send(self(), exit)
        {:exited, reason}
    after
      # A nonconforming start function returned an unlinked, dead PID.
      timeout -> {:exited, :noproc}
    end
  end

  defp child_spec(input, handle, timeout) do
    child = if is_function(input, 1), do: input.(handle), else: input
    # Supervisor.child_spec/2 trusts a supplied map. Validate that input
    # directly before replacing its MFA and enforcing the retirement policy.
    spec = if is_map(child), do: child, else: Supervisor.child_spec(child, [])
    %{id: _, start: {m, f, a}} = spec
    type = Map.get(spec, :type, :worker)
    shutdown = Map.get(spec, :shutdown, if(type == :supervisor, do: :infinity, else: 5000))

    if is_atom(m) and is_atom(f) and is_list(a) and type in [:worker, :supervisor] and
         (shutdown in [:brutal_kill, :infinity] or (is_integer(shutdown) and shutdown >= 0)) do
      shutdown = if shutdown == :brutal_kill, do: shutdown, else: min(shutdown, timeout)
      {:ok, Map.merge(spec, %{restart: :temporary, shutdown: shutdown})}
    else
      {:error, :invalid_child_spec}
    end
  catch
    _, _ -> {:error, :invalid_child_spec}
  end
end
