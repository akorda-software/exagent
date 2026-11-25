defmodule ExAgent.ToolResultSchemaTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Continuation, Coordination, Jobs, Message, Server, Store, Tool}
  alias ExAgent.Continuation.{Approval, Frame, Record}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Test.ToolResultSchema.Encodable
  alias ExAgent.Tool.{Content, OutputLimit}

  @schema %{
    "type" => "object",
    "$defs" => %{"text" => %{"type" => "string"}},
    "properties" => %{"text" => %{"$ref" => "#/$defs/text"}},
    "required" => ["text"],
    "additionalProperties" => false
  }
  @private "do-not-send-callback-data"
  @invalid %{"text" => %{"private-key" => @private}}
  @notice "The tool completed, but its result did not match its schema. Do not repeat the operation."

  defmodule Transform do
    use ExAgent.Capability
    defstruct [:apply]

    def after_tool_call(cap, %{status: :succeeded} = part, _, _),
      do: {:ok, %{part | content: cap.apply.(part.content)}}

    def after_tool_call(_, part, _, _), do: {:ok, part}
  end

  test "direct validation checks the encoded JSON, reuses exact schemas and leaves definitions public" do
    tool = tool(self(), @invalid)
    assert {:ok, prepared} = Tool.prepare(tool)
    value = %Encodable{text: "valid", private: @private}
    assert Tool.validate_result(prepared, value) == {:ok, value}
    assert {:error, errors} = Tool.validate_result(prepared, @invalid)
    assert Enum.any?(errors, &(&1.path == "/text" and &1.keyword == "type"))
    assert {:error, _} = Tool.validate_result(prepared, %{"text" => "a", text: "b"})

    changed = %{prepared | result_schema: %{"type" => "array", "items" => %{"type" => "integer"}}}
    assert {:ok, [3]} = Tool.validate_result(changed, [3])
    assert {:error, _} = Tool.validate_result(changed, value)
    assert {:error, _} = Tool.validate_result(%{prepared | result_schema: false}, value)
    assert Tool.definition(prepared) == Tool.definition(%{tool | result_schema: nil})
  end

  test "invalid configured schemas fail before model or tool IO" do
    owner = self()
    tool = %{tool(owner, @invalid) | result_schema: %{"$ref" => "https://example.invalid/schema"}}
    model = %ExAgent.Models.Test{script: [fn _, _ -> send(owner, :requested) end]}

    assert {:error, %{reason: {:invalid_tool_schema, "lookup", [_ | _]}, partial: partial}} =
             ExAgent.run(ExAgent.new(model: model, tools: [tool]), "go")

    assert partial.request_count == 0
    refute_received :requested
    refute_received :effect
  end

  test "run, stream and Server deliver the same bounded confirmed error and keep reported usage" do
    usage = %Usage{input_tokens: 27, output_tokens: 1}
    tool = tool(self(), {:ok, @invalid, usage})
    agent = agent(tool)
    owner = self()

    progress = fn snapshot ->
      if returns(snapshot.messages) != [], do: send(owner, :tool_progress)
      if Message.to_json(snapshot.messages) =~ @private, do: send(owner, :private_value)
    end

    assert {:ok, direct} = ExAgent.run(agent, "go", on_progress: progress)
    assert_received :tool_progress
    refute_received :private_value

    assert {:result, streamed} =
             agent |> ExAgent.run_stream("go") |> Enum.to_list() |> List.last()

    server = start_supervised!({Server, agent: agent})
    assert {:ok, served} = Server.chat(server, "go")
    assert {:ok, history} = Server.history(server)
    assert_rejected(history)

    for result <- [direct, streamed, served] do
      assert result.output == "done" and result.request_count == 2
      assert result.usage.input_tokens >= 27
      assert [%Part.ToolReturn{usage: ^usage}] = returns(result.messages)
      assert_rejected(result.messages)
      assert_received {:model, seen}
      assert_rejected(seen)
      assert_received :effect
    end

    refute_received :effect
  end

  test "JSV sees the last transformation and rejected values never reach ResultStore" do
    cache = start_supervised!(Tool.ResultStore.ETS)
    limit = OutputLimit.new(max_bytes: 256, offload: {Tool.ResultStore.ETS, cache})
    checked = %{"text" => String.duplicate("visible", 100)}

    # The original payload fails the schema and is already large enough to
    # offload. Only the repaired business value may be written.
    invalid = Map.put(@invalid, "big", String.duplicate(@private, 30))
    owner = self()

    repair = %Transform{
      apply: fn value ->
        send(owner, {:transformed, value})
        %Encodable{text: checked["text"], private: @private}
      end
    }

    assert {:ok, valid} = ExAgent.run(agent(tool(owner, invalid), [repair, limit]), "go")
    assert_received {:transformed, ^invalid}
    assert [%Part.ToolReturn{status: :succeeded, content: preview}] = returns(valid.messages)
    assert byte_size(preview) <= 256
    ref = OutputLimit.reference(preview)
    assert {:ok, json} = Tool.ResultStore.ETS.fetch(cache, valid.run_id, ref)
    assert Jason.decode!(json) == checked
    assert :sys.get_state(cache).count == 1

    break = %Transform{apply: fn _ -> invalid end}
    assert {:ok, rejected} = ExAgent.run(agent(tool(owner, checked), [limit, break]), "go")
    assert_rejected(rejected.messages)
    assert :sys.get_state(cache).count == 1
  end

  test "typed images require the multimodal path and cannot masquerade as schema-checked JSON" do
    parts = [image()]
    assert {:ok, rejected} = ExAgent.run(agent(tool(self(), {:content, parts}, true)), "go")
    assert_rejected(rejected.messages)
    refute Message.to_json(rejected.messages) =~ hd(parts)["data"]

    forged = %{"parts" => parts}
    assert {:ok, portable} = ExAgent.run(agent(tool(self(), forged, true)), "go")
    assert [%Part.ToolReturn{status: :succeeded, content: ^forged}] = returns(portable.messages)

    assert_raise ArgumentError, ~r/result_schema/, fn ->
      Tool.new(result_mode: :multimodal, result_schema: true)
    end
  end

  test "Jobs validates the business result in the worker and returns the submission receipt" do
    jobs = start_supervised!({Jobs, max_result_bytes: 256})
    valid = %{"text" => String.duplicate("ready", 100)}

    for {value, status} <- [{@invalid, :failed}, {valid, :succeeded}] do
      background = Jobs.background(tool(self(), value), jobs: jobs)
      assert {:ok, run} = ExAgent.run(agent(background), "go")

      assert [%Part.ToolReturn{status: :succeeded, content: %{"job_id" => id}}] =
               returns(run.messages)

      assert {:ok, %{status: ^status} = job} = Jobs.wait(jobs, id, 2_000)
      assert_received :effect

      case status do
        :failed -> assert job.error == @notice and is_nil(job.result)
        :succeeded -> assert byte_size(job.result) <= 256 and is_nil(job.error)
      end
    end

    refute_received :effect
  end

  test "delegation checks the child output in the parent and certifies its effect in C7" do
    store = store()
    owner = self()

    child =
      ExAgent.new(
        model: %ExAgent.Models.Test{
          script: [
            fn _, _ ->
              send(owner, :child_dispatched)
              @private
            end
          ]
        }
      )

    local = Coordination.delegation_tool(child, name: "lookup", result_schema: @schema)

    durable =
      Coordination.delegation_tool(child,
        name: "lookup",
        result_schema: @schema,
        continuation: descriptors("child")
      )

    assert {:ok, result} = ExAgent.run(agent(local, [], %{"prompt" => "go"}), "go")
    assert_rejected(result.messages)
    assert_received :child_dispatched

    assert {:ok, result} =
             ExAgent.run(agent(durable, [], %{"prompt" => "go"}), "go",
               continuation: config(store)
             )

    assert_rejected(result.messages)
    assert_received :child_dispatched
    refute_received :child_dispatched

    assert {:ok, record} = Store.load_record(store, :agent, "run")
    assert :ok = Record.validate(record, {store.namespace, :agent, "run"})
    assert [child] = Map.values(record["execution"]["progress"]["runtime"]["children"])
    assert child["status"] == "completed"
    assert child["outcome"]["status"] == "tool_error"
    assert child["outcome"]["data"]["phase"] == "final"
    refute child["parent_result"] =~ @private
  end

  test "C7 binds a new approval to the result schema and reads a legacy fingerprint" do
    store = store()
    tool = %{tool(self(), @invalid) | requires_approval: true}
    config = config(store)

    assert {:ok, %{status: :paused}} = ExAgent.run(agent(tool), "go", continuation: config)
    assert {:ok, [call]} = Continuation.pending(store, "run")
    assert {:ok, hash} = Frame.fingerprint(tool)
    assert {:ok, no_schema} = Frame.fingerprint(%{tool | result_schema: nil})
    assert hash != no_schema

    changed = %{tool | result_schema: false}

    assert {:error, :tool_mismatch} =
             Continuation.decide(store, call, {:approve, args: %{}}, host(changed))

    assert {:ok, %{continuation: ref}} =
             Continuation.decide(store, call, {:approve, args: %{}}, host(tool))

    assert {:error, %{reason: :continuation_tools_changed}} =
             ExAgent.resume(agent(changed), ref, continuation: config)

    assert {:ok, result} = ExAgent.resume(agent(tool), ref, continuation: config)
    assert_rejected(result.messages)
    assert_confirmed(store, "run")
    assert_received :effect
    refute_received :effect

    without_schema = %{tool | result_schema: nil}
    config = %{config | id: "legacy"}

    assert {:ok, %{status: :paused}} =
             ExAgent.run(agent(without_schema), "go", continuation: config)

    assert {:ok, [call]} = Continuation.pending(store, "legacy")

    assert {:error, :tool_mismatch} =
             Continuation.decide(store, call, {:approve, args: %{}}, host(tool))

    restore_legacy_binding!(store, "legacy", without_schema)
    assert {:ok, [call]} = Continuation.pending(store, "legacy")

    assert {:ok, %{continuation: ref}} =
             Continuation.decide(store, call, {:approve, args: %{}}, host(tool))

    assert {:ok, result} = ExAgent.resume(agent(tool), ref, continuation: config)
    assert_rejected(result.messages)
    assert_confirmed(store, "legacy")
    assert_received :effect
    refute_received :effect
  end

  test "C7 can recover a raw confirmed value after owner loss without repeating the hook or effect" do
    store = store()
    owner = self()
    tool = tool(owner, @invalid)
    config = %{config(store) | lease_ms: 600}

    block = %Transform{
      apply: fn _ ->
        send(owner, :hook_entered)

        receive do
          :release -> %{"text" => "too late"}
        end
      end
    }

    agent = agent(tool, [block])
    {pid, ref} = spawn_monitor(fn -> ExAgent.run(agent, "go", continuation: config) end)
    assert_receive :effect
    assert_receive :hook_entered
    assert {:ok, %{record: raw, effects: effects}} = Continuation.get(store, "run")
    assert Enum.any?(effects, &match?(%{kind: :tool, phase: :raw, state: :confirmed}, &1))
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    Process.sleep(max(raw["execution"]["lease_until"] - System.system_time(:millisecond) + 1, 0))

    assert {:ok, %{continuation: resume}} =
             Continuation.recover(store, "run", admin(raw, "recover"))

    assert {:ok, result} = ExAgent.resume(agent, resume, continuation: config)
    assert_rejected(result.messages)
    assert_confirmed(store, "run")
    refute_received :hook_entered
    refute_received :effect
  end

  test "supply_result validates after the result hooks and keeps its exact idempotent receipt" do
    store = store()
    tool = %{tool(self(), {:defer, %{"job" => "external"}}) | requires_deferral: true}

    for {id, transform, status} <- [
          {"reject", &Function.identity/1, :tool_error},
          {"repair", fn _ -> %{"text" => "accepted"} end, :succeeded}
        ] do
      config = %{config(store) | id: id}
      agent = agent(tool, [%Transform{apply: transform}])
      assert {:ok, %{status: :paused}} = ExAgent.run(agent, "go", continuation: config)
      assert_received :effect
      assert {:ok, [call]} = Continuation.pending(store, id)

      assert {:error, :tool_mismatch} =
               Continuation.supply_result(
                 store,
                 call,
                 {:succeeded, @invalid},
                 host(%{tool | result_schema: false})
               )

      assert {:ok, %{continuation: ref, replayed: false}} =
               Continuation.supply_result(store, call, {:succeeded, @invalid}, host(tool))

      assert {:ok, %{replayed: true}} =
               Continuation.supply_result(store, call, {:succeeded, @invalid}, host(tool))

      assert {:ok, result} = ExAgent.resume(agent, ref, continuation: config)
      assert [%Part.ToolReturn{status: ^status, content: content}] = returns(result.messages)
      assert content == if(status == :tool_error, do: @notice, else: %{"text" => "accepted"})
      assert_confirmed(store, id, status)
      refute_received :effect
    end
  end

  test "supply_result preserves typed image content in the durable codec" do
    store = store()
    config = config(store)
    tool = %{tool(self(), {:defer, %{}}, nil) | requires_deferral: true, result_mode: :multimodal}
    agent = agent(tool)
    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "go", continuation: config)
    assert {:ok, [call]} = Continuation.pending(store, "run")
    picture = %Content{parts: [image()]}

    invalid = %Content{parts: [Map.put(image(), "media_type", "image/jpeg")]}

    assert {:error, {:invalid_result, [%{keyword: "content"}]}} =
             Continuation.supply_result(store, call, {:succeeded, invalid}, host(tool))

    assert {:ok, %{continuation: ref}} =
             Continuation.supply_result(store, call, {:succeeded, picture}, host(tool))

    assert {:ok, result} = ExAgent.resume(agent, ref, continuation: config)
    assert [%Part.ToolReturn{status: :succeeded, content: ^picture}] = returns(result.messages)
    assert_received :effect
    refute_received :effect
  end

  test "C7 checks a host-confirmed reconciliation of a new tool intent" do
    store = store()
    config = config(store)
    agent = agent(tool(self(), {:unknown, :lost_reply}))
    assert {:error, _} = ExAgent.run(agent, "go", continuation: config)
    assert_received :effect

    assert {:ok, %{record: record, status: :uncertain, effects: effects}} =
             Continuation.get(store, "run")

    effect = Enum.find(effects, &(&1.kind == :tool))
    proposal = %{"status" => "succeeded", "data" => @invalid}

    assert {:ok, %{continuation: ref}} =
             Continuation.reconcile(
               store,
               "run",
               effect.effect_id,
               proposal,
               admin(record, "reconcile")
             )

    assert {:ok, result} = ExAgent.resume(agent, ref, continuation: config)
    assert_rejected(result.messages)
    assert_confirmed(store, "run")
    refute_received :effect
  end

  for {workflow, options} <- [{Composition, []}, {Flow, [kind: :parallel]}] do
    test "#{inspect(workflow)} settles a schema rejection against the original receipt" do
      store = store()
      workflow = unquote(workflow)
      agent = agent(tool(self(), @invalid))

      steps = [
        Map.merge(descriptors("step"), %{id: "step", agent: agent, output_ref: ref("out")})
      ]

      opts = [id: "workflow", version: "1", steps: steps] ++ unquote(options)
      definition = workflow.new(opts)

      config = config(store) |> Map.drop([:definition, :model_ref, :model_codec])
      assert {:ok, result} = workflow.run(definition, "go", continuation: config)
      assert [%{messages: messages}] = result.steps
      assert_rejected(messages)
      assert_confirmed(store, "run")
      assert {:ok, record} = Store.load_record(store, :agent, "run")
      assert :ok = Record.validate(record, {store.namespace, :agent, "run"})

      data =
        record["execution"]["effects"]
        |> Map.values()
        |> Enum.find_value(fn
          %{"intent" => %{"kind" => "model", "payload" => %{"request_data" => data}}} -> data
          _ -> nil
        end)

      assert data["tool_descriptors"]["lookup"]["result_schema"] == @schema
      assert_received :effect
      refute_received :effect
    end
  end

  defp tool(owner, value, schema \\ @schema) do
    Tool.new(
      name: "lookup",
      max_retries: 0,
      takes_ctx: false,
      result_schema: schema,
      call: fn _ ->
        send(owner, :effect)
        value
      end
    )
  end

  defp agent(tool, capabilities \\ [], args \\ %{}) do
    owner = self()
    call = %Part.ToolCall{tool_name: tool.name, tool_call_id: "lookup", args: args}

    model = %ExAgent.Models.Test{
      script: [
        {:tool_calls, [call]},
        fn messages, _ ->
          send(owner, {:model, messages})
          "done"
        end
      ]
    }

    ExAgent.new(
      model: model,
      tools: [tool],
      capabilities: capabilities,
      max_payload_bytes: 65_536
    )
  end

  defp image do
    %{"type" => "image", "media_type" => "image/png", "data" => ExAgent.Test.Image.png_base64()}
  end

  defp returns(messages), do: for(%Part.ToolReturn{} = part <- Message.parts(messages), do: part)

  defp assert_rejected(messages) do
    assert [%Part.ToolReturn{status: :tool_error, content: @notice}] = returns(messages)
    refute Message.to_json(messages) =~ @private
  end

  defp assert_confirmed(store, id, status \\ :tool_error) do
    assert {:ok, %{status: :completed, effects: effects}} = Continuation.get(store, id)

    assert [%{state: :confirmed, phase: :final, status: ^status}] =
             Enum.filter(effects, &(&1.kind == :tool))
  end

  defp restore_legacy_binding!(store, id, tool) do
    {:ok, data} = Frame.fingerprint_data(tool)
    {:ok, hash} = Record.digest(Map.delete(data, "result_schema"))
    {:ok, record} = Store.load_record(store, :agent, id)

    record =
      record
      |> put_in(["execution", "progress", "runtime", "selected_tools", tool.name], hash)
      |> update_in(["execution", "effects"], fn effects ->
        Map.new(effects, fn {id, effect} ->
          {id, put_in(effect, ["intent", "payload", "request_data", "tools", tool.name], hash)}
        end)
      end)
      |> update_in(["execution", "progress", "approvals"], fn approvals ->
        Map.new(approvals, fn {id, approval} ->
          {:ok, legacy} =
            approval
            |> Map.drop(["decision", "payload_hash"])
            |> Map.put("schema_hash", hash)
            |> Approval.new()

          {id, legacy}
        end)
      end)

    key = {store.namespace, :agent, id}
    {:ok, bytes} = Record.encode(record, key)
    {:ok, physical} = Record.key(key)
    :ets.insert(__MODULE__, {physical, bytes})
  end

  defp store do
    start_supervised!({Store.ETS, name: __MODULE__})
    Store.scoped({Store.ETS, __MODULE__}, "result-schema")
  end

  defp config(store) do
    Map.merge(descriptors("agent"), %{
      store: store,
      id: "run",
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000
    })
  end

  defp descriptors(id) do
    %{
      definition: ref(id),
      policy: ref("policy"),
      model_ref: ref("model"),
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end

  defp ref(id), do: %{"id" => id, "version" => "1"}

  defp host(tool), do: [tool: tool, actor: :host, authorize: fn :host, _, _ -> {:ok, "host"} end]

  defp admin(record, id) do
    [
      record_id: record["record_id"],
      revision: record["revision"],
      operation_id: id,
      actor: :host,
      authorize: fn :host, _, _ -> {:ok, "host"} end
    ]
  end
end
