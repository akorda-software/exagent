defmodule ExAgent.FlowRuntimeTest do
  use ExUnit.Case, async: false
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Continuation.{Frame, Record}
  alias ExAgent.{Continuation, Store, Tool}
  alias ExAgent.Message.Part.ToolCall

  defmodule FatalWrapper do
    use ExAgent.Capability
    defstruct []
    def after_tool_call(_, _, _, _), do: raise("confirmed wrapper failure")
  end

  defmodule UnportableOutput do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:value, :integer)
    end

    def changeset(output, args), do: Ecto.Changeset.cast(output, args, [:value])
  end

  defp ref(id), do: %{"id" => id, "version" => "1"}

  defp codec,
    do: %{
      dump: fn m -> {:ok, %{"index" => m.index}} end,
      load: fn m, d -> {:ok, %{m | index: d["index"]}} end
    }

  defp agent(script, tools \\ []),
    do: ExAgent.new(model: %ExAgent.Models.Test{script: script}, tools: tools)

  defp branch(id, agent),
    do: %{
      id: id,
      agent: agent,
      definition: ref(id),
      policy: ref("policy"),
      model_ref: ref("model"),
      output_ref: ref("output"),
      model_codec: codec()
    }

  defp call(name, id, args \\ %{}), do: %ToolCall{tool_name: name, tool_call_id: id, args: args}

  defp effect(owner, name, result \\ "raw") do
    Tool.new(
      name: name,
      takes_ctx: false,
      parameters_json_schema: %{"type" => "object"},
      call: fn _ ->
        send(owner, {:effect, name, self()})
        {:ok, result}
      end
    )
  end

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "flow-runtime")

    %{
      store: store,
      config: %{
        store: store,
        id: "flow",
        policy: ref("policy"),
        durability: :ephemeral,
        expires_at: nil,
        lease_ms: 600_000
      }
    }
  end

  test "admission refusals carry the leaf's current attempt to the writer" do
    owner = self()

    writer =
      spawn(fn ->
        receive do
          {:"$gen_call", from, message} ->
            send(owner, {:refusal, message})
            GenServer.reply(from, :ok)
        end
      end)

    leaf = %{
      continuation: writer,
      continuation_version: 11,
      attempt_id: "attempt",
      run_id: "node"
    }

    assert :ok = ExAgent.Continuation.Writer.reject_request(leaf, :deadline_exceeded)
    assert_received {:refusal, {:reject_request, "attempt", "node", :deadline_exceeded}}
  end

  test "only the registered active owner can certify admission for its node and attempt" do
    alias ExAgent.Continuation.Writer
    attempt = "current"
    link = fn step -> %{"link" => %{"kind" => "step", "step_id" => step}} end
    children = %{"a" => link.("A"), "b" => link.("B")}
    worker = %{pid: self(), done: false, down: false}
    key = {attempt, "branch:A", nil, nil, :branch}

    for version <- [10, 11] do
      frame = %{"frame_version" => version, "children" => children}
      nodes = Map.new(children, fn {id, _} -> {id, %{state: %{attempt_id: attempt}}} end)

      state = %{
        record: %{
          "execution" => %{
            "state" => "claimed",
            "attempt_id" => attempt,
            "progress" => %{"runtime" => frame}
          }
        },
        checkpoint: %{pending: nil},
        nodes: nodes,
        owner: self(),
        workers: %{key => worker}
      }

      other = Process.whereis(:init)
      invalid = [{"a", "stale", self()}, {"a", attempt, other}, {"absent", attempt, self()}]
      invalid = if version == 11, do: [{"b", attempt, self()} | invalid], else: invalid

      for {id, token, pid} <- invalid do
        assert {:reply, {:error, :invalid_continuation_worker}, ^state} =
                 Writer.handle_call(
                   {:reject_request, token, id, :deadline_exceeded},
                   {pid, make_ref()},
                   state
                 )
      end
    end
  end

  for module <- [Composition, Flow] do
    @tag workflow: module
    test "#{inspect(module)} certifies a declared deferral rejection before tool intent",
         %{workflow: module} = c do
      tool = %{effect(self(), "render") | requires_deferral: true}
      leaf = branch("leaf", agent([{:tool_calls, [call("render", "r")]}], [tool]))
      kind = if module == Flow, do: :parallel, else: :sequence
      definition = module.new(kind: kind, id: "deferral", version: "1", steps: [leaf])

      assert {:error,
              %ExAgent.RunError{reason: {:tool_requires_deferral, "render"}, partial: result}} =
               module.run(definition, "render", continuation: c.config)

      assert [%{status: :failed}] = result.steps

      assert {:ok, %{effects: effects, status: :failed, record: record, continuation: reference}} =
               Continuation.get(c.store, "flow", diagnostics: true)

      refute Enum.any?(effects, &(&1.kind == :tool))
      [batch] = Map.values(record["execution"]["progress"]["runtime"]["tool_batches"])

      assert %{"state" => "settled", "source" => %{"kind" => "host"}, "result" => bytes} =
               batch["calls"]["r"]

      assert {:ok, [%{parts: [%{status: :not_executed}]}]} = ExAgent.Message.from_json(bytes)

      assert {:error,
              %ExAgent.RunError{reason: {:workflow_failed, %{"code" => "tool_requires_deferral"}}}} =
               module.resume(definition, reference, continuation: c.config)

      refute_received {:effect, "render", _}
    end

    @tag workflow: module
    test "#{inspect(module)} rejects overflow recovery before leaf dispatch",
         %{workflow: module} = c do
      leaf = %{
        agent(["unexpected"])
        | context_overflow: {ExAgent.Compaction.ClearToolResults, []}
      }

      kind = if module == Flow, do: :parallel, else: :sequence

      owner = self()

      first =
        agent([
          fn ->
            send(owner, :first_dispatch)
            "done"
          end
        ])

      workflow =
        module.new(
          kind: kind,
          id: "overflow",
          version: "1",
          steps: [branch("first", first), branch("leaf", leaf)]
        )

      assert {:error,
              %{
                reason: {:unsupported, :composition_request_projection},
                partial: %{request_count: 0}
              }} =
               module.run(workflow, "go", continuation: c.config)

      refute_received :first_dispatch
      assert {:error, :not_found} = Continuation.get(c.store, "flow")
    end

    @tag workflow: module, tmp_dir: true
    test "#{inspect(module)} persists bounded ordered validation feedback and verifies it on restore",
         %{workflow: module} = c do
      owner = self()
      fields = Map.new(1..60, fn i -> {"field_#{i}", %{"type" => "integer"}} end)
      args = Map.new(fields, fn {k, _} -> {k, "invalid"} end)

      tool =
        Tool.new(
          name: "checked",
          parameters_json_schema: %{"type" => "object", "properties" => fields},
          call: fn _, _ -> send(owner, :invalid_effect) end
        )

      step =
        branch(
          "B",
          agent(
            [
              {:tool_calls, [call("checked", "bad", args)]},
              fn messages, _ ->
                send(owner, {:feedback, ExAgent.Message.parts(messages)})
                "done"
              end
            ],
            [tool]
          )
        )

      kind = if module == Flow, do: :parallel, else: :sequence
      definition = module.new(kind: kind, id: "validation", version: "1", steps: [step])
      assert {:ok, result} = module.run(definition, "root", continuation: c.config)
      assert_receive {:feedback, parts}
      feedback = Enum.find(parts, &match?(%ExAgent.Message.Part.ToolReturn{}, &1)).content
      details = Jason.decode!(feedback)
      assert {:error, expected} = Tool.validate_args(tool, args)
      expected = expected |> Jason.encode!() |> Jason.decode!()
      assert length(expected) >= 60
      assert details["truncated"] > 0
      assert details["truncated"] + length(details["errors"]) == length(expected)
      assert details["errors"] == Enum.take(expected, length(details["errors"]))
      assert {:ok, record} = Store.load_record(c.store, :agent, "flow")
      [batch] = Map.values(record["execution"]["progress"]["runtime"]["tool_batches"])
      error = batch["calls"]["bad"]["raw"]["control"]["error"]
      assert error["details"] == details and byte_size(Jason.encode!(error)) <= 4096

      path = Path.join(c.tmp_dir, "evidence.json")
      File.write!(path, Jason.encode!(record))
      paths = Path.wildcard(Path.join([Mix.Project.build_path(), "lib", "*", "ebin"]))

      script = """
      [path] = System.argv()
      {:ok, record} = ExAgent.Continuation.Record.decode(File.read!(path), {"flow-runtime", :agent, "flow"})
      [batch] = Map.values(record["execution"]["progress"]["runtime"]["tool_batches"])
      {:ok, [request]} = ExAgent.Message.from_json(batch["calls"]["bad"]["raw"]["result"])
      IO.write(hd(request.parts).content)
      """

      assert {^feedback, 0} =
               System.cmd(
                 System.find_executable("elixir"),
                 ["--erl", "+S 2:2"] ++
                   Enum.flat_map(paths, &["-pa", &1]) ++ ["-e", script, "--", path]
               )

      assert {:ok, ^result} =
               module.resume(definition, result.continuation, continuation: c.config)

      [key] = Map.keys(record["execution"]["progress"]["runtime"]["tool_batches"])

      corrupted =
        put_in(
          record,
          [
            "execution",
            "progress",
            "runtime",
            "tool_batches",
            key,
            "calls",
            "bad",
            "raw",
            "control",
            "error",
            "details",
            "truncated"
          ],
          0
        )

      # Keep both control copies consistent; only the confirmed raw bytes now disagree.
      path = [
        "execution",
        "progress",
        "runtime",
        "tool_batches",
        key,
        "calls",
        "bad",
        "control",
        "error",
        "details",
        "truncated"
      ]

      corrupted = put_in(corrupted, path, 0)
      {:ok, physical} = Record.key({c.store.namespace, :agent, "flow"})
      bytes = Jason.encode!(corrupted)
      :ets.insert(__MODULE__, {physical, bytes})

      assert {:error, %ExAgent.RunError{partial: %{error_phase: :open}}} =
               module.resume(definition, result.continuation, continuation: c.config)

      assert [{^physical, ^bytes}] = :ets.lookup(__MODULE__, physical)
      refute_received {:feedback, _}
      refute_received :invalid_effect
    end
  end

  for module <- [Composition, Flow] do
    @tag workflow: module
    test "#{inspect(module)} rejects a claimed reference before another model call",
         %{workflow: module} = c do
      owner = self()

      leaf =
        agent([
          fn _, _ ->
            send(owner, {:model_started, self()})

            receive do
              :release -> "done"
            end
          end
        ])

      kind = if module == Flow, do: :parallel, else: :sequence
      definition = module.new(kind: kind, id: "claimed", version: "1", steps: [branch("A", leaf)])
      task = Task.async(fn -> module.run(definition, "root", continuation: c.config) end)
      assert_receive {:model_started, pid}, 5000
      {:ok, record} = Store.load_record(c.store, :agent, "flow")
      ref = %{ExAgent.SequenceApprovalFixture.reference(record) | id: "flow"}

      assert {:error, %ExAgent.RunError{reason: {:continuation_not_ready, :claimed}}} =
               module.resume(definition, ref, continuation: c.config)

      assert {:ok, ^record} = Store.load_record(c.store, :agent, "flow")
      send(pid, :release)
      assert {:ok, _} = Task.await(task)
      refute_received {:model_started, _}
    end
  end

  test "router checkpoints trusted selection and terminal projection is data only", c do
    owner = self()

    d =
      Flow.new(
        id: "route",
        version: "1",
        kind: :router,
        select_version: "1",
        select: fn input ->
          send(owner, {:selected, input})
          {:ok, "B"}
        end,
        steps: [
          branch("A", agent([{:tool_calls, [call("a", "a")]}, "A"], [effect(owner, "a")])),
          branch("B", agent([{:tool_calls, [call("b", "b")]}, "B"], [effect(owner, "b")]))
        ]
      )

    assert_raise ArgumentError, fn -> Composition.run(d, "root", continuation: c.config) end

    assert {:error, :not_found} = Continuation.get(c.store, "flow")
    refute_received {:selected, _}

    assert {:ok, result} = Flow.run(d, "root", continuation: c.config)
    assert result.status == :succeeded

    assert result.output == [
             %{
               "id" => "B",
               "status" => "succeeded",
               "output" => "B",
               "output_omitted" => nil,
               "error" => nil
             }
           ]

    assert result.request_count == 2 and result.tool_calls == 1
    assert_receive {:selected, "root"}
    assert_receive {:effect, "b", pid}
    refute Process.alive?(pid)
    refute_receive {:effect, "a", _}
    {:ok, record} = Store.load_record(c.store, :agent, "flow")
    assert :ok = Record.validate(record, {c.store.namespace, :agent, "flow"})
    frame = record["execution"]["progress"]["runtime"]
    assert frame["frame_version"] == 11 and frame["flow"]["selected"] == ["B"]
    assert :ok = Frame.validate(frame)

    assert_raise ArgumentError, fn ->
      Composition.resume(d, result.continuation, continuation: c.config)
    end

    assert {:ok, ^record} = Store.load_record(c.store, :agent, "flow")
    refute_received {:selected, _}

    resume = fn reference, opts ->
      Flow.resume(%{d | select: fn _ -> flunk("selection replay") end}, reference, opts)
    end

    cases = [ExAgent.Eval.Case.new("completed router", result.continuation)]

    checks = [
      ExAgent.Eval.tool_called("b",
        step: "B",
        times: 1,
        status: :succeeded,
        name: "B executed b"
      ),
      ExAgent.Eval.tool_called("b", step: "A", times: 0, name: "A skipped b")
    ]

    [row] =
      ExAgent.Eval.run(resume, cases, evaluators: checks, run_opts: [continuation: c.config]).results

    assert row.run_status == :succeeded and row.passed
    assert row.output == result.output and row.requests == result.request_count
    assert {:ok, ^record} = Store.load_record(c.store, :agent, "flow")
  end

  test "parallel branches retain independent root input and deterministic outcome order", c do
    owner = self()

    branches =
      for id <- ~w(A B C),
          do:
            branch(
              id,
              agent([{:tool_calls, [call(id, id)]}, id <> " final"], [effect(owner, id)])
            )

    d =
      Flow.new(
        id: "parallel",
        version: "1",
        kind: :parallel,
        max_concurrency: 2,
        steps: branches
      )

    ref = make_ref()

    unrelated = [
      {:flow_branch_result, self(), ref},
      {:flow_branch_result, self(), self(), ref},
      {:DOWN, ref, :process, self(), :normal}
    ]

    Enum.each(unrelated, &send(self(), &1))

    assert {:ok, result} = Flow.run(d, "root", continuation: c.config)
    {:messages, queued} = Process.info(self(), :messages)
    assert Enum.filter(queued, &(&1 in unrelated)) == unrelated
    assert result.status == :succeeded and Enum.map(result.output, & &1["id"]) == ~w(A B C)
    assert result.request_count == 6 and result.tool_calls == 3
    assert Enum.map(result.steps, & &1.input) == ["root", "root", "root"]
    for id <- ~w(A B C), do: assert_receive({:effect, ^id, _})
    {:ok, record} = Store.load_record(c.store, :agent, "flow")
    assert :ok = Record.validate(record, {c.store.namespace, :agent, "flow"})
  end

  test "branch worker concurrency is bounded while two model requests are really in flight", c do
    owner = self()

    branches =
      for id <- ~w(A B C D) do
        branch(
          id,
          agent([
            fn _, _ ->
              send(owner, {:model_inflight, id, self()})

              receive do
                :release -> id
              end
            end
          ])
        )
      end

    d =
      Flow.new(
        id: "concurrency",
        version: "1",
        kind: :parallel,
        max_concurrency: 2,
        steps: branches
      )

    task = Task.async(fn -> Flow.run(d, "root", continuation: c.config) end)
    assert_receive {:model_inflight, "A", a}, 5000
    assert_receive {:model_inflight, "B", b}, 5000
    refute_receive {:model_inflight, _, _}, 100
    send(b, :release)
    assert_receive {:model_inflight, "C", cc}, 5000
    send(cc, :release)
    assert_receive {:model_inflight, "D", dd}, 5000
    send(dd, :release)
    send(a, :release)
    assert {:ok, result} = Task.await(task, 30_000)
    assert result.request_count == 4 and result.tool_calls == 0
    assert Enum.map(result.output, & &1["output"]) == ~w(A B C D)
    for pid <- [a, b, cc, dd], do: refute(Process.alive?(pid))
  end

  test "a merged result releases the original buffer on delivery and inspection", c do
    flow =
      Flow.new(
        id: "sliced-merge",
        version: "1",
        kind: :parallel,
        steps: [branch("A", agent(["A"]))],
        merge_version: "1",
        merge: fn _ ->
          value = binary_part(:binary.copy("z", 2_200_000), 100, 110)
          {:ok, %{"value" => value}}
        end
      )

    assert {:ok, result} = Flow.run(flow, "root", continuation: c.config)
    assert {:ok, inspected} = Flow.resume(flow, result.continuation, continuation: c.config)
    assert inspected == result

    for r <- [result, inspected] do
      value = r.output["value"]
      assert value == String.duplicate("z", 110)
      assert :binary.referenced_byte_size(value) == byte_size(value)
    end
  end

  for delta <- [0, 1] do
    @tag delta: delta
    test "merged portable result bound exact/+1 #{delta} has data or marker, without replay", c do
      owner = self()

      d =
        Flow.new(
          id: "merge-limit",
          version: "1",
          kind: :parallel,
          steps: [branch("A", agent(["A"]))],
          max_result_bytes: 4096,
          merge_version: "1",
          merge: fn _ ->
            send(owner, :merged)
            {:ok, String.duplicate("x", 4094 + c.delta)}
          end
        )

      outcome = Flow.run(d, "root", continuation: c.config)
      assert_receive :merged
      {:ok, record} = Store.load_record(c.store, :agent, "flow")
      assert :ok = Record.validate(record, {c.store.namespace, :agent, "flow"})

      if c.delta == 0 do
        assert {:ok, %{output: result, status: :succeeded}} = outcome
        assert byte_size(Jason.encode!(result)) == 4096
      else
        assert {:error, %ExAgent.RunError{partial: partial, reason: reason}} = outcome
        assert partial.error_phase == :checkpoint
        assert {:retention_limit_exceeded, _} = reason
        assert record["execution"]["state"] == "failed"
        assert partial.output == nil
        assert partial.output_omitted == ExAgent.Retention.marker(:output, 4097, 4096)

        assert record["execution"]["progress"]["runtime"]["flow"]["host_error"]["phase"] ==
                 "merging"
      end

      reference = %{
        version: 1,
        id: "flow",
        record_id: record["record_id"],
        revision: record["revision"],
        run_id: record["execution"]["run_id"]
      }

      same =
        Flow.resume(%{d | merge: fn _ -> flunk("merge replay") end}, reference,
          continuation: c.config
        )

      assert elem(same, 0) == elem(outcome, 0)
      refute_receive :merged
      assert {:ok, ^record} = Store.load_record(c.store, :agent, "flow")
    end
  end

  for {phase, reason} <- [select: :no_route, merge: {:invalid_return, "private"}] do
    @tag phase: phase, reason: reason
    test "confirmed #{phase} failure preserves its live cause and never replays", c do
      owner = self()

      opts =
        case c.phase do
          :select ->
            [
              kind: :router,
              select_version: "1",
              select: fn _ ->
                send(owner, :called)
                {:error, :no_route}
              end
            ]

          :merge ->
            [
              kind: :parallel,
              merge_version: "1",
              merge: fn _ ->
                send(owner, :called)
                "private"
              end
            ]
        end

      flow = Flow.new([id: "host", version: "1", steps: [branch("A", agent(["ok"]))]] ++ opts)
      phase = c.phase
      reason = c.reason

      assert {:error,
              %ExAgent.RunError{reason: {:callback_failed, ^phase, ^reason}, partial: partial}} =
               Flow.run(flow, "root", continuation: c.config)

      assert partial.error_phase == phase
      assert_received :called
      assert {:ok, record} = Store.load_record(c.store, :agent, "flow")
      assert record["execution"]["state"] == "failed"
      refute Jason.encode!(record) =~ "private"

      assert {:error,
              %ExAgent.RunError{
                reason: {:workflow_failed, %{"code" => "runtime_error"}},
                partial: %{error_phase: ^phase}
              }} =
               Flow.resume(flow, partial.continuation, continuation: c.config)

      assert {:ok, ^record} = Store.load_record(c.store, :agent, "flow")
      refute_received :called
    end
  end

  test "unknown route rejects before agent IO and closes a confirmed host failure", c do
    owner = self()

    d =
      Flow.new(
        id: "bad-route",
        version: "1",
        kind: :router,
        select_version: "1",
        select: fn _ -> {:ok, "untrusted"} end,
        steps: [
          branch(
            "A",
            agent([
              fn _, _ ->
                send(owner, :model)
                "A"
              end
            ])
          )
        ]
      )

    assert {:error,
            %ExAgent.RunError{
              reason: {:callback_failed, :select, {:unknown_step, "untrusted"}},
              partial: result
            }} =
             Flow.run(d, "root", continuation: c.config)

    assert result.error_phase == :select
    assert result.request_count == 0 and result.tool_calls == 0
    refute_receive :model
    {:ok, record} = Store.load_record(c.store, :agent, "flow")
    assert record["execution"]["state"] == "failed"
    assert :ok = Record.validate(record, {c.store.namespace, :agent, "flow"})

    assert {:error, %ExAgent.RunError{partial: replay, reason: {:workflow_failed, portable}}} =
             Flow.resume(d, result.continuation, continuation: c.config)

    assert replay.error_phase == :select
    assert portable["message"] == "Invalid Flow branch ID."
    assert portable["code"] == "runtime_error"
    assert {:ok, ^record} = Store.load_record(c.store, :agent, "flow")
  end

  test "fail_fast preserves a completed sibling, closes certified failure and never admits the queued branch",
       c do
    owner = self()

    failing = %{
      agent([{:tool_calls, [call("effect", "a")]}], [effect(owner, "effect")])
      | capabilities: [%FatalWrapper{}]
    }

    d =
      Flow.new(
        id: "fail-fast",
        version: "1",
        kind: :parallel,
        max_concurrency: 1,
        steps: [
          branch("done", agent(["done"])),
          branch("B", failing),
          branch(
            "never",
            agent([
              fn _, _ ->
                send(owner, :forbidden)
                "never"
              end
            ])
          )
        ]
      )

    # The live reason is the branch's own, as for a Composition step.
    assert {:error,
            %ExAgent.RunError{
              reason: {:capability_failed, FatalWrapper, :after_tool_call, %RuntimeError{}},
              partial: result
            }} = Flow.run(d, "root", continuation: c.config)

    assert result.request_count == 2 and result.tool_calls == 1
    assert Enum.map(result.steps, & &1.status) == [:succeeded, :failed, :not_started]
    assert result.error_phase == :execute and result.error_step_id == "B"

    assert {:error, %ExAgent.RunError{reason: {:workflow_failed, error}, partial: ^result}} =
             Flow.resume(d, result.continuation, continuation: c.config)

    assert Enum.at(result.steps, 1).error == error and is_map(error)
    assert_receive {:effect, "effect", _}
    refute_receive :forbidden
    {:ok, record} = Store.load_record(c.store, :agent, "flow")
    assert record["execution"]["state"] == "failed"
    assert :ok = Record.validate(record, {c.store.namespace, :agent, "flow"})
  end

  test "a branch without steps left is a confirmed failure that collect keeps and fail_fast closes",
       c do
    owner = self()
    error = ExAgent.Continuation.ToolEvidence.steps_error10(1)

    for policy <- [:collect, :fail_fast] do
      id = "steps-#{policy}"
      script = [{:tool_calls, [call("effect", "a")]}, {:tool_calls, [call("effect", "b")]}]
      exhausted = %{agent(script, [effect(owner, "effect")]) | max_steps: 1}

      d =
        Flow.new(
          id: id,
          version: "1",
          kind: :parallel,
          max_concurrency: 1,
          failure_policy: policy,
          steps: [branch("A", exhausted), branch("Q", agent(["done"]))]
        )

      config = %{c.config | id: id}
      outcome = Flow.run(d, "root", continuation: config)
      assert_receive {:effect, "effect", _}
      refute_receive {:effect, _, _}
      {:ok, record} = Store.load_record(c.store, :agent, id)
      assert :ok = Record.validate(record, {c.store.namespace, :agent, id})

      case policy do
        :collect ->
          assert {:ok, result} = outcome
          assert record["execution"]["state"] == "completed"

          assert Enum.map(result.steps, &{&1.status, &1.error}) == [
                   {:failed, error},
                   {:succeeded, nil}
                 ]

          assert [
                   %{"id" => "A", "status" => "failed", "error" => ^error},
                   %{"status" => "succeeded"}
                 ] =
                   result.output

          assert {:ok, ^result} = Flow.resume(d, result.continuation, continuation: config)

        :fail_fast ->
          assert {:error, %ExAgent.RunError{reason: {:max_steps_exceeded, 1}, partial: result}} =
                   outcome

          assert record["execution"]["state"] == "failed"

          assert Enum.map(result.steps, &{&1.status, &1.error}) == [
                   {:failed, error},
                   {:not_started, nil}
                 ]

          assert {:error, %ExAgent.RunError{reason: {:workflow_failed, ^error}}} =
                   Flow.resume(d, result.continuation, continuation: config)
      end
    end
  end

  for mode <- [:sequence, :fail_fast, :collect],
      cause <- [:usage, :deadline, :quota, :quota_deadline] do
    @tag mode: mode, cause: cause
    test "#{mode} persists a #{cause} refusal before dispatch and reads it without replay",
         %{mode: mode, cause: cause} = c do
      owner = self()
      blocked = agent([fn -> send(owner, :refused_model_ran) end])

      {blocked, options, live, details} =
        case cause do
          :usage ->
            {%{blocked | usage_limits: %ExAgent.UsageLimits{request_limit: 0}}, [],
             {:usage_limit_exceeded, :requests, 0},
             %{"reason" => "usage_limit_exceeded", "limit" => "request_limit"}}

          :deadline ->
            deadline = System.monotonic_time(:millisecond) + 1_000

            wait = fn
              %{status: :running, run_step: 1} ->
                Process.sleep(max(0, deadline - System.monotonic_time(:millisecond)))

              _ ->
                :ok
            end

            {blocked, [deadline: deadline, on_progress: wait], :deadline_exceeded,
             %{"reason" => "deadline_exceeded"}}

          :quota ->
            name = __MODULE__.Quota
            start_supervised!({ExAgent.RateLimiter, name: name, limits: %{"test" => [tpm: 1]}})

            {%{blocked | rate_limiter: name}, [], {:rate_limited, "test", :infinity},
             %{"reason" => "rate_limited"}}

          :quota_deadline ->
            name = __MODULE__.Quota
            start_supervised!({ExAgent.RateLimiter, name: name, limits: %{"test" => [rpm: 1]}})
            deadline = System.monotonic_time(:millisecond) + 900

            {%{blocked | rate_limiter: name}, [deadline: deadline], :deadline_exceeded,
             %{"reason" => "deadline_exceeded"}}
        end

      sibling =
        agent([
          fn ->
            send(owner, :sibling_ran)
            "done"
          end
        ])

      steps = [branch("A", blocked), branch("B", sibling)]

      {module, opts} =
        if mode == :sequence,
          do: {Composition, []},
          else: {Flow, [kind: :parallel, failure_policy: mode, max_concurrency: 1]}

      d = module.new([id: "admission", version: "1", steps: steps] ++ opts)

      run = fn ->
        module.run(d, "root", continuation: c.config, step_options: %{"A" => options})
      end

      outcome =
        if cause == :quota_deadline do
          limiter = Process.whereis(blocked.rate_limiter)
          :ok = :sys.suspend(limiter)

          try do
            Task.await(Task.async(run), 2_500)
          after
            :ok = :sys.resume(limiter)
          end
        else
          run.()
        end

      result =
        case mode do
          :collect ->
            assert {:ok, result} = outcome
            assert [_, %{status: :succeeded, output: "done"}] = result.steps
            assert_receive :sibling_ran
            result

          _ ->
            assert {:error, %ExAgent.RunError{reason: ^live, partial: result}} = outcome
            assert [_, %{status: :not_started}] = result.steps
            result
        end

      assert [%{status: :failed, error: %{"details" => ^details} = error} | _] = result.steps
      assert {:ok, record} = Store.load_record(c.store, :agent, "flow")
      assert :ok = Record.validate(record, {c.store.namespace, :agent, "flow"})
      assert map_size(record["execution"]["effects"]) == if(mode == :collect, do: 1, else: 0)

      reread = module.resume(d, result.continuation, continuation: c.config)

      if mode == :collect do
        assert {:ok, ^result} = reread
      else
        assert {:error, %ExAgent.RunError{reason: {:workflow_failed, ^error}, partial: ^result}} =
                 reread
      end

      refute_received :refused_model_ran
      refute_received :sibling_ran
    end
  end

  test "collect can refuse the next request after a consumed output retry", c do
    reply = {:tool_calls, [call("final_result", "bad", %{"count" => -1})]}

    blocked =
      ExAgent.new(
        model: %ExAgent.Models.Test{script: [reply]},
        output: ExAgent.ContinuationNativeFixture.CountOutput,
        usage_limits: %ExAgent.UsageLimits{request_limit: 1}
      )

    d =
      Flow.new(
        id: "retry",
        version: "1",
        kind: :parallel,
        failure_policy: :collect,
        steps: [branch("A", blocked), branch("B", agent(["done"]))]
      )

    assert {:ok, result} = Flow.run(d, "input", continuation: c.config)

    assert [
             %{status: :failed, error: %{"details" => %{"reason" => "usage_limit_exceeded"}}},
             %{status: :succeeded}
           ] = result.steps

    assert result.request_count == 2
    assert {:ok, ^result} = Flow.resume(d, result.continuation, continuation: c.config)
  end

  test "collect confirms one refusal while its parallel sibling still owns a model intent", c do
    owner = self()
    refused = %{agent(["unexpected"]) | usage_limits: %ExAgent.UsageLimits{request_limit: 0}}

    sibling =
      agent([
        fn ->
          send(owner, {:inside_sibling, self()})

          receive do
            :finish -> "done"
          end
        end
      ])

    wait = fn
      %{status: :running, run_step: 0} ->
        send(owner, {:before_admission, self()})

        receive do
          :admit -> :ok
        end

      %{status: :failed} ->
        send(owner, :refused)

      _ ->
        :ok
    end

    d =
      Flow.new(
        id: "parallel",
        version: "1",
        kind: :parallel,
        max_concurrency: 2,
        failure_policy: :collect,
        steps: [branch("A", refused), branch("B", sibling)]
      )

    task =
      Task.async(fn ->
        Flow.run(d, "input", continuation: c.config, step_options: %{"A" => [on_progress: wait]})
      end)

    assert_receive {:before_admission, a}, 5000
    assert_receive {:inside_sibling, b}, 5000
    send(a, :admit)
    assert_receive :refused, 5000
    assert {:ok, record} = Store.load_record(c.store, :agent, "flow")
    assert Record.unresolved?(record["execution"])

    assert %{"A" => %{"kind" => "node"}} =
             record["execution"]["progress"]["runtime"]["flow"]["failures"]

    send(b, :finish)
    assert {:ok, result} = Task.await(task)
    assert [%{status: :failed}, %{status: :succeeded, output: "done"}] = result.steps
    assert {:ok, ^result} = Flow.resume(d, result.continuation, continuation: c.config)
  end

  test "a request cursor with a dispatched model cannot certify an admission refusal", c do
    owner = self()

    model =
      agent([
        fn ->
          send(owner, {:inside_model, self()})

          receive do
            :finish -> raise "unconfirmed outcome"
          end
        end
      ])

    d =
      Flow.new(
        id: "uncertain",
        version: "1",
        kind: :parallel,
        failure_policy: :collect,
        steps: [branch("A", model)]
      )

    task = Task.async(fn -> Flow.run(d, "input", continuation: c.config) end)
    assert_receive {:inside_model, pid}, 5000
    assert {:ok, record} = Store.load_record(c.store, :agent, "flow")
    execution = record["execution"]
    root = execution["progress"]["runtime"]
    [{id, node}] = Map.to_list(root["children"])
    assert node["frame"]["cursor"] == "request"

    payload =
      execution
      |> Map.take(~w(owner_id attempt_id fence))
      |> Map.merge(%{
        "node_id" => id,
        "admission" => %{"reason" => "rate_limited"},
        "epoch" => root["frontier"]["epoch"]
      })

    command =
      ExAgent.Continuation.Checkpoint.runtime_command(record["record_id"], "node_fail", payload)

    assert {:error, :invalid_frame10_transition} =
             Store.transition(c.store, :agent, "flow", record["revision"], command)

    send(pid, :finish)
    assert {:error, %ExAgent.RunError{partial: result}} = Task.await(task)
    assert [%{status: :running, error: nil}] = result.steps
    assert {:ok, ^record} = Store.load_record(c.store, :agent, "flow")
    assert Record.unresolved?(execution)
  end

  test "collect keeps a confirmed failed branch alongside C7 delegated pause and resumes no old effects",
       c do
    owner = self()

    slow =
      Tool.new(
        name: "effect",
        takes_ctx: false,
        parameters_json_schema: %{"type" => "object"},
        call: fn _ ->
          send(owner, {:blocked_effect, self()})

          receive do
            :release -> {:ok, "A raw"}
          end
        end
      )

    a = %{
      agent([{:tool_calls, [call("effect", "a")]}, "forbidden"], [slow])
      | capabilities: [%FatalWrapper{}]
    }

    ask = effect(owner, "ask")
    d_agent = agent([{:tool_calls, [call("ask", "d")]}, "D final"], [ask])

    delegate =
      ExAgent.Coordination.delegation_tool(fn _, _ -> flunk("durable builder") end,
        name: "delegate",
        prompt_arg: "task",
        continuation: %{
          definition: ref("D"),
          policy: ref("policy"),
          model_ref: ref("model"),
          model_codec: codec()
        }
      )

    b =
      agent([{:tool_calls, [call("delegate", "b", %{"task" => "D input"})]}, "B final"], [
        delegate
      ])

    flow =
      Flow.new(
        id: "collect",
        version: "1",
        kind: :parallel,
        failure_policy: :collect,
        max_concurrency: 2,
        steps: [branch("A", a), branch("B", b), branch("C", agent(["C final"]))]
      )

    catalog = [
      %{
        definition: ref("D"),
        policy: ref("policy"),
        model_ref: ref("model"),
        load: fn _, _ ->
          {:ok, d_agent,
           [permissions: ExAgent.Permissions.new!(default: :allow, rules: [{"ask", :ask}])],
           %{model_codec: codec()}}
        end
      }
    ]

    task =
      Task.async(fn ->
        Flow.run(flow, "root", continuation: c.config, delegate_definitions: catalog)
      end)

    assert_receive {:blocked_effect, pid}, 5000
    send(pid, :release)
    assert {:ok, paused} = Task.await(task, 30_000)
    assert paused.status == :paused
    refute Process.alive?(pid)
    refute_receive {:effect, "ask", _}
    {:ok, record} = Store.load_record(c.store, :agent, "flow")
    assert :ok = Record.validate(record, {c.store.namespace, :agent, "flow"})
    frame = record["execution"]["progress"]["runtime"]
    assert map_size(frame["flow"]["failures"]) == 1
    assert frame["flow"]["failures"]["A"]["kind"] == "call"
    assert Enum.any?(paused.steps, &(&1.id == "A" and &1.status == :failed))

    record =
      Enum.reduce(Map.keys(record["execution"]["progress"]["approvals"]), record, fn id, r ->
        {:ok, %{record: next}} =
          ExAgent.Test.Review.decide(c.store, "flow", :approve,
            record_id: r["record_id"],
            revision: r["revision"],
            operation_id: "approve-#{r["revision"]}",
            actor: "human",
            authorize: fn actor, _, _ -> {:ok, actor} end,
            approval_id: id,
            payload_hash: r["execution"]["progress"]["approvals"][id]["payload_hash"]
          )

        next
      end)

    reference = %{paused.continuation | revision: record["revision"]}

    assert {:ok, completed} =
             Flow.resume(flow, reference, continuation: c.config, delegate_definitions: catalog)

    assert completed.status == :succeeded
    assert Enum.map(completed.output, & &1["id"]) == ~w(A B C)
    assert Enum.map(completed.output, & &1["status"]) == ~w(failed succeeded succeeded)
    assert completed.request_count == 6 and completed.tool_calls == 3
    assert_receive {:effect, "ask", _}
    refute_receive {:blocked_effect, _}
    refute_receive {:effect, _, _}
    {:ok, closed} = Store.load_record(c.store, :agent, "flow")
    assert :ok = Record.validate(closed, {c.store.namespace, :agent, "flow"})
  end

  test "collect certifies exhausted ordinary retry from the canonical batch reducer", c do
    owner = self()

    tool =
      Tool.new(
        name: "retry",
        takes_ctx: false,
        max_retries: 0,
        parameters_json_schema: %{"type" => "object"},
        call: fn _ ->
          send(owner, :retry_effect)
          raise ExAgent.ModelRetry, "confirmed retryable result"
        end
      )

    a = agent([{:tool_calls, [call("retry", "r")]}], [tool])

    d =
      Flow.new(
        id: "collect-retry",
        version: "1",
        kind: :parallel,
        failure_policy: :collect,
        steps: [branch("A", a), branch("B", agent(["B"]))]
      )

    assert {:ok, result} = Flow.run(d, "root", continuation: c.config)
    assert result.status == :succeeded
    assert Enum.map(result.output, & &1["status"]) == ~w(failed succeeded)
    assert result.request_count == 2 and result.tool_calls == 1
    assert_receive :retry_effect
    refute_receive :retry_effect
    {:ok, record} = Store.load_record(c.store, :agent, "flow")
    assert :ok = Record.validate(record, {c.store.namespace, :agent, "flow"})
    assert record["execution"]["progress"]["runtime"]["flow"]["failures"]["A"]["kind"] == "batch"
  end

  for delta <- [0, 1] do
    @tag delta: delta
    test "branch portable output bound #{delta} preserves confirmed source and produces exact value or marker",
         c do
      d =
        Flow.new(
          id: "branch-limit",
          version: "1",
          kind: :parallel,
          failure_policy: :collect,
          max_branch_result_bytes: 4096,
          steps: [
            branch("A", agent([String.duplicate("x", 4094 + c.delta)])),
            branch("B", agent(["B"]))
          ]
        )

      assert {:ok, result} = Flow.run(d, "root", continuation: c.config)
      [a, b] = result.output
      assert b["output"] == "B"

      if c.delta == 0 do
        assert a["status"] == "succeeded" and byte_size(Jason.encode!(a["output"])) == 4096
      else
        assert a["status"] == "failed" and a["output"] == nil
        assert a["output_omitted"] == ExAgent.Retention.marker(:output, 4097, 4096)
      end

      assert result.request_count == 2 and result.tool_calls == 0
      {:ok, record} = Store.load_record(c.store, :agent, "flow")
      assert :ok = Record.validate(record, {c.store.namespace, :agent, "flow"})
    end
  end

  @tag :tmp_dir
  test "collect A8 crosses two fresh VMs and an actual crash after D final before parent wrapper",
       c do
    alias ExAgent.DelegationRuntimeFixture, as: F
    dir = Path.join(c.tmp_dir, "flow-vm-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, "record.json")
    effects = Path.join(dir, "effects.txt")
    store = Store.scoped({Store.ETS, __MODULE__}, "delegation-runtime")
    {definition, catalog} = ExAgent.FlowRuntimeFixture.host(effects)

    assert {:ok, %{status: :paused}} =
             Flow.run(definition, "root",
               continuation: F.config(store),
               delegate_definitions: catalog
             )

    {:ok, record} = Store.load_record(store, :agent, "run")

    approved =
      Enum.reduce(Map.keys(record["execution"]["progress"]["approvals"]), record, fn id, r ->
        {:ok, %{record: next}} = ExAgent.SequenceApprovalFixture.decide(store, r, id)
        next
      end)

    File.write!(path, Jason.encode!(approved))
    paths = Path.wildcard(Path.join([Mix.Project.build_path(), "lib", "*", "ebin"]))

    args =
      ["--erl", "+S 2:2"] ++
        Enum.flat_map(paths, &["-pa", &1]) ++ ["test/support/flow_runtime_vm.exs", path, effects]

    {out, status} =
      System.cmd(System.find_executable("elixir"), args ++ ["crash"], stderr_to_stdout: true)

    assert status == 71, out
    crashed = Jason.decode!(File.read!(path))
    assert :ok = Record.validate(crashed, {"delegation-runtime", :agent, "run"})

    assert crashed["execution"]["state"] == "claimed" and
             not Record.unresolved?(crashed["execution"])

    assert crashed["execution"]["progress"]["runtime"]["flow"]["failures"]["A"]["kind"] == "call"

    {out, status} =
      System.cmd(System.find_executable("elixir"), args ++ ["recover"], stderr_to_stdout: true)

    assert status == 0, out
    assert out =~ "FLOW_VM completed"
    lines = String.split(File.read!(effects), "\n", trim: true)

    for label <-
          ~w(A B D C ASK:ask1 ASK:ask2 before:a before:b before:d before:delegate before:ask1 before:ask2 after:a after:b after:d after:delegate after:ask1 after:ask2),
        do: assert(Enum.count(lines, &(&1 == label)) == 1)
  end

  test "typed branch outcome is retained and merged by definition order", c do
    typed =
      ExAgent.new(
        output: ExAgent.ContinuationNativeFixture.CountOutput,
        model: %ExAgent.Models.Test{
          script: [{:tool_calls, [call("final_result", "typed", %{"count" => 7})]}]
        }
      )

    d =
      Flow.new(
        id: "typed",
        version: "1",
        kind: :parallel,
        steps: [branch("typed", typed), branch("text", agent(["text"]))]
      )

    assert {:ok, result} = Flow.run(d, "root", continuation: c.config)
    assert Enum.map(result.output, & &1["output"]) == [%{"count" => 7}, "text"]
    assert result.request_count == 2 and result.tool_calls == 0
    {:ok, record} = Store.load_record(c.store, :agent, "flow")
    assert :ok = Record.validate(record, {c.store.namespace, :agent, "flow"})
  end

  test "unportable typed result preserves confirmed output attestation and fails only its collected branch",
       c do
    typed =
      ExAgent.new(
        output: UnportableOutput,
        model: %ExAgent.Models.Test{
          script: [{:tool_calls, [call("final_result", "typed", %{"value" => 7})]}]
        }
      )

    d =
      Flow.new(
        id: "typed-omission",
        version: "1",
        kind: :parallel,
        failure_policy: :collect,
        steps: [branch("typed", typed), branch("text", agent(["text"]))]
      )

    assert {:ok, result} = Flow.run(d, "root", continuation: c.config)
    [a, b] = result.output
    assert a["status"] == "failed" and a["output"] == nil
    assert a["output_omitted"]["boundary"] == "checkpoint"
    assert a["error"]["omitted"] == a["output_omitted"]
    assert b["output"] == "text"
    assert result.request_count == 2 and result.tool_calls == 0
    {:ok, record} = Store.load_record(c.store, :agent, "flow")
    assert :ok = Record.validate(record, {c.store.namespace, :agent, "flow"})
    [entry] = Map.values(record["execution"]["progress"]["runtime"]["output_resolutions"])
    assert entry["decision"] == "succeeded" and entry["result"] == nil and entry["result_omitted"]
  end

  for sibling <- [:known, :unknown] do
    @tag sibling: sibling
    test "fail_fast drains #{sibling} admitted sibling without new wrapper or Model IO", c do
      owner = self()

      tool = fn id ->
        Tool.new(
          name: "effect",
          takes_ctx: false,
          parameters_json_schema: %{"type" => "object"},
          call: fn _ ->
            send(owner, {:inflight, id, self()})

            receive do
              :release ->
                if id == "B" and c.sibling == :unknown, do: raise("uncertain external effect")
                id <> " raw"
            end
          end
        )
      end

      a = %{
        agent([{:tool_calls, [call("effect", "a")]}], [tool.("A")])
        | capabilities: [%FatalWrapper{}]
      }

      b =
        agent(
          [
            {:tool_calls, [call("effect", "b")]},
            fn _, _ ->
              send(owner, :forbidden_model)
              "forbidden"
            end
          ],
          [tool.("B")]
        )

      d =
        Flow.new(
          id: "fatal-drain",
          version: "1",
          kind: :parallel,
          max_concurrency: 2,
          steps: [
            branch("A", a),
            branch("B", b),
            branch(
              "C",
              agent([
                fn _, _ ->
                  send(owner, :queued_model)
                  "C"
                end
              ])
            )
          ]
        )

      config = Map.merge(c.config, %{lease_ms: 2000, active_time_limit_ms: 5000})
      task = Task.async(fn -> Flow.run(d, "root", continuation: config) end)
      assert_receive {:inflight, "A", apid}, 5000
      assert_receive {:inflight, "B", bpid}, 5000
      send(apid, :release)
      await_fatal(c.store, 500)
      send(bpid, :release)
      assert {:error, %ExAgent.RunError{partial: result}} = Task.await(task, 30_000)
      assert result.request_count == 2 and result.tool_calls == 2
      refute Process.alive?(apid)
      refute Process.alive?(bpid)
      refute_receive :forbidden_model
      refute_receive :queued_model
      {:ok, record} = Store.load_record(c.store, :agent, "flow")
      assert :ok = Record.validate(record, {c.store.namespace, :agent, "flow"})
      frame = record["execution"]["progress"]["runtime"]
      bcall = Enum.find_value(frame["tool_batches"], fn {_, batch} -> batch["calls"]["b"] end)

      if c.sibling == :known do
        {:ok, [%ExAgent.Message.Request{parts: [raw]}]} =
          ExAgent.Message.from_json(bcall["raw"]["result"])

        assert record["execution"]["state"] == "failed"
        assert bcall["state"] == "blocked" and bcall["result"] == nil
        assert raw.content == "B raw" and raw.status == :succeeded
        assert record["execution"]["progress"]["active_budget"]["reserved_ms"] == nil
      else
        assert record["execution"]["state"] == "claimed" and
                 Record.unresolved?(record["execution"])

        assert bcall["raw"] == nil and bcall["result"] == nil

        {effect_id, effect} =
          Enum.find(record["execution"]["effects"], fn {_, effect} ->
            effect["intent"]["kind"] == "tool" and effect["intent"]["call_id"] == "b"
          end)

        assert effect["state"] == "running" and effect["outcome"] == nil
        assert record["execution"]["progress"]["active_budget"]["remaining_ms"] == 0
        assert record["execution"]["progress"]["active_budget"]["reserved_ms"] > 0

        receive do
        after
          max(record["execution"]["lease_until"] - System.system_time(:millisecond) + 1, 0) -> :ok
        end

        admin = [
          record_id: record["record_id"],
          revision: record["revision"],
          actor: "host",
          authorize: fn actor, _, _ -> {:ok, actor} end,
          diagnostics: true
        ]

        {:ok, %{record: uncertain}} =
          Continuation.recover(
            c.store,
            "flow",
            Keyword.put(admin, :operation_id, "recover-fatal")
          )

        assert uncertain["execution"]["state"] == "uncertain"
        assert uncertain["execution"]["effects"] == record["execution"]["effects"]

        assert uncertain["execution"]["progress"]["runtime"] ==
                 record["execution"]["progress"]["runtime"]

        assert uncertain["execution"]["progress"]["active_budget"]["remaining_ms"] == 0

        assert {:ok, %{status: :uncertain, retryable_effects: [], record: ^uncertain}} =
                 Continuation.get(c.store, "flow", diagnostics: true)

        {:ok, binding} = ExAgent.Continuation.Retry.binding(uncertain, effect_id)
        admin = Keyword.put(admin, :revision, uncertain["revision"])

        retry_options =
          Keyword.merge(admin,
            operation_id: "retry-fatal",
            idempotency_key: "synthetic-visible-key",
            accept_duplicate_risk: true
          )

        assert {:error, :unsupported_operation} =
                 Continuation.retry_effect(c.store, "flow", binding, retry_options)

        assert {:error, :unsupported_operation} =
                 Continuation.reconcile(
                   c.store,
                   "flow",
                   effect_id,
                   %{"status" => "succeeded", "data" => "receipt"},
                   Keyword.put(admin, :operation_id, "reconcile-fatal")
                 )

        ref = %{
          version: 1,
          id: "flow",
          record_id: uncertain["record_id"],
          revision: uncertain["revision"],
          run_id: uncertain["execution"]["run_id"]
        }

        assert {:error, %ExAgent.RunError{}} = Flow.resume(d, ref, continuation: config)
        assert {:ok, ^uncertain} = Store.load_record(c.store, :agent, "flow")
        refute_receive {:inflight, _, _}
      end
    end
  end

  defp await_fatal(store, left) when left > 0 do
    {:ok, record} = Store.load_record(store, :agent, "flow")

    if record["execution"]["progress"]["runtime"]["frontier"]["reason"] != "fatal" do
      receive do
      after
        10 -> :ok
      end

      await_fatal(store, left - 1)
    end
  end

  defp await_fatal(_, _), do: flunk("fatal ACK was not observed")
end
