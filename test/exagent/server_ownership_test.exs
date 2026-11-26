defmodule ExAgent.ServerOwnershipTest do
  use ExUnit.Case, async: true

  alias ExAgent.{AgentSupervisor, Event, Models.Test, PubSub, Server, Tool}
  alias ExAgent.Message.Part

  for outcome <- [:complete, :abort, :crash, :owner_kill] do
    @tag :capture_log
    test "guardian is cleaned up after #{outcome}" do
      parent = self()

      model = %Test{
        script: [
          fn ->
            # Owner cancellation must work even if provider/user code traps exits.
            Process.flag(:trap_exit, unquote(outcome == :owner_kill))
            send(parent, {:working, self()})

            receive do
              :release -> "done"
            end
          end
        ]
      }

      server =
        start_supervised!(
          Supervisor.child_spec(
            {Server, agent: ExAgent.new(model: model), pubsub: :local},
            restart: :temporary
          )
        )

      :ok =
        PubSub.subscribe(
          {ExAgent.PubSub.Local, []},
          Event.agent_topic(:sys.get_state(server).agent_id)
        )

      assert {:ok, %{request_id: request_id}} = Server.send_message(server, "go")
      # Readiness took 155ms under the full async suite; cancellation is measured
      # only after this barrier, with the unchanged DOWN assertions below.
      assert_receive {:working, worker}, 1000
      {:monitored_by, monitors} = Process.info(worker, :monitored_by)
      # The runtime guardian and the execution-scope owner both monitor the run.
      # Check cleanup of every run-owned monitor rather than a fixed process count.
      guardians = List.delete(monitors, server)
      assert guardians != []
      guardian_refs = Enum.map(guardians, &{&1, Process.monitor(&1)})
      worker_ref = Process.monitor(worker)
      on_exit(fn -> Process.exit(worker, :kill) end)

      case unquote(outcome) do
        :complete -> send(worker, :release)
        :abort -> assert :ok = Server.abort(server)
        :crash -> Process.exit(worker, :kill)
        :owner_kill -> Process.exit(server, :kill)
      end

      assert_receive {:DOWN, ^worker_ref, :process, ^worker, _}, 1000

      for {guardian, guardian_ref} <- guardian_refs do
        assert_receive {:DOWN, ^guardian_ref, :process, ^guardian, _}, 1000
      end

      if unquote(outcome == :complete) do
        assert_receive {:exagent_event, %Event{type: :run_finished, request_id: ^request_id}}
        assert {:ok, %{status: :idle}} = Server.health(server)
      end

      if unquote(outcome == :crash) do
        assert_receive {:exagent_event, %Event{type: :run_failed, request_id: ^request_id}}
        assert {:ok, %{status: :idle}} = Server.health(server)
      end
    end
  end

  for {mode, request_opts} <- [send_message: [], streamed: [stream_text: true]],
      stop <- [:normal, :kill, :stop_agent] do
    test "#{stop} cancels the #{mode} worker" do
      parent = self()

      model = %Test{
        script: [
          fn ->
            send(parent, {:working, self()})

            receive do
              :release -> "done"
            end
          end
        ]
      }

      opts = [agent: ExAgent.new(model: model)]

      server =
        if unquote(stop) == :stop_agent do
          {:ok, pid} = AgentSupervisor.start_agent(opts)
          on_exit(fn -> AgentSupervisor.stop_agent(pid) end)
          pid
        else
          start_supervised!(Supervisor.child_spec({Server, opts}, restart: :temporary))
        end

      assert {:ok, _} = Server.send_message(server, "go", unquote(request_opts))
      # Wait for the provider's readiness barrier before testing cancellation;
      # scheduling this async worker is not a 100 ms startup-latency contract.
      assert_receive {:working, worker}, 1000
      ref = Process.monitor(worker)
      on_exit(fn -> Process.exit(worker, :kill) end)

      case unquote(stop) do
        :normal -> GenServer.stop(server)
        :kill -> Process.exit(server, :kill)
        :stop_agent -> assert :ok = AgentSupervisor.stop_agent(server)
      end

      assert_receive {:DOWN, ^ref, :process, ^worker, _}, 1000
    end
  end

  test "owner death cancels tool tasks too" do
    parent = self()

    tool =
      Tool.new(
        name: "block",
        takes_ctx: false,
        call: fn _ ->
          send(parent, {:tool, self()})

          receive do
            :release -> {:ok, "done"}
          end
        end
      )

    model = %Test{script: [{:tool_calls, [%Part.ToolCall{tool_name: "block", args: %{}}]}]}

    server =
      start_supervised!(
        Supervisor.child_spec(
          {Server, agent: ExAgent.new(model: model, tools: [tool])},
          restart: :temporary
        )
      )

    assert {:ok, _} = Server.send_message(server, "go")
    # Wait for tool readiness before measuring owner-death cancellation, just
    # like the model-worker barriers above. Startup has no 100 ms latency contract.
    assert_receive {:tool, worker}, 1000
    ref = Process.monitor(worker)
    run = :sys.get_state(server).current.pid

    on_exit(fn ->
      Process.exit(run, :kill)
      Process.exit(worker, :kill)
    end)

    Process.exit(server, :kill)
    assert_receive {:DOWN, ^ref, :process, ^worker, _}, 1000
  end

  test "abort stops a worker trapping exits, replies to chat and permits another run" do
    parent = self()

    model = %Test{
      script: [
        fn ->
          Process.flag(:trap_exit, true)
          send(parent, {:working, self()})

          receive do
            {:EXIT, _from, :shutdown} ->
              send(parent, :graceful_shutdown_received)
              Process.sleep(:infinity)
          end
        end
      ]
    }

    server = start_supervised!({Server, agent: ExAgent.new(model: model), pubsub: :local})

    :ok =
      PubSub.subscribe(
        {ExAgent.PubSub.Local, []},
        Event.agent_topic(:sys.get_state(server).agent_id)
      )

    start_supervised!({Task, fn -> send(parent, {:chat_result, Server.chat(server, "go")}) end})
    # Readiness barrier, as above: worker scheduling has no 100 ms contract.
    assert_receive {:working, worker}, 1000
    ref = Process.monitor(worker)
    assert {:error, :busy} = Server.chat(server, "busy")
    assert :ok = Server.abort(server)
    refute Process.alive?(worker)
    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}, 1000
    refute_received :graceful_shutdown_received

    assert_receive {:chat_result,
                    {:error, %ExAgent.RunError{reason: :cancelled, partial: %{run_id: run_id}}}}

    assert_receive {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run_id}}
    assert {:ok, %{status: :idle}} = Server.health(server)
    assert :ok = Server.abort(server)
    assert :ok = Server.set_model(server, %Test{label: "new"})
    assert {:ok, %{output: "new"}} = Server.chat(server, "again")
    refute_received {:exagent_event, %Event{type: :server_request_cancelled}}
  end
end
