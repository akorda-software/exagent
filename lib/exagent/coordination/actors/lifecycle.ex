defmodule ExAgent.Coordination.Actors.Lifecycle do
  @moduledoc false

  alias ExAgent.{CallTimeout, Options, Telemetry}

  defstruct restart: :temporary, idle_timeout: :infinity, max_restarts: 3, max_seconds: 5

  def parse!(opts) do
    label = "actor lifecycle"
    defaults = %__MODULE__{}
    opts = Options.validate!(opts, label, [:attach | Map.keys(Map.from_struct(defaults))])
    {client, fields} = Keyword.pop(opts, :attach)
    config = struct!(defaults, fields)

    Options.check!(!Keyword.has_key?(opts, :attach) or is_pid(client), label, :attach, "a PID")

    Options.check!(
      config.restart in [:temporary, :transient],
      label,
      :restart,
      ":temporary or :transient"
    )

    Options.check!(
      config.idle_timeout == :infinity or positive?(config.idle_timeout),
      label,
      :idle_timeout,
      ":infinity or positive milliseconds"
    )

    Options.check!(
      is_integer(config.max_restarts) and config.max_restarts >= 0,
      label,
      :max_restarts,
      "a non-negative integer"
    )

    Options.check!(positive?(config.max_seconds), label, :max_seconds, "positive seconds")

    {config, client}
  end

  # Idle saves through the runtime's store; without one the root never sleeps.
  def require_store!(%__MODULE__{idle_timeout: :infinity}, _runtime), do: :ok

  def require_store!(%__MODULE__{}, %{checkpoint_store: %{save: save}})
      when is_function(save, 2),
      do: :ok

  def require_store!(%__MODULE__{}, _runtime) do
    raise ArgumentError,
          "invalid actor lifecycle :idle_timeout: a finite timeout requires the runtime's :checkpoint_store"
  end

  def managed?(%__MODULE__{restart: :temporary, idle_timeout: :infinity}), do: false
  def managed?(%__MODULE__{}), do: true

  def shutdown_timeout(runtime), do: min(runtime.timeout, 5_000)

  def reason_class(reason) when is_atom(reason), do: :atom
  def reason_class(reason) when is_tuple(reason), do: :tuple
  def reason_class(_), do: :other

  # The guard outlives OTP's hard shutdown deadline. It can still kill the
  # callback and report the outcome if the supervisor kills the waiting actor.
  def cleanup(callback, reason, data, deadline, meta) do
    actor = self()

    {guard, ref} =
      spawn_monitor(fn ->
        owner = Process.monitor(actor)

        {worker, job} =
          spawn_monitor(fn ->
            outcome =
              cond do
                CallTimeout.remaining(deadline) == 0 -> :timeout
                not Process.alive?(actor) -> :interrupted
                true -> invoke_cleanup(callback, reason, data)
              end

            exit({:cleanup, outcome})
          end)

        outcome = await_cleanup(owner, worker, job, deadline)
        Telemetry.execute([:actor, :terminate], %{count: 1}, Map.put(meta, :outcome, outcome))
      end)

    receive do
      {:DOWN, ^ref, :process, ^guard, _} -> :ok
    end
  end

  defp invoke_cleanup(callback, reason, data) do
    callback.terminate(reason, data)
    :ok
  catch
    kind, _ -> kind
  end

  defp await_cleanup(owner, worker, job, deadline) do
    receive do
      {:DOWN, ^job, :process, ^worker, {:cleanup, result}} ->
        result

      {:DOWN, ^job, :process, ^worker, _} ->
        :exit

      {:DOWN, ^owner, :process, _, _} ->
        kill_cleanup(worker, job)
        if CallTimeout.remaining(deadline) == 0, do: :timeout, else: :interrupted
    after
      CallTimeout.remaining(deadline) ->
        kill_cleanup(worker, job)
        :timeout
    end
  end

  defp kill_cleanup(pid, ref) do
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    end
  end

  def start_timer(delay, message) do
    deadline = System.monotonic_time(:millisecond) + delay
    last = System.convert_time_unit(:erlang.system_info(:end_time), :native, :millisecond)

    # A deadline beyond the VM's monotonic clock range cannot fire in this VM.
    # Keep a cancellable identity without passing an unrepresentable time to OTP.
    if deadline > last,
      do: make_ref(),
      else: :erlang.start_timer(deadline, self(), message, abs: true)
  end

  defp positive?(n), do: is_integer(n) and n > 0
end
