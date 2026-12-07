defmodule G3.Stress32.StreamCase do
  alias G3.Stress32.{Cases, Fixture, Transport}
  alias ExAgent.{Message, Tool, UsageLimits}

  defmodule QueryScope do
    use ExAgent.Capability
    defstruct [:handle]

    def before_model_request(cap, req, ctx) do
      Agent.update(cap.handle, fn _ -> ctx.execution_scope end)
      {:ok, req}
    end
  end

  # A single-use loopback relay makes the close of the stock Finch connection
  # observable. The paid leg receives only the admitted Messages body. Its
  # credentials stay on the TLS leg and no header is written to the ledger.
  def run(ctx) do
    # Keep the relay's TLS connections independent of earlier cases and of
    # the stock client's own pool. Check all sockets before stopping this pool.
    {:ok, pool} =
      Finch.start_link(
        name: __MODULE__.Relay,
        pools: %{default: [protocols: [:http1], size: 1, count: 1]}
      )

    try do
      exercise(ctx)
    after
      Supervisor.stop(pool)
    end
  end

  defp exercise(ctx) do
    history = [
      Message.new_request([%Message.Part.User{content: "Remember the archive code HERON-621."}]),
      Message.new_response([%Message.Part.Text{content: "Understood."}])
    ]

    {:ok, effects} = Agent.start_link(fn -> 0 end)

    tool =
      Tool.new(
        name: "stamp",
        description: "Store a long text as one effect.",
        takes_ctx: false,
        max_retries: 0,
        parameters_json_schema: Cases.object(%{"text" => %{"type" => "string"}}, ["text"]),
        call: fn _ ->
          Agent.update(effects, &(&1 + 1))
          {:ok, "stored"}
        end
      )

    rows = for n <- 1..20, do: interrupt(ctx, history, tool, n)

    recovered =
      Cases.run(
        Cases.agent(ctx, "recovery", [], []),
        "What archive code did I ask you to remember? Reply only with the code.",
        message_history: history
      )

    seen = Agent.get(effects, & &1)
    Agent.stop(effects)

    {%{
       distinct_cuts: Enum.map(rows, & &1.cut) == Enum.map(1..20, &cut_bytes/1),
       zero_live_tasks: Enum.all?(rows, & &1.tasks_retired),
       connections_closed: Enum.all?(rows, & &1.socket_closed),
       unfinished_usage_unknown:
         Enum.all?(rows, & &1.unknown) and
           Enum.all?(
             Enum.filter(Transport.calls(ctx), & &1.stream),
             &(is_nil(&1.nano_usd) and is_nil(&1.output))
           ),
       incomplete_tools_never_executed: seen == 0 and Enum.all?(rows, & &1.incomplete),
       next_run_on_history:
         match?({:ok, %{output: output}} when is_binary(output), recovered) and
           String.trim(elem(recovered, 1).output) == "HERON-621" and
           Enum.take(elem(recovered, 1).messages, 2) == history
     }, %{attempts: rows, effects: seen, recovery: Cases.short(recovered)}}
  end

  defp interrupt(ctx, history, tool, n) do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        ip: {127, 0, 0, 1},
        packet: :http_bin,
        active: false,
        reuseaddr: true
      ])

    {:ok, port} = :inet.port(listener)
    key = Base.url_encode64(:crypto.strong_rand_bytes(24))
    tag = "cut#{n}"
    limit = cut_bytes(n)
    owner = self()
    peer = Task.async(fn -> serve(listener, ctx, tag, key, {owner, tag, limit}) end)
    {:ok, scope} = Agent.start_link(fn -> nil end)

    a =
      Cases.agent(ctx, tag, [key: key, base_url: "http://127.0.0.1:#{port}"],
        tools: [tool],
        max_steps: 1,
        capabilities: [%QueryScope{handle: scope}],
        usage_limits: %UsageLimits{request_limit: 1},
        model_settings: [max_tokens: 1024]
      )

    prompt =
      "Trial #{n}. Directly call stamp once with the text argument containing a detailed 400-word fictional garden description. Put the entire description inside that single tool argument. No preliminary text."

    before = MapSet.new(Process.list())
    connections_before = connections(port)

    {pid, ref} =
      spawn_monitor(fn ->
        :erlang.trace(self(), true, [:procs, :set_on_spawn, {:tracer, owner}])

        ExAgent.run_stream(a, prompt,
          tool_call_deltas: true,
          stream_text: true,
          message_history: history
        )
        |> Enum.each(fn
          {:tool_call_delta, _} ->
            unless Process.put(:seen_preview, true), do: send(owner, {:preview, tag})

          {:error, e} ->
            send(owner, {:terminal, tag, Cases.short({:error, e})})

          {:result, _} ->
            send(owner, {:terminal, tag, :succeeded})

          _ ->
            :ok
        end)
      end)

    {cut, observed, usage, error} =
      receive do
        {:wire_cut, ^tag, ^limit} ->
          extra =
            for p <- Process.list(),
                not MapSet.member?(before, p),
                :proc_lib.translate_initial_call(p) == {ReqLLM.StreamServer, :init, 1},
                do: p

          {:ok, r} = ExAgent.ExecutionScope.snapshot(Agent.get(scope, & &1))

          {limit, extra,
           {r.usage_status, r.usage && r.usage.input_tokens, r.usage && r.usage.output_tokens},
           nil}

        {:terminal, ^tag, outcome} ->
          {nil, [], nil, outcome}

        {:DOWN, ^ref, :process, ^pid, _} ->
          {nil, [], nil, :consumer_ended}
      after
        150_000 -> {nil, [], nil, :barrier_timeout}
      end

    # Tasks started by ReqLLM's shared supervisor are outside the consumer's
    # spawn tree. Observe them while the HTTP callback is held at the gate.
    http_tasks =
      Task.Supervisor.children(ReqLLM.TaskSupervisor) |> Enum.reject(&MapSet.member?(before, &1))

    run_tasks =
      Task.Supervisor.children(ExAgent.TaskSupervisor) |> Enum.reject(&MapSet.member?(before, &1))

    # A provider can close its socket after sending the entire reply while
    # the loopback client is still gated. Capture TLS identity at POST send.
    upstream =
      receive do
        {:paid_socket, ^tag, handles} -> handles
      after
        0 -> %{}
      end

    sockets = connections(port) |> Map.reject(fn {_, v} -> v == :tls end) |> Map.merge(upstream)
    sockets = Map.drop(sockets, Map.keys(connections_before))
    legs = Enum.frequencies(Map.values(sockets))
    Process.exit(pid, :kill)

    if Process.alive?(pid),
      do:
        (receive do
           {:DOWN, ^ref, :process, ^pid, _} -> :ok
         after
           2000 -> :timeout
         end)

    Process.demonitor(ref, [:flush])
    :gen_tcp.close(listener)

    socket_closed =
      case Task.yield(peer, 10_000) || Task.shutdown(peer, :brutal_kill) do
        {:ok, :client_closed} -> true
        _ -> false
      end

    pids = Enum.uniq([pid | observed ++ spawned([]) ++ http_tasks ++ run_tasks])

    tasks_retired =
      http_tasks != [] and wait_gone(fn -> Enum.any?(pids, &Process.alive?/1) end, 2000)

    sockets_closed =
      legs[:client] == 1 and (not ctx.live or legs[:tls] == 1) and
        wait_gone(
          fn ->
            not MapSet.disjoint?(
              MapSet.new(Map.keys(sockets)),
              MapSet.new(Map.keys(connections(port)))
            )
          end,
          2000
        )

    preview =
      receive do
        {:preview, ^tag} -> true
      after
        0 -> false
      end

    Agent.stop(scope)

    %{
      cut: cut,
      target: limit,
      incomplete: cut == limit,
      preview: preview,
      error: error,
      socket_closed: socket_closed and sockets_closed,
      peer_observed_close: socket_closed,
      connections_at_cut: legs,
      supervised_http_tasks: length(http_tasks),
      supervised_run_tasks: length(run_tasks),
      tasks_retired: tasks_retired,
      observed_processes: length(pids),
      usage: usage && Tuple.to_list(usage),
      unknown: usage == {:unknown, nil, nil}
    }
  end

  # Include early tool argument delivery on responses whose entire wire
  # transfer can end before 2 KiB. Every target requires a further real byte.
  defp cut_bytes(n), do: 900 + 10 * n

  defp spawned(pids) do
    receive do
      {:trace, _, :spawn, pid, _} -> spawned([pid | pids])
      {:trace, _, _, _} -> spawned(pids)
      {:trace, _, _, _, _} -> spawned(pids)
    after
      0 -> pids
    end
  end

  # Include both inet backends. Persist only the number of sockets on each leg.
  defp connections(port) do
    inet =
      for s <- :erlang.ports(),
          {:ok, {_, peer}} <- [:inet.peername(s)],
          peer in [port, 443],
          do: {s, peer}

    socket =
      for s <- :socket.which_sockets(),
          {:ok, %{port: peer}} <- [:socket.peername(s)],
          peer in [port, 443],
          do: {s, peer}

    Map.new(inet ++ socket, fn {s, peer} -> {s, if(peer == port, do: :client, else: :tls)} end)
  end

  defp wait_gone(alive?, left) do
    cond do
      not alive?.() ->
        true

      left <= 0 ->
        false

      true ->
        Process.sleep(20)
        wait_gone(alive?, left - 20)
    end
  end

  defp serve(listener, ctx, tag, key, gate) do
    with {:ok, s} <- :gen_tcp.accept(listener, 10_000) do
      try do
        {:ok, {:http_request, :POST, {:abs_path, "/v1/messages"}, _}} = :gen_tcp.recv(s, 0, 5000)
        headers = headers(s, %{})
        true = headers["x-api-key"] == key
        size = String.to_integer(headers["content-length"])
        true = size in 1..8192
        :ok = :inet.setopts(s, packet: :raw)
        {:ok, body} = :gen_tcp.recv(s, size, 5000)
        {sent, hash} = Transport.admit(ctx, tag, body)

        true =
          sent["stream"] == true and sent["max_tokens"] == 1024 and length(sent["tools"]) == 1

        :ok = :inet.setopts(s, active: :once)
        started = System.monotonic_time(:millisecond)
        sender = Task.async(fn -> send_response(ctx, s, headers, body, tag, hash, gate) end)

        reply =
          receive do
            {:tcp_closed, ^s} -> :client_closed
            {:tcp_error, ^s, _} -> :client_closed
            {ref, _} when ref == sender.ref -> :upstream_finished
          after
            150_000 -> :timeout
          end

        reply =
          if reply == :client_closed do
            # Returning {:halt, _} from Finch.stream_while/5 closes Mint's
            # checked-out connection. Killing its caller here skips that path.
            send(sender.pid, :release)

            case Task.yield(sender, 8000) || Task.shutdown(sender, :brutal_kill) do
              {:ok, _} -> :client_closed
              _ -> :relay_close_timeout
            end
          else
            Task.shutdown(sender, :brutal_kill)
            reply
          end

        Transport.settle(ctx, tag, hash, %{
          elapsed_ms: System.monotonic_time(:millisecond) - started,
          close: reply
        })

        reply
      after
        :gen_tcp.close(s)
      end
    end
  end

  defp headers(s, acc) do
    case :gen_tcp.recv(s, 0, 5000) do
      {:ok, :http_eoh} ->
        acc

      {:ok, {:http_header, _, name, _, value}} ->
        headers(s, Map.put(acc, name |> to_string() |> String.downcase(), value))
    end
  end

  defp send_response(%{live: false} = ctx, s, _, _, tag, hash, gate) do
    start_response(s, ctx, tag, hash, 200)

    Enum.reduce_while(Fixture.stream_events(), 0, fn event, offset ->
      forward(s, "event: #{event.type}\ndata: #{Jason.encode!(event)}\n\n", offset, gate)
    end)
  end

  defp send_response(ctx, s, headers, body, tag, hash, {owner, tag, _} = gate) do
    forwarded = [
      {"content-type", "application/json"},
      {"x-api-key", System.fetch_env!("ANTHROPIC_API_KEY")},
      {"connection", "close"}
      | Map.to_list(Map.take(headers, ~w(anthropic-version anthropic-beta)))
    ]

    req = Finch.build(:post, "https://api.anthropic.com/v1/messages", forwarded, body)

    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(id, [:finch, :send, :stop], &__MODULE__.sent/4, {self(), owner, tag})

    try do
      Finch.stream_while(
        req,
        __MODULE__.Relay,
        0,
        fn
          {:status, status}, acc ->
            start_response(s, ctx, tag, hash, status)
            {:cont, acc}

          {:data, data}, acc ->
            forward(s, data, acc, gate)

          _, acc ->
            {:cont, acc}
        end,
        receive_timeout: 120_000
      )
    after
      :telemetry.detach(id)
    end
  end

  def sent(_, _, %{request: %Finch.Request{host: "api.anthropic.com"}}, {sender, owner, tag})
      when sender == self() do
    send(owner, {:paid_socket, tag, connections(0) |> Map.filter(fn {_, leg} -> leg == :tls end)})
  end

  def sent(_, _, _, _), do: :ok

  # Hold the *next* byte in the relay. The consumer disconnects while a real
  # upstream body is still open, even when Finch coalesces several SSE events.
  # Keep the byte sequence opaque to the harness.
  defp forward(socket, data, offset, {owner, tag, limit}) do
    remaining = limit - offset

    if byte_size(data) > remaining do
      :ok = :gen_tcp.send(socket, binary_part(data, 0, remaining))
      send(owner, {:wire_cut, tag, limit})

      receive do
        :release -> {:halt, limit}
      after
        150_000 -> {:halt, limit}
      end
    else
      case :gen_tcp.send(socket, data) do
        :ok -> {:cont, offset + byte_size(data)}
        _ -> {:halt, offset}
      end
    end
  end

  defp start_response(s, ctx, tag, hash, status) do
    Transport.settle(ctx, tag, hash, %{status: status})

    :gen_tcp.send(
      s,
      "HTTP/1.1 #{status} Response\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
    )
  end
end
