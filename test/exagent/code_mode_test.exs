defmodule ExAgent.Tool.CodeModeTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Guardrail, Permissions, RunError, Tool, UsageLimits}
  alias ExAgent.Message.{Part, Request, Usage}
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Tool.CodeMode

  defmodule HideTool do
    use ExAgent.Capability

    @impl true
    def before_model_request(_cap, req, _ctx) do
      {:ok, %{req | tools: Enum.reject(req.tools, &(&1.name == "hidden"))}}
    end
  end

  defmodule TransformTool do
    use ExAgent.Capability

    @impl true
    def before_tool_call(_cap, %{tool_name: "read", args: args} = call, _ctx),
      do: {:ok, %{call | args: Map.put(args, "id", 2)}}

    def before_tool_call(_cap, call, _ctx), do: {:ok, call}

    @impl true
    def after_tool_call(_cap, %{tool_name: "read", status: :succeeded} = part, _call, _ctx),
      do: {:ok, %{part | content: %{"safe" => part.content}}}

    def after_tool_call(_cap, part, _call, _ctx), do: {:ok, part}
  end

  defmodule GrowAfterReturn do
    use ExAgent.Capability

    @impl true
    def after_tool_call(_cap, part, _call, _ctx) do
      data = :binary.copy(<<0>>, 8 * 1_024 * 1_024)
      :erlang.garbage_collect()
      {:ok, %{part | content: byte_size(data)}}
    end
  end

  defp tool(name, callback, opts \\ []) do
    Tool.new([name: name, takes_ctx: false, call: callback] ++ opts)
  end

  defp program_call(steps) do
    %Part.ToolCall{
      tool_name: "run_tool_program",
      tool_call_id: "program",
      args: %{"calls" => steps}
    }
  end

  defp step(name, args \\ %{}), do: %{"tool" => name, "args" => args}

  defp agent(tools, steps, opts \\ []) do
    {usage, opts} = Keyword.pop(opts, :usage, :unknown)
    {mode_opts, opts} = Keyword.pop(opts, :mode, [])
    {caps, opts} = Keyword.pop(opts, :capabilities, [])
    {names, mode_opts} = Keyword.pop(mode_opts, :tools, Enum.map(tools, & &1.name))
    mode = CodeMode.new([tools: names] ++ mode_opts)
    model = %TestModel{script: [{:tool_calls, [program_call(steps)]}, "done"], usage: usage}
    ExAgent.new([model: model, tools: tools, capabilities: [mode | caps]] ++ opts)
  end

  defp returns(result) do
    for %Request{parts: parts} <- result.messages,
        %Part.ToolReturn{} = part <- parts,
        do: {part.tool_name, part.status, part.content}
  end

  test "runs sequential calls with references in one model turn and counts every call" do
    test = self()

    source =
      tool(
        "lookup",
        fn _ ->
          {:ok, %{records: [%{id: 7}]}, %Usage{input_tokens: 3, output_tokens: 1}}
        end,
        effect: :read
      )

    target =
      tool("summarize", fn args ->
        send(test, {:arguments, args})
        "accepted"
      end)

    steps = [
      step("lookup"),
      step("summarize", %{"limit" => 2})
      |> Map.put("bindings", %{"id" => [0, "records", 0, "id"]})
    ]

    definition = agent([source, target], steps, usage: %Usage{input_tokens: 2, output_tokens: 1})

    assert {:ok, result} = ExAgent.run(definition, "go")
    assert_receive {:arguments, %{"id" => 7, "limit" => 2}}
    assert result.request_count == 2
    assert result.tool_calls == 3
    assert result.usage.input_tokens == 7
    assert result.usage.output_tokens == 3
    assert returns(result) == [{"run_tool_program", :succeeded, "accepted"}]
  end

  test "streaming emits distinct receipts for nested calls in sequence" do
    read = tool("read", fn _ -> "accepted" end)
    definition = agent([read], [step("read"), step("read")])
    events = definition |> ExAgent.run_stream("go") |> Enum.to_list()

    starts = for {:tool_call_started, %{tool: name, call_ref: ref}} <- events, do: {name, ref}

    finishes =
      for {:tool_call_finished, %{tool: name, call_ref: ref, return: %{status: :succeeded}}} <-
            events,
          do: {name, ref}

    assert [{"run_tool_program", program}, {"read", first}, {"read", second}] = starts
    assert is_binary(first) and is_binary(second) and first != second
    assert finishes == [{"read", first}, {"read", second}, {"run_tool_program", program}]
    assert {:result, result} = List.last(events)
    assert returns(result) == [{"run_tool_program", :succeeded, "accepted"}]
  end

  test "uses the active permission policy before each call" do
    test = self()
    read = tool("read", fn _ -> send(test, :ran_read) end)
    later = tool("later", fn _ -> send(test, :ran_later) end)
    permissions = Permissions.new!(rules: [{"read", :deny}])
    definition = agent([read, later], [step("read"), step("later")])

    assert {:ok, result} = ExAgent.run(definition, "go", permissions: permissions)
    assert [{"run_tool_program", :tool_error, _}] = returns(result)
    refute_received :ran_read
    refute_received :ran_later
  end

  test "reserves each nested call in the run's ordinary tool call limit" do
    test = self()

    read =
      tool(
        "read",
        fn args ->
          send(test, {:ran, args["n"]})
          "ok"
        end,
        effect: :read
      )

    definition = agent([read], [step("read", %{"n" => 1}), step("read", %{"n" => 2})])

    assert {:error, %RunError{reason: {:usage_limit_exceeded, :tool_calls, 3}, partial: partial}} =
             ExAgent.run(definition, "go", usage_limits: %UsageLimits{tool_calls_limit: 2})

    assert partial.tool_calls == 2
    assert_received {:ran, 1}
    refute_received {:ran, 2}
  end

  test "checks the whole program against the current offer before its first effect" do
    test = self()
    read = tool("read", fn _ -> send(test, :ran_read) end)
    hidden = tool("hidden", fn _ -> send(test, :ran_hidden) end)

    definition =
      agent([read, hidden], [step("read"), step("hidden")], capabilities: [HideTool])

    assert {:ok, result} = ExAgent.run(definition, "go")
    assert [{"run_tool_program", :tool_error, "A tool in the program" <> _}] = returns(result)
    assert result.tool_calls == 1
    refute_received :ran_read
    refute_received :ran_hidden
  end

  test "invalid references are rejected before any call and missing paths stop execution" do
    test = self()

    read =
      tool("read", fn args ->
        send(test, {:read, args})
        %{"id" => 7}
      end)

    for {reference, notice, calls} <- [
          {[1, "id"], "A binding must name an earlier call", 1},
          {[0, "missing"], "A previous result did not contain the bound value", 2}
        ] do
      binding = Map.put(step("read"), "bindings", %{"input" => reference})
      definition = agent([read], [step("read"), binding])
      assert {:ok, result} = ExAgent.run(definition, "go")
      assert [{"run_tool_program", :tool_error, message}] = returns(result)
      assert String.starts_with?(message, notice)
      assert result.tool_calls == calls

      if calls == 2, do: assert_received({:read, %{}})
      refute_received {:read, _}
    end
  end

  test "bounds expanded arguments before creating the nested task" do
    test = self()
    source = tool("read", fn _ -> String.duplicate("x", 1_024) end)
    target = tool("target", fn _ -> send(test, :dispatched) end)
    bindings = Map.new(1..16, &{Integer.to_string(&1), [0]})
    steps = [step("read"), Map.put(step("target"), "bindings", bindings)]
    definition = agent([source, target], steps, max_payload_bytes: 8_192)

    assert {:error, %RunError{reason: reason, partial: %{tool_calls: 2}}} =
             ExAgent.run(definition, "go")

    assert {:retention_limit_exceeded, %{boundary: :hook, limit: 8_192, bytes: size}} = reason
    assert size > 8_192
    refute_received :dispatched
  end

  test "effective nested arguments and returns pass through hooks, schemas and approval" do
    test = self()

    schema = %{type: "object", required: ["id"], properties: %{id: %{type: "integer"}}}

    read =
      tool(
        "read",
        fn %{"id" => id} ->
          send(test, {:dispatched, id})
          id
        end,
        parameters_json_schema: schema,
        requires_approval: true
      )

    inspect_value = tool("confirm", fn args -> args end)

    steps = [
      step("read"),
      Map.put(step("confirm"), "bindings", %{"value" => [0, "safe"]})
    ]

    definition = agent([read, inspect_value], steps, capabilities: [TransformTool])

    assert {:ok, result} =
             ExAgent.run(definition, "go",
               approve: fn %{tool_name: "read", args: args} ->
                 send(test, {:reviewed, args})
                 {:approve, args: %{"id" => 3}}
               end
             )

    assert_received {:reviewed, %{"id" => 2}}
    assert_received {:dispatched, 3}
    assert returns(result) == [{"run_tool_program", :succeeded, %{"value" => 3}}]

    assert {:error, %RunError{reason: {:tool_approval_failed, "read", {:invalid_args, _}}}} =
             ExAgent.run(definition, "go", approve: fn _ -> {:approve, args: %{"id" => nil}} end)

    refute_received {:dispatched, _}
  end

  test "a nested output guardrail veto withholds the value and stops the program" do
    test = self()
    private = "guarded-test-data"
    read = tool("read", fn _ -> private end)
    later = tool("later", fn _ -> send(test, :ran_later) end)

    guard =
      Guardrail.tool_output("guard", fn
        %{tool_name: "read", content: ^private} -> {:tripwire, "private"}
        _ -> :ok
      end)

    definition = agent([read, later], [step("read"), step("later")], capabilities: [guard])
    events = definition |> ExAgent.run_stream("go") |> Enum.to_list()

    assert {:error, %RunError{reason: {:guardrail_tripped, "guard", :tool_output, "private"}}} =
             List.last(events)

    assert {:tool_call_finished, %{tool: "read", return: %{content_withheld: true}}} =
             Enum.find(events, &match?({:tool_call_finished, %{tool: "read"}}, &1))

    refute inspect(events) =~ private
    refute_received :ran_later
  end

  test "a heap cap kills the tool task after dispatch and is distinct from its timeout" do
    test = self()

    heap =
      tool(
        "heap",
        fn _ ->
          send(test, {:dispatched, self()})
          data = :binary.copy(<<0>>, 8 * 1_024 * 1_024)
          :erlang.garbage_collect()
          byte_size(data)
        end,
        max_heap_bytes: 1_048_576
      )

    call = %Part.ToolCall{tool_name: "heap", tool_call_id: "heap", args: %{}}
    definition = ExAgent.new(model: %TestModel{script: [{:tool_calls, [call]}]}, tools: [heap])

    assert {:error,
            %RunError{reason: {:tool_execution_failed, "heap", {:exit, :killed}}, partial: result}} =
             ExAgent.run(definition, "go")

    assert_receive {:dispatched, pid}
    refute Process.alive?(pid)
    assert [{"heap", :unknown, _}] = returns(result)
  end

  test "a heap kill in a result hook keeps the confirmed receipt" do
    heap = tool("heap", fn _ -> "confirmed" end, max_heap_bytes: 1_048_576)
    call = %Part.ToolCall{tool_name: "heap", tool_call_id: "heap", args: %{}}

    definition =
      ExAgent.new(
        model: %TestModel{script: [{:tool_calls, [call]}]},
        tools: [heap],
        capabilities: [GrowAfterReturn]
      )

    assert {:error,
            %RunError{reason: {:tool_execution_failed, "heap", {:exit, :killed}}, partial: result}} =
             ExAgent.run(definition, "go")

    assert returns(result) == [{"heap", :succeeded, "confirmed"}]
  end

  test "a capped nested task keeps its timeout and is reclaimed" do
    test = self()

    wait =
      tool(
        "wait",
        fn _ ->
          Process.flag(:trap_exit, true)
          send(test, {:dispatched, self()})
          receive do: (:finish -> "late")
        end,
        max_heap_bytes: 1_048_576,
        timeout: 500
      )

    definition = agent([wait], [step("wait")], usage: %Usage{input_tokens: 2, output_tokens: 1})

    assert {:error,
            %RunError{reason: {:tool_execution_failed, "wait", {:exit, :timeout}}} = error} =
             ExAgent.run(definition, "go")

    assert RunError.unconfirmed_effect?(error)
    assert error.partial.usage_status == :partial
    assert error.partial.usage.input_tokens == 2
    assert_received {:dispatched, pid}
    refute Process.alive?(pid)
  end

  test "the program deadline bounds its active step even if the step has a longer timeout" do
    test = self()

    wait =
      tool(
        "wait",
        fn _ ->
          Process.flag(:trap_exit, true)
          send(test, {:dispatched, self()})
          receive do: (:finish -> "late")
        end,
        timeout: 30_000
      )

    definition = agent([wait], [step("wait")], mode: [timeout: 500])

    assert {:error, %RunError{reason: {:tool_execution_failed, name, {:exit, :timeout}}}} =
             ExAgent.run(definition, "go")

    assert name in ["wait", "run_tool_program"]
    assert_received {:dispatched, pid}
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
  end

  test "constructor controls validate before IO" do
    for bytes <- [-1, 0, 1, 4.0, :infinity, Integer.pow(2, 100)] do
      assert_raise ArgumentError, ~r/:max_heap_bytes/, fn ->
        tool("invalid", fn _ -> :ok end, max_heap_bytes: bytes)
      end
    end

    for opts <- [
          [],
          [tools: []],
          [tools: ["read", "read"]],
          [tools: ["run_tool_program"]],
          [tools: ["read"], max_calls: 33],
          [tools: ["read"], max_heap_bytes: nil]
        ] do
      assert_raise ArgumentError, fn -> CodeMode.new(opts) end
    end
  end
end
