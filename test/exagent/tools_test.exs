defmodule ExAgent.ToolsTest do
  use ExUnit.Case, async: true

  alias ExAgent.{RunContext, Tool}
  alias ExAgent.Message.Part
  alias ExAgent.Test.SampleTools

  defmodule SharedTools do
    defmacro __using__(_opts) do
      quote do
        use ExAgent.Tools

        deftool scale(ctx, value :: integer()) when value <= ctx.deps.limit do
          ctx.deps.factor * value
        end

        tool_plain(double(value :: integer()), do: 2 * value)
      end
    end
  end

  test "a host macro can define tools with hygienic parameters in guards and bodies" do
    defmodule GeneratedTools do
      use SharedTools
    end

    ctx = %RunContext{deps: %{limit: 5, factor: 3}}
    assert GeneratedTools.tool(:scale).call.(ctx, %{"value" => 4}) == 12
    assert GeneratedTools.tool(:double).call.(%{"value" => 5}) == 10
  end

  test "tool macros diagnose defaults and patterns while compiling the declaration" do
    for signature <- [
          ~S|tool_plain read(value \\ 3)|,
          "tool_plain read(%{a: x} :: map())",
          ~S|deftool read(_ctx, value :: integer() \\ 3)|,
          "deftool read(%{deps: deps}, value)"
        ] do
      declaration = Code.string_to_quoted!(signature <> ", do: :ok")

      module =
        quote do
          defmodule InvalidToolParameters do
            use ExAgent.Tools
            unquote(declaration)
          end
        end

      assert_raise ArgumentError, ~r/Tool\.new/, fn -> Code.compile_quoted(module) end
    end
  end

  defmodule GuardedTools do
    use ExAgent.Tools

    tool_plain percentage(value :: integer()) when value in 1..5 do
      send(__MODULE__, {:percentage, value})
      20 * value
    end

    deftool within_limit(ctx, value :: integer()) when value <= ctx.deps.limit do
      value
    end
  end

  test "tool_plain respects the guard on direct and model calls" do
    Process.register(self(), GuardedTools)
    assert GuardedTools.percentage(3) == 60
    assert_receive {:percentage, 3}
    assert_raise FunctionClauseError, fn -> GuardedTools.percentage(6) end

    run = fn value ->
      call = %Part.ToolCall{tool_name: "percentage", tool_call_id: "rate", args: %{value: value}}
      model = %ExAgent.Models.Test{script: [{:tool_calls, [call]}, "done"]}
      ExAgent.run(ExAgent.new(model: model, tools: [GuardedTools.tool(:percentage)]), "rate")
    end

    assert {:ok, result} = run.(3)

    assert %Part.ToolReturn{status: :succeeded, content: 60} =
             find_part(result.messages, Part.ToolReturn)

    assert_receive {:percentage, 3}

    assert {:error, %ExAgent.RunError{reason: {:tool_execution_failed, "percentage", _}}} =
             run.(6)

    refute_received {:percentage, _}
  end

  test "deftool guards can use both the run context and a parameter" do
    tool = GuardedTools.tool(:within_limit)
    ctx = %RunContext{deps: %{limit: 3}}
    assert tool.call.(ctx, %{"value" => 3}) == 3
    assert_raise FunctionClauseError, fn -> tool.call.(ctx, %{"value" => 4}) end
  end

  test "deftool options preserve the typed function and declare execution controls" do
    [{module, _}] =
      Code.compile_string("""
      defmodule #{inspect(__MODULE__)}.DeclaredTools do
        use ExAgent.Tools

        @doc "Read an inventory level."
        deftool stock(ctx, sku :: String.t()), effect: :read do
          Map.fetch!(ctx.deps, sku)
        end

        deftool wait(_ctx), requires_deferral: true do
          {:defer, %{}}
        end
      end
      """)

    assert [
             %Tool{name: "stock", description: "Read an inventory level.", effect: :read} = read,
             %Tool{name: "wait", effect: :write, requires_deferral: true}
           ] = module.tools()

    assert read.requires_deferral == false
    assert read.call.(%RunContext{deps: %{"sku" => 3}}, %{"sku" => "sku"}) == 3

    tool_call = %Part.ToolCall{tool_name: "wait", tool_call_id: "wait", args: %{}}
    model = %ExAgent.Models.Test{script: [{:tool_calls, [tool_call]}]}
    agent = ExAgent.new(model: model, tools: module.tools())

    assert {:error, %ExAgent.RunError{reason: {:tool_requires_deferral, "wait"}}} =
             ExAgent.run(agent, "wait")
  end

  test "deftool rejects invalid execution options while compiling" do
    for {opts, expectation} <- [
          {"effect: :external", ~r/invalid Tool option :effect/},
          {"requires_deferral: :yes", ~r/invalid Tool option :requires_deferral/},
          {"effect: :read, effect: :write", ~r/unknown or duplicate deftool options/},
          {"unknown_option: true", ~r/unknown or duplicate deftool options/}
        ] do
      assert_raise ArgumentError, expectation, fn ->
        Code.compile_string("""
        defmodule #{inspect(__MODULE__)}.InvalidDeclaration do
          use ExAgent.Tools
          deftool read(_ctx), #{opts} do
            :ok
          end
        end
        """)
      end
    end
  end

  defmodule ContextTools do
    use ExAgent.Tools

    deftool rate(ctx, value :: 1..5) do
      send(ctx.deps.observer, {:rated, value})
      value
    end

    deftool quote_order(ctx, order :: %{quantity: pos_integer(), sku: String.t()}) do
      send(ctx.deps.observer, {:quoted, order})
      "quoted"
    end

    deftool quote_total(ctx, quantity :: integer(), fee :: integer()) do
      send(ctx.deps.observer, {:macro_context, ctx, quantity, fee})
      {:ok, %{"tenant" => ctx.deps.tenant, "total" => ctx.deps.unit_price * quantity + fee}}
    end

    deftool total(ctx, values :: list(integer())) do
      send(ctx.deps.observer, {:total_called, values})
      {:ok, Enum.sum(values)}
    end

    deftool submit(ctx, ids :: nonempty_list(pos_integer()) | nil) do
      send(ctx.deps.observer, {:submitted, ids})
      "accepted"
    end
  end

  describe "tools/0 (macro-defined)" do
    test "in-memory tools retain their declared descriptions for discovery" do
      defmodule InlineCatalogue do
        use ExAgent.Tools

        @doc " Convert kilometres to metres. "
        tool_plain(convert_a(value :: integer()), do: value * 1000)

        @doc false
        tool_plain(convert_b(value :: integer()), do: value)

        tool_plain(convert_c(value :: integer()), do: value)
      end

      tools = InlineCatalogue.tools()

      assert Enum.map(tools, &Tool.definition(&1).description) == [
               "Convert kilometres to metres.",
               nil,
               nil
             ]

      search = ExAgent.Tool.Search.new(deferred: tools)
      [lookup | _] = ExAgent.Tool.Search.tools(search)
      assert %{"tools" => [%{"name" => "convert_a"}]} = lookup.call.(%{"query" => "kilometres"})
    end

    test "tool metadata from previously compiled modules still reads documentation" do
      meta = %{
        name: "add",
        function: :add,
        arity: 2,
        args: [:a, :b],
        takes_ctx: false,
        parameters_json_schema: %{type: "object"}
      }

      assert Tool.definition(ExAgent.Tools.build(SampleTools, meta)).description ==
               "Add two numbers."
    end

    test "returns Tool structs with derived schemas and descriptions" do
      tools = SampleTools.tools()
      names = Enum.map(tools, & &1.name)
      assert names == ["get_weather", "add", "ping"]

      weather = SampleTools.tool(:get_weather)
      assert %Tool{} = weather
      assert weather.description == "Get the weather for a city."
      assert weather.takes_ctx == true

      assert weather.parameters_json_schema == %{
               type: "object",
               properties: %{"city" => %{type: "string"}, "days" => %{type: "integer"}},
               required: ["city", "days"]
             }

      add = SampleTools.tool(:add)
      assert add.takes_ctx == false

      assert add.parameters_json_schema.properties == %{
               "a" => %{type: "integer"},
               "b" => %{type: "integer"}
             }

      assert SampleTools.tool(:ping).parameters_json_schema == %{
               type: "object",
               properties: %{},
               required: []
             }
    end
  end

  describe "call closure" do
    test "maps string-keyed args to positional, with ctx" do
      quote = ContextTools.tool(:quote_total)
      ctx = %RunContext{deps: %{observer: self(), tenant: "direct", unit_price: 7}}

      assert quote.call.(ctx, %{"quantity" => 3, "fee" => 2}) ==
               {:ok, %{"tenant" => "direct", "total" => 23}}

      assert_receive {:macro_context, ^ctx, 3, 2}
    end

    test "plain tool maps args without ctx" do
      add = SampleTools.tool(:add)
      assert add.call.(%{"a" => 2, "b" => 3}) == {:ok, 5}
    end

    test "the real function is still callable directly" do
      assert SampleTools.add(2, 3) == {:ok, 5}
    end
  end

  describe "integration with the agent loop" do
    test "a nullable nonempty list validates the batch before calling the tool" do
      for {ids, status} <- [
            {[], :validation_error},
            {"x", :validation_error},
            {[0], :validation_error},
            {[3], :succeeded},
            {nil, :succeeded}
          ] do
        call = %Part.ToolCall{tool_name: "submit", tool_call_id: "batch", args: %{"ids" => ids}}
        model = %ExAgent.Models.Test{script: [{:tool_calls, [call]}, "done"]}
        agent = ExAgent.new(model: model, tools: [ContextTools.tool(:submit)])
        assert {:ok, result} = ExAgent.run(agent, "submit", deps: %{observer: self()})
        assert %Part.ToolReturn{status: ^status} = find_part(result.new_messages, Part.ToolReturn)
      end

      assert_received {:submitted, [3]}
      assert_received {:submitted, nil}
      refute_received {:submitted, _}
    end

    test "a tool with a literal map argument runs only for a valid order" do
      valid = %{"quantity" => 2, "sku" => "A", "unit" => "box"}

      calls =
        for {id, order} <- [{"incomplete", %{"quantity" => 0}}, {"complete", valid}] do
          {:tool_calls,
           [%Part.ToolCall{tool_name: "quote_order", tool_call_id: id, args: %{"order" => order}}]}
        end

      model = %ExAgent.Models.Test{script: calls ++ ["done"]}
      agent = ExAgent.new(model: model, tools: [ContextTools.tool(:quote_order)])
      assert {:ok, result} = ExAgent.run(agent, "quote", deps: %{observer: self()})
      returns = for msg <- result.new_messages, %Part.ToolReturn{} = part <- msg.parts, do: part

      assert [
               %{tool_call_id: "incomplete", status: :validation_error},
               %{tool_call_id: "complete", status: :succeeded, content: "quoted"}
             ] = returns

      assert_received {:quoted, ^valid}
      refute_received {:quoted, _}
    end

    test "a range annotation lets the model correct a rating before the tool runs" do
      call = fn value, id ->
        {:tool_calls,
         [%Part.ToolCall{tool_name: "rate", tool_call_id: id, args: %{"value" => value}}]}
      end

      model = %ExAgent.Models.Test{script: [call.(6, "outside"), call.(3, "inside"), "done"]}
      agent = ExAgent.new(model: model, tools: [ContextTools.tool(:rate)])
      assert {:ok, result} = ExAgent.run(agent, "rate", deps: %{observer: self()})

      returns = for msg <- result.messages, %Part.ToolReturn{} = part <- msg.parts, do: part

      assert [
               %{tool_call_id: "outside", status: :validation_error},
               %{tool_call_id: "inside", status: :succeeded, content: 3}
             ] = returns

      assert_received {:rated, 3}
      refute_received {:rated, _}
    end

    test "a list argument can be corrected before the callback runs" do
      model = %ExAgent.Models.Test{
        script: [
          {:tool_calls,
           [%Part.ToolCall{tool_name: "total", tool_call_id: "bad", args: %{values: "oops"}}]},
          {:tool_calls,
           [%Part.ToolCall{tool_name: "total", tool_call_id: "good", args: %{values: [1, 2]}}]},
          "done"
        ]
      }

      agent = ExAgent.new(model: model, tools: [ContextTools.tool(:total)])
      assert {:ok, result} = ExAgent.run(agent, "sum", deps: %{observer: self()})

      returns =
        for message <- result.messages, %Part.ToolReturn{} = part <- message.parts, do: part

      assert [
               %{tool_call_id: "bad", status: :validation_error},
               %{tool_call_id: "good", status: :succeeded, content: 3}
             ] = returns

      assert_received {:total_called, [1, 2]}
      refute_received {:total_called, _}
    end

    test "agent executes a macro-defined tool, then finalizes" do
      model = %ExAgent.Models.Test{
        script: [
          {:tool_calls, [%Part.ToolCall{tool_name: "add", args: ~s({"a":2,"b":40})}]},
          "the sum is ready"
        ]
      }

      agent = ExAgent.new(model: model, tools: SampleTools.tools())

      assert {:ok, %{output: "the sum is ready", messages: messages}} = ExAgent.run(agent, "add")

      assert %Part.ToolReturn{tool_name: "add", content: 42} =
               find_part(messages, ExAgent.Message.Part.ToolReturn)
    end

    test "deftool with ctx receives the RunContext" do
      quote = ContextTools.tool(:quote_total)

      model = %ExAgent.Models.Test{
        script: [
          {:tool_calls,
           [
             %Part.ToolCall{
               tool_name: "quote_total",
               tool_call_id: "quote-ctx",
               args: ~s({"quantity":4,"fee":3})
             }
           ]},
          fn messages, _params ->
            %Part.ToolReturn{content: %{"tenant" => tenant, "total" => total}} =
              find_part(messages, Part.ToolReturn)

            "#{tenant}: #{total}"
          end
        ]
      }

      deps = %{observer: self(), tenant: "loop", unit_price: 11}
      agent = ExAgent.new(model: model, tools: [quote])
      assert {:ok, %{output: "loop: 47"} = result} = ExAgent.run(agent, "quote", deps: deps)

      assert_receive {:macro_context, ctx, 4, 3}
      assert ctx.deps == deps
      assert ctx.run_id == result.run_id
      assert ctx.tool_call_id == "quote-ctx"
      assert ctx.tool_name == "quote_total"
      assert ctx.run_step == 1

      assert %Part.ToolReturn{
               tool_call_id: "quote-ctx",
               status: :succeeded,
               content: %{"tenant" => "loop", "total" => 47}
             } = find_part(result.messages, Part.ToolReturn)
    end
  end

  defp find_part(messages, mod) do
    matcher = fn
      %struct{} = part -> if struct == mod, do: part, else: nil
      _ -> nil
    end

    Enum.find_value(messages, fn
      %ExAgent.Message.Request{parts: parts} -> Enum.find_value(parts, matcher)
      %ExAgent.Message.Response{parts: parts} -> Enum.find_value(parts, matcher)
      _ -> nil
    end)
  end
end
