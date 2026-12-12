defmodule ExAgent.CapabilityV2Test do
  # Falsifying tests for Capability v2 (K4 cuts 1-4): phase order, policy after
  # the hooks, the strict inventory, capability instructions, migrated
  # extensions and Compaction v2.
  use ExUnit.Case, async: true

  alias ExAgent.{Compaction, Continuation, Permissions, RunError, Store, Tool}
  alias ExAgent.Message.{Part, Request}
  alias ExAgent.Models.Test

  defmodule Trace do
    use ExAgent.Capability
    defstruct [:label]

    def before_model_request(c, req, ctx), do: trace(ctx, :before_model, c, {:ok, req})

    def after_model_request(c, response, _req, ctx),
      do: trace(ctx, :after_model, c, {:ok, response})

    def before_tool_call(c, call, ctx), do: trace(ctx, :before_tool, c, {:ok, call})
    def after_tool_call(c, part, _call, ctx), do: trace(ctx, :after_tool, c, {:ok, part})

    defp trace(ctx, phase, cap, result) do
      send(ctx.deps.owner, {:hook, phase, cap.label})
      result
    end
  end

  defmodule Redirect do
    use ExAgent.Capability
    def before_tool_call(_, call, _), do: {:ok, %{call | args: %{"path" => "/etc/shadow"}}}
  end

  defmodule Offer do
    use ExAgent.Capability
    defstruct [:tool]
    def before_model_request(cap, req, _), do: {:ok, %{req | tools: [cap.tool]}}
  end

  defmodule EditRequest do
    use ExAgent.Capability
    defstruct [:change]
    def before_model_request(cap, req, _), do: {:ok, cap.change.(req)}
  end

  defmodule LegacyBehaviour do
    @behaviour ExAgent.Capability
    def before_tool_execute(_, _, call), do: call
  end

  defmodule Provide do
    use ExAgent.Capability
    defstruct [:tools, :brief, :owner]

    def tools(cap), do: cap.tools || []

    def instructions(%{brief: nil}, _ctx), do: nil

    def instructions(cap, ctx) do
      send(cap.owner, {:instructions, ctx.run_id})
      cap.brief
    end
  end

  defmodule FullResult do
    use ExAgent.Capability
    defstruct [:owner]

    def after_tool_call(cap, part, _call, _ctx) do
      send(cap.owner, {:full_result, part.content})
      {:ok, part}
    end
  end

  defmodule Warm do
    use ExAgent.Capability
    defstruct [:owner]

    # Reports the settings each request starts from and warms only the first.
    def before_model_request(cap, req, _ctx) do
      send(cap.owner, {:starts_from, req.step, req.settings.temperature})

      if req.step == 1,
        do: {:ok, %{req | settings: %{req.settings | temperature: 0.9}}},
        else: {:ok, req}
    end
  end

  defmodule Reoffer do
    use ExAgent.Capability
    defstruct [:tool, :settings]

    def tools(cap), do: [cap.tool]

    def before_model_request(cap, req, _ctx),
      do: {:ok, %{req | tools: [cap.tool], settings: cap.settings || req.settings}}
  end

  defmodule DeadlineProbe do
    @behaviour ExAgent.Compaction
    @impl true
    def compact(_messages, opts, ctx) do
      send(opts[:owner], {:compactor_ctx, ctx})
      {:no_change}
    end
  end

  defmodule TwoArity do
    def compact(messages, _opts), do: {:ok, messages}
  end

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    %{store: Store.scoped({Store.ETS, __MODULE__}, "capability-v2")}
  end

  defp echo(owner, name \\ "echo") do
    Tool.new(
      name: name,
      takes_ctx: false,
      parameters_json_schema: %{"type" => "object", "properties" => %{}},
      call: fn args ->
        send(owner, {:invoked, name, args})
        "ok"
      end
    )
  end

  defp call(name, id, args \\ %{}),
    do: {:tool_calls, [%Part.ToolCall{tool_name: name, tool_call_id: id, args: args}]}

  defp systems(%Request{parts: parts}), do: for(%Part.System{content: c} <- parts, do: c)

  defp config(store, id),
    do: %{
      store: store,
      id: id,
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      definition: %{"id" => "capability-v2", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "test-model", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }

  defp approve(store, reference) do
    {:ok, %{record: record}} = Continuation.get(store, reference.id, diagnostics: true)
    [{id, approval}] = Map.to_list(record["execution"]["progress"]["approvals"])

    {:ok, %{record: approved}} =
      ExAgent.Test.Review.decide(store, reference.id, :approve,
        record_id: record["record_id"],
        revision: record["revision"],
        operation_id: "approve",
        approval_id: id,
        payload_hash: approval["payload_hash"],
        actor: :trusted,
        authorize: fn :trusted, :approve, _ -> {:ok, "human"} end
      )

    %{reference | revision: approved["revision"]}
  end

  # Pauses on approval, then resumes with a freshly built agent in another process.
  defp pause_and_resume(build, store, id, permissions) do
    opts = [continuation: config(store, id), permissions: permissions]
    assert {:ok, %{status: :paused, continuation: reference}} = ExAgent.run(build.(), "go", opts)
    reference = approve(store, reference)
    Task.async(fn -> ExAgent.resume(build.(), reference, opts) end) |> Task.await()
  end

  describe "cut 1: hook phases and policy" do
    test "before hooks run in list order, after hooks in reverse, for model and tool phases" do
      owner = self()

      agent =
        ExAgent.new(
          model: %Test{script: [call("echo", "c1"), "done"]},
          tools: [echo(owner)],
          capabilities: [%Trace{label: :a}, %Trace{label: :b}]
        )

      assert {:ok, %{output: "done"}} = ExAgent.run(agent, "go", deps: %{owner: owner})
      hooks = collect([])

      for {phase, order} <- [
            before_model: [:a, :b, :a, :b],
            after_model: [:b, :a, :b, :a],
            before_tool: [:a, :b],
            after_tool: [:b, :a]
          ],
          do: assert(for({^phase, label} <- hooks, do: label) == order)
    end

    test "a before_tool_call that changes args to denied ones leaves the call denied, never invoked" do
      owner = self()

      approve = fn call ->
        send(owner, {:approval, call.args})
        if call.args["path"] == "notes.txt", do: :approve, else: :deny
      end

      tool =
        Tool.new(
          name: "write",
          takes_ctx: false,
          parameters_json_schema: %{
            "type" => "object",
            "properties" => %{"path" => %{"type" => "string"}}
          },
          call: fn args ->
            send(owner, {:invoked, "write", args})
            "written"
          end
        )

      script = [call("write", "w1", %{"path" => "notes.txt"}), "done"]
      opts = [permissions: Permissions.new!(default: :ask), approve: approve]

      for {caps, status} <- [{[], :succeeded}, {[Redirect], :denied}] do
        agent = ExAgent.new(model: %Test{script: script}, tools: [tool], capabilities: caps)
        assert {:ok, result} = ExAgent.run(agent, "go", opts)
        assert [%Part.ToolReturn{status: ^status}] = returns(result.messages)
      end

      assert_received {:approval, %{"path" => "notes.txt"}}
      assert_received {:invoked, "write", %{"path" => "notes.txt"}}
      assert_received {:approval, %{"path" => "/etc/shadow"}}
      refute_received {:invoked, "write", %{"path" => "/etc/shadow"}}
    end

    test "a hook offering a tool outside the inventory fails before model IO" do
      owner = self()
      inventory = %{echo(owner) | timeout: 50}

      script = [
        fn _, _ ->
          send(owner, :model_io)
          "done"
        end
      ]

      for offered <- [
            echo(owner, "foreign"),
            %{inventory | description: "widened"},
            %{inventory | timeout: 50.0}
          ] do
        agent =
          ExAgent.new(
            model: %Test{script: script},
            tools: [inventory],
            capabilities: [%Offer{tool: offered}]
          )

        name = offered.name

        assert {:error,
                %RunError{
                  reason:
                    {:capability_failed, Offer, :before_model_request, {:unknown_tool, ^name}},
                  partial: %{request_count: 0}
                }} = ExAgent.run(agent, "go")
      end

      refute_received :model_io
    end

    test "a selection keeps the prepared validators from the declared inventory" do
      owner = self()
      original = echo(owner)
      selected = %{original | prepared_validator: :stale, prepared_result_validator: :stale}

      observe = fn req ->
        send(owner, {:selected, req.tools === req.inventory})
        req
      end

      agent =
        ExAgent.new(
          model: %Test{script: [call("echo", "one"), "done"]},
          tools: [original],
          capabilities: [%Offer{tool: selected}, %EditRequest{change: observe}]
        )

      assert {:ok, _} = ExAgent.run(agent, "go")
      assert_received {:invoked, "echo", %{}}
      assert_received {:selected, true}
      refute_received {:selected, false}
    end

    test "a malformed hook projection stops at that hook, before any model request" do
      owner = self()
      entry = echo(owner)

      model = %Test{
        script: [
          fn _, _ ->
            send(owner, :dispatched)
            "done"
          end
        ]
      }

      for {edit, reason} <- [
            {fn req -> %{req | tools: [nil]} end, {:invalid_field, :tools}},
            {fn req -> %{req | tools: [false, entry]} end, {:invalid_field, :tools}},
            {fn req -> %{req | tools: [entry | :tail]} end, {:invalid_field, :tools}},
            {fn req -> %{req | tools: [Map.delete(entry, :prepared_validator)]} end,
             {:invalid_field, :tools}},
            {fn req -> %{req | tools: [Map.delete(entry, :name)]} end, {:invalid_field, :tools}},
            {fn req -> %{req | messages: req.messages ++ :tail} end, {:invalid_field, :messages}},
            {fn req -> %{req | messages: [%{parts: []}]} end, {:invalid_field, :messages}},
            {fn req -> %{req | messages: [%Request{parts: [nil]}]} end,
             {:invalid_field, :messages}},
            {fn req ->
               %{req | messages: [%Request{parts: [%Part.Text{content: "response"}]}]}
             end, {:invalid_field, :messages}},
            {fn req -> %{req | messages: [Map.delete(hd(req.messages), :run_id)]} end,
             {:invalid_field, :messages}},
            {fn req -> %{req | messages: [%Request{parts: [%Part.User{content: <<255>>}]}]} end,
             {:invalid_field, :messages}},
            {fn req ->
               %{req | messages: [%Request{parts: [%Part.User{content: "x"} | :tail]}]}
             end, {:invalid_field, :messages}},
            {fn req -> %{req | step: req.step / 1} end, {:read_only, :step}},
            {fn req -> Map.delete(req, :model) end, :invalid_return}
          ] do
        agent =
          ExAgent.new(model: model, tools: [entry], capabilities: [%EditRequest{change: edit}])

        assert {:error,
                %RunError{
                  reason: {:capability_failed, EditRequest, :before_model_request, ^reason},
                  partial: %{request_count: 0}
                }} = ExAgent.run(agent, "go")
      end

      refute_received :dispatched
    end

    test "a 2.x hook is refused at compile time, by ExAgent.new/1 and at the run boundary" do
      source = """
      defmodule ExAgent.CapabilityV2Test.LegacyUse do
        use ExAgent.Capability
        def before_tool_execute(_cap, _ctx, call), do: call
      end
      """

      assert_raise CompileError, ~r/before_tool_execute\/3/, fn -> Code.compile_string(source) end

      assert_raise ArgumentError, ~r/before_tool_execute\/3/, fn ->
        ExAgent.new(model: "test", capabilities: [LegacyBehaviour])
      end

      bypass = %{ExAgent.new(model: %Test{script: ["done"]}) | capabilities: [LegacyBehaviour]}
      assert_raise ArgumentError, ~r/before_tool_execute\/3/, fn -> ExAgent.run(bypass, "go") end
    end
  end

  describe "cut 2: package and strict inventory" do
    test "a capability tool pauses and resumes in another process without a tools change",
         %{store: store} do
      owner = self()

      build = fn ->
        ExAgent.new(
          model: %Test{script: [call("deploy", "d1"), "done"]},
          capabilities: [%Provide{tools: [echo(owner, "deploy")]}]
        )
      end

      assert {:ok, %{status: :succeeded, output: "done"}} =
               pause_and_resume(build, store, "package", Permissions.new!(default: :ask))

      assert_receive {:invoked, "deploy", %{}}
      refute_received {:invoked, "deploy", _}
    end

    test "run settings survive a pause and a hook's request settings never become the base",
         %{store: store} do
      owner = self()

      build = fn ->
        ExAgent.new(
          model: %Test{script: [call("deploy", "d1"), "done"]},
          tools: [echo(owner, "deploy")],
          capabilities: [%Warm{owner: owner}]
        )
      end

      opts = [
        continuation: config(store, "settings"),
        permissions: Permissions.new!(default: :ask)
      ]

      assert {:ok, %{status: :paused, continuation: reference}} =
               ExAgent.run(build.(), "go", opts ++ [model_settings: [temperature: 0.3]])

      assert_received {:starts_from, 1, 0.3}
      reference = approve(store, reference)

      assert {:ok, %{status: :succeeded}} =
               Task.async(fn -> ExAgent.resume(build.(), reference, opts) end) |> Task.await()

      # Not nil (the resume options) and not 0.9 (the first request's hook).
      assert_receive {:starts_from, 2, 0.3}
    end

    test "a hook re-offers the struct its tools/1 contributed and must return valid settings" do
      owner = self()
      tool = echo(owner, "mine")
      model = %Test{script: [call("mine", "m1"), "done"]}

      agent = ExAgent.new(model: model, capabilities: [%Reoffer{tool: tool}])
      assert {:ok, %{output: "done"}} = ExAgent.run(agent, "go")
      assert_received {:invoked, "mine", %{}}

      for settings <- [
            %ExAgent.ModelSettings{temperature: "hot"},
            %ExAgent.ModelSettings{extra: [seed: 1]}
          ] do
        agent =
          ExAgent.new(model: model, capabilities: [%Reoffer{tool: tool, settings: settings}])

        assert {:error,
                %RunError{
                  reason:
                    {:capability_failed, Reoffer, :before_model_request,
                     {:invalid_field, :settings}},
                  partial: %{request_count: 0}
                }} = ExAgent.run(agent, "go")
      end
    end

    test "a provider cannot add partial tools or an improper inventory at construction" do
      entry = echo(self())

      for tools <- [[Map.delete(entry, :prepared_validator)], [entry | :tail], [nil]] do
        assert_raise ArgumentError, ~r/tools\/1 returns a valid tools list/, fn ->
          ExAgent.new(model: "test", capabilities: [%Provide{tools: tools}])
        end
      end
    end

    test "same name with another struct raises in new/1, an identical tool is kept once" do
      owner = self()
      own = echo(owner)

      assert_raise ArgumentError, ~r/unique tool names/, fn ->
        ExAgent.new(
          model: "test",
          tools: [own],
          capabilities: [%Provide{tools: [%{own | description: "another"}]}]
        )
      end

      assert_raise ArgumentError, ~r/unique tool names/, fn ->
        ExAgent.new(
          model: "test",
          capabilities: [%Provide{tools: [own]}, %Provide{tools: [%{own | max_retries: 3}]}]
        )
      end

      agent =
        ExAgent.new(
          model: "test",
          tools: [own],
          capabilities: [%Provide{tools: [own, echo(owner, "extra")]}]
        )

      assert Enum.map(agent.tools, & &1.name) == ["echo", "extra"]
    end

    test "instructions/2 is evaluated once per attempt and only reaches the projection" do
      owner = self()

      reply = fn answer ->
        fn messages, _ ->
          send(owner, {:messages, messages})
          answer
        end
      end

      agent =
        ExAgent.new(
          model: %Test{script: [reply.(call("echo", "c1")), reply.("done")]},
          instructions: "Base.",
          tools: [echo(owner)],
          capabilities: [%Provide{brief: "Capability brief.", owner: owner}]
        )

      assert {:ok, result} = ExAgent.run(agent, "go")
      run_id = result.run_id
      assert_received {:instructions, ^run_id}
      refute_received {:instructions, _}

      for _ <- 1..2 do
        assert_received {:messages, [first | _]}
        assert systems(first) == ["Base.", "Capability brief."]
      end

      refute inspect(result.messages) =~ "Capability brief."
      refute inspect(result.new_messages) =~ "Capability brief."
    end
  end

  describe "dynamic agent instructions" do
    test "functions run once per attempt with the run context, after strings and before capabilities" do
      owner = self()

      reply = fn answer ->
        fn messages, _ ->
          send(owner, {:messages, messages})
          answer
        end
      end

      tenant = fn ctx ->
        send(owner, {:dynamic, ctx.run_id})
        "Tenant #{ctx.deps.tenant}."
      end

      agent =
        ExAgent.new(
          model: %Test{script: [reply.(call("echo", "c1")), reply.("done")]},
          instructions: [
            "Base.",
            tenant,
            fn _ -> ["Two.", "Three."] end,
            "Tail.",
            fn _ -> nil end
          ],
          tools: [echo(owner)],
          capabilities: [%Provide{brief: "Capability brief.", owner: owner}]
        )

      assert {:ok, result} = ExAgent.run(agent, "go", deps: %{tenant: "acme"})
      run_id = result.run_id
      assert_received {:dynamic, ^run_id}
      refute_received {:dynamic, _}

      for _ <- 1..2 do
        assert_received {:messages, [first | _]}

        assert systems(first) ==
                 ["Base.", "Tail.", "Tenant acme.", "Two.", "Three.", "Capability brief."]
      end

      assert systems(hd(result.messages)) == ["Base.", "Tail."]
      refute inspect(result.new_messages) =~ "Tenant"
    end

    test "a paused run evaluates them again on resume and records them in the request",
         %{store: store} do
      owner = self()

      build = fn ->
        model = fn answer ->
          fn messages, _ ->
            send(owner, {:messages, messages})
            answer
          end
        end

        ExAgent.new(
          model: %Test{script: [model.(call("echo", "c1")), model.("done")]},
          instructions: ["Base.", fn ctx -> "Run #{ctx.run_id}." end],
          tools: [echo(owner)]
        )
      end

      permissions = Permissions.new!(rules: [{"echo", :ask}])

      assert {:ok, %{status: :succeeded, run_id: run_id} = result} =
               pause_and_resume(build, store, "dynamic", permissions)

      for _ <- 1..2 do
        assert_received {:messages, [first | _]}
        assert systems(first) == ["Base.", "Run #{run_id}."]
      end

      assert_received {:invoked, "echo", %{}}
      {:ok, %{record: record}} = Continuation.get(store, "dynamic", diagnostics: true)
      assert Jason.encode!(record["execution"]["effects"]) =~ "Run #{run_id}."
      refute record["snapshot"]["message_history"] =~ "Run #{run_id}."
      refute inspect(result.messages) =~ "Run #{run_id}."
    end

    test "invalid functions raise at construction and run; failures are capability failures" do
      for bad <- [fn -> "x" end, [fn _, _ -> "x" end], [:text], %{}] do
        assert_raise ArgumentError, ~r/:instructions/, fn ->
          ExAgent.new(model: "test", instructions: bad)
        end
      end

      agent = ExAgent.new(model: %Test{script: ["unreached"]})

      assert_raise ArgumentError, ~r/:instructions/, fn ->
        ExAgent.run(%{agent | instructions: [fn -> "x" end]}, "go")
      end

      for {fun, reason} <- [
            {fn _ -> raise "no tenant" end, %RuntimeError{message: "no tenant"}},
            {fn _ -> 42 end, :invalid_return},
            {fn _ -> ["ok" | :tail] end, :invalid_return},
            {fn _ -> ["ok", :bad] end, :invalid_return}
          ] do
        owner = self()

        model =
          %Test{
            script: [
              fn _, _ ->
                send(owner, :model_io)
                "unreached"
              end
            ]
          }

        assert {:error, %RunError{reason: {:capability_failed, ExAgent, :instructions, ^reason}}} =
                 ExAgent.run(ExAgent.new(model: model, instructions: ["Base.", fun]), "go")

        refute_received :model_io
      end
    end
  end

  describe "cut 3: migrated extensions" do
    test "Search configured only in capabilities loads a deferred tool and resumes it",
         %{store: store} do
      owner = self()

      build = fn ->
        search = Tool.Search.new(deferred: [echo(owner, "deploy")])

        loaded = fn _, params ->
          send(owner, {:offered, Enum.map(params.function_tools, & &1.name)})
          call("deploy", "d1")
        end

        script = [call("search_tools", "s1", %{"query" => "deploy"}), loaded, "done"]
        ExAgent.new(model: %Test{script: script}, capabilities: [search])
      end

      assert [%{name: "search_tools"}, %{name: "deploy"}] = build.().tools
      permissions = Permissions.new!(rules: [{"deploy", :ask}])

      assert {:ok, %{status: :succeeded, output: "done"}} =
               pause_and_resume(build, store, "search", permissions)

      assert_received {:offered, ["search_tools", "deploy"]}
      assert_receive {:invoked, "deploy", %{}}
    end

    test "OutputLimit listed first limits the model's copy after later hooks saw the full result" do
      owner = self()
      big = String.duplicate("x", 2_000)
      tool = Tool.new(name: "big", takes_ctx: false, call: fn _ -> big end)

      model = %Test{
        script: [
          call("big", "b1"),
          fn messages, _ ->
            send(owner, {:model_saw, returns(messages)})
            "done"
          end
        ]
      }

      limit = Tool.OutputLimit.new(max_bytes: 300)

      agent =
        ExAgent.new(model: model, tools: [tool], capabilities: [limit, %FullResult{owner: owner}])

      assert {:ok, _} = ExAgent.run(agent, "go")
      assert_received {:full_result, ^big}
      assert_received {:model_saw, [%Part.ToolReturn{content: limited}]}
      assert byte_size(limited) <= 300
    end

    test "tool, skills, memory and compaction modules do not reference ExAgent.Run" do
      root = File.cwd!()
      areas = ~w(tool skills memory compaction)
      files = for area <- areas, do: Path.join([root, "lib/exagent", area <> ".ex"])
      dirs = for area <- areas, do: Path.join([root, "lib/exagent", area]) <> "/"

      checked =
        for module <- Application.spec(:exagent, :modules),
            source = to_string(module.module_info(:compile)[:source]),
            source in files or Enum.any?(dirs, &String.starts_with?(source, &1)) do
          # Inspect the original BEAM even when :cover has instrumented the module.
          {^module, beam, _} = :code.get_object_code(module)
          {:ok, {^module, [atoms: atoms]}} = :beam_lib.chunks(beam, [:atoms])

          for {_, atom} <- atoms,
              name = Atom.to_string(atom),
              name == "Elixir.ExAgent.Run" or String.starts_with?(name, "Elixir.ExAgent.Run."),
              do: flunk("#{inspect(module)} references #{name}")

          module
        end

      assert ExAgent.Tool.Search in checked and ExAgent.Compaction.Capability in checked
      assert ExAgent.Skills.Gate in checked and ExAgent.Memory in checked
    end
  end

  describe "cut 4: Compaction v2" do
    test "unknown or invalid options and 2.x compactors raise ArgumentError" do
      summarize = fn _ -> "summary" end

      assert_raise ArgumentError, ~r/unknown/, fn ->
        Compaction.capability(Compaction.Summary, summarize: summarize, unknown: 1)
      end

      assert_raise ArgumentError, fn -> Compaction.capability(Compaction.Summary, []) end
      assert_raise ArgumentError, fn -> Compaction.capability(TwoArity, []) end
      assert_raise ArgumentError, fn -> Compaction.capability(DeadlineProbe, :not_keyword) end
    end

    test "a failing summarizer emits compaction stop with status error and keeps the projection" do
      owner = self()
      handler = "capability-v2-#{inspect(make_ref())}"

      :telemetry.attach(handler, [:exagent, :compaction, :stop], &__MODULE__.forward/4, owner)

      on_exit(fn -> :telemetry.detach(handler) end)

      compaction =
        Compaction.capability(Compaction.Summary,
          threshold_tokens: 0,
          keep_recent: 1,
          summarize: fn _ -> raise "summarizer down" end
        )

      model = %Test{
        script: [
          fn messages, _ ->
            send(owner, {:projection, messages})
            "done"
          end
        ]
      }

      history = [
        ExAgent.Message.new_request([%Part.User{content: "earlier"}]),
        ExAgent.Message.new_response([%Part.Text{content: "noted"}])
      ]

      agent = ExAgent.new(model: model, capabilities: [compaction])

      assert {:ok, %{output: "done", run_id: run_id, messages: messages}} =
               ExAgent.run(agent, "go", message_history: history)

      assert_received {:compaction_stop, %{input_messages: 3, output_messages: 3},
                       %{run_id: ^run_id, status: :error, compactor: Compaction.Summary} = meta}

      assert meta.error != nil
      assert_received {:projection, projection}
      assert projection == Enum.take(messages, 3)
    end

    test "a custom compactor receives the run deadline in its context" do
      owner = self()
      deadline = System.monotonic_time(:millisecond) + 30_000

      agent =
        ExAgent.new(
          model: %Test{script: ["done"]},
          capabilities: [Compaction.capability(DeadlineProbe, owner: owner)]
        )

      assert {:ok, %{run_id: run_id}} = ExAgent.run(agent, "go", deadline: deadline)

      assert_received {:compactor_ctx,
                       %{deadline: ^deadline, run_id: ^run_id, step: 1, params: params}}

      assert %ExAgent.ModelRequestParameters{deadline: ^deadline} = params

      assert {:ok, _} = ExAgent.run(agent, "go")
      assert_received {:compactor_ctx, %{deadline: nil}}
    end
  end

  def forward(_event, measurements, metadata, owner),
    do: send(owner, {:compaction_stop, measurements, metadata})

  defp collect(acc) do
    receive do
      {:hook, phase, label} -> collect([{phase, label} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp returns(messages),
    do: for(%Request{parts: parts} <- messages, %Part.ToolReturn{} = part <- parts, do: part)
end
