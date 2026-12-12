defmodule ExAgent.ContinuationCapabilitiesTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Classifier, Continuation, Coordination, Guardrail, Store, Tool}
  alias ExAgent.Continuation.Capabilities
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.Test

  defmodule ClassifierAdapter do
    @behaviour Classifier
    defstruct []

    @impl true
    def identity(_), do: {"local", "classifier"}

    @impl true
    def classify(_, _, _), do: raise("the delegate must never dispatch")
  end

  test "the guide lists a single recovery path for a lost Flow model request" do
    support = File.read!(Path.expand("../../docs/guides/support.md", __DIR__))
    assert [_] = Regex.scan(~r/^\| Retry a lost Flow model request \|/m, support)
  end

  test "the Broadway recipe treats missing schema as a permanent admission failure" do
    guide =
      File.read!(Path.expand("../../docs/guides/recipes/framework-integrations.md", __DIR__))

    [_, source] = String.split(guide, "defmodule MyApp.Ingest do", parts: 2)
    [snippet, _] = String.split(source, "```", parts: 2)

    [branch] =
      Regex.run(~r/when reason in \[[^\]]*\] ->\s*Message\.failed\(message, reason\)/s, snippet)

    assert branch =~ ":missing_exagent_jobs_table"
    assert branch =~ ":jobs_migration_required"
  end

  test "the ReqLLM main canary can be run directly" do
    path = Path.expand("../../bin/check-req-llm-main", __DIR__)
    # Checkouts honor the umask, so only the owner execute bit is guaranteed.
    assert Bitwise.band(File.stat!(path).mode, 0o100) == 0o100
    assert {help, 0} = System.cmd(path, ["--help"])
    assert help =~ "Usage:"
  end

  test "a static delegate with an unsupported guard leaves no claim to recover" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "delegate-guard")
    owner = self()

    classifier =
      Classifier.new(
        adapter: %ClassifierAdapter{},
        labels: %{"yes" => "Allowed", "no" => "Denied"}
      )

    guards = [
      Guardrail.stream("child-stream", fn _ -> :ok end),
      Classifier.guardrail(classifier, :output, "child-classifier", allow: ["yes"])
    ]

    for guard <- guards do
      config = continuation(store, "static-#{guard.stage}")
      child = ExAgent.new(model: %Test{script: ["child"]}, capabilities: [guard])
      agent = parent(child, config, owner)

      feature = if guard.stage == :stream, do: :stream_guard, else: :classifier_guard
      assert {:error, reason} = Capabilities.check(feature, :agent_delegate, guard.stage)

      assert {:error, %{reason: ^reason, partial: %{request_count: 0}}} =
               ExAgent.run(agent, "go", continuation: config)

      assert {:error, :not_found} = Continuation.get(store, config.id)
      refute_received :parent_dispatched
    end
  end

  test "a builder that returns a guarded delegate records a refusal and finishes the parent" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "delegate-guard")
    config = continuation(store, "builder")
    guard = Guardrail.stream("child-stream", fn _ -> :ok end)
    child = ExAgent.new(model: %Test{script: ["child"]}, capabilities: [guard])
    owner = self()

    agent =
      parent(
        fn _, _ ->
          send(owner, :built_delegate)
          child
        end,
        config,
        owner
      )

    assert {:ok, %{output: "parent finished", request_count: 2, messages: messages}} =
             ExAgent.run(agent, "go", continuation: config)

    assert [%{status: :not_executed, content: diagnostic}] =
             for(
               message <- messages,
               %ExAgent.Message.Part.ToolReturn{} = part <- message.parts,
               do: part
             )

    assert diagnostic =~ "agent_continuation_delegate"
    assert_received :built_delegate
    refute_received :built_delegate
    assert {:ok, %{status: :completed, lease_until: nil}} = Continuation.get(store, config.id)
  end

  test "a heap kill releases the C7 claim with an uncertain write and a confirmed sibling" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "heap-write")
    config = continuation(store, "write")
    owner = self()
    sibling = Tool.new(name: "keep", call: fn _, _ -> "confirmed" end)

    capped =
      Tool.new(
        name: "write",
        effect: :write,
        max_heap_bytes: 1_048_576,
        call: fn _, _ ->
          send(owner, {:write_dispatched, self()})
          data = :binary.copy(<<0>>, 8 * 1_024 * 1_024)
          :erlang.garbage_collect()
          byte_size(data)
        end
      )

    calls =
      for name <- ["write", "keep"], do: %ToolCall{tool_name: name, tool_call_id: name, args: %{}}

    agent = ExAgent.new(model: %Test{script: [{:tool_calls, calls}]}, tools: [capped, sibling])

    assert {:error, %{reason: {:tool_execution_failed, "write", {:exit, :killed}}}} =
             ExAgent.run(agent, "go", continuation: config)

    assert_received {:write_dispatched, pid}
    refute Process.alive?(pid)

    assert {:ok, %{status: :uncertain, lease_until: nil, effects: effects}} =
             Continuation.get(store, config.id)

    assert %{status: :succeeded} = Enum.find(effects, &(&1.tool_name == "keep"))
    assert %{effect: :write, state: :uncertain} = Enum.find(effects, &(&1.tool_name == "write"))
  end

  test "the published C7 table lists the admission matrix in frame order" do
    support = File.read!(Path.expand("../../docs/guides/support.md", __DIR__))
    [_, section] = String.split(support, "## Persistent execution by frame\n", parts: 2)
    [table | _] = String.split(section, "\n## ", parts: 2)

    [header, _separator | rows] =
      table
      |> String.split("\n")
      |> Enum.filter(&String.starts_with?(&1, "|"))

    assert header ==
             "| Capability | Agent and Server (Frame 3) | Agent delegate (Frame 3) | Composition (Frame 10) | Flow (Frame 11) |"

    expected =
      Map.new(Capabilities.rows(), fn {feature, label, allowed, _} ->
        cells =
          for frame <- [:agent, :agent_delegate, :composition, :flow],
              do: if(frame in allowed, do: "Yes", else: "No")

        {feature, "| " <> Enum.join([label | cells], " | ") <> " |"}
      end)

    ordered = Enum.map(Capabilities.rows(), fn {feature, _, _, _} -> expected[feature] end)
    assert rows == ordered
  end

  test "output overrides are refused in every continuation frame" do
    reason = {:unsupported, :continuation_output_override}

    assert {:output_override, _, [], ^reason} =
             List.keyfind(Capabilities.rows(), :output_override, 0)

    for frame <- [:agent, :agent_delegate, :composition, :flow] do
      assert {:error, ^reason} = Capabilities.check(:output_override, frame)
    end
  end

  test "delegation depth limits are refused in every continuation frame" do
    reason = {:unsupported, :continuation_max_depth}

    assert {:max_depth, _, [], ^reason} = List.keyfind(Capabilities.rows(), :max_depth, 0)

    for frame <- [:agent, :agent_delegate, :composition, :flow] do
      assert {:error, ^reason} = Capabilities.check(:max_depth, frame)
    end
  end

  test "provider-constrained function tools are admitted in Frame 3" do
    reason = {:unsupported, :continuation_strict_tools}

    assert {:strict_tools, _, [:agent, :agent_delegate], ^reason} =
             List.keyfind(Capabilities.rows(), :strict_tools, 0)

    for frame <- [:agent, :agent_delegate],
        do: assert(:ok = Capabilities.check(:strict_tools, frame))

    for frame <- [:composition, :flow],
        do: assert({:error, ^reason} = Capabilities.check(:strict_tools, frame))
  end

  defp parent(delegate, config, owner) do
    leaf = Map.take(config, [:policy, :model_ref, :model_codec])
    leaf = Map.put(leaf, :definition, %{"id" => "child", "version" => "1"})
    tool = Coordination.delegation_tool(delegate, name: "sub", continuation: leaf)
    call = %ToolCall{tool_name: "sub", tool_call_id: "sub", args: %{"prompt" => "go"}}

    first = fn _, _ ->
      send(owner, :parent_dispatched)
      {:tool_calls, [call]}
    end

    ExAgent.new(model: %Test{script: [first, "parent finished"]}, tools: [tool])
  end

  defp continuation(store, id) do
    ref = %{"id" => "parent", "version" => "1"}

    %{
      store: store,
      id: id,
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end
end
