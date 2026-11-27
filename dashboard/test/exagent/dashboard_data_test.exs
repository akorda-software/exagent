defmodule ExAgent.DashboardDataTest do
  use ExUnit.Case, async: false

  alias ExAgent.{AgentSupervisor, Server, Store}
  alias ExAgent.Dashboard.{Data, InspectorActions}
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.Models.Test

  defmodule HeaderErrors do
    def capabilities(_), do: %{continuation: :atomic, durability: :ephemeral}
    def load_record(_, _), do: {:error, :not_found}
    def transition(reason, _, _, _), do: {:error, reason}
    def scan_records(reason, _, %{projection: :headers}), do: {:error, reason}
  end

  test "enabling an inspector action requires authorization and export requires a redactor" do
    callback = {__MODULE__, :callback, []}

    assert_raise ArgumentError, ~r/:authorize/, fn ->
      InspectorActions.config!(fork: true)
    end

    assert_raise ArgumentError, ~r/:redact/, fn ->
      InspectorActions.config!(authorize: callback, export: [target: callback])
    end
  end

  test "continuation inventory directs operators to the schema migration or the row rebuild" do
    for {reason, action} <- [
          {{:store_migration_required, 4}, "Apply PostgreSQL Store migration 4"},
          {:run_header_missing, "Rebuild run headers"}
        ] do
      config = %{
        scope: {__MODULE__, :header_scope, [reason]},
        namespaces: {__MODULE__, :namespaces, []},
        limit: 1
      }

      assert %{rows: [], next: nil, error: error} =
               Data.inventory(:continuations, config, "dash", nil, nil, Data.deadline())

      assert error =~ action
    end
  end

  def header_scope(namespace, reason), do: Store.scoped({HeaderErrors, reason}, namespace)

  test "an owner detail reads at most eight event pages and retains only the latest 50" do
    chunks = List.duplicate({:text_delta, "x"}, 2_090)
    response = %Response{finish_reason: :stop, parts: [%Part.Text{content: "done"}]}
    model = %Test{script: [Test.stream(chunks, {:finish, response})]}

    pid =
      start_supervised!(
        {Server,
         agent: ExAgent.new(model: model), event_buffer: [max_events: 4096, max_bytes: 8_388_608]}
      )

    assert {:ok, _} = Server.chat(pid, "events", stream_text: true)
    initial = Data.detail(Data.encode(pid), node())
    assert length(initial.events) == 50
    assert List.last(initial.events).seq == 8 * 256

    assert %{events: events} = Data.read(initial)
    assert length(events) == 50
    assert List.last(events).type == :run_finished
  end

  test "detail and usage return unavailable after a remote owner's node disappears" do
    {dashboard, _} = start_peer()
    {origin, origin_node} = start_peer()

    try do
      assert call(dashboard, Node, :connect, [origin_node])
      assert {:ok, _} = call(origin, Application, :ensure_all_started, [:exagent])
      agent = ExAgent.new(model: %Test{})

      assert {:ok, pid} =
               call(origin, AgentSupervisor, :start_agent, [
                 [agent: agent, agent_id: "remote-owner"]
               ])

      assert {:ok, _} = call(origin, Server, :chat, [pid, "hello"])
      entry = call(dashboard, Data, :encode, [pid])

      assert %{pid: ^pid, info: %{agent_id: "remote-owner"}} =
               detail = call(dashboard, Data, :detail, [entry, origin_node])

      assert :ok = :peer.stop(origin)

      assert %{info: nil, pending: nil, error: "The process is unavailable."} =
               call(dashboard, Data, :read, [detail])

      assert {:error, "The node did not answer."} = call(dashboard, Data, :usage, [origin_node])
    after
      if Process.alive?(origin), do: :peer.stop(origin)
      :peer.stop(dashboard)
    end
  end

  test "an inventory that misses the refresh deadline drops its page and stops its worker" do
    config = %{
      scope: {__MODULE__, :slow_scope, [self()]},
      namespaces: {__MODULE__, :namespaces, []},
      limit: 1
    }

    deadline = System.monotonic_time(:millisecond) + 500

    assert %{rows: [], after: nil, next: nil, error: "The Store page did not answer in time."} =
             Data.inventory(:conversations, config, "dash", nil, nil, deadline)

    assert_received {:scope_worker, worker}
    refute Process.alive?(worker)
  end

  def namespaces, do: ["dash"]

  def slow_scope("dash", owner) do
    send(owner, {:scope_worker, self()})
    Process.sleep(2_000)
  end

  defp start_peer do
    {:ok, peer, node} =
      :peer.start_link(%{
        name: :peer.random_name(~c"exagent_dashboard_test"),
        host: ~c"localhost",
        longnames: false,
        connection: :standard_io,
        args: [
          ~c"+S",
          ~c"2:2",
          ~c"-setcookie",
          ~c"exagent_dashboard_fixture",
          ~c"-kernel",
          ~c"inet_dist_use_interface",
          ~c"{127,0,0,1}"
        ],
        wait_boot: 15_000
      })

    :ok = call(peer, :code, :add_paths, [:code.get_path()])
    :ok = call(peer, Application, :put_env, [:req_llm, :load_dotenv, false])
    :ok = call(peer, Application, :put_env, [:llm_db, :load_dotenv, false])
    {peer, node}
  end

  defp call(peer, mod, fun, args), do: :peer.call(peer, mod, fun, args, 15_000)
end
