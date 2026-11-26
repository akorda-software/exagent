defmodule ExAgent.SandboxTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Continuation, Event, Jobs, Message, Permissions, Sandbox, Store, Tool}
  alias ExAgent.Continuation.ToolEvidence
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.Part
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Sandbox.Memory

  defmodule LostReceipt do
    @behaviour Sandbox.Backend
    @impl true
    defdelegate create(server, op, policy), to: Memory
    @impl true
    defdelegate read(server, op), to: Memory
    @impl true
    defdelegate capture(server, op), to: Memory
    @impl true
    defdelegate destroy(server, op), to: Memory

    @impl true
    def execute(server, op, code) do
      {:ok, _} = Memory.execute(server, op, code)
      {:unknown, :result_unconfirmed}
    end
  end

  defmodule WrongReceipt do
    @behaviour Sandbox.Backend
    @impl true
    defdelegate create(server, op, policy), to: Memory
    @impl true
    defdelegate read(server, op), to: Memory
    @impl true
    defdelegate capture(server, op), to: Memory
    @impl true
    defdelegate destroy(server, op), to: Memory

    @impl true
    def execute(server, op, code) do
      {:ok, receipt} = Memory.execute(server, op, code)
      {:ok, %{receipt | "operation_id" => "tool-" <> String.duplicate("f", 64)}}
    end
  end

  defmodule LostJobReceipt do
    use GenServer

    def start_link(jobs), do: GenServer.start_link(__MODULE__, jobs)

    @impl true
    def init(jobs), do: {:ok, jobs}

    @impl true
    def handle_call({:start_with_id, id, name, work, nil, timeout}, _from, jobs) do
      {:ok, %{id: ^id}} = Jobs.start(jobs, name, work, id: id, timeout: timeout)
      {:reply, {:error, {:delivery_unconfirmed, id}}, jobs}
    end
  end

  defp sandbox(server, opts \\ []) do
    Sandbox.new(
      Keyword.merge(
        [
          backend: {Memory, server},
          scope: "project-a",
          identity: %{"id" => "tests", "version" => "1"}
        ],
        opts
      )
    )
  end

  defp fake(owner, opts \\ []) do
    run = fn op, code, policy ->
      send(owner, {:execution, op, code, policy})

      {:ok,
       %{
         status: "exited",
         exit_code: 0,
         truncated: false,
         text: "code-output",
         capture: {"image/png", Base.decode64!(ExAgent.Test.Image.png_base64())}
       }}
    end

    start_supervised!({Memory, Keyword.put(opts, :run, run)})
  end

  defp id(char), do: "tool-" <> String.duplicate(char, 64)

  defp call(name, args, id \\ "one"),
    do: %Part.ToolCall{tool_name: name, tool_call_id: id, args: args}

  defp agent(sandbox, calls, opts \\ []) do
    model = %TestModel{script: [{:tool_calls, calls}, "done"]}
    ExAgent.new(model: model, tools: Sandbox.tools(sandbox, Keyword.put(opts, :model, model)))
  end

  defp returns(%{messages: messages}),
    do: Enum.filter(Message.parts(messages), &is_struct(&1, Part.ToolReturn))

  test "construction validates host policy before adapter IO and binds it without paths or scope" do
    server = fake(self())
    mounts = [{"/private/dataset", "/inputs/data"}]
    sandbox = sandbox(server, scope: "scope-canary", mounts: mounts)
    [execute | _] = Sandbox.tools(sandbox)

    assert execute.requires_approval
    assert execute.result_schema["required"] == ~w(exit_code operation_id status truncated)
    assert Tool.valid_execution_binding?(execute.execution_binding)

    for artifact <- [Tool.definition(execute), execute.execution_binding, inspect(sandbox)] do
      refute inspect(artifact) =~ "scope-canary"
      refute inspect(artifact) =~ "private/dataset"
    end

    assert [renamed | _] = ExAgent.Toolset.prefix(Sandbox.tools(sandbox), "project_")
    assert renamed.execution_binding == execute.execution_binding

    for invalid <- [
          [network: :host],
          [mounts: [{"/x", "/tmp"}]],
          [mounts: mounts ++ mounts],
          [mounts: [{"/private,path", "/inputs/data"}]],
          [limits: [cpu_millis: 500]],
          [limits: [output_bytes: 0]],
          [limits: [time_ms: 100, time_ms: 200]]
        ] do
      assert_raise ArgumentError, fn -> sandbox(server, invalid) end
    end

    assert {:error, :invalid_code} =
             Sandbox.execute(sandbox, id("a"), String.duplicate("é", 32_769))

    refute_received {:execution, _, _, _}
  end

  test "host operation IDs and millicore limits keep the original C7 policy hash" do
    backend = fake(self())

    sandbox =
      sandbox(backend,
        mounts: [{"/private/dataset", "/inputs/data"}],
        limits: [cpu_millicores: 750]
      )

    [execute | _] = Sandbox.tools(sandbox)

    assert execute.execution_binding["target_hash"] ==
             "7812d744997516565ad4d34cda43790b142ebd80b4ba42944003eae6677821d8"

    id = Sandbox.new_id()
    assert id =~ ~r/\Atool-[0-9a-f]{64}\z/
    refute Sandbox.new_id() == id
    assert {:ok, %{"operation_id" => ^id}} = Sandbox.execute(sandbox, id, "host code")

    assert_receive {:execution, %{id: ^id}, "host code",
                    %{limits: %{cpu_millicores: 750} = limits}}

    refute Map.has_key?(limits, :cpu_millis)
  end

  test "denial precedes execution and a streamed approval edit is the only code sent" do
    backend = fake(self())
    sandbox = sandbox(backend, limits: [output_bytes: 4])
    model = agent(sandbox, [call("sandbox_execute", %{"code" => "never-execute-this"})])

    assert {:ok, denied} = ExAgent.run(model, "go")
    assert [%{status: :denied}] = returns(denied)

    deny = Permissions.new!(rules: [{"sandbox_execute", :deny}])

    assert {:ok, denied} =
             ExAgent.run(model, "go", permissions: deny, approve: fn _ -> :approve end)

    assert [%{status: :denied}] = returns(denied)
    refute_received {:execution, _, _, _}

    approval = fn _ -> {:approve, args: %{"code" => "reviewed-code"}} end
    events = Enum.to_list(ExAgent.run_stream(model, "go", approve: approval))
    assert {:result, success} = List.last(events)

    assert [%{status: :succeeded, content: %{"operation_id" => id, "truncated" => true}}] =
             returns(success)

    assert_received {:execution, %{scope: "project-a", id: ^id}, "reviewed-code",
                     %{network: :none, mounts: [], limits: %{output_bytes: 4}}}

    {:tool_call_started, data} = Enum.find(events, &match?({:tool_call_started, _}, &1))
    projected = Event.payload(:tool_call_started, data)
    exported = Event.Export.payload(:tool_call_started, projected)
    assert exported.tool == "sandbox_execute"
    refute inspect(exported) =~ "reviewed-code"

    assert {:ok, %{"text" => "code", "operation_id" => ^id}} = Sandbox.read(sandbox, id)
    assert {:error, {:operation_exists, ^id}} = Sandbox.execute(sandbox, id, "duplicate")
    refute_received {:execution, _, _, _}
  end

  test "job receipt and result use one operation ID, and reads and image returns stay in scope" do
    backend = fake(self())
    jobs = start_supervised!(Jobs)
    sandbox = sandbox(backend)
    other = sandbox(backend, scope: "project-b")
    model = agent(sandbox, [call("sandbox_start", %{"code" => "long-work"})], jobs: jobs)

    assert {:ok, submitted} = ExAgent.run(model, "go", approve: fn _ -> :approve end)

    assert [%{status: :succeeded, content: %{"operation_id" => id, "status" => "submitted"}}] =
             returns(submitted)

    assert_receive {:execution, %{id: ^id, scope: "project-a"}, "long-work", _}
    assert {:ok, %{id: ^id, status: :succeeded, result: job_result}} = Jobs.wait(jobs, id, 2_000)
    assert %{"operation_id" => ^id, "status" => "exited"} = Jason.decode!(job_result)
    refute job_result =~ "code-output"

    assert {:error, :job_id_in_use} =
             Jobs.start(jobs, "duplicate", fn -> flunk("repeated job") end, id: id)

    assert {:error, :not_found} = Sandbox.read(other, id)
    assert {:error, :not_found} = Sandbox.capture(other, id)
    assert {:error, :not_found} = Sandbox.destroy(other, id)

    args = %{"operation_id" => id}
    reader = agent(sandbox, [call("sandbox_read", args), call("sandbox_capture", args, "two")])
    assert {:ok, read} = ExAgent.run(reader, "go")
    assert [text, image] = returns(read)
    assert text.content["text"] == "code-output"
    assert %Tool.Content{parts: [%{"type" => "image", "data" => data}]} = image.content
    assert data == ExAgent.Test.Image.png_base64()

    assert :ok = Sandbox.destroy(sandbox, id)
    assert {:error, :not_found} = Sandbox.read(sandbox, id)
  end

  test "unavailable image profiles keep text tools usable and skip capture before calling the backend" do
    # Gemini 2.5 supports tools and image input, but its stock profile cannot
    # carry an image inside a tool result.
    model = ExAgent.Models.ReqLLM.new(model: "google:gemini-2.5-flash-lite", api_key: "synthetic")
    sandbox = sandbox(fake(self()))

    assert Enum.map(Sandbox.tools(sandbox, model: model), & &1.name) ==
             ~w(sandbox_execute sandbox_read)

    capture =
      Enum.find(Sandbox.tools(sandbox, model: %TestModel{}), &(&1.name == "sandbox_capture"))

    assert {:tool_error, "The model profile does not accept image tool results."} =
             capture.call.(%ExAgent.RunContext{model: model}, %{"operation_id" => id("a")})
  end

  test "concurrent duplicate dispatch cannot run and late receipts are kept after the caller exits" do
    owner = self()

    run = fn op, _, _ ->
      send(owner, {:running, self(), op.id})

      receive do
        :finish -> {:ok, %{status: "exited", exit_code: 0, truncated: false, text: "done"}}
      end
    end

    server = start_supervised!({Memory, run: run, max_running: 1})
    sandbox = sandbox(server)
    id = id("a")
    {:ok, caller} = Task.start(fn -> Sandbox.execute(sandbox, id, "work") end)
    assert_receive {:running, worker, ^id}
    assert {:error, {:operation_exists, ^id}} = Sandbox.execute(sandbox, id, "again")
    assert {:error, :busy} = Sandbox.execute(sandbox, id("b"), "other")
    assert {:error, :busy} = Sandbox.destroy(sandbox, id)
    Process.exit(caller, :kill)
    monitor = Process.monitor(worker)
    send(worker, :finish)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}

    # The worker's result and this read come from different senders.
    assert eventually_read(sandbox, id) == {:ok, %{"text" => "done"}}
    refute_received {:running, _, _}
  end

  defp eventually_read(sandbox, id, attempts \\ 100)
  defp eventually_read(_, _, 0), do: :timeout

  defp eventually_read(sandbox, id, attempts) do
    case Sandbox.read(sandbox, id) do
      {:error, :busy} -> eventually_read(sandbox, id, attempts - 1)
      {:ok, result} -> {:ok, Map.take(result, ["text"])}
      other -> other
    end
  end

  test "an ack with another operation ID is uncertain even if the sandbox ran" do
    sandbox = sandbox(nil, backend: {WrongReceipt, fake(self())})
    id = id("a")
    assert {:error, {:result_unconfirmed, ^id}} = Sandbox.execute(sandbox, id, "once")
    assert {:ok, %{"operation_id" => ^id}} = Sandbox.read(sandbox, id)
  end

  test "an existing reservation stays uncertain and an unavailable query returns a tool error" do
    sandbox = sandbox(fake(self()))
    [execute, _read] = Sandbox.tools(sandbox)
    ctx = %{run_id: "run", model_request_id: "request", tool_call_id: "call"}
    id = ToolEvidence.effect_id("run", "request", "call")
    assert {:ok, %{"operation_id" => ^id}} = Sandbox.execute(sandbox, id, "once")
    assert_receive {:execution, %{id: ^id}, "once", _}
    assert {:unknown, {:operation_exists, ^id}} = execute.call.(ctx, %{"code" => "again"})
    refute_received {:execution, _, _, _}

    offline = sandbox(:missing_test_sandbox)
    assert {:error, :unavailable} = Sandbox.execute(offline, id, "never dispatched")
    assert {:error, {:unavailable, ^id}} = Sandbox.read(offline, id)
    assert {:error, {:unavailable, ^id}} = Sandbox.capture(offline, id)

    model = %TestModel{}
    [_, read, capture] = Sandbox.tools(offline, model: model)

    for tool <- [read, capture] do
      assert {:tool_error, "The sandbox is unavailable. Try this query again later."} =
               tool.call.(%ExAgent.RunContext{model: model}, %{"operation_id" => id})
    end
  end

  test "reads distinguish retained uncertainty from an unavailable backend" do
    backend = start_supervised!({Memory, run: fn _, _, _ -> {:unknown, :result_unconfirmed} end})
    sandbox = sandbox(backend)
    id = Sandbox.new_id()

    assert {:error, {:result_unconfirmed, ^id}} = Sandbox.execute(sandbox, id, "uncertain")
    assert {:error, {:result_unconfirmed, ^id}} = Sandbox.read(sandbox, id)
    assert {:error, {:result_unconfirmed, ^id}} = Sandbox.capture(sandbox, id)
    assert {:error, {:result_unconfirmed, ^id}} = Sandbox.destroy(sandbox, id)

    reader = query_agent(sandbox, id)

    assert {:result, result} = ExAgent.run_stream(reader, "look") |> Enum.to_list() |> List.last()

    assert [
             %{status: :tool_error, content: message},
             %{status: :tool_error, content: capture_message}
           ] = returns(result)

    assert capture_message == message

    assert message ==
             "The execution outcome is unconfirmed. Ask the host to reconcile this operation."
  end

  test "C7 confirms sandbox query failures with ETS" do
    assert_confirmed_queries(continuation(start_store()))
  end

  test "C7 confirms a timed-out read and capture with the reference backend" do
    config = continuation(start_store())
    backend = fake(self())
    reader = %{query_agent(sandbox(backend), Sandbox.new_id()) | tool_timeout: 1_000}
    :sys.suspend(backend)

    try do
      assert_query_errors(
        reader,
        config,
        "The sandbox is unavailable. Try this query again later."
      )
    after
      :sys.resume(backend)
    end
  end

  @tag :postgres
  test "C7 confirms sandbox query failures with PostgreSQL" do
    scope = "sandbox-queries-#{System.unique_integer([:positive])}"
    store = Store.scoped({Store.Postgres, ExAgent.TestRepo}, scope)
    assert_confirmed_queries(%{continuation(store) | durability: :durable})
  end

  test "a candidate's uncertain sandbox query restores for explicit reconciliation" do
    config = continuation(start_store())
    id = id("a")

    reader =
      agent(sandbox(:missing_test_sandbox), [call("sandbox_read", %{"operation_id" => id})])

    owner = self()

    # Recreate the old callable while keeping its actual definition and binding.
    legacy = %{
      reader
      | tools:
          Enum.map(reader.tools, fn
            %{name: "sandbox_read"} = tool ->
              call = fn _, _ ->
                send(owner, :legacy_read)
                {:unknown, {:unavailable, id}}
              end

              %{tool | call: call}

            tool ->
              tool
          end)
    }

    assert {:error,
            %ExAgent.RunError{
              reason: {:tool_execution_failed, "sandbox_read", {:unavailable, ^id}}
            }} =
             ExAgent.run(legacy, "look", continuation: config)

    assert_received :legacy_read

    assert {:ok, %{status: :uncertain, record: record, effects: effects}} =
             Continuation.get(config.store, config.id, diagnostics: true)

    assert [%{tool_name: "sandbox_read", state: :uncertain, effect_id: effect}] =
             Enum.filter(effects, &(&1.kind == :tool))

    opts =
      admin("reconcile-query") ++ [record_id: record["record_id"], revision: record["revision"]]

    message = "The sandbox was unavailable."

    assert {:ok, %{continuation: ready}} =
             Continuation.reconcile(
               config.store,
               config.id,
               effect,
               %{"status" => "tool_error", "data" => message},
               opts
             )

    assert {:ok, %{output: "done"} = result} = ExAgent.resume(reader, ready, continuation: config)
    assert [%{status: :tool_error, content: ^message}] = returns(result)
    refute_received :legacy_read
  end

  defp assert_confirmed_queries(config) do
    backend = start_supervised!({Memory, run: fn _, _, _ -> {:unknown, :result_unconfirmed} end})
    sandbox = sandbox(backend)
    id = Sandbox.new_id()
    assert {:error, {:result_unconfirmed, ^id}} = Sandbox.execute(sandbox, id, "uncertain")

    for {sandbox, label, message} <- [
          {sandbox(:missing_test_sandbox), "unavailable",
           "The sandbox is unavailable. Try this query again later."},
          {sandbox, "unconfirmed",
           "The execution outcome is unconfirmed. Ask the host to reconcile this operation."}
        ] do
      reader = query_agent(sandbox, id)
      assert_query_errors(reader, %{config | id: label}, message)
    end

    assert {:error, {:result_unconfirmed, ^id}} = Sandbox.read(sandbox, id)
  end

  defp assert_query_errors(reader, config, message) do
    assert {:ok, %{output: "done"} = result} = ExAgent.run(reader, "look", continuation: config)

    for tool <- ~w(sandbox_read sandbox_capture) do
      assert %{status: :tool_error, content: ^message} =
               Enum.find(returns(result), &(&1.tool_name == tool))
    end

    assert {:ok, %{status: :completed, effects: effects}} =
             Continuation.get(config.store, config.id)

    assert Enum.sort(for %{kind: :tool} = e <- effects, do: {e.tool_name, e.state, e.status}) ==
             [
               {"sandbox_capture", :confirmed, :tool_error},
               {"sandbox_read", :confirmed, :tool_error}
             ]
  end

  defp query_agent(sandbox, id) do
    args = %{"operation_id" => id}
    agent(sandbox, [call("sandbox_read", args), call("sandbox_capture", args, "two")])
  end

  test "formatted OTP status redacts code and results" do
    backend = fake(self())
    sandbox = sandbox(backend)
    assert :ok = :sys.log(backend, true)
    assert {:ok, _} = Sandbox.execute(sandbox, id("c"), "sandbox-status-canary")
    # The sys envelope also carries the privileged debugger's raw state.
    assert {:status, ^backend, {:module, :gen_server}, [_, _, _, _, formatted]} =
             :sys.get_status(backend)

    status = :erlang.term_to_binary(formatted)
    refute status =~ "sandbox-status-canary"
    refute status =~ "code-output"
  end

  test "C7 binds approval and reconciliation to the executed operation and disallows retry" do
    backend = fake(self())
    sandbox = sandbox(backend, backend: {LostReceipt, backend})
    agent = agent(sandbox, [call("sandbox_execute", %{"code" => "once"})])
    start_supervised!({Store.ETS, name: __MODULE__.Snapshots})
    store = Store.scoped({Store.ETS, __MODULE__.Snapshots}, "project-a")
    config = continuation(store)

    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "go", continuation: config)
    assert {:ok, [request]} = Continuation.pending(store, config.id)
    refute_received {:execution, _, _, _}

    assert {:ok, %{continuation: approved}} =
             Continuation.decide(store, request, :approve, host())

    changed = sandbox(backend, backend: {LostReceipt, backend}, limits: [cpu_millicores: 750])
    different = agent(changed, [call("sandbox_execute", %{"code" => "once"})])
    assert {:error, _} = ExAgent.resume(different, approved, continuation: config)
    refute_received {:execution, _, _, _}

    assert {:error, %ExAgent.RunError{}} = ExAgent.resume(agent, approved, continuation: config)
    assert_received {:execution, %{id: id}, "once", _}

    assert {:ok, %{status: :uncertain, retryable_effects: [], effects: effects}} =
             Continuation.get(store, config.id)

    assert [%{effect_id: ^id, state: :uncertain}] = Enum.filter(effects, &(&1.kind == :tool))

    assert {:ok, record} = Store.load_record(store, :agent, config.id)
    assert {:ok, binding} = Continuation.Retry.binding(record, id)

    assert {:error, :invalid_effect_retry} =
             Continuation.retry_effect(
               store,
               config.id,
               binding,
               admin("retry") ++ [idempotency_key: id, accept_duplicate_risk: true]
             )

    assert {:ok, retained} = Sandbox.read(sandbox, id)
    receipt = Map.delete(retained, "text")
    opts = admin("reconcile") ++ [record_id: record["record_id"], revision: record["revision"]]

    assert {:error, :invalid_reconciliation} =
             Continuation.reconcile(
               store,
               config.id,
               id,
               %{"status" => "succeeded", "data" => %{receipt | "operation_id" => id("f")}},
               opts
             )

    assert {:ok, %{continuation: ready}} =
             Continuation.reconcile(
               store,
               config.id,
               id,
               %{"status" => "succeeded", "data" => receipt},
               opts
             )

    assert {:ok, %{output: "done"} = resumed} = ExAgent.resume(agent, ready, continuation: config)
    assert [%{status: :succeeded, content: ^receipt}] = returns(resumed)
    refute_received {:execution, _, _, _}
  end

  test "a lost background admission reply can be reconciled by the same scoped Job ID" do
    sandbox = sandbox(fake(self()))
    jobs = start_supervised!(Jobs)
    lossy = start_supervised!({LostJobReceipt, jobs})
    agent = agent(sandbox, [call("sandbox_start", %{"code" => "once"})], jobs: lossy)
    store = start_store()
    config = continuation(store)

    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "go", continuation: config)
    assert {:ok, [request]} = Continuation.pending(store, config.id)

    assert {:ok, %{continuation: approved}} =
             Continuation.decide(store, request, :approve, host())

    assert {:error, %ExAgent.RunError{}} = ExAgent.resume(agent, approved, continuation: config)

    assert_receive {:execution, %{id: id}, "once", _}
    assert {:ok, %{id: ^id, status: :succeeded}} = Jobs.wait(jobs, id, 2_000)

    assert {:ok, %{status: :uncertain, retryable_effects: [], effects: effects, record: record}} =
             Continuation.get(store, config.id, diagnostics: true)

    assert [%{effect_id: ^id, state: :uncertain}] = Enum.filter(effects, &(&1.kind == :tool))

    receipt = %{"operation_id" => id, "status" => "submitted"}
    opts = admin("reconcile") ++ [record_id: record["record_id"], revision: record["revision"]]

    assert {:ok, %{continuation: ready}} =
             Continuation.reconcile(
               store,
               config.id,
               id,
               %{"status" => "succeeded", "data" => receipt},
               opts
             )

    assert {:ok, %{output: "done"} = resumed} = ExAgent.resume(agent, ready, continuation: config)
    assert [%{status: :succeeded, content: ^receipt}] = returns(resumed)
    refute_received {:execution, _, _, _}
  end

  test "durable Composition and Flow journal the same operation as the approved sandbox" do
    sandbox = sandbox(fake(self()))
    agent = agent(sandbox, [call("sandbox_execute", %{"code" => "once"})])
    store = start_store()
    leaf = continuation(store)

    step = %{
      id: "leaf",
      agent: agent,
      definition: leaf.definition,
      policy: leaf.policy,
      model_ref: leaf.model_ref,
      model_codec: leaf.model_codec,
      output_ref: %{id: "text", version: "1"}
    }

    for {engine, kind, name} <- [{Composition, :sequence, "sequence"}, {Flow, :parallel, "flow"}] do
      workflow = engine.new(id: name, version: "1", kind: kind, steps: [step])

      config =
        leaf
        |> Map.drop([:model_codec, :model_ref])
        |> Map.merge(%{id: name, definition: %{"id" => name, "version" => "1"}})

      assert {:ok, %{status: :paused}} = engine.run(workflow, "go", continuation: config)
      assert {:ok, [request]} = Continuation.pending(store, name)
      refute_received {:execution, _, _, _}

      assert {:ok, %{continuation: approved}} =
               Continuation.decide(store, request, :approve, host())

      assert {:ok, %{status: :succeeded, steps: [result]}} =
               engine.resume(workflow, approved, continuation: config)

      assert [%{status: :succeeded, content: %{"operation_id" => id}}] = returns(result)
      assert_received {:execution, %{id: ^id}, "once", _}
      assert {:ok, %{effects: effects}} = Continuation.get(store, name)
      assert [%{effect_id: ^id, state: :confirmed}] = Enum.filter(effects, &(&1.kind == :tool))
      refute_received {:execution, _, _, _}
    end
  end

  defp host, do: [actor: :host, authorize: fn :host, _, _ -> {:ok, "owner"} end]
  defp admin(op), do: Keyword.put(host(), :operation_id, op)

  defp start_store do
    start_supervised!({Store.ETS, name: __MODULE__.Snapshots})
    Store.scoped({Store.ETS, __MODULE__.Snapshots}, "project-a")
  end

  defp continuation(store),
    do: %{
      store: store,
      id: "sandbox-test",
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 10_000,
      definition: %{"id" => "sandbox-definition", "version" => "1"},
      policy: %{"id" => "sandbox-policy", "version" => "1"},
      model_ref: %{"id" => "sandbox-model", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
end
