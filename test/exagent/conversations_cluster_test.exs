defmodule ExAgent.ConversationsClusterTest do
  # F3.4: Conversations owned through a cluster registry. The Store arbitrates
  # two owners of one conversation; :global keeps one when a partition heals.
  use ExUnit.Case, async: false
  import ExAgent.TestSupport.Read, only: [read_ok!: 1]

  alias ExAgent.{Continuation, Conversations, Event, Message, Permissions, Server, Store}
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Test.ConversationCluster, as: Cluster

  @moduletag timeout: 120_000
  @name __MODULE__.Chats
  @key {"cluster", "chat"}

  setup do
    start_supervised!({Store.ETS, name: __MODULE__.Table})
    :ok = Cluster.setup_node()

    %{
      local: {Store.ETS, __MODULE__.Table},
      durable: {Cluster.RemoteStore, {node(), __MODULE__.Table}}
    }
  end

  defp conversations(store, opts) do
    spec = {Conversations, [name: @name, server: {Cluster, :server_options, [store]}] ++ opts}
    start_supervised!(spec)
  end

  describe "registry option" do
    test "rejects an unknown registry and a cluster without durable continuations", ctx do
      for registry <- [:bogus, {Cluster, []}, {:not_loaded, []}] do
        assert_raise ArgumentError, fn ->
          Conversations.start_link(name: @name, server: fn _ -> [] end, registry: registry)
        end
      end

      start_supervised!(
        {Conversations,
         name: @name, registry: :global, server: {Cluster, :server_options, [ctx.durable, false]}}
      )

      assert_raise ArgumentError, ~r/durable :continuation/, fn ->
        Conversations.ensure(@name, @key)
      end

      stop_supervised!(@name)
      conversations(ctx.local, registry: :global)

      assert_raise ArgumentError, ~r/atomic, durable Store/, fn ->
        Conversations.ensure(@name, @key)
      end

      # The node registry keeps accepting Servers without continuations.
      stop_supervised!(@name)

      start_supervised!(
        {Conversations, name: @name, server: {Cluster, :server_options, [ctx.local, false]}}
      )

      assert {:ok, %{output: "done"}} = Cluster.chat(@name, @key, "one")
    end

    test ":global names the owner across the cluster, also on a single node", ctx do
      conversations(ctx.durable, registry: :global)
      {:ok, owner} = Conversations.ensure(@name, @key)
      assert Conversations.whereis(@name, @key) == owner
      assert :global.whereis_name({Conversations, @name, @key}) == owner
      assert {:ok, ^owner} = Conversations.ensure(@name, @key)
      assert {:ok, %{output: "done"}} = Cluster.chat(@name, @key, "one")
      assert :ok = Conversations.stop(@name, @key)
      assert Conversations.whereis(@name, @key) == nil
      assert :global.whereis_name({Conversations, @name, @key}) == :undefined
      {:ok, restored} = Conversations.ensure(@name, @key, create: false)
      assert Cluster.prompts(restored) == ["one"]
    end
  end

  describe "superseded notice" do
    setup ctx do
      conversations(ctx.durable, registry: :global)
      :ok = Cluster.record_events(@key)
      {:ok, owner} = Conversations.ensure(@name, @key)
      %{owner: owner, monitor: Process.monitor(owner)}
    end

    test "an idle owner stops at once", %{owner: owner, monitor: monitor} do
      send(owner, {:exagent_conversation_superseded, self()})
      assert_receive {:DOWN, ^monitor, :process, ^owner, {:shutdown, :superseded}}

      assert [%Event{payload: %{reason: :superseded}}] =
               for(%Event{type: :server_stopped} = e <- Cluster.events(), do: e)
    end

    test "a running owner finishes its turn, cancels queued ones and stops", ctx do
      %{owner: owner, monitor: monitor} = ctx
      :ok = Cluster.close_gate()
      :ok = Cluster.async_chat(@name, @key, "one")
      await(fn -> read_ok!(Server.health(owner)).status == :running end)
      assert {:ok, %{request_id: "q1"}} = Server.send_message(owner, "queued", request_id: "q1")

      send(owner, {:exagent_conversation_superseded, self()})
      Process.sleep(50)
      assert Process.alive?(owner)

      :ok = Cluster.open_gate()
      await(fn -> Cluster.result("one") != :pending end)
      assert {:ok, %{output: "done"}} = Cluster.result("one")
      assert_receive {:DOWN, ^monitor, :process, ^owner, {:shutdown, :superseded}}, 5_000

      events = Cluster.events()

      assert [%Event{payload: %{reason: "superseded"}}] =
               for(%Event{type: :server_request_cancelled, request_id: "q1"} = e <- events, do: e)

      assert [%Event{payload: %{reason: :superseded}}] =
               for(%Event{type: :server_stopped} = e <- events, do: e)

      assert {Cluster.counted(:model), Cluster.counted(:effect)} == {2, 1}
      {:ok, restored} = Conversations.ensure(@name, @key, create: false)
      assert Cluster.prompts(restored) == ["one"]
    end
  end

  @tag :distributed
  test "a connected replica consults the registered owner while it is still restoring" do
    {a, a_node} = peer("restoring_owner")
    {b, b_node} = peer("activation_caller")
    connect(a, b, b_node)
    store = {Cluster.RemoteStore, {a_node, Store.ETS}}

    for p <- [a, b], do: assert({:ok, _} = call(p, Application, :ensure_all_started, [:exagent]))

    gate = call(a, Cluster, :restoration_gate, [])
    gated_store = {Cluster.RemoteStore, {a_node, Store.ETS, gate}}

    assert {:ok, _} =
             call(a, Cluster, :start_conversations, [@name, gated_store, [registry: :global]])

    assert {:ok, _} =
             call(b, Cluster, :start_conversations, [
               @name,
               store,
               [registry: :global, server: {Cluster, :unexpected_factory, []}]
             ])

    first =
      Task.async(fn -> call(a, Conversations, :ensure, [@name, @key, [timeout: :infinity]]) end)

    owner = call(a, Cluster, :await_restoring, [gate])
    assert is_pid(owner)
    assert :ok = call(b, :global, :sync, [])
    assert call(b, :global, :whereis_name, [{Conversations, @name, @key}]) == owner
    assert call(b, Conversations, :whereis, [@name, @key]) == nil

    assert {:error, :result_unconfirmed} =
             call(b, Conversations, :ensure, [@name, @key, [timeout: 250]])

    assert :restore = call(a, Kernel, :send, [owner, :restore])
    assert {:ok, ^owner} = Task.await(first)
    assert {:ok, ^owner} = call(b, Conversations, :ensure, [@name, @key])
    refute call(b, Cluster, :unexpected_factory?, [])
  end

  @tag :distributed
  test "a remote owner reports a timed out read and acknowledges orderly stop" do
    {a, a_node} = peer("read_owner")
    {b, b_node} = peer("reader")
    connect(a, b, b_node)
    store = {Cluster.RemoteStore, {a_node, Store.ETS}}

    for p <- [a, b] do
      {:ok, _} = call(p, Application, :ensure_all_started, [:exagent])
      {:ok, _} = call(p, Cluster, :start_conversations, [@name, store, [registry: :global]])
    end

    {:ok, owner} = call(a, Conversations, :ensure, [@name, @key])
    :ok = call(a, :global, :sync, [])
    assert {:ok, ^owner} = call(b, Conversations, :ensure, [@name, @key])
    :ok = call(a, :sys, :suspend, [owner])

    try do
      assert {:error, :unavailable} =
               call(b, Conversations, :call, [@name, @key, &Cluster.read_health/1])

      {:messages, messages} = call(a, Process, :info, [owner, :messages])
      assert Enum.count(messages, &match?({:"$gen_call", _, :health}, &1)) == 1
    after
      :ok = call(a, :sys, :resume, [owner])
    end

    assert {:ok, %{status: :idle}} =
             call(b, Conversations, :call, [@name, @key, &Server.health/1])

    assert :ok = call(b, Conversations, :stop, [@name, @key])
    refute call(a, Process, :alive?, [owner])
  end

  @tag :distributed
  test "a remote caller cancels a restored pause without losing accepted history" do
    {a, a_node} = peer("cancel_owner")
    {b, b_node} = peer("cancel_caller")
    connect(a, b, b_node)
    store = {Cluster.RemoteStore, {a_node, Store.ETS}}

    for p <- [a, b] do
      {:ok, _} = call(p, Application, :ensure_all_started, [:exagent])
      :ok = call(p, Cluster, :setup_node, [])
      {:ok, _} = call(p, Cluster, :start_conversations, [@name, store, [registry: :global]])
    end

    {:ok, owner} = call(a, Conversations, :ensure, [@name, @key])
    assert {:ok, %{output: "done"}} = call(a, Server, :chat, [owner, "previous"])
    options = [request_id: "pause-from-a", permissions: Permissions.new!(default: :ask)]

    assert {:ok, %{status: :paused, run_id: run}} =
             call(a, Server, :chat, [owner, "cancel this", options])

    assert :ok = call(a, Conversations, :stop, [@name, @key])
    assert {:ok, restored} = call(a, Conversations, :ensure, [@name, @key, [create: false]])
    refute restored == owner
    assert :ok = call(a, :global, :sync, [])
    assert {:ok, ^restored} = call(b, Conversations, :ensure, [@name, @key])

    assert :ok = call(b, Server, :abort_run, [restored, run])
    assert {:ok, %{status: :idle}} = call(b, Server, :health, [restored])

    assert {:ok,
            %{
              items: [
                %Event{
                  type: :server_request_cancelled,
                  run_id: ^run,
                  request_id: "pause-from-a",
                  payload: %{status: :cancelled, persistence: %{status: :confirmed}}
                }
              ]
            }} = call(b, Server, :events_since, [restored, nil])

    assert {:ok, %{output: "done"}} = call(b, Cluster, :chat, [@name, @key, "next"])
    assert call(b, Cluster, :prompts, [restored]) == ["previous", "next"]
    assert counts(a) == {5, 2}
    assert counts(b) == {0, 0}
  end

  @tag :distributed
  test "another node resumes a persisted argument approval and keeps the original floor" do
    {origin, origin_node} = peer("argument_origin")
    {resumer, resumer_node} = peer("argument_resumer")
    connect(origin, resumer, resumer_node)

    for peer <- [origin, resumer] do
      assert {:ok, _} = call(peer, Application, :ensure_all_started, [:exagent])
      assert :ok = call(peer, Cluster, :setup_node, [])
    end

    store = Store.scoped({Cluster.RemoteStore, {origin_node, Store.ETS}}, "cluster")
    safe = %{"command" => "git status"}
    blocked = %{"command" => "rm -rf /tmp/example"}
    request = &{:tool_calls, [%ToolCall{tool_name: "effect", tool_call_id: &1, args: &2}]}
    model = %TestModel{script: [request.("a", safe), request.("b", blocked), "done"]}
    agent = %{Cluster.server_options(@key, store)[:agent] | model: model}
    config = Cluster.argument_continuation(store)

    rules = [{"effect", :deny}, {"effect", :ask, args: %{"command" => "git *"}}]
    policy = Permissions.new!(rules: rules)
    opts = [continuation: config]

    assert {:ok, %{status: :paused, run_id: run}} =
             call(origin, Cluster, :run_with_permissions, [agent, opts, rules])

    assert call(origin, Cluster, :counted, [:effect]) == 0

    assert {:ok, [%{args: ^safe, permission_rule: rule} = pending]} =
             call(resumer, Continuation, :pending, [store, config.id])

    assert {:ask, ^rule} = Permissions.match_rule(policy, "effect", safe)

    review = [actor: "reviewer", authorize: &Cluster.authorize_review/3]

    assert {:ok, %{continuation: reference}} =
             call(resumer, Continuation, :decide, [store, pending, :approve, review])

    assert {:ok, %{output: "done", run_id: ^run, messages: messages}} =
             call(resumer, ExAgent, :resume, [agent, reference, opts])

    assert [{"a", :succeeded}, {"b", :denied}] =
             for(
               %ToolReturn{} = part <- Message.parts(messages),
               do: {part.tool_call_id, part.status}
             )

    assert call(origin, Cluster, :counted, [:effect]) == 0
    assert call(resumer, Cluster, :counted, [:effect]) == 1
  end

  @tag :distributed
  test "a partition gives each side an owner; the Store confirms one turn at a time and the heal keeps one" do
    {s, s_node} = peer("s", [~c"-hidden"])
    {a, a_node} = peer("a")
    {b, b_node} = peer("b")

    for p <- [s, a, b],
        do: assert({:ok, _} = call(p, Application, :ensure_all_started, [:exagent]))

    for p <- [a, b], do: assert(true == call(p, Node, :connect, [s_node]))
    connect(a, b, b_node)
    assert call(a, Node, :list, []) == [b_node]

    store = {Cluster.RemoteStore, {s_node, Store.ETS}}

    for p <- [a, b] do
      :ok = call(p, Cluster, :setup_node, [])

      assert {:ok, _} =
               call(p, Cluster, :start_conversations, [@name, store, [registry: :global]])
    end

    # Concurrent activations on both nodes share one owner.
    race = {"cluster", "race"}

    tasks =
      for p <- [a, b], do: Task.async(fn -> call(p, Cluster, :ensure_many, [@name, race, 25]) end)

    assert [[{:ok, raced}], [{:ok, seen}]] = Task.await_many(tasks, 20_000)
    assert raced == seen and node(raced) in [a_node, b_node]

    # One owner for the cluster: B reaches the one A started.
    {:ok, owner_a} = call(a, Conversations, :ensure, [@name, @key])
    assert node(owner_a) == a_node
    assert {:ok, ^owner_a} = call(b, Conversations, :ensure, [@name, @key])
    assert {:ok, %{output: "done"}} = call(b, Cluster, :chat, [@name, @key, "one"])
    assert counts(a) == {2, 1} and counts(b) == {0, 0}

    # Partition: B activates its own owner from the Store.
    true = call(a, :erlang, :disconnect_node, [b_node])
    await(fn -> call(b, :global, :whereis_name, [{Conversations, @name, @key}]) == :undefined end)
    {:ok, stale} = call(b, Conversations, :ensure, [@name, @key])
    refute stale == owner_a
    :ok = call(b, Cluster, :watch, [stale])

    # A confirms a turn; B's owner, now behind the Store, stops before any IO.
    assert {:ok, _} = call(a, Server, :chat, [owner_a, "two"])
    assert {:error, :superseded} = call(b, Server, :chat, [stale, "stale"])
    await(fn -> call(b, Cluster, :down, [stale]) == {:shutdown, :superseded} end)
    assert counts(b) == {0, 0}

    # B activates again and blocks mid-turn, with a turn queued behind it.
    :ok = call(b, Cluster, :record_events, [@key])
    :ok = call(b, Cluster, :close_gate, [])
    :ok = call(b, Cluster, :async_chat, [@name, @key, "three"])
    await(fn -> running(b) != nil end)
    owner_b = running(b)
    :ok = call(b, Cluster, :watch, [owner_b])

    assert {:ok, %{request_id: "q1", run_id: queued_run}} =
             call(b, Server, :send_message, [owner_b, "queued", [request_id: "q1"]])

    # Heal: :global keeps A's owner (its node sorts first) and tells B's.
    connect(a, b, b_node)
    await(fn -> call(b, Conversations, :whereis, [@name, @key]) == owner_a end)
    assert call(a, Conversations, :whereis, [@name, @key]) == owner_a
    assert call(b, Process, :alive?, [owner_b])

    # B's owner finishes the turn it started, cancels the queued one and stops.
    :ok = call(b, Cluster, :open_gate, [])
    await(fn -> call(b, Cluster, :down, [owner_b]) != :alive end)
    assert call(b, Cluster, :down, [owner_b]) == {:shutdown, :superseded}
    assert {:ok, %{output: "done"}} = call(b, Cluster, :result, ["three"])
    events = call(b, Cluster, :events, [])

    assert [%Event{payload: %{reason: "superseded"}}] =
             for(
               %Event{type: :server_request_cancelled, request_id: "q1", run_id: ^queued_run} =
                 event <- events,
               do: event
             )

    assert counts(b) == {2, 1}

    # A's owner is behind the Store now: the call retries on a restored owner.
    assert {:ok, %{output: "done"}} = call(a, Cluster, :chat, [@name, @key, "four"])
    refute call(a, Process, :alive?, [owner_a])
    {:ok, final} = call(a, Conversations, :ensure, [@name, @key])
    assert call(b, Conversations, :whereis, [@name, @key]) == final
    assert call(a, Cluster, :prompts, [final]) == ["one", "two", "three", "four"]
    assert counts(a) == {6, 3}
  end

  test "remote calls distinguish preflight absence from a partition after dispatch" do
    {left, left_node} = peer("caller")
    {right, right_node} = peer("target")
    connect(left, right, right_node)

    dead = call(right, :erlang, :spawn, [:timer, :sleep, [0]])
    await(fn -> not call(right, Process, :alive?, [dead]) end)

    for address <- [dead, {:missing_client, right_node}] do
      assert {:error, :unavailable} =
               call(left, ExAgent.MCP.Client, :call_tool, [address, "record", %{}])
    end

    target = call(right, :erlang, :spawn, [:timer, :sleep, [:infinity]])
    true = call(right, :erlang, :register, [:live_client, target])

    request =
      Task.async(fn ->
        call(left, ExAgent.MCP.Client, :call_tool, [{:live_client, right_node}, "record", %{}])
      end)

    await(fn ->
      match?(
        {:messages, [{:"$gen_call", _, {{:call_tool, "record", %{}}, _trace}}]},
        call(right, Process, :info, [target, :messages])
      )
    end)

    true = call(right, :erlang, :disconnect_node, [left_node])
    assert {:error, :result_unconfirmed} = Task.await(request)
  end

  defp counts(peer),
    do: {call(peer, Cluster, :counted, [:model]), call(peer, Cluster, :counted, [:effect])}

  defp running(peer) do
    with pid when is_pid(pid) <- call(peer, Conversations, :whereis, [@name, @key]),
         true <- node(pid) == call(peer, Kernel, :node, []),
         {:ok, %{status: :running}} <- call(peer, Server, :health, [pid]),
         do: pid,
         else: (_ -> nil)
  end

  defp await(check, tries \\ 500) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(10) && await(check, tries - 1)
    end
  end

  defp peer(label, extra \\ []) do
    opts = %{
      name: :peer.random_name(String.to_charlist("exagent_conv_" <> label)),
      host: ~c"localhost",
      longnames: false,
      connection: :standard_io,
      args:
        [
          ~c"+S",
          ~c"2:2",
          ~c"-setcookie",
          ~c"exagent_conversations_cluster_fixture",
          ~c"-kernel",
          ~c"inet_dist_use_interface",
          ~c"{127,0,0,1}",
          # Only the test connects nodes, so a partition cannot heal by accident.
          ~c"-kernel",
          ~c"dist_auto_connect",
          ~c"never"
        ] ++ extra,
      wait_boot: 15_000
    }

    {:ok, peer, node} =
      start_supervised(%{
        id: make_ref(),
        start: {:peer, :start_link, [opts]},
        restart: :temporary
      })

    :ok = call(peer, :code, :add_paths, [:code.get_path()])
    :ok = call(peer, Application, :put_env, [:req_llm, :load_dotenv, false])
    {peer, node}
  end

  defp connect(left, right, right_node) do
    assert true == call(left, Node, :connect, [right_node])
    assert :ok == call(left, :global, :sync, [])
    assert :ok == call(right, :global, :sync, [])
  end

  defp call(peer, mod, fun, args), do: :peer.call(peer, mod, fun, args, 15_000)
end
