defmodule ExAgent.Sandbox.Local do
  @moduledoc false
  use GenServer

  alias ExAgent.{Options, Sandbox, ServerCall}

  @options [name: nil, max_running: 4, max_retained: 64, retention_ms: 600_000]

  def options, do: @options

  def start_link(run, opts) do
    for {key, range} <- [max_running: 1..64, max_retained: 1..256, retention_ms: 100..86_400_000] do
      Options.check!(
        is_integer(opts[key]) and opts[key] in range,
        "Sandbox adapter",
        key,
        "#{range.first}..#{range.last}"
      )
    end

    name = if opts[:name], do: [name: opts[:name]], else: []
    GenServer.start_link(__MODULE__, {run, Map.new(opts)}, name)
  end

  def create(server, operation, policy) do
    server
    |> ServerCall.call({:create, operation, policy}, 5_000, :result_unconfirmed)
    |> unknown_reply()
  end

  def execute(server, operation, code) do
    server
    |> ServerCall.call({:execute, operation, code}, :infinity, :result_unconfirmed)
    |> unknown_reply()
  end

  def read(server, operation), do: ServerCall.read(server, {:read, operation}, 5_000)
  def capture(server, operation), do: ServerCall.read(server, {:capture, operation}, 5_000)

  def destroy(server, operation) do
    server
    |> ServerCall.call({:destroy, operation}, 5_000, :result_unconfirmed)
    |> unknown_reply()
  end

  defp unknown_reply({:error, :result_unconfirmed}), do: {:unknown, :result_unconfirmed}
  defp unknown_reply(reply), do: reply

  @impl true
  def init({run, opts}) do
    {:ok, supervisor} = Task.Supervisor.start_link()
    schedule_prune(opts)
    {:ok, %{run: run, supervisor: supervisor, opts: opts, entries: %{}, tasks: %{}}}
  end

  @impl true
  def format_status(status) do
    # Calls and replies can contain code and output. Keep them out of OTP logs.
    ExAgent.Runtime.format_status(status, %{operations: map_size(status.state.entries)})
  end

  @impl true
  def handle_call({:create, operation, policy}, {owner, _}, state) do
    state = prune(state)

    cond do
      Map.has_key?(state.entries, operation) ->
        {:reply, {:error, :operation_exists}, state}

      running(state.entries) >= state.opts.max_running ->
        {:reply, {:error, :busy}, state}

      true ->
        reservation = {:reserved, owner, policy, now() + min(state.opts.retention_ms, 30_000)}
        {:reply, :ok, put_in(state.entries[operation], reservation)}
    end
  end

  def handle_call({:execute, operation, code}, {owner, _} = from, state) do
    state = prune(state)

    case state.entries[operation] do
      {:reserved, ^owner, policy, _} ->
        run = state.run

        # The adapter owns cleanup even when the tool caller or Job exits.
        task =
          Task.Supervisor.async_nolink(state.supervisor, fn ->
            run_operation(run, operation, code, policy)
          end)

        state =
          state
          |> put_in([:entries, operation], :running)
          |> put_in([:tasks, task.ref], {operation, from})

        {:noreply, state}

      nil ->
        {:reply, {:error, :not_found}, state}

      _ ->
        {:reply, {:unknown, :result_unconfirmed}, state}
    end
  end

  def handle_call({verb, operation}, _from, state) when verb in [:read, :capture, :destroy] do
    state = prune(state)

    case {verb, state.entries[operation]} do
      {_, nil} ->
        {:reply, {:error, :not_found}, state}

      {:destroy, {:finished, {:unknown, _} = unknown, _}} ->
        {:reply, unknown, state}

      {:destroy, {:finished, _, _}} ->
        {:reply, :ok, update_in(state.entries, &Map.delete(&1, operation))}

      {_, {:finished, outcome, _}} ->
        {:reply, project(verb, outcome), state}

      _ ->
        {:reply, {:error, :busy}, state}
    end
  end

  @impl true
  def handle_info({ref, outcome}, state) when is_map_key(state.tasks, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish(state, ref, outcome)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, state) when is_map_key(state.tasks, ref),
    do: {:noreply, finish(state, ref, {:unknown, :result_unconfirmed})}

  def handle_info(:prune, state) do
    schedule_prune(state.opts)
    {:noreply, prune(state)}
  end

  defp finish(state, ref, outcome) do
    {{operation, from}, tasks} = Map.pop!(state.tasks, ref)
    entry = {:finished, outcome, now() + state.opts.retention_ms}

    entries = Map.put(state.entries, operation, entry)
    retained = for {key, {:finished, _, expires}} <- entries, do: {expires, key}
    evicted = retained |> Enum.sort(:desc) |> Enum.drop(state.opts.max_retained)
    entries = Map.drop(entries, Enum.map(evicted, &elem(&1, 1)))

    GenServer.reply(from, project(:execute, outcome))
    %{state | entries: entries, tasks: tasks}
  end

  defp project(:execute, {:ok, receipt, _, _}), do: {:ok, receipt}
  defp project(:read, {:ok, receipt, text, _}), do: {:ok, receipt, :binary.copy(text)}
  defp project(:capture, {:ok, _, _, nil}), do: {:error, :capture_unavailable}
  defp project(:capture, {:ok, _, _, capture}), do: {:ok, capture}
  defp project(_, outcome), do: outcome

  defp run_operation(run, operation, code, policy) do
    run.(operation, code, policy) |> normalize(operation, policy.limits)
  catch
    _, _ -> {:unknown, :result_unconfirmed}
  end

  defp normalize(
         {:ok, %{status: status, exit_code: exit_code, text: text, truncated: truncated} = data},
         operation,
         limits
       )
       when is_binary(text) and is_boolean(truncated) do
    retained = min(byte_size(text), limits.output_bytes)

    receipt = %{
      "operation_id" => operation.id,
      "status" => status,
      "exit_code" => exit_code,
      "truncated" => truncated or retained < byte_size(text)
    }

    if Sandbox.valid_receipt?(receipt, operation.id) do
      text = text |> binary_part(0, retained) |> String.replace_invalid("?") |> :binary.copy()
      capture = retain_capture(data[:capture], limits.capture_bytes)
      {:ok, receipt, text, capture}
    else
      {:unknown, :result_unconfirmed}
    end
  end

  defp normalize({:error, reason}, _, _) when reason in [:unavailable, :invalid_mount],
    do: {:error, reason}

  defp normalize(_, _, _), do: {:unknown, :result_unconfirmed}

  defp retain_capture({mime, bytes}, limit)
       when mime in ~w(image/png image/jpeg image/webp) and is_binary(bytes) and
              byte_size(bytes) <= limit,
       do: {mime, :binary.copy(bytes)}

  defp retain_capture(_, _), do: nil

  defp schedule_prune(opts), do: Process.send_after(self(), :prune, min(opts.retention_ms, 1_000))

  defp prune(state) do
    now = now()

    entries =
      Map.reject(state.entries, fn
        {_, {:reserved, _, _, expires}} -> expires <= now
        {_, {:finished, _, expires}} -> expires <= now
        _ -> false
      end)

    %{state | entries: entries}
  end

  defp running(entries),
    do: Enum.count(entries, fn {_, e} -> not match?({:finished, _, _}, e) end)

  defp now, do: System.monotonic_time(:millisecond)
end
