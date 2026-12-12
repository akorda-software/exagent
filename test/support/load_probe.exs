# EXAGENT_OFFLINE=1 MIX_ENV=test ERL_FLAGS="+S 4:4" mix run test/support/load_probe.exs
# Pass scenario names after the filename to run a subset. Prints one JSON object per sample.
defmodule ExAgent.LoadProbe.LongModel do
  @behaviour ExAgent.Model
  alias ExAgent.Message.Part
  defstruct [:steps, step: 1, cursor: nil]
  def model_name(_), do: "offline-load"
  def system(_), do: "test"
  def profile(_), do: %ExAgent.ModelProfile{supports_tools: true}

  def request(model, messages, settings, params) do
    item =
      if model.step == model.steps do
        "done"
      else
        {:tool_calls,
         [%Part.ToolCall{tool_name: "echo", tool_call_id: "t#{model.step}", args: %{}}]}
      end

    {:ok, response, _} =
      ExAgent.Models.Test.request(
        %ExAgent.Models.Test{script: [item]},
        messages,
        settings,
        params
      )

    # Model-private state changes each request. It never enters message history.
    {:ok, response,
     %{model | step: model.step + 1, cursor: :binary.copy(<<rem(model.step, 256)>>, 65_536)}}
  end
end

defmodule ExAgent.LoadProbe.Sample do
  use ExAgent.Capability
  defstruct [:steps]

  def before_model_request(%{steps: steps}, request, ctx) do
    if ctx.run_step in steps do
      ExAgent.LoadProbe.row("long_sample", %{
        step: ctx.run_step,
        history_bytes: :erlang.external_size(ctx.messages),
        run: ExAgent.LoadProbe.process(self()),
        ledger: ExAgent.LoadProbe.process(ctx.execution_scope.pid)
      })
    end

    {:ok, request}
  end
end

defmodule ExAgent.LoadProbe do
  alias ExAgent.{
    Continuation,
    Message,
    Model,
    ModelRequestParameters,
    Models.Test,
    Server,
    Store,
    Tool
  }

  alias ExAgent.MCP.Server, as: MCP
  alias ExAgent.LoadProbe.{LongModel, Sample}

  def main(names) do
    true = System.get_env("EXAGENT_OFFLINE") == "1"

    row("host", %{
      otp: System.otp_release(),
      elixir: System.version(),
      schedulers: System.schedulers_online()
    })

    for {name, run} <- [
          {"runs", &runs/0},
          {"progress", &progress/0},
          {"long", &long/0},
          {"servers", &servers/0},
          {"streams", &streams/0},
          {"store", &store/0},
          {"mcp", &mcp/0}
        ],
        names == [] or name in names do
      Task.async(run) |> Task.await(:infinity)
    end
  end

  def row(name, data), do: IO.puts(Jason.encode!(Map.put(data, :sample, name)))

  def process(pid) do
    :erlang.garbage_collect(pid)
    info = Process.info(pid, [:memory, :stack_size, :binary, :message_queue_len, :reductions])
    # Count each backing allocation once within this process. Shared binaries
    # may appear in several processes, so these bytes cannot be added to VM RAM.
    bytes = info[:binary] |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    info |> Map.new() |> Map.delete(:binary) |> Map.put(:referenced_binary_bytes, bytes)
  end

  defp vm, do: :erlang.memory() |> Map.new() |> Map.take([:total, :processes, :binary, :ets])

  defp cost(name, count, fun) do
    initial = vm()
    {r0, _} = :erlang.statistics(:reductions)
    start = System.monotonic_time()
    value = fun.()
    ns = System.convert_time_unit(System.monotonic_time() - start, :native, :nanosecond)
    {r1, _} = :erlang.statistics(:reductions)

    row(name, %{
      count: count,
      us_per_unit: ns / count / 1000,
      reductions_per_unit: (r1 - r0) / count,
      vm_before: initial,
      vm_after: vm()
    })

    value
  end

  defp tool,
    do: Tool.new(name: "echo", takes_ctx: false, call: fn _ -> String.duplicate("t", 4096) end)

  defp call,
    do: {:tool_calls, [%Message.Part.ToolCall{tool_name: "echo", tool_call_id: "c", args: %{}}]}

  defp timed_runs(name, count, fun) do
    for _ <- 1..10, do: fun.()
    cost(name, count, fn -> Enum.each(1..count, fn _ -> fun.() end) end)
  end

  def telemetry(_event, _measurements, _metadata, counter), do: :atomics.add(counter, 1, 1)

  defp runs do
    plain = %Test{label: "done"}
    model = %Test{script: [call(), "done"]}
    run = ExAgent.new(model: plain)
    agent = ExAgent.new(model: model, tools: [tool()])
    messages = [Message.new_request([%Message.Part.User{content: "go"}])]
    params = %ModelRequestParameters{}
    settings = %ExAgent.ModelSettings{}

    timed_runs("direct_model", 10_000, fn ->
      {:ok, _, _} = Model.request(plain, messages, settings, params)
    end)

    timed_runs("direct_model_pair", 10_000, fn ->
      {:ok, _, next} = Model.request(model, messages, settings, params)
      {:ok, _, _} = Model.request(next, messages, settings, params)
    end)

    timed_runs("simple_run", 300, fn -> {:ok, %{output: "done"}} = ExAgent.run(run, "go") end)

    timed_runs("tool_run", 200, fn ->
      {:ok, %{output: "done", tool_calls: 1}} = ExAgent.run(agent, "go")
    end)

    counter = :atomics.new(2, [])

    events =
      for prefix <- [[:exagent, :run], [:exagent, :model, :request]],
          suffix <- [:start, :stop],
          do: prefix ++ [suffix]

    :ok = :telemetry.attach_many(__MODULE__, events, &__MODULE__.telemetry/4, counter)

    try do
      timed_runs("simple_run_observed", 300, fn ->
        {:ok, %{output: "done"}} =
          ExAgent.run_internal(run, "go", on_event: fn _ -> :atomics.add(counter, 2, 1) end)
      end)

      row("callbacks_including_warmup", %{
        telemetry: :atomics.get(counter, 1),
        run_events: :atomics.get(counter, 2)
      })
    after
      :telemetry.detach(__MODULE__)
    end
  end

  defp progress do
    history =
      for i <- 1..512,
          do:
            Message.new_request([
              %Message.Part.User{content: "#{i}" <> String.duplicate("p", 1024)}
            ])

    calls =
      for i <- 1..8,
          do: %Message.Part.ToolCall{tool_name: "echo", tool_call_id: "c#{i}", args: %{}}

    agent = ExAgent.new(model: %Test{script: [{:tool_calls, calls}, "done"]}, tools: [tool()])

    timed_runs("unobserved_batch_with_history", 50, fn ->
      {:ok, %{tool_calls: 8}} = ExAgent.run(agent, "go", message_history: history)
    end)

    # The stream guardian receives one full progress map per ACK. Measure the
    # same maps via its internal sink, without tracing/copying them again.
    counter = :atomics.new(2, [])

    sink = fn snapshot ->
      :atomics.add(counter, 1, 1)
      :atomics.put(counter, 2, max(:atomics.get(counter, 2), :erlang.external_size(snapshot)))
    end

    {:ok, %{tool_calls: 8}} =
      ExAgent.run_internal(agent, "go", message_history: history, on_progress: sink)

    row("observed_batch_progress", %{
      snapshots: :atomics.get(counter, 1),
      largest_etf_bytes: :atomics.get(counter, 2)
    })
  end

  defp long do
    warmup = ExAgent.new(model: %LongModel{steps: 3}, tools: [tool()])
    {:ok, %{tool_calls: 2}} = ExAgent.run(warmup, "warmup")
    Enum.each([50, 200, 800], &long/1)
  end

  defp long(steps) do
    history =
      for i <- 1..128,
          do:
            Message.new_request([
              %Message.Part.User{content: "#{i}" <> String.duplicate("x", 8192)}
            ])

    agent =
      ExAgent.new(
        model: %LongModel{steps: steps},
        max_steps: steps,
        tools: [tool()],
        capabilities: [%Sample{steps: [1, steps]}]
      )

    tools = steps - 1

    cost("long_run_#{steps}", steps, fn ->
      {:ok, %{output: "done", request_count: ^steps, tool_calls: ^tools}} =
        ExAgent.run(agent, "go", message_history: history)

      :ok
    end)
  end

  defp parallel(inputs, fun, concurrency) do
    inputs
    |> Task.async_stream(fun, max_concurrency: concurrency, timeout: :infinity)
    |> Enum.map(fn {:ok, value} -> value end)
  end

  defp wait_for(tag, count) do
    for _ <- 1..count do
      receive do
        {^tag, pid} -> pid
      after
        30_000 -> raise "load barrier timed out: #{tag}"
      end
    end
  end

  defp servers do
    parent = self()

    blocked = fn _, _ ->
      send(parent, {:model, self()})

      receive do
        :go -> "done"
      end
    end

    agent = ExAgent.new(model: %Test{script: [blocked]})

    for n <- [100, 1000] do
      cost("server_lifecycle", n, fn ->
        servers =
          for _ <- 1..n do
            {:ok, pid} = Server.start_link(agent: agent)
            pid
          end

        chats =
          Enum.map(servers, fn pid ->
            Task.async(fn ->
              {:ok, %{output: "done"}} = Server.chat(pid, "go", timeout: 60_000)
              :ok
            end)
          end)

        workers = wait_for(:model, n)

        row("conversations_in_flight", %{
          count: n,
          vm: vm(),
          server: process(hd(servers)),
          worker: process(hd(workers))
        })

        Enum.each(workers, &send(&1, :go))
        Task.await_many(chats, 60_000)
        Enum.each(servers, &GenServer.stop/1)
      end)
    end
  end

  defp streams do
    parent = self()
    agent = ExAgent.new(model: %Test{label: String.duplicate("word ", 32)})
    n = 100

    cost("slow_stream", n, fn ->
      consumers =
        for _ <- 1..n do
          Task.async(fn ->
            stream = ExAgent.run_stream(agent, "go")

            {:result, %{status: :succeeded}} =
              Enum.reduce(stream, nil, fn element, last ->
                case element do
                  {:text_delta, _} ->
                    unless match?({:text_delta, _}, last) do
                      send(parent, {:stalled, self()})

                      receive do
                        :go -> :ok
                      end
                    end

                    Process.sleep(1)

                  _ ->
                    :ok
                end

                element
              end)

            :ok
          end)
        end

      stalled = wait_for(:stalled, n)
      Process.sleep(50)
      queues = Enum.map(stalled, fn pid -> elem(Process.info(pid, :message_queue_len), 1) end)
      row("stalled_consumers", %{count: n, max_mailbox: Enum.max(queues), vm: vm()})
      Enum.each(stalled, &send(&1, :go))
      Task.await_many(consumers, 60_000)
    end)
  end

  defp store do
    table = __MODULE__.Table
    {:ok, owner} = Store.ETS.start_link(name: table)
    store = Store.scoped({Store.ETS, table}, "load")
    snapshots = 1_000
    executions = 32

    cost("ets_save_load", snapshots, fn ->
      parallel(
        1..snapshots,
        fn i ->
          id = "snap#{i}"
          snapshot = Server.Snapshot.new(agent_id: id)
          :ok = Store.ETS.save_agent_snapshot(table, snapshot)
          {:ok, _} = Store.ETS.load_agent_snapshot(table, id)
          :ok
        end,
        32
      )
    end)

    agent = ExAgent.new(model: %Test{script: [call(), "done"]}, tools: [tool()])

    cost("frame3_pause_decide_resume", executions, fn ->
      parallel(
        1..executions,
        fn i ->
          id = "run#{i}"

          config = %{
            store: store,
            id: id,
            durability: :ephemeral,
            expires_at: nil,
            deadline_at: nil,
            lease_ms: 60_000,
            active_time_limit_ms: 60_000,
            definition: %{"id" => "load", "version" => "1"},
            policy: %{"id" => "review", "version" => "1"},
            model_ref: %{"id" => "test", "version" => "1"},
            model_codec: %{
              dump: fn m -> {:ok, %{"index" => m.index}} end,
              load: fn m, %{"index" => idx} -> {:ok, %{m | index: idx}} end
            }
          }

          opts = [continuation: config, permissions: ExAgent.Permissions.new!(default: :ask)]
          {:ok, %{status: :paused}} = ExAgent.run(agent, "go", opts)
          {:ok, %{record: record}} = Continuation.get(store, id, diagnostics: true)
          3 = get_in(record, ["execution", "progress", "runtime", "frame_version"])
          {:ok, [approval]} = Continuation.pending(store, id)

          {:ok, %{continuation: ref}} =
            Continuation.decide(store, approval, :approve,
              actor: :host,
              authorize: fn :host, :approve, _ -> {:ok, "operator"} end
            )

          {:ok, %{output: "done"}} = ExAgent.resume(agent, ref, opts)
          :ok
        end,
        8
      )
    end)

    # The named table also contains format and retention control rows.
    # Count the actual snapshots and executions, with run headers separate.
    {^snapshots, ^executions, json_bytes, header_bytes} =
      :ets.foldl(
        fn
          {{:agent, _}, payload, :snapshot}, {s, e, bytes, headers} ->
            {s + 1, e, bytes + byte_size(payload), headers}

          {{:agent, _}, payload, header}, {s, e, bytes, headers} ->
            {s, e + 1, bytes + byte_size(payload), headers + byte_size(header)}

          _control, acc ->
            acc
        end,
        {0, 0, 0, 0},
        table
      )

    row("ets_retained", %{
      records: snapshots + executions,
      table_entries: :ets.info(table, :size),
      table_bytes: :ets.info(table, :memory) * :erlang.system_info(:wordsize),
      json_bytes: json_bytes,
      header_bytes: header_bytes,
      owner: process(owner)
    })

    GenServer.stop(owner)
  end

  defp mcp do
    n = 1000
    {:ok, pid} = MCP.start_link(tools: [], max_sessions: n)

    init = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => "2025-11-25",
        "capabilities" => %{},
        "clientInfo" => %{"name" => "bench", "version" => "1"}
      }
    }

    ready = %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}

    cost("mcp_lifecycle", n, fn ->
      sids =
        parallel(
          1..n,
          fn _ ->
            {:ok, sid, %{"result" => _}} = MCP.handle(pid, nil, init, "bench")
            {:ok, ^sid, nil} = MCP.handle(pid, sid, ready, "bench")
            sid
          end,
          32
        )

      {:error, :capacity} = MCP.handle(pid, nil, init, "bench")
      row("mcp_full", %{count: n, owner: process(pid), vm: vm()})
      parallel(sids, fn sid -> :ok = MCP.close(pid, sid, "bench") end, 32)
      row("mcp_closed", %{owner: process(pid), vm: vm()})
    end)

    GenServer.stop(pid)
  end
end

ExAgent.LoadProbe.main(System.argv())
