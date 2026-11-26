defmodule ExAgent.FixtureIdentityTest do
  use ExUnit.Case, async: true

  alias ExAgent.{
    Continuation,
    ExecutionScope,
    Fixture,
    Message,
    Model,
    ModelRequestParameters,
    Models.Test
  }

  alias ExAgent.{RequestError, Run, Store, Tool}
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.Coordination.Flow

  @moduletag :tmp_dir

  test "child labels distinguish the same request under a labeled parent", %{tmp_dir: dir} do
    path = Path.join(dir, "children.json")
    owner = self()

    for {mode, labels} <- [record: ~w(left right), replay: ~w(right left)] do
      assert {:ok, fixture} = Fixture.open(path, mode: mode)
      root = Fixture.with_label(fixture, "parent")

      tool =
        Tool.new(
          name: "delegate",
          call: fn ctx, _args ->
            inherited = ExAgent.RunContext.fixture(ctx)

            outputs =
              for label <- labels do
                model =
                  if mode == :record, do: %Test{label: label}, else: %Test{script: [:invalid]}

                {:ok, %{output: output}} =
                  ExAgent.run_child(ctx, ExAgent.new(model: model), "same input",
                    fixture: Fixture.with_label(inherited, label)
                  )

                output
              end

            send(owner, {:children, outputs})
            Enum.sort(outputs)
          end
        )

      call = %Part.ToolCall{tool_name: tool.name, tool_call_id: "delegate-1", args: %{}}
      parent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "done"]}, tools: [tool])
      assert {:ok, %{output: "done"}} = ExAgent.run(parent, "delegate", fixture: root)
      assert_received {:children, ^labels}

      assert {:ok, stats} = Fixture.close(fixture)
      assert stats[if(mode == :record, do: :recorded, else: :hits)] == 4
    end

    assert %{"version" => 4, "attempts" => [%{"interactions" => entries}]} = document(path)
    assert [left, right] = Enum.filter(entries, &("child" in &1["path"]))
    assert left["fingerprint"] == right["fingerprint"]
    assert %{"path" => ["root", "parent", "child", "left"], "ordinal" => 1} = left
    assert %{"path" => ["root", "parent", "child", "right"], "ordinal" => 1} = right
  end

  test "a nested child extends its inherited path and keeps the parent's harness", %{tmp_dir: dir} do
    path = Path.join(dir, "nested.json")
    assert {:ok, fixture} = Fixture.open(path, mode: :record)
    assert {:ok, foreign} = Fixture.open(Path.join(dir, "foreign.json"), mode: :record)
    assert {:ok, root} = ExecutionScope.start("root", %Test{}, fixture: fixture)

    try do
      assert {:ok, scope} =
               ExecutionScope.join(root, "branch", %Test{},
                 fixture_child_view: Fixture.with_label(fixture, "branch")
               )

      parent = %{execution_scope: scope, run_id: scope.run_id, root_run_id: scope.root_run_id}
      agent = ExAgent.new(model: %Test{label: "recorded"})

      assert {:ok, %{output: "recorded"}} =
               ExAgent.run_child(parent, agent, "nested",
                 fixture: Fixture.with_label(fixture, "branch")
               )

      assert {:ok, %{output: "recorded"}} =
               ExAgent.run_child(parent, agent, "nested",
                 fixture: Fixture.with_label(foreign, "foreign")
               )
    after
      ExecutionScope.stop(root)
    end

    assert {:ok, %{recorded: 2}} = Fixture.close(fixture)
    assert {:ok, %{recorded: 0}} = Fixture.close(foreign)
    assert %{"attempts" => [%{"interactions" => entries}]} = document(path)

    assert Enum.map(entries, & &1["path"]) ==
             [["child", "branch", "child", "branch"], ["child", "branch"]]
  end

  test "Flow replays equal requests by step when terminal order is reversed", %{tmp_dir: dir} do
    owner = self()
    start_supervised!({Store.ETS, name: __MODULE__})

    steps =
      for id <- ~w(A B) do
        request = fn _, _ ->
          send(owner, {:live_request, id, self()})

          receive do
            :finish -> "from " <> id
          after
            5_000 -> raise "test did not release the model request"
          end
        end

        step(id, ExAgent.new(model: %Test{script: [request]}))
      end

    flow = Flow.new(id: "order", version: "1", kind: :parallel, steps: steps)
    path = Path.join(dir, "flow.json")

    assert {:ok, fixture} = Fixture.open(path, mode: :record)
    record = run_flow(flow, fixture, "record")
    assert_receive {:before_request, "A", a}, 5_000
    assert_receive {:before_request, "B", b}, 5_000
    send(a, :dispatch)
    assert_receive {:live_request, "A", live_a}, 5_000
    send(b, :dispatch)
    assert_receive {:live_request, "B", live_b}, 5_000
    send(live_b, :finish)
    assert_receive {:branch_finished, "B", "from B"}, 5_000
    send(live_a, :finish)
    assert_receive {:branch_finished, "A", "from A"}, 5_000
    assert {:ok, recorded} = Task.await(record, 5_000)
    assert {:ok, %{recorded: 2}} = Fixture.close(fixture)

    assert %{"version" => 4, "attempts" => [%{"interactions" => [first, second]}]} =
             document(path)

    assert first["fingerprint"] == second["fingerprint"]
    assert %{"path" => ["flow", "order", "1", "B"], "ordinal" => 1} = first
    assert %{"path" => ["flow", "order", "1", "A"], "ordinal" => 1} = second

    assert {:ok, fixture} = Fixture.open(path)
    replay = run_flow(flow, fixture, "replay")
    assert_receive {:before_request, "A", a}, 5_000
    assert_receive {:before_request, "B", b}, 5_000
    send(a, :dispatch)
    assert_receive {:branch_finished, "A", output_a}, 5_000
    send(b, :dispatch)
    assert_receive {:branch_finished, "B", output_b}, 5_000
    assert {:ok, replayed} = Task.await(replay, 5_000)
    assert {:ok, %{hits: 2}} = Fixture.close(fixture)
    refute_received {:live_request, _, _}

    assert {output_a, output_b} == {"from A", "from B"}
    assert Enum.map(replayed.steps, & &1.output) == Enum.map(recorded.steps, & &1.output)
  end

  test "equal root streams keep their own deltas and terminal in either completion order", %{
    tmp_dir: dir
  } do
    owner = self()
    path = Path.join(dir, "streams.json")
    assert {:ok, fixture} = Fixture.open(path, mode: :record, stream_events: :verbatim)

    tasks =
      Map.new(~w(A B), fn label ->
        chunks = [text_delta: label, thinking_delta: "thought " <> label, text_delta: "-delta"]
        gate = fn -> stream_gate(owner, label) end
        script = Test.stream(chunks ++ [await: gate], {:finish, response("final " <> label)})
        agent = ExAgent.new(model: %Test{script: [script]})
        {label, start_stream(agent, Fixture.with_label(fixture, label))}
      end)

    assert_receive {:stream_gate, "A", a}, 5_000
    assert_receive {:stream_gate, "B", b}, 5_000
    send(b, :finish)
    recorded_b = Task.await(tasks["B"], 5_000)
    send(a, :finish)
    recorded_a = Task.await(tasks["A"], 5_000)
    assert {:ok, %{recorded: 2}} = Fixture.close(fixture)

    assert %{"attempts" => [%{"interactions" => [first, second]}]} = document(path)
    assert first["fingerprint"] == second["fingerprint"]
    assert %{"path" => ["root", "B"], "ordinal" => 1} = first
    assert %{"path" => ["root", "A"], "ordinal" => 1} = second

    assert {:ok, fixture} = Fixture.open(path)
    agent = ExAgent.new(model: %Test{script: [:invalid]})
    a = start_stream(agent, Fixture.with_label(fixture, "A"), fn -> stream_gate(owner, "A") end)
    assert_receive {:stream_gate, "A", a_pid}, 5_000
    b = start_stream(agent, Fixture.with_label(fixture, "B"), fn -> stream_gate(owner, "B") end)
    assert_receive {:stream_gate, "B", b_pid}, 5_000

    send(a_pid, :finish)
    assert stream_output(Task.await(a, 5_000)) == stream_output(recorded_a)
    send(b_pid, :finish)
    assert stream_output(Task.await(b, 5_000)) == stream_output(recorded_b)

    assert stream_output(recorded_a) ==
             {[text_delta: "A", thinking_delta: "thought A", text_delta: "-delta"], "final A"}

    assert stream_output(recorded_b) ==
             {[text_delta: "B", thinking_delta: "thought B", text_delta: "-delta"], "final B"}

    unknown = agent |> ExAgent.run_stream("same input", fixture: fixture) |> Enum.to_list()
    assert_stream_failure(unknown, :fixture_miss)
    assert {:ok, %{hits: 2, misses: 1}} = Fixture.close(fixture)
  end

  test "ordinals advance for each path and fingerprint at the Model boundary", %{tmp_dir: dir} do
    path = Path.join(dir, "ordinals.json")
    assert {:ok, record} = Fixture.open(path, mode: :record)

    for {label, output} <- [{"A", "A1"}, {"B", "B1"}, {"A", "A2"}, {"B", "B2"}] do
      assert model_request(Fixture.with_label(record, label), output) == output
    end

    assert {:ok, %{recorded: 4}} = Fixture.close(record)
    assert %{"attempts" => [%{"interactions" => entries} = attempt]} = doc = document(path)
    assert Enum.map(entries, & &1["ordinal"]) == [1, 1, 2, 2]
    write_attempt(path, doc, %{attempt | "interactions" => Enum.reverse(entries)})
    assert {:ok, replay} = Fixture.open(path)

    for {label, output} <- [{"B", "B1"}, {"B", "B2"}, {"A", "A1"}, {"A", "A2"}] do
      assert model_request(Fixture.with_label(replay, label), "never live") == output
    end

    assert {:ok, %{hits: 4}} = Fixture.close(replay)
  end

  test "independent roots cannot reuse the same path for identical requests", %{tmp_dir: dir} do
    path = Path.join(dir, "collision.json")
    agent = ExAgent.new(model: %Test{label: "one"})

    for label <- [nil, "shared"] do
      assert {:ok, record} = Fixture.open(path, mode: :record)
      view = if label, do: Fixture.with_label(record, label), else: record
      assert {:ok, %{output: "one"}} = ExAgent.run(agent, "same input", fixture: view)

      assert {:error,
              %{reason: {:model_request_failed, %RequestError{reason: {:fixture_ambiguous, _}}}}} =
               ExAgent.run(agent, "same input", fixture: view)

      assert {:error, :not_written} = Fixture.close(record)
      refute File.exists?(path)
    end

    assert {:ok, record} = Fixture.open(path, mode: :record)

    for invalid <- ["", <<255>>, String.duplicate("a", 513)] do
      assert_raise ArgumentError, ~r/Fixture.with_label option :label/, fn ->
        Fixture.with_label(record, invalid)
      end
    end

    assert {:ok, _} = Fixture.close(record)
  end

  test "two pending captures of the same request in one process are ambiguous", %{tmp_dir: dir} do
    path = Path.join(dir, "pending.json")
    assert {:ok, record} = Fixture.open(path, mode: :record, stream_events: :verbatim)
    model = %Test{script: [Test.stream([text_delta: "draft"], {:finish, response("final")})]}
    params = %ModelRequestParameters{fixture: record}
    stream = Model.request_stream(model, [], nil, params)

    assert {:suspended, {:text_delta, "draft"}, continuation} =
             Enumerable.reduce(stream, {:cont, nil}, fn event, _ -> {:suspend, event} end)

    assert [{:error, %RequestError{provider: :fixture, reason: {:fixture_ambiguous, _}}}] =
             Enum.to_list(Model.request_stream(model, [], nil, params))

    assert {:halted, nil} = continuation.({:halt, nil})
    assert {:error, :not_written} = Fixture.close(record)
    refute File.exists?(path)
  end

  test "legacy versions replay a unique fingerprint and reject duplicate candidates", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "legacy.json")
    chunks = [text_delta: "two", text_delta: " chunks"]
    script = Test.stream(chunks, {:finish, response("two chunks")})
    agent = ExAgent.new(model: %Test{script: [script]})
    {:ok, record} = Fixture.open(path, mode: :record, stream_events: :verbatim)

    assert {:result, %{output: "two chunks"}} =
             agent |> ExAgent.run_stream("in", fixture: record) |> Enum.to_list() |> List.last()

    assert {:ok, _} = Fixture.close(record)
    assert %{"attempts" => [%{"interactions" => [entry]} = attempt]} = doc = document(path)

    for version <- [1, 2] do
      keys = if version == 1, do: ~w(path ordinal events), else: ~w(path ordinal)
      entry = Map.drop(entry, keys)
      doc = %{doc | "version" => version}
      write_attempt(path, doc, %{attempt | "interactions" => [entry]})

      idle = ExAgent.new(model: %Test{script: [:invalid]})
      {:ok, replay} = Fixture.open(path)
      events = Enum.to_list(ExAgent.run_stream(idle, "in", fixture: replay))

      assert stream_output(events) ==
               {if(version == 1, do: [text_delta: "two ", text_delta: "chunks"], else: chunks),
                "two chunks"}

      assert {:ok, %{hits: 1}} = Fixture.close(replay)

      duplicate = write_attempt(path, doc, %{attempt | "interactions" => [entry, entry]})

      for mode <- [:replay, :record_missing] do
        assert {:ok, fixture} = Fixture.open(path, mode: mode)
        view = Fixture.with_label(fixture, "new path")
        events = Enum.to_list(ExAgent.run_stream(idle, "in", fixture: view))
        assert_stream_failure(events, :fixture_ambiguous)

        if mode == :replay do
          assert {:ok, %{hits: 0, misses: 1}} = Fixture.close(fixture)
        else
          assert {:error, :not_written} = Fixture.close(fixture)
          assert File.read!(path) == duplicate
        end
      end
    end

    for invalid <- [
          entry,
          Map.delete(entry, "path"),
          %{entry | "ordinal" => 0},
          %{entry | "path" => ["flow", "without step"]}
        ] do
      write_attempt(path, doc, %{attempt | "interactions" => [entry, invalid]})
      assert {:error, :invalid_fixture} = Fixture.open(path)
    end
  end

  test "v3 retains exact paths and ordinals and can be rewritten as v4", %{tmp_dir: dir} do
    path = Path.join(dir, "v3.json")
    assert {:ok, record} = Fixture.open(path, mode: :record)
    label = "legacy"
    view = Fixture.with_label(record, label)
    assert model_request(view, "first") == "first"
    assert model_request(view, "second") == "second"
    assert {:ok, _} = Fixture.close(record)

    assert %{"attempts" => [%{"interactions" => [first, second]} = attempt]} =
             doc = document(path)

    v3 = %{doc | "version" => 3}
    write_attempt(path, v3, %{attempt | "interactions" => [second, first]})

    assert {:ok, old} = Fixture.open(path, mode: :record_missing)
    assert model_request(Fixture.with_label(old, label), "never live") == "first"
    assert model_request(Fixture.with_label(old, label), "never live") == "second"
    assert {:ok, %{hits: 2, recorded: 0}} = Fixture.close(old)
    assert %{"version" => 4} = document(path)

    child = %{first | "path" => ["root", label, "child", "nested"]}
    write_attempt(path, v3, %{attempt | "interactions" => [child]})
    assert {:error, :invalid_fixture} = Fixture.open(path)
  end

  for backend <- [:ets, :postgres] do
    if backend == :postgres, do: @tag(:postgres)

    test "a restored Flow step on #{backend} retains the path and ordinal of its requests", %{
      tmp_dir: dir
    } do
      owner = self()
      backend = unquote(backend)

      store = Store.scoped(test_store(backend), Run.new_id("fixture-identity"))
      path = Path.join(dir, "resume.json")

      tool =
        Tool.new(
          name: "accept",
          requires_approval: true,
          call: fn _, _ -> send(owner, :live_tool) end
        )

      call = %Part.ToolCall{tool_name: "accept", tool_call_id: "approval", args: %{}}
      stubs = %{"accept" => fn _ -> send(owner, :stub_called) && "accepted" end}

      for mode <- [:record, :replay] do
        script = if mode == :record, do: [{:tool_calls, [call]}, "approved"], else: [:invalid]
        agent = ExAgent.new(model: %Test{script: script}, tools: [tool])
        flow = Flow.new(id: "resume", version: "1", kind: :parallel, steps: [step("A", agent)])
        config = config(store, Atom.to_string(mode), backend)

        assert {:ok, fixture} =
                 Fixture.open(path,
                   mode: mode,
                   redact_request: fn _ -> %{} end,
                   tool_stubs: stubs
                 )

        opts = [
          continuation: config,
          root_options: [fixture: Fixture.with_label(fixture, "resumed")]
        ]

        assert {:ok, %{status: :paused}} = Flow.run(flow, "go", opts)
        assert {:ok, [approval]} = Continuation.pending(store, config.id)
        refute_received :stub_called

        assert {:ok, %{continuation: reference}} =
                 Continuation.decide(store, approval, :approve,
                   actor: :test,
                   authorize: fn :test, _, _ -> {:ok, "test"} end
                 )

        assert {:ok, %{status: :succeeded, steps: [%{output: "approved"}]}} =
                 Flow.resume(flow, reference, opts)

        assert_received :stub_called
        refute_received :stub_called
        refute_received :live_tool
        assert {:ok, stats} = Fixture.close(fixture)
        assert stats[if(mode == :replay, do: :hits, else: :recorded)] == 2
      end

      assert %{"attempts" => [%{"interactions" => [first, second]}]} = document(path)
      assert first["fingerprint"] == second["fingerprint"]
      route = ["root", "resumed", "flow", "resume", "1", "A"]
      assert %{"path" => ^route, "ordinal" => 1} = first
      assert %{"path" => ^route, "ordinal" => 2} = second
    end
  end

  defp start_stream(agent, fixture, on_first_delta \\ fn -> :ok end) do
    Task.async(fn ->
      agent
      |> ExAgent.run_stream("same input", fixture: fixture)
      |> Enum.map(fn
        {:text_delta, %{text: text}} = event when text in ["A", "B"] ->
          on_first_delta.()
          event

        event ->
          event
      end)
    end)
  end

  defp stream_gate(owner, label) do
    send(owner, {:stream_gate, label, self()})

    receive do
      :finish -> :ok
    after
      5_000 -> raise "test did not release the stream"
    end
  end

  defp stream_output(events) do
    {:result, %{output: output}} = List.last(events)
    {chunks(events), output}
  end

  defp assert_stream_failure(events, kind) do
    assert {:error,
            %{
              reason:
                {:model_request_failed, %RequestError{provider: :fixture, reason: {^kind, _}}}
            }} =
             List.last(events)

    assert chunks(events) == []
  end

  defp chunks(events) do
    for {kind, %{text: text}} <- events, kind in [:text_delta, :thinking_delta], do: {kind, text}
  end

  defp model_request(fixture, label) do
    params = %ModelRequestParameters{fixture: fixture}
    assert {:ok, result, _} = Model.request(%Test{label: label}, [], nil, params)
    Response.text(result)
  end

  defp response(text), do: Message.new_response([%Part.Text{content: text}], finish_reason: :stop)
  defp document(path), do: path |> File.read!() |> Jason.decode!()

  defp write_attempt(path, doc, attempt) do
    bytes = Jason.encode!(%{doc | "attempts" => [attempt]})
    File.write!(path, bytes)
    bytes
  end

  defp run_flow(flow, fixture, run) do
    owner = self()

    step_options =
      Map.new(~w(A B), fn id ->
        on_progress = fn
          %{status: :running, run_id: run_id} ->
            key = {__MODULE__, run_id}

            unless Process.put(key, true) do
              send(owner, {:before_request, id, self()})

              receive do
                :dispatch -> :ok
              after
                5_000 -> send(owner, {:gate_timed_out, id})
              end
            end

          %{status: :succeeded, output: output} ->
            send(owner, {:branch_finished, id, output})

          %{status: :failed} = result ->
            send(owner, {:branch_failed, id, result})

          _ ->
            :ok
        end

        {id, [on_progress: on_progress]}
      end)

    Task.async(fn ->
      Flow.run(flow, "same input",
        continuation:
          config(Store.scoped({Store.ETS, __MODULE__}, "fixture-identity"), run, :ets),
        root_options: [fixture: fixture],
        step_options: step_options
      )
    end)
  end

  defp config(store, id, backend) do
    %{
      store: store,
      id: id,
      policy: ref("policy"),
      durability: if(backend == :ets, do: :ephemeral, else: :durable),
      expires_at: nil,
      lease_ms: 60_000
    }
  end

  defp test_store(:ets) do
    start_supervised!({Store.ETS, name: __MODULE__})
    {Store.ETS, __MODULE__}
  end

  defp test_store(:postgres), do: {Store.Postgres, ExAgent.TestRepo}

  defp step(id, agent) do
    %{
      id: id,
      agent: agent,
      definition: ref(id),
      policy: ref("policy"),
      model_ref: ref("model"),
      output_ref: ref("output"),
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end

  defp ref(id), do: %{"id" => id, "version" => "1"}
end
