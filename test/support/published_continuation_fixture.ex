defmodule ExAgent.PublishedContinuationFixture do
  @moduledoc false
  # Trusted definitions behind test/fixtures/published-2.3.0. The stored record
  # bytes there were produced by `generate/1` with this file copied into a
  # v2.3.0 tag checkout (`MIX_ENV=test mix run -e
  # 'ExAgent.PublishedContinuationFixture.generate("out")'`); the restore test
  # rebuilds the same definitions at HEAD.

  alias ExAgent.{Coordination, Permissions, Server, Store, Tool}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.Part.ToolCall

  @namespace "published"
  @ids ~w(tree sequence flow abort)

  defmodule BlockingCreate do
    @moduledoc false
    alias ExAgent.Store
    def capabilities(_), do: %{continuation: :atomic, durability: :ephemeral}
    def load_record({table, _}, key), do: Store.ETS.load_record(table, key)
    def scan_records({table, _}, ns, query), do: Store.ETS.scan_records(table, ns, query)

    def transition({table, owner}, key, revision, command) do
      if command["operation"] == "create" do
        send(owner, {:creating_record, self()})
        receive do: (:release_create -> :ok)
      end

      Store.ETS.transition(table, key, revision, command)
    end
  end

  def namespace, do: @namespace
  def ids, do: @ids
  def ref(id), do: %{"id" => id, "version" => "1"}

  def codec,
    do: %{
      dump: fn m -> {:ok, %{"index" => m.index}} end,
      load: fn m, d -> {:ok, %{m | index: d["index"]}} end
    }

  def ask, do: Permissions.new!(default: :ask)

  # Root agent delegating to a child whose effect needs approval (Frame 3 tree
  # with a child node frame), plus a confirmed sibling effect.
  def tree(owner, store) do
    child =
      agent(owner, [calls([{"child-effect", "child-call"}]), "child done"], ["child-effect"])

    delegate =
      Coordination.delegation_tool(child,
        name: "delegate",
        permissions: ask(),
        continuation: refs("child")
      )

    root =
      ExAgent.new(
        model: %ExAgent.Models.Test{
          script: [
            {:tool_calls,
             [
               call("delegate", "delegate-call", %{"prompt" => "child task"}),
               call("sibling", "sibling-call")
             ]},
            "root done"
          ]
        },
        tools: [delegate, tool(owner, "sibling")]
      )

    config =
      Map.merge(refs("root"), %{
        store: store,
        id: "tree",
        durability: :ephemeral,
        expires_at: nil,
        deadline_at: nil,
        lease_ms: 60_000,
        active_time_limit_ms: 30_000
      })

    {root, config}
  end

  # Two-step sequence paused at step B (Frame 10).
  def sequence(owner, store) do
    steps = [
      step("A", agent(owner, ["A output"], [])),
      step("B", agent(owner, [calls([{"b-effect", "b"}]), "B output"], ["b-effect"]))
    ]

    {:ok, definition} = Composition.new(id: "sequence", version: "1", steps: steps)
    {definition, composition_options(store, "sequence")}
  end

  # Parallel flow with branch B paused (Frame 11).
  def flow(owner, store) do
    {:ok, definition} =
      Flow.new(
        id: "flow",
        version: "1",
        kind: :parallel,
        max_concurrency: 2,
        branches: [
          step("A", agent(owner, ["A done"], [])),
          step("B", agent(owner, [calls([{"b-effect", "b"}]), "B done"], ["b-effect"]))
        ]
      )

    {definition, composition_options(store, "flow")}
  end

  # Server run aborted before its initial record dispatch (abort frame 2).
  def server_options(owner, store, agent_id) do
    [
      agent: agent(owner, ["done"], []),
      agent_id: agent_id,
      namespace: @namespace,
      store: store,
      continuation:
        Map.merge(refs("server"), %{
          durability: :ephemeral,
          lease_ms: 60_000,
          expires_at: nil,
          deadline_at: nil,
          active_time_limit_ms: 30_000
        })
    ]
  end

  def generate(dir) do
    table = :published_continuation_fixture
    {:ok, _} = Store.ETS.start_link(table: table)
    store = Store.scoped({Store.ETS, table}, @namespace)
    owner = self()

    {root, config} = tree(owner, store)
    {:ok, %{status: :paused}} = ExAgent.run(root, "root task", continuation: config)
    {definition, opts} = sequence(owner, store)
    {:ok, %{status: :paused}} = Composition.run(definition, "input", opts)
    {definition, opts} = flow(owner, store)
    {:ok, %{status: :paused}} = Flow.run(definition, "input", opts)

    {:ok, server} =
      Server.start_link(server_options(owner, {BlockingCreate, {table, owner}}, "abort"))

    caller = Task.async(fn -> Server.chat(server, "go") end)
    receive do: ({:creating_record, _writer} -> :ok)
    :ok = Server.abort(server)
    {:error, _} = Task.await(caller)
    {:ok, %{status: :cancelled}} = Server.continuation(server)
    GenServer.stop(server)

    File.mkdir_p!(dir)

    for id <- @ids do
      {:ok, physical} = ExAgent.Continuation.Record.key({@namespace, :agent, id})
      [{^physical, bytes}] = :ets.lookup(table, physical)
      File.write!(Path.join(dir, id <> ".json"), bytes)
    end
  end

  defp composition_options(store, id),
    do: [
      continuation: %{
        store: store,
        id: id,
        policy: ref("policy"),
        durability: :ephemeral,
        expires_at: nil,
        lease_ms: 60_000
      },
      step_options: %{"B" => [permissions: ask()]}
    ]

  defp step(id, agent),
    do: %{
      id: id,
      agent: agent,
      definition: ref(id),
      policy: ref("policy"),
      model_ref: ref("model"),
      output_ref: ref("output"),
      model_codec: codec()
    }

  defp refs(id),
    do: %{
      definition: ref(id),
      policy: ref(id <> "-policy"),
      model_ref: ref("test"),
      model_codec: codec()
    }

  defp agent(owner, script, tools),
    do:
      ExAgent.new(
        model: %ExAgent.Models.Test{script: script},
        tools: Enum.map(tools, &tool(owner, &1))
      )

  defp tool(owner, name),
    do:
      Tool.new(
        name: name,
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, {:effect, name})
          "done"
        end
      )

  defp calls(pairs), do: {:tool_calls, Enum.map(pairs, fn {name, id} -> call(name, id) end)}
  defp call(name, id, args \\ %{}), do: %ToolCall{tool_name: name, tool_call_id: id, args: args}
end
