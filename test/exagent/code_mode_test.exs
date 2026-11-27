defmodule ExAgent.Tool.CodeModeTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Event, Guardrail, Permissions, RunError, Server, Tool, UsageLimits}
  alias ExAgent.Message.{Part, Request, Usage}
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Tool.{CodeMode, Search}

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

  test "streaming correlates each nested call with the program, the step and its declared effect" do
    read = tool("read", fn _ -> "found" end, effect: :read)
    write = tool("write", fn _ -> "accepted" end)
    definition = agent([read, write], [step("read"), step("write")])
    events = definition |> ExAgent.run_stream("go") |> Enum.to_list()

    tool_events =
      for {event, data} <- events,
          event in [:tool_call_started, :tool_call_finished],
          do: {event, data}

    assert [
             {:tool_call_started, %{tool: "run_tool_program", call_ref: program} = parent_start},
             {:tool_call_started, %{tool: "read", call_ref: first} = read_start},
             {:tool_call_finished, %{call_ref: first, return: %{status: :succeeded}} = read_stop},
             {:tool_call_started, %{tool: "write", call_ref: second} = write_start},
             {:tool_call_finished,
              %{call_ref: second, return: %{status: :succeeded}} = write_stop},
             {:tool_call_finished, %{call_ref: program, return: %{status: :succeeded}}}
           ] = tool_events

    assert length(Enum.uniq([program, first, second])) == 3
    refute Map.has_key?(parent_start, :program_step)

    for {data, step, effect} <- [
          {read_start, 1, :read},
          {read_stop, 1, :read},
          {write_start, 2, :write},
          {write_stop, 2, :write}
        ] do
      assert %{program_call_ref: ^program, program_step: ^step, effect: ^effect, step: 1} = data
    end

    assert {:result, result} = List.last(events)
    assert returns(result) == [{"run_tool_program", :succeeded, "accepted"}]
  end

  test "Server events and tool telemetry correlate a step without exporting its content" do
    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, [:exagent, :tool, :stop], &__MODULE__.forward_stop/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    lookup = tool("mode_lookup", fn _ -> "private result" end, effect: :read)
    definition = agent([lookup], [step("mode_lookup", %{"query" => "private query"})])
    server = start_supervised!({Server, agent: definition})
    assert {:ok, %{output: "done"}} = Server.chat(server, "go")
    assert {:ok, %{items: events}} = Server.events_since(server, nil)

    assert [program] =
             for(
               %Event{type: :tool_call_started, payload: %{tool: "run_tool_program"}} = event <-
                 events,
               do: event.payload.call_ref
             )

    assert [start, finish] = Enum.filter(events, &(&1.payload[:tool] == "mode_lookup"))

    assert %Event{type: :tool_call_started, payload: %{args: %{"query" => "private query"}}} =
             start

    assert %Event{type: :tool_call_finished, payload: %{content: "private result"}} = finish
    ref = start.payload.call_ref

    for event <- [start, finish] do
      stripped = Event.strip_content(event)

      assert %{
               program_call_ref: ^program,
               program_step: 1,
               effect: :read,
               call_ref: ^ref
             } = stripped.payload

      refute Jason.encode!(stripped) =~ "private"
    end

    assert_received {:tool_stop,
                     %{
                       call_ref: ^ref,
                       program_call_ref: ^program,
                       program_step: 1,
                       effect: :read,
                       status: :succeeded
                     }}
  end

  def forward_stop(_name, _measurements, %{tool_name: "mode_lookup"} = metadata, pid),
    do: send(pid, {:tool_stop, metadata})

  def forward_stop(_name, _measurements, _metadata, _pid), do: :ok

  test "bindings fill nested object arguments without replacing literals" do
    source = tool("lookup", fn _ -> %{"id" => 7, "title" => "Record 7"} end)
    target = tool("write", fn %{"input" => input} -> input end)

    step =
      step("write", %{"input" => %{"status" => "closed"}})
      |> Map.put("bindings", %{"input" => %{"id" => [0, "id"], "title" => [0, "title"]}})

    assert {:ok, result} = ExAgent.run(agent([source, target], [step("lookup"), step]), "go")

    assert returns(result) == [
             {"run_tool_program", :succeeded,
              %{"id" => 7, "status" => "closed", "title" => "Record 7"}}
           ]
  end

  test "a nested binding conflict fails preflight and identifies the step" do
    owner = self()

    read =
      tool("read", fn _ ->
        send(owner, :read)
        %{"id" => 7}
      end)

    for input <- [%{"id" => 1}, "literal", nil] do
      step =
        step("read", %{"input" => input})
        |> Map.put("bindings", %{"input" => %{"id" => [0, "id"]}})

      assert {:ok, result} = ExAgent.run(agent([read], [step("read"), step]), "go")
      assert [{"run_tool_program", :tool_error, notice}] = returns(result)
      assert notice =~ ~s|Step 2 ("read")|
      assert notice =~ "binding"
      assert result.tool_calls == 1
      refute_received :read
    end
  end

  test "a nested tool error identifies the step and does not reveal its returned data" do
    owner = self()
    source = tool("lookup", fn _ -> %{"id" => 7} end)
    target = tool("write", fn _ -> {:tool_error, "private-service-error"} end)
    later = tool("later", fn _ -> send(owner, :later) end)
    steps = [step("lookup"), step("write"), step("later")]

    assert {:ok, result} = ExAgent.run(agent([source, target, later], steps), "go")
    assert [{"run_tool_program", :tool_error, notice}] = returns(result)
    assert notice =~ ~s|Step 2 ("write")|
    assert notice =~ "tool_error"
    refute notice =~ "private-service-error"
    refute_received :later
  end

  test "uses the active permission policy before each call" do
    test = self()
    read = tool("read", fn _ -> send(test, :ran_read) end)
    later = tool("later", fn _ -> send(test, :ran_later) end)
    permissions = Permissions.new!(rules: [{"read", :deny}])
    definition = agent([read, later], [step("read"), step("later")])
    events = definition |> ExAgent.run_stream("go", permissions: permissions) |> Enum.to_list()

    assert {:result, result} = List.last(events)
    assert [{"run_tool_program", :tool_error, _}] = returns(result)

    assert [{:tool_call_started, %{call_ref: program, tool: "run_tool_program"}}] =
             Enum.filter(events, &match?({:tool_call_started, _}, &1))

    assert {:tool_call_finished,
            %{program_call_ref: ^program, program_step: 1, return: %{status: :denied}}} =
             Enum.find(events, &match?({:tool_call_finished, %{tool: "read"}}, &1))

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

  test "a program over the configured step limit dispatches no calls" do
    owner = self()
    write = tool("write", fn _ -> send(owner, :wrote) end)
    definition = agent([write], [step("write"), step("write")], mode: [max_calls: 1])
    events = definition |> ExAgent.run_stream("go") |> Enum.to_list()

    assert {:error, %RunError{reason: {:tool_retries_exhausted, "run_tool_program", _}}} =
             List.last(events)

    refute Enum.any?(events, &match?({:tool_call_started, _}, &1))
    refute_received :wrote
  end

  test "checks the whole program against the current offer before its first effect" do
    test = self()
    read = tool("read", fn _ -> send(test, :ran_read) end)
    hidden = tool("hidden", fn _ -> send(test, :ran_hidden) end)

    definition =
      agent([read, hidden], [step("read"), step("hidden")], capabilities: [HideTool])

    assert {:ok, result} = ExAgent.run(definition, "go")
    assert [{"run_tool_program", :tool_error, notice}] = returns(result)
    assert notice =~ ~s|Step 2 ("hidden")|
    assert notice =~ "unavailable for nested calls"
    assert result.tool_calls == 1
    refute_received :ran_read
    refute_received :ran_hidden
  end

  test "preflight excludes bridge-only tools and the dispatcher that routes to them" do
    owner = self()
    write = tool("write", fn _ -> send(owner, :wrote) end)
    hidden = tool("hidden", fn _ -> send(owner, :ran_hidden) end)
    search = Search.new(deferred: [hidden], mode: :bridge)

    for target <- [step("hidden"), step("call_tool", %{"name" => "hidden", "arguments" => %{}})] do
      definition =
        agent([write], [step("write"), target],
          capabilities: [search],
          mode: [tools: ["write", "hidden", "call_tool"]]
        )

      assert {:ok, result} = ExAgent.run(definition, "go")
      assert [{"run_tool_program", :tool_error, notice}] = returns(result)
      assert notice =~ "Step 2 (#{inspect(target["tool"])})"
      assert notice =~ "unavailable for nested calls"
      assert result.tool_calls == 1
    end

    refute_received :wrote
    refute_received :ran_hidden
  end

  test "a declared deferral stops preflight before the first step can dispatch" do
    owner = self()
    write = tool("write", fn _ -> send(owner, :wrote) end)
    wait = tool("wait", fn _ -> send(owner, :waited) end, requires_deferral: true)

    assert {:ok, result} = ExAgent.run(agent([write, wait], [step("write"), step("wait")]), "go")
    assert [{"run_tool_program", :tool_error, notice}] = returns(result)
    assert notice =~ ~s|Step 2 ("wait")|
    assert notice =~ "requires a durable deferral"
    assert result.tool_calls == 1
    refute_received :wrote
    refute_received :waited
  end

  test "an unexpected deferral leaves the dispatched write unconfirmed and stops the program" do
    owner = self()
    read = tool("read", fn _ -> "found" end, effect: :read)
    wait = tool("wait", fn _ -> {:defer, %{"private" => "deferred-content"}} end)
    later = tool("later", fn _ -> send(owner, :ran_later) end)
    definition = agent([read, wait, later], [step("read"), step("wait"), step("later")])
    events = definition |> ExAgent.run_stream("go") |> Enum.to_list()

    assert {:error, %RunError{reason: {:deferral_unsupported, "wait"}} = error} =
             List.last(events)

    assert RunError.unconfirmed_effect?(error)
    assert [%{step: 1, effect: :read, status: :succeeded}] = error.confirmed_program_steps
    assert [{"run_tool_program", :unknown, _}] = returns(error.partial)

    assert {:tool_call_finished, %{program_step: 2, effect: :write, return: %{status: :unknown}}} =
             Enum.find(events, &match?({:tool_call_finished, %{tool: "wait"}}, &1))

    refute inspect(events) =~ "deferred-content"
    refute_received :ran_later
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
      assert message =~ ~s|Step 2 ("read")|
      assert message =~ notice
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

  test "bounds the combined results needed by outstanding bindings" do
    owner = self()
    read = tool("read", fn _ -> String.duplicate("x", 5_000) end, effect: :read)
    write = tool("write", fn _ -> send(owner, :wrote) end)
    bindings = %{"left" => [0], "right" => [1]}
    steps = [step("read"), step("read"), Map.put(step("write"), "bindings", bindings)]

    assert {:error,
            %RunError{reason: {:retention_limit_exceeded, limit}, partial: partial} = error} =
             ExAgent.run(agent([read, write], steps, max_payload_bytes: 8_192), "go")

    assert %{boundary: :tool_program, bytes: bytes, limit: 8_192} = limit
    assert bytes > 8_192

    assert %{reason: ["retention_limit_exceeded", %{boundary: "tool_program", bytes: ^bytes}]} =
             Event.error_payload(error)

    assert partial.tool_calls == 3
    assert [{"run_tool_program", :failed, notice}] = returns(partial)
    assert notice =~ ~s|Step 2 ("read")|
    assert Enum.map(error.confirmed_program_steps, & &1.step) == [1, 2]
    refute_received :wrote
  end

  test "releases results at their last use and keeps unused intermediate results out of the buffer" do
    read = tool("read", fn _ -> String.duplicate("x", 5_000) end, effect: :read)
    next = tool("next", fn %{"prior" => prior} -> prior end, effect: :read)
    collect = tool("collect", fn %{"prior" => prior} -> byte_size(prior) end, effect: :read)

    steps = [
      step("read"),
      step("read"),
      Map.put(step("next"), "bindings", %{"prior" => [0]}),
      Map.put(step("collect"), "bindings", %{"prior" => [2]})
    ]

    assert {:ok, result} =
             ExAgent.run(agent([read, next, collect], steps, max_payload_bytes: 8_192), "go")

    assert result.tool_calls == 5
    assert returns(result) == [{"run_tool_program", :succeeded, 5_000}]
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

    assert {:ok, denied} = ExAgent.run(definition, "go")
    assert [{"run_tool_program", :tool_error, notice}] = returns(denied)
    assert notice =~ "denied"
    refute_received {:dispatched, _}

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

  test "a failed program reports the write confirmed before a later input veto" do
    owner = self()

    write =
      tool("write", fn args ->
        send(owner, {:wrote, args})
        "private-write-result"
      end)

    guard =
      Guardrail.tool_input("no-second-write", fn
        %Part.ToolCall{tool_name: "write", args: %{"n" => 2}} -> {:tripwire, nil}
        _ -> :ok
      end)

    steps = for n <- 1..3, do: step("write", %{"n" => n})
    definition = agent([write], steps, capabilities: [guard])
    events = definition |> ExAgent.run_stream("go") |> Enum.to_list()

    assert {:error, error} = List.last(events)
    assert error.reason == {:guardrail_tripped, "no-second-write", :tool_input, nil}

    assert [{:tool_call_started, %{call_ref: program}}, {:tool_call_started, %{call_ref: first}}] =
             Enum.filter(events, &match?({:tool_call_started, _}, &1))

    assert %{
             confirmed_program_steps: [
               %{
                 program_call_ref: ^program,
                 step: 1,
                 call_ref: ^first,
                 effect: :write,
                 status: :succeeded
               }
             ]
           } = error

    assert [{"run_tool_program", :failed, notice}] = returns(error.partial)
    assert notice =~ ~s|Step 2 ("write")|
    refute inspect(error.confirmed_program_steps) =~ "private-write-result"
    assert_received {:wrote, %{"n" => 1}}
    refute_received {:wrote, _}
  end

  test "an omitted nested return keeps the confirmed steps of the failed program" do
    written = tool("write", fn _ -> "written" end)
    read = tool("read", fn _ -> String.duplicate("x", 32_768) end, effect: :read)
    definition = agent([written, read], [step("write"), step("read")], max_payload_bytes: 8_192)

    assert {:error,
            %RunError{reason: {:retention_limit_exceeded, %{boundary: :tool_return}}} = error} =
             ExAgent.run(definition, "go")

    assert %{
             confirmed_program_steps: [
               %{step: 1, effect: :write, status: :succeeded},
               %{step: 2, effect: :read, status: :succeeded}
             ]
           } = error

    refute RunError.unconfirmed_effect?(error)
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
    write = tool("write", fn _ -> "confirmed" end)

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

    definition = agent([write, wait], [step("write"), step("wait")], mode: [timeout: 500])

    assert {:error,
            %RunError{
              reason: {:tool_execution_failed, name, {:exit, :timeout}},
              confirmed_program_steps: [%{step: 1, effect: :write, status: :succeeded}]
            }} = ExAgent.run(definition, "go")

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
