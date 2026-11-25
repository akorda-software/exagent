defmodule ExAgent.MemoryCapabilityTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Continuation, Memory, Message, Permissions, RunError, Store, UsageLimits}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.{Part, Request}
  alias ExAgent.Models.Test, as: TestModel

  setup do
    name = :"memory_cap_#{System.unique_integer([:positive])}"
    start_supervised!({ExAgent.Memory.ETS, name: name})
    {:ok, memory: {ExAgent.Memory.ETS, name}}
  end

  defp scope, do: fn ctx -> "user:" <> ctx.deps.user end

  defp seed(memory, files),
    do: {:ok, _} = Memory.update(memory, "user:1", fn _ -> {:ok, files} end)

  defmodule MemorySpy do
    def load(owner, scope) do
      send(owner, {:loaded_memory, scope})
      {:ok, 1, %{"/memories/note" => "local note"}}
    end

    def store(owner, _, _, _) do
      send(owner, :unexpected_write)
      {:error, :unexpected_write}
    end
  end

  test "a memory view reads its scope only after permission and tool-budget admission" do
    call = %Part.ToolCall{
      tool_name: "memory",
      tool_call_id: "read-note",
      args: %{"command" => "view", "path" => "/memories/note"}
    }

    model = %TestModel{script: [{:tool_calls, [call]}, "done"]}
    memory = Memory.capability({MemorySpy, self()}, scope: "private", read_only: true)
    agent = ExAgent.new(model: model, capabilities: [memory])

    assert {:ok, %{messages: denied}} =
             ExAgent.run(agent, "check", permissions: Permissions.new!(default: :deny))

    assert %Part.ToolReturn{status: :denied} =
             Enum.find(Message.parts(denied), &is_struct(&1, Part.ToolReturn))

    refute_received {:loaded_memory, _}

    limited = %{agent | usage_limits: %UsageLimits{tool_calls_limit: 0}}

    assert {:error, %RunError{reason: {:usage_limit_exceeded, :tool_calls, _}}} =
             ExAgent.run(limited, "check")

    refute_received {:loaded_memory, _}

    assert {:ok, %{messages: accepted, tool_calls: 1, request_count: 2}} =
             ExAgent.run(agent, "check")

    assert_received {:loaded_memory, "private"}

    [%Part.ToolReturn{content: text}] =
      Enum.filter(Message.parts(accepted), &is_struct(&1, Part.ToolReturn))

    assert text =~ "local note"
    refute_received :unexpected_write
  end

  for mode <- [:sync, :stream, :durable, Composition, Flow] do
    @tag mode: mode
    test "the default exposes notes only as an accounted tool return in #{mode}", %{
      memory: memory,
      mode: mode
    } do
      note = "note from another turn"
      path = "/memories/diet.md"
      seed(memory, %{path => note})
      owner = self()

      call = %Part.ToolCall{
        tool_name: "memory",
        tool_call_id: "lookup",
        args: %{"command" => "view", "path" => path}
      }

      model = %TestModel{
        script:
          for answer <- [{:tool_calls, [call]}, "ok"] do
            fn messages, _ ->
              send(owner, {:model_parts, Message.parts(messages)})
              answer
            end
          end
      }

      agent =
        ExAgent.new(model: model, capabilities: [Memory.capability(memory, scope: "user:1")])

      assert {:ok, result} = run_with_memory(mode, agent)

      assert_received {:model_parts, [%Part.User{content: "hi"}]}

      assert_received {:model_parts,
                       [
                         %Part.User{},
                         ^call,
                         %Part.ToolReturn{tool_call_id: "lookup", content: text}
                       ]}

      assert text =~ note
      assert %{status: :succeeded, tool_calls: 1, request_count: 2} = result
    end
  end

  defp run_with_memory(:sync, agent), do: ExAgent.run(agent, "hi")

  defp run_with_memory(:stream, agent) do
    assert {:result, result} =
             ExAgent.run_stream(agent, "hi", stream_text: true) |> Enum.to_list() |> List.last()

    {:ok, result}
  end

  defp run_with_memory(:durable, agent),
    do: ExAgent.run(agent, "hi", continuation: continuation("current", "2"))

  defp run_with_memory(workflow, agent) when workflow in [Composition, Flow] do
    config = continuation("workflow", "2")

    step =
      config
      |> Map.take([:definition, :policy, :model_ref, :model_codec])
      |> Map.merge(%{id: "notes", agent: agent, output_ref: %{"id" => "text", "version" => "1"}})

    opts = [id: "lookup", version: "1", steps: [step]]
    opts = if workflow == Flow, do: Keyword.put(opts, :kind, :parallel), else: opts

    workflow.run(workflow.new(opts), "hi",
      continuation: Map.drop(config, [:definition, :model_ref, :model_codec])
    )
  end

  defp continuation(id, version) do
    start_supervised!({Store.ETS, name: __MODULE__})

    %{
      id: id,
      store: Store.scoped({Store.ETS, __MODULE__}, "memory-upgrade"),
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      definition: %{"id" => "memory", "version" => version},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: ExAgent.PublishedContinuationFixture.codec()
    }
  end

  test "the previous definition resumes a pre-upgrade approval with its original preload and tool",
       %{memory: memory} do
    config = continuation("legacy", "1")
    # Frame3 captured with the omitted preload option before the default changed.
    record =
      File.read!(Path.expand("../fixtures/memory-preload-v3-dev.json", __DIR__))
      |> Jason.decode!()

    ExAgent.DelegationRuntimeFixture.import(__MODULE__, record)

    {:ok, _} =
      Memory.update(memory, "user", fn _ ->
        {:ok, %{"/memories/n" => "updated between attempts"}}
      end)

    trusted = Memory.capability(memory, scope: "user", preload: true)

    agent =
      ExAgent.new(model: observing(["already confirmed", "restored"]), capabilities: [trusted])

    assert {:ok, [request]} = Continuation.pending(config.store, config.id)

    assert {:ok, %{continuation: ref}} =
             Continuation.decide(config.store, request, :approve,
               actor: "host",
               authorize: fn a, _, _ -> {:ok, a} end
             )

    assert {:ok, %{output: "restored", tool_calls: 1, request_count: 2}} =
             ExAgent.resume(agent, ref,
               continuation: config,
               permissions: ExAgent.Permissions.new!(default: :ask)
             )

    assert_received {:request, [preload], ["memory"]}
    assert preload =~ "updated between attempts"
  end

  # A model that reports the system parts and offered tools of every request.
  defp observing(answers) do
    owner = self()

    script =
      for answer <- answers do
        fn [%Request{parts: parts} | _], info ->
          systems = for %Part.System{content: c} <- parts, do: c
          send(owner, {:request, systems, Enum.map(info.function_tools, & &1.name)})
          answer
        end
      end

    %TestModel{script: script}
  end

  describe "construction" do
    test "rejects unknown options, also inside :preload", %{memory: memory} do
      assert_raise ArgumentError,
                   ~r/unknown or duplicate Memory.capability options: \[:max\]/,
                   fn ->
                     Memory.capability(memory, scope: "s", max: 1)
                   end

      assert_raise ArgumentError,
                   ~r/unknown or duplicate Memory.capability :preload options: \[:budget\]/,
                   fn -> Memory.capability(memory, scope: "s", preload: [budget: 1]) end

      assert_raise ArgumentError, ~r/invalid Memory.capability :preload option :max_bytes/, fn ->
        Memory.capability(memory, scope: "s", preload: [max_bytes: 0])
      end

      assert_raise ArgumentError, ~r/invalid Memory.capability option :preload/, fn ->
        Memory.capability(memory, scope: "s", preload: :yes)
      end

      assert_raise ArgumentError,
                   ~r/missing required Memory.capability options: \[:scope\]/,
                   fn ->
                     Memory.capability(memory, [])
                   end

      assert_raise ArgumentError, ~r/invalid Memory.capability option :read_only/, fn ->
        Memory.capability(memory, scope: "s", read_only: :maybe)
      end
    end

    test "contributes the same tool as Memory.tool/2", %{memory: memory} do
      cap = Memory.capability(memory, scope: "s", read_only: true, name: "notes")
      agent = ExAgent.new(model: "test", capabilities: [cap])
      [tool] = agent.tools
      expected = Memory.tool(memory, scope: "s", read_only: true, name: "notes")

      assert ExAgent.Tool.definition(tool) == ExAgent.Tool.definition(expected)
    end
  end

  test "every run starts with the latest memory, outside the history", %{memory: memory} do
    seed(memory, %{"/memories/diet.md" => "vegetarian"})

    agent =
      ExAgent.new(
        model: observing(["one"]),
        instructions: "Base.",
        capabilities: [cap(memory, preload: true)]
      )

    assert {:ok, first} = ExAgent.run(agent, "hi", deps: %{user: "1"})
    assert_received {:request, ["Base.", preload], ["memory"]}
    assert preload =~ "loaded at the start of this turn"
    assert preload =~ ~s(<file path="/memories/diet.md">\nvegetarian\n</file>)

    # An edit between turns (here by the host) reaches the next run.
    seed(memory, %{"/memories/diet.md" => "vegan"})
    agent = %{agent | model: observing(["two"])}

    assert {:ok, second} =
             ExAgent.run(agent, "again", deps: %{user: "1"}, message_history: first.messages)

    assert_received {:request, ["Base.", preload], ["memory"]}
    assert preload =~ "vegan"
    refute preload =~ "vegetarian"
    refute inspect(second.messages) =~ "<memory>"
  end

  test "preload options apply and preload: false contributes only the tool", %{memory: memory} do
    seed(memory, %{"/memories/a.md" => String.duplicate("a", 200), "/memories/z.md" => "short"})

    capped = cap(memory, preload: [max_bytes: 200, priority_paths: ["/memories/z.md"]])
    agent = ExAgent.new(model: observing(["ok"]), capabilities: [capped])
    assert {:ok, _} = ExAgent.run(agent, "hi", deps: %{user: "1"})
    assert_received {:request, [preload], _}
    assert preload =~ "short"
    assert preload =~ "- /memories/a.md"

    agent = ExAgent.new(model: observing(["ok"]), capabilities: [cap(memory, preload: false)])
    assert {:ok, _} = ExAgent.run(agent, "hi", deps: %{user: "1"})
    assert_received {:request, [], ["memory"]}
  end

  test "a scope that cannot be resolved fails the run before any request", %{memory: memory} do
    agent = ExAgent.new(model: observing(["never"]), capabilities: [cap(memory, preload: true)])

    assert {:error,
            %ExAgent.RunError{
              reason:
                {:capability_failed, ExAgent.Memory.Capability, :instructions,
                 {:throw, {:memory_scope_failed, KeyError}}}
            }} = ExAgent.run(agent, "hi", deps: %{})

    refute_received {:request, _, _}
  end

  defmodule Unavailable do
    @behaviour ExAgent.Memory
    @impl true
    def load(_config, _scope), do: {:error, :down}
    @impl true
    def store(_config, _scope, _expected, _files), do: {:error, :down}
  end

  test "a backend load failure degrades to a notice and telemetry" do
    ref = make_ref()
    owner = self()

    :telemetry.attach(
      "memory-cap-#{inspect(ref)}",
      [:exagent, :memory, :command],
      &__MODULE__.forward/4,
      {owner, ref}
    )

    on_exit(fn -> :telemetry.detach("memory-cap-#{inspect(ref)}") end)

    agent =
      ExAgent.new(
        model: observing(["fine"]),
        capabilities: [cap({Unavailable, nil}, preload: true)]
      )

    assert {:ok, %{output: "fine"}} = ExAgent.run(agent, "hi", deps: %{user: "1"})
    assert_received {:request, [notice], ["memory"]}
    assert notice =~ "could not be loaded"
    assert_received {^ref, %{command: :preload, status: :unavailable}}
  end

  def forward(_event, _measurements, meta, {owner, ref}), do: send(owner, {ref, meta})

  defp cap(memory, opts), do: Memory.capability(memory, [scope: scope()] ++ opts)
end
