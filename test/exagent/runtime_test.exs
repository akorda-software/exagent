defmodule ExAgent.RuntimeTest do
  use ExUnit.Case, async: true
  import ExAgent.TestSupport.Read, only: [read_ok!: 1]
  alias ExAgent.{AgentSupervisor, ExecutionScope, Jobs, Runtime, Server, Session}
  alias ExAgent.Models.Test
  @secret "private-runtime-canary"

  defmodule ObservedStore do
    def load_agent_snapshot(owner, _id) do
      send(owner, :store_read)
      {:error, :not_found}
    end

    def save_agent_snapshot(owner, _snapshot) do
      send(owner, :store_write)
      :ok
    end
  end

  test "bounded namespace and kind queries include both supervision paths" do
    ns = "runtime-list"
    opts = [namespace: ns, agent: ExAgent.new(model: %Test{})]
    own = start_supervised!({Server, opts})
    {:ok, dynamic} = AgentSupervisor.start_agent(opts)
    on_exit(fn -> AgentSupervisor.stop_agent(dynamic) end)
    session = start_supervised!({Session, namespace: ns})
    jobs = start_supervised!({Jobs, namespace: ns})
    assert {:ok, rows} = Runtime.list(namespace: ns)

    assert Enum.sort(Enum.map(rows, &{&1.pid, &1.kind})) ==
             Enum.sort([{own, :server}, {dynamic, :server}, {session, :session}, {jobs, :jobs}])

    assert Enum.all?(rows, &(&1.version == 1 and &1.node == node() and is_integer(&1.started_at)))
    assert {:ok, [%{pid: ^jobs}]} = Runtime.list(kind: :jobs, namespace: ns, limit: 1)
    assert :ok = AgentSupervisor.stop_agent(dynamic)
    assert {:error, :unavailable} = Runtime.info(dynamic)

    assert Enum.any?(1..100, fn _ ->
             {:ok, list} = Runtime.list(namespace: ns)
             Process.sleep(1)
             Enum.all?(list, &(&1.pid != dynamic))
           end)
  end

  test "active run, qualified usage, bounded pages and private history" do
    owner = self()

    model = %Test{
      script: [
        fn _, _ ->
          send(owner, {:waiting, self()})

          receive do
            :release -> @secret
          end
        end
      ]
    }

    server =
      start_supervised!(
        {Server,
         agent: ExAgent.new(model: model),
         store: {ObservedStore, owner},
         metadata: %{value: @secret}}
      )

    assert_received :store_read

    task = Task.async(fn -> Server.chat(server, @secret) end)
    assert_receive {:waiting, worker}, 1_000
    assert {:ok, %{current: %{run_id: id, kind: :chat}, status: :running}} = Runtime.info(server)
    assert is_binary(id)
    refute_received :store_read
    refute_received :store_write
    send(worker, :release)
    assert {:ok, _} = Task.await(task)
    assert {:ok, info} = Runtime.info(server, events: 256)
    assert info.usage == read_ok!(Server.usage(server))
    assert %{count: 2, last_role: :response} = info.history
    assert is_integer(info.idle_ms) and info.idle_ms >= 0
    assert info.attachments == 0
    :ok = Server.attach(server, self())
    assert {:ok, %{attachments: 1}} = Runtime.info(server, content: false)
    :ok = Server.detach(server, self())
    assert {:ok, %{attachments: 0}} = Runtime.info(server, content: false)
    assert Enum.all?(info.events.items, &(&1.metadata == %{}))
    private?(info)
    check_status(Server, server)
    assert {:ok, %{events: %{items: [first], cursor: cursor}}} = Runtime.info(server, events: 1)
    assert {:ok, %{events: %{items: [second]}}} = Runtime.info(server, events: 1, after: cursor)
    assert second.seq == first.seq + 1
    assert {:error, {:cursor_expired, _}} = Runtime.info(server, after: "previous:1")
    assert {:error, :continuation_not_configured} = Runtime.pending(server)
  end

  test "session shared state and job results stay out of diagnostics" do
    session =
      start_supervised!({Session, shared_state: %{value: @secret}, metadata: %{private: @secret}})

    jobs = start_supervised!({Jobs, []})
    {:ok, job} = Jobs.start(jobs, "work", fn -> @secret end)
    assert {:ok, %{result: @secret}} = Jobs.wait(jobs, job.id, 1_000)

    for {module, pid} <- [{Session, session}, {Jobs, jobs}] do
      assert {:ok, info} = Runtime.info(pid)
      private?(info)
      check_status(module, pid)
    end
  end

  # A crash prints the callback arguments of the failing frame and the state.
  defmodule Holder do
    use GenServer
    def init(state), do: {:ok, state}
    def handle_info(:crash, state), do: {:noreply, crash!(state, Process.get(:absent))}
    def handle_cast(:crash, state), do: {:noreply, crash!(state, Process.get(:absent))}
    defp crash!(state, %{never: true}), do: state
  end

  test "crash reports and stacktrace arguments omit private state" do
    temporary = &Supervisor.child_spec(&1, id: make_ref(), restart: :temporary)
    agent = ExAgent.new(model: %Test{label: @secret})

    server =
      start_supervised!(temporary.({Server, agent: agent, metadata: %{private: @secret}}))

    {:ok, _} = Server.chat(server, @secret)
    session = start_supervised!(temporary.({Session, shared_state: %{value: @secret}}))
    jobs = start_supervised!(temporary.({Jobs, []}))
    {:ok, job} = Jobs.start(jobs, "work", fn -> @secret end)
    assert {:ok, %{result: @secret}} = Jobs.wait(jobs, job.id, 1_000)

    assert {:error, :unsupported_request} = GenServer.call(server, {:unknown, @secret})
    assert {:error, :invalid_command} = GenServer.call(session, {:unknown, @secret})
    assert {:error, :unsupported_request} = GenServer.call(jobs, {:unknown, @secret})
    states = Enum.map([server, session, jobs], &:sys.get_state/1)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        holders =
          for state <- states, message <- [:info, :cast] do
            {:ok, pid} = GenServer.start(Holder, state)
            if message == :info, do: send(pid, :crash), else: GenServer.cast(pid, :crash)
            pid
          end

        for pid <- holders ++ [server, session, jobs] do
          ref = Process.monitor(pid)
          if pid in [server, session, jobs], do: GenServer.cast(pid, :crash)
          assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
        end

        Logger.flush()
      end)

    assert log =~ "#ExAgent.Server.State<"
    assert log =~ "#ExAgent.Jobs.State<"
    assert length(Regex.scan(~r/terminating/, log)) >= 9
    refute log =~ @secret
  end

  test "execution scope status hides the active model, the message and the reason" do
    model = %Test{label: @secret}
    {:ok, scope} = ExecutionScope.start("status", model, [])
    on_exit(fn -> ExecutionScope.stop(scope) end)
    assert :ok = ExecutionScope.admit_request(scope, "active", model)
    check_status(ExecutionScope, scope.pid)
    refute inspect(:sys.get_state(scope.pid), limit: :infinity) =~ @secret
  end

  test "OTP summaries hide application-defined keys as well as payloads" do
    metadata = %{@secret => "value"}
    server = start_supervised!({Server, agent: ExAgent.new(model: %Test{}), metadata: metadata})
    session = start_supervised!({Session, metadata: metadata, shared_state: metadata})

    check_status(Server, server)
    check_status(Session, session)
  end

  test "workers handling application data redact the last message and diagnostic log" do
    for module <- [
          ExAgent.Continuation.Recovery,
          ExAgent.Continuation.Writer,
          ExAgent.Conversations.Activation,
          ExAgent.Eval.Online,
          ExAgent.Memory.ETS,
          ExAgent.RateLimiter,
          ExAgent.Runtime.Index,
          ExAgent.Store.ETS,
          ExAgent.Store.Postgres.Maintenance,
          ExAgent.Tool.ResultStore.ETS,
          ExAgent.UsageLimits.Budget.ETS,
          ExAgent.UsageLimits.Budget.Postgres.Admission
        ] do
      status = %{
        state: %{@secret => @secret},
        message: {:call, @secret},
        log: [@secret],
        reason: {:failed, @secret}
      }

      private?(module.format_status(status))
    end
  end

  test "invalid options, timeout and unavailable" do
    for opts <- [
          [content: {:redact, fn -> :secret end}],
          [events: 257],
          [after: false],
          [timeout: -1]
        ] do
      assert_raise ArgumentError, fn -> Runtime.info(self(), opts) end
    end

    assert_raise ArgumentError, fn -> Runtime.list(limit: 10_001) end
    assert {:error, :unavailable} = Runtime.info(self())
    jobs = start_supervised!({Jobs, []})
    :sys.suspend(jobs)

    try do
      assert {:error, :timeout} = Runtime.info(jobs, timeout: 5)
    after
      :sys.resume(jobs)
    end
  end

  defp check_status(module, pid) do
    private?(:sys.get_status(pid))

    private?(
      module.format_status(%{
        state: :sys.get_state(pid),
        message: @secret,
        log: [@secret],
        reason: {:failed, @secret}
      })
    )
  end

  defp private?(term),
    do: assert(:binary.match(:erlang.term_to_binary(term), @secret) == :nomatch)
end
