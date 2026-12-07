defmodule G3.CoordLoad.Actor do
  @behaviour ExAgent.Coordination.Actor
  @impl true
  def init(key), do: %{key: key, deliveries: [], parts: [], recovered: 0, events: []}
  @impl true
  def handle_signal(:signal, %{data: build}, state), do: handle_signal(:work, build, state)

  def handle_signal(:work, build, state) do
    {tag, fun} = build.(state.key)
    {state, [{:job, tag, "coordload32", fun, [id: tag]}]}
  end

  def handle_signal(type, %{tag: tag, job: job}, state)
      when type in [:job_failed, :job_finished] do
    row = %{
      tag: tag,
      status: job.status,
      value: job.result,
      error: job.error,
      usage_status: job.usage_status,
      input: job.usage && job.usage.input_tokens,
      output: job.usage && job.usage.output_tokens
    }

    send(G3.CoordLoad, {:delivery, state.key, tag, row})

    outgoing =
      case state.key do
        {:team, n} when n != :lead -> [{:send, {:team, :lead}, {:part, {tag, row.value}}}]
        _ -> []
      end

    {%{state | deliveries: [row | state.deliveries]}, outgoing}
  end

  def handle_signal(:recovered, %{from: :checkpoint}, s),
    do: {%{s | recovered: s.recovered + 1}, []}

  def handle_signal(:part, part, s), do: {%{s | parts: [part | s.parts]}, []}

  def handle_signal(:arm, _, s),
    do: {s, [{:spawn_process, :feed, fn h -> {G3.CoordLoad.Feed, h} end}]}

  def handle_signal(:sample, {seq, work}, s),
    do: handle_signal(:work, work, %{s | events: [seq | s.events]})

  def handle_signal(:marker, id, s), do: {%{s | events: [id | s.events]}, []}
  def handle_signal(:batch, batch, s), do: {s, batch}

  def handle_signal(:directive_failed, %{reason: reason}, s) do
    send(G3.CoordLoad, {:directive_failed, s.key, reason})
    {s, []}
  end

  def handle_signal(_, _, s), do: {s, []}
end

defmodule G3.CoordLoad.Feed do
  use GenServer
  def start_link(handle), do: GenServer.start_link(__MODULE__, handle)

  def init(handle) do
    send(G3.CoordLoad, {:feed, self(), handle})
    {:ok, handle}
  end

  def handle_call({:event, item}, _, handle),
    do: {:reply, ExAgent.Coordination.Actors.relay(handle, {:sample, item}), handle}
end

defmodule G3.CoordLoad.Probe do
  alias G3.CoordLoad.{Actor, Transport}
  alias ExAgent.Coordination.Actors

  def start(rt, key), do: Actors.start(rt, key, Actor, key)

  def data(rt, key) do
    {:ok, %{data: data}} = Actors.snapshot(rt, key)
    data
  end

  def work(ctx, tag, answer, opts \\ []) do
    fn _key ->
      {tag,
       fn ->
         if opts[:gate_job], do: Transport.gate(ctx, tag, :job_ready)
         if opts[:observe_job], do: send(ctx.owner, {:job_task, tag, self()})
         a = Transport.agent(ctx, tag, answer, opts)

         case ExAgent.run(a, opts[:prompt] || "Reply with only #{answer}.", stream_text: false) do
           {:ok, r} ->
             if opts[:effect], do: Transport.bump(ctx.table, {:effect, tag})
             {:ok, String.trim(r.output), r.usage}

           {:error,
            %ExAgent.RunError{
              reason: {:model_request_failed, %ExAgent.RequestError{status: status}}
            }} = error ->
             :ets.insert(ctx.table, {{:error, tag}, status})
             error

           error ->
             error
         end
       end}
    end
  end

  def delivery(key, tag) do
    receive do
      {:delivery, ^key, ^tag, row} -> row
      {:directive_failed, ^key, _} -> raise "directive refused for #{tag}"
    after
      60_000 -> raise "delivery timeout #{tag}"
    end
  end

  def boundary(tag, phase) do
    receive do
      {:gate, ^tag, ^phase, pid} -> pid
      {:delivery, _, ^tag, _} -> raise "unexpected delivery before #{phase} for #{tag}"
    after
      60_000 -> raise "missing boundary #{phase} for #{tag}"
    end
  end

  def until(fun, timeout \\ 4000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    wait(fun, deadline)
  end

  defp wait(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(10)
        wait(fun, deadline)
    end
  end

  def kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, :killed} -> :ok
    after
      5000 -> raise "kill unconfirmed"
    end
  end
end
