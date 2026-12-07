# Run from the checkout with plain `elixir test/support/without_ecto.exs`
# after compiling the locked test dependencies. Do not use mix run: it loads
# the project's compiled modules and optional dependencies before the probe.
import ExUnit.Assertions

Mix.start()

Mix.Project.in_project(:exagent, ".", fn _ ->
  assert {:ecto, _, opts} = List.keyfind(Mix.Project.config()[:deps], :ecto, 0)
  assert opts[:optional]
  assert {:oban, _, oban_opts} = List.keyfind(Mix.Project.config()[:deps], :oban, 0)
  assert oban_opts[:optional]
end)

for ebin <- Path.wildcard("_build/test/lib/*/ebin"),
    Path.basename(Path.dirname(ebin)) not in ~w(exagent ecto ecto_sql postgrex oban) do
  Code.prepend_path(Path.expand(ebin))
end

for module <- [Ecto, Ecto.Schema, Ecto.Changeset, ExAgent],
    do: refute(Code.ensure_loaded?(module))

assert {:ok, _, %{compile_warnings: [], runtime_warnings: []}} =
         Kernel.ParallelCompiler.compile(Path.wildcard("lib/**/*.ex"), return_diagnostics: true)

refute Code.ensure_loaded?(ExAgent.OutputSchema.EctoAdapter)
refute Code.ensure_loaded?(ExAgent.Tool.ResultStore.Postgres)
refute Code.ensure_loaded?(ExAgent.RateLimiter.Postgres)
refute Code.ensure_loaded?(ExAgent.UsageLimits.Budget.Postgres)
assert Code.ensure_loaded?(ExAgent.UsageLimits.Budget)
refute Code.ensure_loaded?(Oban)
refute Code.ensure_loaded?(ExAgent.Jobs.Durable)

assert_raise ArgumentError, "ExAgent.Migration requires ecto_sql and a PostgreSQL Repo", fn ->
  ExAgent.Migration.up(version: 1)
end

defmodule WithoutEctoProbe do
  import ExUnit.Assertions
  alias ExAgent.{Continuation, Jobs, Permissions, Server, Store, Tool}
  alias ExAgent.MCP.Server, as: MCP
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}
  alias ExAgent.Models.Test

  defmodule Native do
    @behaviour ExAgent.Model
    defstruct []
    def model_name(_), do: "probe"
    def system(_), do: "probe"
    def profile(_), do: %ExAgent.ModelProfile{supports_json_schema_output: true}

    def request(model, _, _, %{output_mode: :native, output_object: %{module: nil}}) do
      {:ok,
       ExAgent.Message.new_response([%ExAgent.Message.Part.Text{content: ~s({"value":7})}],
         finish_reason: :stop
       ), model}
    end
  end

  def run do
    {:ok, _} = Application.ensure_all_started(:telemetry)
    {:ok, _} = ExAgent.Application.start(:normal, [])
    doctor = ExAgent.Mix.Doctor.report(:exagent, model: "test")

    assert %{required: false, status: :missing} =
             Enum.find(doctor.checks, &(&1.id == "dependency.ecto"))

    assert doctor.status == :ok
    model = %Test{script: ["hello"]}
    agent = ExAgent.new(model: model)
    assert {:ok, %{output: "hello"}} = ExAgent.run(agent, "hi")

    assert {:ok, %{output: "hello"}} =
             ExAgent.run(ExAgent.new(model: model, output: [:text]), "hi")

    {:ok, server} = Server.start_link(agent: agent)
    assert {:ok, %{output: "hello"}} = Server.chat(server, "hi")
    {:ok, jobs} = Jobs.start_link()
    {:ok, job} = Jobs.start(jobs, "hello", fn -> ExAgent.run!(agent, "hi") end)
    assert {:ok, %{status: :succeeded, result: "hello"}} = Jobs.wait(jobs, job.id, 5_000)
    mcp(agent, %{"content" => [%{"type" => "text", "text" => "hello"}]})
    map_output()
    continuation()
    missing_schema(agent)
  end

  defp map_output do
    schema = %{type: "object", properties: %{value: %{type: "integer"}}, required: ["value"]}
    expected = %{"value" => 7}
    tool = %ToolCall{tool_name: "final_result", args: %{value: 7}, tool_call_id: "m"}
    agent = ExAgent.new(model: %Test{script: [{:tool_calls, [tool]}]}, output: schema)
    assert {:ok, %{output: ^expected}} = ExAgent.run(agent, "value")
    guarded = %{agent | capabilities: [ExAgent.Guardrail.output("accept", fn _ -> :ok end)]}
    {:ok, server} = Server.start_link(agent: guarded)
    assert {:ok, %{output: ^expected}} = Server.chat(server, "value")
    assert {:ok, %{items: items}} = Server.history_page(server, projection: :visible_text)
    assert Jason.decode!(List.last(items)) == expected
    GenServer.stop(server)
    mcp(agent, %{"structuredContent" => expected})
    native = ExAgent.new(model: %Native{}, output: schema, output_mode: :native)
    assert {:ok, %{output: ^expected}} = ExAgent.run(native, "value")

    prompted =
      ExAgent.new(
        model: %Test{script: [Jason.encode!(expected)]},
        output: schema,
        output_mode: :prompted
      )

    events = Enum.to_list(ExAgent.run_stream(prompted, "value"))
    assert {:result, %{output: ^expected}} = List.last(events)
    assert Enum.any?(events, &match?({:output_partial, %{output: ^expected}}, &1))
  end

  defp mcp(agent, expected) do
    {:ok, server} = MCP.start_link(tools: [MCP.agent_tool(agent, name: "chat")])

    init = %{
      "protocolVersion" => "2025-06-18",
      "clientInfo" => %{"name" => "probe", "version" => "1"},
      "capabilities" => %{}
    }

    {:ok, sid, %{"result" => _}} = MCP.handle(server, nil, request("initialize", init), :actor)
    ready = %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}
    {:ok, ^sid, nil} = MCP.handle(server, sid, ready, :actor)
    call = request("tools/call", %{"name" => "chat", "arguments" => %{"prompt" => "hi"}})

    assert {:ok, ^sid, %{"result" => result}} = MCP.handle(server, sid, call, :actor)
    assert Map.take(result, Map.keys(expected)) == expected

    :ok = MCP.close(server, sid, :actor)
  end

  defp request(method, params),
    do: %{"jsonrpc" => "2.0", "method" => method, "id" => 1, "params" => params}

  defp continuation do
    owner = self()
    schema = %{type: "object", properties: %{n: %{type: "integer"}}, required: ["n"]}

    tool =
      Tool.new(
        name: "count",
        parameters_json_schema: schema,
        result_schema: schema,
        takes_ctx: false,
        call: fn %{"n" => n} ->
          send(owner, {:count, n})
          %{"n" => n}
        end
      )

    assert {:ok, %{status: :succeeded, content: %{"n" => 6}}} = Tool.execute(tool, %{n: 6})
    assert_receive {:count, 6}, 0

    call = %ToolCall{tool_name: "count", args: %{"n" => 7}, tool_call_id: "c"}
    agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "done"]}, tools: [tool])
    store = Store.scoped({Store.ETS, Store.ETS}, "probe")
    ref = %{"id" => "probe", "version" => "1"}

    config = %{
      store: store,
      id: "run",
      durability: :ephemeral,
      expires_at: nil,
      deadline_at: nil,
      lease_ms: 60_000,
      active_time_limit_ms: 30_000,
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }

    opts = [continuation: config, permissions: Permissions.new!(default: :ask)]
    assert {:ok, %{status: :paused, continuation: reference}} = ExAgent.run(agent, "count", opts)
    refute_received {:count, _}
    {:ok, record} = Store.load_record(store, :agent, reference.id)
    assert get_in(record, ~w(execution progress runtime frame_version)) == 3
    {:ok, [approval]} = Continuation.pending(store, reference.id)

    {:ok, approved} =
      Continuation.decide(store, approval, :approve,
        actor: :host,
        authorize: fn :host, :approve, _ -> {:ok, "host"} end
      )

    assert {:ok, %{output: "done", request_count: 2, tool_calls: 1, messages: messages}} =
             ExAgent.resume(agent, approved.continuation, opts)

    assert [%ToolReturn{tool_name: "count", status: :succeeded, content: %{"n" => 7}}] =
             for(message <- messages, %ToolReturn{} = part <- message.parts, do: part)

    assert_received {:count, 7}
    refute_received {:count, _}
  end

  defp missing_schema(agent) do
    message = ~r/Ecto schema output requires the optional dependency \{:ecto,/
    owner = self()

    model = %Test{
      script: [
        fn _, _ ->
          send(owner, :model_called)
          "unexpected"
        end
      ]
    }

    for mode <- [:tool, :native, :prompted] do
      assert_raise ArgumentError, message, fn ->
        ExAgent.new(model: model, output: MyApp.Answer, output_mode: mode)
      end

      assert_raise ArgumentError, message, fn ->
        ExAgent.run(%{agent | model: model, output: MyApp.Answer, output_mode: mode}, "hi")
      end
    end

    assert_raise ArgumentError, message, fn ->
      ExAgent.new(model: model, output: [:text, ExAgent.Output.tool(MyApp.Answer)])
    end

    assert_raise ArgumentError, message, fn ->
      MCP.agent_tool(%{agent | output: MyApp.Answer}, name: "needs_schema")
    end

    assert_raise ArgumentError, message, fn -> ExAgent.OutputSchema.json_schema(MyApp.Answer) end

    assert_raise ArgumentError, message, fn ->
      ExAgent.OutputSchema.validate(MyApp.Answer, %{})
    end

    assert_raise ArgumentError, ~r/:output/, fn -> ExAgent.new(model: model, output: %{}) end
    refute_received :model_called
  end
end

WithoutEctoProbe.run()
refute Code.ensure_loaded?(Ecto)

IO.puts(
  "PASS without Ecto: text, map outputs and previews, Server, Jobs, MCP, JSON tool, Frame3 approval/resume, configuration errors"
)
