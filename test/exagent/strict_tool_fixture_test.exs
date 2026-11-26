defmodule ExAgent.StrictToolFixtureTest do
  use ExUnit.Case, async: true

  alias ExAgent.{
    Continuation,
    Coordination,
    Eval,
    Fixture,
    Message,
    Permissions,
    Store,
    Testing,
    Tool
  }

  alias ExAgent.Message.Part
  alias ExAgent.Models.Test
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    effects = :atomics.new(1, [])

    tool =
      Tool.new(
        name: "write",
        parameters_json_schema: %{
          "type" => "object",
          "properties" => %{"n" => %{"type" => "integer"}},
          "required" => ["n"]
        },
        takes_ctx: false,
        call: fn _ ->
          :atomics.add(effects, 1, 1)
          "live"
        end
      )

    %{path: Path.join(dir, "case.json"), effects: effects, tool: tool}
  end

  defp agent(tool, args \\ %{"n" => 1}) do
    call = %Part.ToolCall{tool_name: tool.name, tool_call_id: "one", args: args}
    ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "done"]}, tools: [tool])
  end

  defp returns(result), do: for(%Part.ToolReturn{} = p <- Message.parts(result.messages), do: p)

  test "strict recording and replay substitute the named output function after validators", ctx do
    output =
      ExAgent.Output.function("quote", %{"type" => "object"}, fn _, _ ->
        :atomics.add(ctx.effects, 1, 1)
        {:ok, "live"}
      end)

    call = %Part.ToolCall{tool_name: "quote", tool_call_id: "q", args: %{}}

    agent =
      ExAgent.new(
        model: %Test{script: [{:tool_calls, [call]}]},
        output: output,
        output_validators: [fn _, _ -> {:ok, %{"accepted" => true}} end]
      )

    for {mode, stubs, expected} <- [
          {:record, %{}, :missing_tool_stub},
          {:replay, %{}, :missing_tool_stub},
          {:replay, %{"quote" => :delegate}, :invalid_delegate_stub},
          {:replay, %{"quote" => fn %{"accepted" => true} -> {:ok, "one"} end}, "one"},
          {:replay,
           %{
             "quote" => fn %{"accepted" => true}, %ExAgent.RunContext{} ->
               {:ok, "two"}
             end
           }, "two"}
        ] do
      {:ok, f} = Fixture.open(ctx.path, mode: mode, tool_stubs: stubs)

      result =
        if mode == :record do
          ExAgent.run(agent, "go", fixture: f)
        else
          case agent |> ExAgent.run_stream("go", fixture: f) |> Enum.at(-1) do
            {:result, value} -> {:ok, value}
            {:error, _} = error -> error
          end
        end

      assert {:ok, _} = Fixture.close(f)
      assert :atomics.get(ctx.effects, 1) == 0

      case expected do
        value when is_binary(value) ->
          assert {:ok, %{output: ^value, output_name: "quote"}} = result

        reason ->
          assert {:error, %{reason: {:tool_execution_failed, "quote", ^reason}}} = result
      end
    end
  end

  test "record and streamed replay dispatch edited arguments only to the registered callback",
       ctx do
    parent = self()

    stubs = %{
      "write" => fn tool_ctx, args ->
        send(parent, {tool_ctx.tool_name, tool_ctx.tool_call_id, args})
        {:ok, args}
      end
    }

    opts = [
      permissions: Permissions.new!(default: :ask),
      approve: fn _ -> {:approve, args: %{"n" => 8}} end
    ]

    agent = agent(ctx.tool)

    {:ok, f} = Fixture.open(ctx.path, mode: :record, tool_stubs: stubs)
    assert {:ok, recorded} = ExAgent.run(agent, "go", [fixture: f] ++ opts)
    assert_received {"write", "one", %{"n" => 8}}
    assert [%{status: :succeeded, content: %{"n" => 8}}] = returns(recorded)
    assert {:ok, %{recorded: 2}} = Fixture.close(f)

    {:ok, f} = Fixture.open(ctx.path)
    strict = Testing.with_tool_stubs(f, stubs)

    assert {:result, replay} =
             agent |> ExAgent.run_stream("go", [fixture: strict] ++ opts) |> Enum.at(-1)

    assert_received {"write", "one", %{"n" => 8}}
    assert returns(replay) == returns(recorded)
    assert {:ok, %{hits: 2, misses: 0}} = Fixture.close(f)
    assert :atomics.get(ctx.effects, 1) == 0
  end

  test "empty inventory fails closed on replay, after permission and argument validation", ctx do
    {:ok, f} = Fixture.open(ctx.path, mode: :record, tool_stubs: %{"write" => fn _ -> "ok" end})
    assert {:ok, _} = ExAgent.run(agent(ctx.tool), "go", fixture: f)
    assert {:ok, _} = Fixture.close(f)
    {:ok, strict} = Fixture.open(ctx.path, tool_stubs: %{})

    assert {:error, %{reason: {:tool_execution_failed, "write", :missing_tool_stub}, partial: p}} =
             ExAgent.run(agent(ctx.tool), "go", fixture: strict)

    assert [%{status: :not_executed}] = returns(p)
    assert {:ok, %{hits: 1}} = Fixture.close(strict)

    {:ok, f} = Fixture.open(ctx.path, mode: :record, tool_stubs: %{})

    assert {:ok, denied} =
             ExAgent.run(agent(ctx.tool), "go",
               fixture: Fixture.with_label(f, "denied"),
               permissions: Permissions.new!(default: :deny)
             )

    assert [%{status: :denied}] = returns(denied)

    assert {:ok, invalid} =
             ExAgent.run(agent(ctx.tool, %{"n" => "wrong"}), "go",
               fixture: Fixture.with_label(f, "invalid")
             )

    assert [%{status: :validation_error}] = returns(invalid)
    assert {:ok, _} = Fixture.close(f)
    assert :atomics.get(ctx.effects, 1) == 0
  end

  test "strict views are local to the run and validate before file IO", ctx do
    for bad <- [nil, [], %{write: fn _ -> 1 end}, %{"write" => :live}, %{"write" => fn -> 1 end}] do
      assert_raise ArgumentError, ~r/:tool_stubs/, fn ->
        Fixture.open(ctx.path, tool_stubs: bad)
      end
    end

    {:ok, f} = Fixture.open(ctx.path, mode: :record)

    values =
      Task.async_stream(["first", "second"], fn value ->
        view = Testing.with_tool_stubs(f, %{"write" => fn _ -> value end})
        {:ok, result} = ExAgent.run(agent(ctx.tool), value, fixture: view)
        [part] = returns(result)
        part.content
      end)
      |> Enum.to_list()

    assert values == [ok: "first", ok: "second"]
    assert :atomics.get(ctx.effects, 1) == 0
    assert {:ok, _} = ExAgent.run(agent(ctx.tool), "normal", fixture: f)
    assert :atomics.get(ctx.effects, 1) == 1
    assert {:ok, _} = Fixture.close(f)
  end

  test "the delegated child's own tool uses the parent's stubs", ctx do
    child = agent(ctx.tool)
    delegate = Coordination.delegation_tool(child)

    parent =
      agent(
        %{
          delegate
          | call: fn _, _ ->
              :atomics.add(ctx.effects, 1, 1)
              "live"
            end
        },
        %{"prompt" => "child"}
      )

    owner = self()

    for mode <- [:record, :replay] do
      stubs = %{
        "delegate" => delegate.call,
        "write" => fn _, args ->
          send(owner, {:child, args})
          "stub"
        end
      }

      {:ok, f} = Fixture.open(ctx.path, mode: mode, tool_stubs: stubs)

      assert {:result, %{output: "done", request_count: 4}} =
               parent |> ExAgent.run_stream("root", fixture: f) |> Enum.at(-1)

      assert_received {:child, %{"n" => 1}}
      assert {:ok, stats} = Fixture.close(f)
      assert stats.hits == if(mode == :replay, do: 4, else: 0)
    end

    assert :atomics.get(ctx.effects, 1) == 0
  end

  defp config(namespace) do
    ref = %{"id" => "test-only", "version" => "1"}

    %{
      store: Store.scoped(:ets, namespace),
      id: "test-run",
      definition: ref,
      policy: ref,
      model_ref: ref,
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 30_000,
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, %{"index" => i} -> {:ok, %{m | index: i}} end
      }
    }
  end

  test "an approved C7 call resumes once with a strict binding and refuses a live resume", ctx do
    agent = agent(%{ctx.tool | requires_approval: true})
    owner = self()

    stubs = %{
      "write" => fn args ->
        send(owner, {:test_write, args})
        "saved"
      end
    }

    for mode <- [:record, :replay] do
      c = config("fixture-approval-#{mode}")
      {:ok, f} = Fixture.open(ctx.path, mode: mode, tool_stubs: stubs)
      assert {:ok, %{status: :paused}} = ExAgent.run(agent, "go", fixture: f, continuation: c)
      refute_received {:test_write, _}
      assert {:ok, [req]} = Continuation.pending(c.store, c.id)

      assert {:ok, %{continuation: ref}} =
               Continuation.decide(c.store, req, :approve,
                 actor: :ci,
                 authorize: fn :ci, _, _ -> {:ok, "test"} end
               )

      assert {:error, %{reason: :continuation_definition_changed}} =
               ExAgent.resume(agent, ref, continuation: c)

      assert {:ok, record} = Store.load_record(c.store, :agent, c.id)

      assert_raise ArgumentError, ~r/:continuation/, fn ->
        ExAgent.resume(agent, ref, continuation: %{c | policy: record["execution"]["policy"]})
      end

      refute_received {:test_write, _}

      assert {:result, %{output: "done"}} =
               agent |> ExAgent.resume_stream(ref, fixture: f, continuation: c) |> Enum.at(-1)

      assert_received {:test_write, %{"n" => 1}}
      assert {:error, _} = ExAgent.resume(agent, ref, fixture: f, continuation: c)
      refute_received {:test_write, _}
      assert {:ok, stats} = Fixture.close(f)
      assert stats.hits == if(mode == :replay, do: 2, else: 0)
    end

    assert :atomics.get(ctx.effects, 1) == 0
  end

  test "C7 journals a missing or mismatched stub as a confirmed pre-dispatch rejection", ctx do
    for {stubs, reason} <- [
          {%{}, :missing_tool_stub},
          {%{"write" => :delegate}, :invalid_delegate_stub}
        ] do
      c = config("fixture-refusal-#{reason}")
      {:ok, f} = Fixture.open(ctx.path, mode: :record, tool_stubs: stubs)

      assert {:error, %{reason: {:tool_execution_failed, "write", ^reason}, partial: result}} =
               ExAgent.run(agent(ctx.tool), "go", fixture: f, continuation: c)

      assert [%{status: :not_executed}] = returns(result)
      assert {:ok, record} = Store.load_record(c.store, :agent, c.id)

      assert [%{"state" => "confirmed", "intent" => %{"payload" => %{"phase" => "pre_dispatch"}}}] =
               for(
                 {_, effect} <- record["execution"]["effects"],
                 effect["intent"]["kind"] == "tool",
                 do: effect
               )

      assert {:ok, _} = Fixture.close(f)
    end

    assert :atomics.get(ctx.effects, 1) == 0
  end

  test "Composition and Flow execute a bound test delegate and reject a missing leaf stub", ctx do
    alias Coordination.{Composition, Flow}
    c = config("workflow-stubs")
    descriptor = Map.take(c, [:definition, :policy, :model_ref, :model_codec])
    child = %{agent(ctx.tool) | max_payload_bytes: 8192}
    delegate = Coordination.delegation_tool(child, continuation: descriptor)
    parent = %{agent(delegate, %{"prompt" => "child"}) | max_payload_bytes: 8192}
    step = Map.merge(descriptor, %{agent: parent, id: "step", output_ref: c.definition})
    owner = self()

    catalog = [
      descriptor
      |> Map.delete(:model_codec)
      |> Map.put(:load, fn _, _ ->
        {:ok, child, [], %{model_codec: c.model_codec}}
      end)
    ]

    workflow_config = Map.drop(c, [:definition, :model_ref, :model_codec])

    stub = fn _, %{"n" => 1} ->
      send(owner, :workflow_write)
      "test"
    end

    for {module, kind} <- [{Composition, []}, {Flow, [kind: :parallel]}] do
      definition = module.new([id: "test", version: "1", steps: [step]] ++ kind)
      path = Path.join(ctx.tmp_dir, "#{inspect(module)}.json")

      for {tag, mode, stubs} <- [
            {:record, :record, %{"delegate" => :delegate, "write" => stub}},
            {:replay, :replay, %{"delegate" => :delegate, "write" => stub}},
            {:missing, :replay, %{"delegate" => :delegate}}
          ] do
        {:ok, f} = Fixture.open(path, mode: mode, tool_stubs: stubs)

        opts = [
          root_options: [fixture: f],
          delegate_definitions: catalog,
          continuation: %{workflow_config | id: "#{inspect(module)}-#{tag}"}
        ]

        result = module.run(definition, "run", opts)

        if tag == :missing do
          assert {:error, %ExAgent.RunError{reason: reason}} = result
          assert inspect(reason) =~ "missing_tool_stub"
          assert {:ok, record} = Store.load_record(c.store, :agent, opts[:continuation].id)

          refute Enum.any?(record["execution"]["effects"], fn {_, effect} ->
                   effect["intent"]["kind"] == "tool"
                 end)

          refute_received :workflow_write
        else
          assert {:ok, %{status: :succeeded}} = result
          assert_received :workflow_write
        end

        assert {:ok, stats} = Fixture.close(f)
        if mode == :replay, do: assert(stats.misses == 0)
      end
    end

    assert :atomics.get(ctx.effects, 1) == 0
  end

  test "Eval propagates strict fixture options", ctx do
    for mode <- [:record, :replay] do
      report =
        Eval.run(agent(ctx.tool), [Eval.Case.new("write", "go", expected: "done")],
          evaluators: [Eval.equals()],
          fixtures: [mode: mode, dir: ctx.tmp_dir, tool_stubs: %{"write" => fn _ -> "stub" end}]
        )

      assert report.summary.passed == 1
    end

    assert :atomics.get(ctx.effects, 1) == 0
  end
end
