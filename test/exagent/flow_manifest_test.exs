defmodule ExAgent.FlowManifestTest do
  use ExUnit.Case, async: false

  alias ExAgent.Continuation.Frame
  alias ExAgent.Coordination.Flow
  alias ExAgent.Message.Part.{ToolCall, User}
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.{Continuation, Fixture, RunError, Store}

  defmodule CreateAckGate do
    def capabilities({store, _}), do: Store.capabilities(store)

    def load_record({%{store: {mod, config}}, _}, key), do: mod.load_record(config, key)

    def scan_records({%{store: {mod, config}}, _}, namespace, query),
      do: mod.scan_records(config, namespace, query)

    def transition({%{store: {mod, config}}, owner}, key, revision, command) do
      result = mod.transition(config, key, revision, command)

      if command["operation"] == "create" do
        send(owner, {:create_committed, self(), result})

        receive do
          :acknowledge -> :ok
        after
          10_000 -> exit(:create_gate_timeout)
        end
      end

      result
    end
  end

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "flow-manifest")

    config = %{
      store: store,
      id: "items",
      policy: ref("root"),
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 30_000
    }

    %{config: config}
  end

  test "one template receives each JSON input and returns outcomes in manifest order", c do
    owner = self()

    flow =
      flow(fn messages, _ ->
        content = prompt(messages)
        send(owner, {:seen, content})
        content
      end)

    manifest = [
      %{id: "z", input: %{z: [1, nil], a: true}},
      %{"id" => "a", "input" => "text"},
      %{id: "m", input: nil}
    ]

    progress = fn result -> send(owner, {:progress, result.run_id}) end

    opts = [
      continuation: c.config,
      step_options: %{"template" => [on_progress: progress]}
    ]

    assert {:ok, result} = Flow.run(flow, manifest, opts)
    assert result.status == :succeeded

    assert Enum.map(result.steps, &{&1.id, &1.index, &1.input, &1.output}) == [
             {"z", 0, ~s({"a":true,"z":[1,null]}), ~s({"a":true,"z":[1,null]})},
             {"a", 1, "text", "text"},
             {"m", 2, "null", "null"}
           ]

    assert Enum.map(result.output, & &1["id"]) == ~w(z a m)

    for step <- result.steps do
      assert_receive {:seen, input} when input == step.input
      assert_receive {:progress, id} when id == step.run_id
    end

    assert Flow.resume(flow, result.continuation, opts) == {:ok, result}
    refute_received {:seen, _}
  end

  test "bad manifests fail before creating a record or calling a model", c do
    owner = self()
    flow = flow(fn _, _ -> send(owner, :model_called) end, max_items: 2)
    item = %{id: "x", input: nil}

    for {manifest, reason} <- [
          {[%{item | id: "a"}, item, %{item | id: "c"}], {:flow_manifest_limit, 2}},
          {[item, %{"id" => "x", "input" => false}],
           {:invalid_flow_manifest, {:duplicate_id, 1}}},
          {[%{item | input: self()}], {:invalid_flow_manifest, {:invalid_item, 0}}},
          {[%{item | id: ""}], {:invalid_flow_manifest, {:invalid_item, 0}}},
          {[%{item | input: String.duplicate("a", 65_536)}],
           {:flow_manifest_bytes_limit, 65_536}},
          {[item | :improper], {:invalid_flow_manifest, :invalid_list}},
          {item, {:invalid_flow_manifest, :invalid_list}}
        ] do
      assert {:error, %RunError{reason: ^reason, partial: %{steps: [], continuation: nil}}} =
               Flow.run(flow, manifest, continuation: c.config)
    end

    assert {:error, :not_found} = Continuation.get(c.config.store, c.config.id)
    refute_received :model_called
  end

  test "an empty manifest completes and can be read from its continuation", c do
    owner = self()
    flow = flow(fn _, _ -> send(owner, :model_called) end)
    opts = [continuation: c.config]

    assert {:ok, %{status: :succeeded, output: [], steps: [], request_count: 0} = result} =
             Flow.run(flow, [], opts)

    assert Flow.resume(flow, result.continuation, opts) == {:ok, result}
    refute_received :model_called
  end

  test "the create CAS saves the complete manifest even when its acknowledgement is lost", c do
    owner = self()

    flow =
      flow(fn messages, _ ->
        send(owner, :model_called)
        prompt(messages)
      end)

    manifest = [%{"id" => "later", "input" => %{"item" => 1}}, %{"id" => "earlier", "input" => 2}]
    store = Store.scoped({CreateAckGate, {c.config.store, owner}}, c.config.store.namespace)
    config = %{c.config | store: store}
    {pid, monitor} = spawn_monitor(fn -> Flow.run(flow, manifest, continuation: config) end)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)

    assert_receive {:create_committed, writer, {:ok, %{record: record}}}, 5_000
    assert record["execution"]["state"] == "ready"
    assert record["execution"]["effects"] == %{}
    frame = record["execution"]["progress"]["runtime"]
    assert frame["input"] == nil
    assert frame["flow"]["manifest"] === manifest
    refute_received :model_called

    writer_monitor = Process.monitor(writer)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 5_000
    assert_receive {:DOWN, ^writer_monitor, :process, ^writer, :killed}, 5_000

    assert {:ok, %{status: :ready, continuation: reference}} =
             Continuation.get(c.config.store, c.config.id)

    assert {:ok, result} = Flow.resume(flow, reference, continuation: c.config)

    assert Enum.map(result.steps, &{&1.id, &1.output}) == [
             {"later", ~s({"item":1})},
             {"earlier", "2"}
           ]

    assert_received :model_called
    assert_received :model_called
    refute_received :model_called

    assert {:ok, terminal} = Store.load_record(c.config.store, :agent, c.config.id)
    saved = terminal["execution"]["progress"]["runtime"]

    tweaked =
      put_in(saved["flow"]["manifest"], [%{hd(manifest) | "input" => "different"} | tl(manifest)])

    assert {:error, :invalid_continuation_frame} = Frame.validate(tweaked)

    reversed =
      saved
      |> put_in(["flow", "manifest"], Enum.reverse(manifest))
      |> put_in(["flow", "selected"], ["earlier", "later"])

    assert {:error, :invalid_continuation_frame} = Frame.validate(reversed)
  end

  test "collect certifies a veto for one item and merges the next", c do
    script = fn messages, _ ->
      value = String.to_integer(prompt(messages))

      {:tool_calls,
       [%ToolCall{tool_name: "final_result", tool_call_id: "result", args: %{"value" => value}}]}
    end

    schema = %{
      "type" => "object",
      "properties" => %{"value" => %{"type" => "integer"}},
      "required" => ["value"],
      "additionalProperties" => false
    }

    validator = fn
      %{"value" => 0} -> {:error, :too_small}
      _ -> :ok
    end

    owner = self()

    flow =
      flow(script,
        max_concurrency: 1,
        agent_options: [output: schema, output_validators: [{:pure, validator}]],
        merge_version: "1",
        merge: fn outcomes ->
          send(owner, {:merge, outcomes})
          {:ok, Enum.map(outcomes, & &1["status"])}
        end
      )

    manifest = [%{id: "bad", input: 0}, %{id: "ok", input: 1}]

    assert {:ok, result} = Flow.run(flow, manifest, continuation: c.config)
    assert result.output == ~w(failed succeeded)
    assert [%{id: "bad", status: :failed}, %{id: "ok", output: %{"value" => 1}}] = result.steps

    assert_received {:merge,
                     [
                       %{"id" => "bad", "status" => "failed", "error" => %{"details" => details}},
                       %{"id" => "ok", "status" => "succeeded"}
                     ]}

    assert details["reason"] == "output_validation_failed"
  end

  @tag :tmp_dir
  test "the cassette distinguishes identical item requests when manifest order changes", c do
    calls = :atomics.new(1, signed: false)
    flow = flow(fn _, _ -> "response #{:atomics.add_get(calls, 1, 1)}" end, max_concurrency: 1)
    manifest = Enum.map(["z", "a"], &%{id: &1, input: "same prompt"})
    path = Path.join(c.tmp_dir, "map.json")

    assert {:ok, recorder} = Fixture.open(path, mode: :record)

    assert {:ok, %{steps: [%{output: "response 1"}, %{output: "response 2"}]}} =
             Flow.run(flow, manifest, continuation: c.config, root_options: [fixture: recorder])

    assert {:ok, %{recorded: 2}} = Fixture.close(recorder)

    assert %{"version" => 1, "attempts" => [%{"interactions" => [z, a]}]} =
             path |> File.read!() |> Jason.decode!()

    assert z["fingerprint"] == a["fingerprint"]
    assert %{"path" => ["flow", "map", "1", "z"], "ordinal" => 1} = z
    assert %{"path" => ["flow", "map", "1", "a"], "ordinal" => 1} = a

    assert {:ok, replayer} = Fixture.open(path)

    assert {:ok, %{steps: [%{id: "a", output: "response 2"}, %{id: "z", output: "response 1"}]}} =
             Flow.run(flow, Enum.reverse(manifest),
               continuation: %{c.config | id: "replay"},
               root_options: [fixture: replayer]
             )

    assert {:ok, %{hits: 2}} = Fixture.close(replayer)
    assert :atomics.get(calls, 1) == 2
  end

  defp flow(script, opts \\ []) do
    {agent_opts, opts} = Keyword.pop(opts, :agent_options, [])

    template = %{
      id: "template",
      agent: ExAgent.new([model: %TestModel{script: [script]}] ++ agent_opts),
      definition: ref("agent"),
      policy: ref("leaf"),
      model_ref: ref("model"),
      output_ref: ref("output"),
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }

    Flow.new([id: "map", version: "1", kind: :map, template: template] ++ opts)
  end

  defp prompt(messages) do
    Enum.find_value(hd(messages).parts, fn
      %User{content: content} -> content
      _ -> nil
    end)
  end

  defp ref(id), do: %{"id" => id, "version" => "1"}
end
