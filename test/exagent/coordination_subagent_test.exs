defmodule ExAgent.CoordinationSubagentTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Continuation, Coordination, Message, RunError, Store, Toolset}
  alias ExAgent.Continuation.Frame
  alias ExAgent.Message.Part.{ToolCall, ToolReturn, User}
  alias ExAgent.Models.ReqLLMEnvelope, as: Envelope
  alias ExAgent.Models.Test

  test "one strict schema describes the catalog and dispatches only the selected specialist" do
    owner = self()
    args = %{agent: "builder", prompt: "the builder's task"}

    builder = fn ctx, original ->
      send(owner, {:builder, ctx.deps, original})
      specialist_model(owner, :built, "from builder")
    end

    tool =
      Coordination.subagent_tool([
        [
          id: "indexed-0",
          description: "Look up records",
          agent: specialist_model(owner, :static, "from static")
        ],
        %{
          id: "builder",
          description: "Work with the current tenant",
          agent: builder,
          history: :transcript
        }
      ])

    schema = %{
      "type" => "object",
      "properties" => %{
        "agent" => %{"type" => "string", "enum" => ["indexed-0", "builder"]},
        "prompt" => %{"type" => "string"}
      },
      "required" => ["agent", "prompt"],
      "additionalProperties" => false
    }

    assert tool.name == "subagent"
    assert tool.max_retries == 1
    assert tool.result_schema == nil
    assert tool.description =~ "indexed-0: Look up records"
    assert tool.description =~ "builder: Work with the current tenant"
    assert tool.parameters_json_schema == schema
    assert Envelope.strict?(Envelope.wrap(schema))

    parent =
      parent(tool, [
        {:tool_calls,
         [call(tool.name, %{"agent" => "indexed-0", "prompt" => "the lookup"}, "1")]},
        {:tool_calls, [call(tool.name, args, "2")]},
        "parent finished"
      ])

    assert {:ok, %{output: "parent finished", request_count: 5, messages: messages}} =
             ExAgent.run(parent, "parent context", deps: %{tenant: "a"})

    assert Enum.map(returns(messages), & &1.content) == ["from static", "from builder"]
    assert_received {:specialist, :static, "the lookup"}
    assert_received {:builder, %{tenant: "a"}, ^args}
    assert_received {:specialist, :built, view}
    assert view =~ "parent context"
    assert String.ends_with?(view, "the builder's task")
  end

  test "an unknown specialist produces a retry and only the corrected call runs a child" do
    tool = Coordination.subagent_tool([entry(specialist_model(self(), :known, "result"))])
    args = %{"agent" => "missing", "prompt" => "work"}
    assert {:retry, message} = tool.call.(%{}, args)
    assert message =~ "listed specialist"

    parent =
      parent(tool, [
        {:tool_calls, [call(tool.name, args, "wrong")]},
        {:tool_calls, [call(tool.name, %{args | "agent" => "worker"}, "corrected")]},
        "done"
      ])

    assert {:ok, %{output: "done", request_count: 4, messages: messages}} =
             ExAgent.run(parent, "work")

    assert [
             %ToolReturn{status: :validation_error, tool_call_id: "wrong"},
             %ToolReturn{status: :succeeded, tool_call_id: "corrected", content: "result"}
           ] = returns(messages)

    assert_received {:specialist, :known, "work"}
    refute_received {:specialist, _, _}
  end

  test "catalog constraints and tool options are checked at construction" do
    agent = ExAgent.new(model: "test")
    base = entry(agent)

    max = for index <- 1..32, do: %{base | id: "worker-#{index}"}

    tool =
      Coordination.subagent_tool(max,
        name: "dispatch",
        description: "Pick a worker.",
        max_retries: 0
      )

    assert tool.name == "dispatch"
    assert tool.max_retries == 0
    assert String.starts_with?(tool.description, "Pick a worker.")
    assert tool.parameters_json_schema["properties"]["agent"]["enum"] == Enum.map(max, & &1.id)

    assert %ExAgent.Tool{} = Coordination.subagent_tool([%{base | id: String.duplicate("a", 64)}])
    assert [%ExAgent.Tool{name: "worker"}] = Toolset.rename([tool], %{"dispatch" => "worker"})

    for invalid <- [[], max ++ [base], %{}, [base | :tail]] do
      assert_raise ArgumentError, ~r/1 to 32 specialists/, fn ->
        Coordination.subagent_tool(invalid)
      end
    end

    assert_raise ArgumentError, ~r/distinct specialist IDs/, fn ->
      Coordination.subagent_tool([base, Map.to_list(base)])
    end

    for id <- ["", "Upper", "dot.id", "él", "end\n", String.duplicate("a", 65), :worker] do
      assert_raise ArgumentError, ~r/option :id/, fn ->
        Coordination.subagent_tool([%{base | id: id}])
      end
    end

    for {invalid, diagnostic} <- [
          {Map.delete(base, :description), ~r/missing required.*:description/},
          {%{base | description: ""}, ~r/option :description/},
          {%{base | agent: fn -> agent end}, ~r/function of arity 2/},
          {Map.put(base, :history, :fork), ~r/option :history/},
          {Map.put(base, :max_depth, 0), ~r/option :max_depth/},
          {Map.put(base, :permissions, :allow), ~r/option :permissions/}
        ] do
      assert_raise ArgumentError, diagnostic, fn -> Coordination.subagent_tool([invalid]) end
    end

    for key <- [:continuation, :result_schema] do
      assert_raise ArgumentError, ~r/unknown.*#{key}/, fn ->
        Coordination.subagent_tool([base], [{key, %{}}])
      end
    end
  end

  test "the specialist depth limit reaches its scope and refuses a further child" do
    leaf = specialist_model(self(), :blocked, "unused")
    delegate = Coordination.delegation_tool(leaf)
    owner = self()

    bounded =
      parent(delegate, [
        {:tool_calls, [call(delegate.name, %{"prompt" => "forward"}, "nested")]},
        fn messages, _ ->
          send(owner, {:nested, returns(messages)})
          "bounded"
        end
      ])

    tool = Coordination.subagent_tool([Map.put(entry(bounded), :max_depth, 1)])

    agent =
      parent(tool, [
        {:tool_calls, [call(tool.name, %{"agent" => "worker", "prompt" => "go"}, "1")]},
        "done"
      ])

    assert {:ok, %{output: "done", request_count: 4}} = ExAgent.run(agent, "start")
    assert_received {:nested, [%ToolReturn{status: :tool_error, content: message}]}
    assert message =~ "depth limit (1)"
    refute_received {:specialist, :blocked, _}
  end

  test "continuation admission refuses a specialist tool before any model request" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "volatile-specialists")
    child = specialist_model(self(), :child, "unused")
    owner = self()

    ref = %{"id" => "root", "version" => "1"}

    config = %{
      id: "durable",
      store: store,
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

    for tool <- [
          Coordination.subagent_tool([entry(child)]),
          Coordination.delegation_tool(child, max_depth: 1),
          Coordination.delegation_tool(child, history: :transcript)
        ] do
      agent =
        parent(tool, [
          fn _, _ ->
            send(owner, :root_requested)
            "unexpected"
          end
        ])

      assert {:error, :tool_continuation_binding_required} = Frame.fingerprint(tool)

      assert {:error,
              %RunError{reason: :tool_continuation_binding_required, partial: %{request_count: 0}}} =
               ExAgent.run(agent, "go", continuation: config)

      assert {:error, :not_found} = Continuation.get(store, config.id)
    end

    refute_received :root_requested
    refute_received {:specialist, _, _}
  end

  defp entry(agent), do: %{id: "worker", description: "Run the subtask", agent: agent}

  defp specialist_model(owner, id, output) do
    model = %Test{
      script: [
        fn messages, _ ->
          [%User{content: prompt}] = Message.parts(messages)
          send(owner, {:specialist, id, prompt})
          output
        end
      ]
    }

    ExAgent.new(model: model)
  end

  defp parent(tool, script), do: ExAgent.new(model: %Test{script: script}, tools: [tool])
  defp call(name, args, id), do: %ToolCall{tool_name: name, tool_call_id: id, args: args}
  defp returns(messages), do: Enum.filter(Message.parts(messages), &is_struct(&1, ToolReturn))
end
