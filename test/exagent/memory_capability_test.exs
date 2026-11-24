defmodule ExAgent.MemoryCapabilityTest do
  # K4: Memory.capability/2 contributes the memory tool and renders the scope
  # as instructions once per run attempt, never into the history.
  use ExUnit.Case, async: true

  alias ExAgent.Memory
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
      ExAgent.new(model: observing(["one"]), instructions: "Base.", capabilities: [cap(memory)])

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
    agent = ExAgent.new(model: observing(["never"]), capabilities: [cap(memory)])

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

    agent = ExAgent.new(model: observing(["fine"]), capabilities: [cap({Unavailable, nil})])

    assert {:ok, %{output: "fine"}} = ExAgent.run(agent, "hi", deps: %{user: "1"})
    assert_received {:request, [notice], ["memory"]}
    assert notice =~ "could not be loaded"
    assert_received {^ref, %{command: :preload, status: :unavailable}}
  end

  def forward(_event, _measurements, meta, {owner, ref}), do: send(owner, {ref, meta})

  defp cap(memory, opts \\ []), do: Memory.capability(memory, [scope: scope()] ++ opts)
end
