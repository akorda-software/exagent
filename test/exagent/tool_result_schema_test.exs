defmodule ExAgent.ToolResultSchemaTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Continuation, Coordination, Guardrail, Jobs, Message, Server, Store, Tool}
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
  @withheld "The tool completed, but its result was withheld. Do not repeat the operation."

  defmodule Transform do
    use ExAgent.Capability
    defstruct [:apply]

    def after_tool_call(cap, %{status: :succeeded} = part, _, _),
      do: {:ok, %{part | content: cap.apply.(part.content)}}

    def after_tool_call(_, part, _, _), do: {:ok, part}
  end

  defmodule ObserveResult do
    use ExAgent.Capability
    defstruct [:owner]

    def after_tool_call(cap, part, _, _) do
      send(cap.owner, {:result_hook, part.status, part.content})
      {:ok, part}
    end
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

  test "domain errors that match internal notices still reach result hooks and output guardrails" do
    guard =
      Guardrail.tool_output("reject-domain-failure", fn
        %Part.ToolReturn{status: :tool_error} -> {:tripwire, "domain-error"}
        _ -> :ok
      end)

    for message <- [@notice, @withheld] do
      agent = agent(tool(self(), {:tool_error, message}), [%ObserveResult{owner: self()}, guard])

      assert {:error,
              %{
                reason:
                  {:guardrail_tripped, "reject-domain-failure", :tool_output, "domain-error"}
              }} =
               ExAgent.run(agent, "go")

      assert_received :effect
      assert_received {:result_hook, :tool_error, ^message}
      refute_received {:model, _}
    end
  end

  test "an unportable success is withheld before result hooks and becomes a fixed schema error" do
    guard = Guardrail.tool_output("reject-domain-failure", fn _ -> {:tripwire, "unexpected"} end)
    agent = agent(tool(self(), {:ok, self()}), [%ObserveResult{owner: self()}, guard])

    assert {:ok, result} = ExAgent.run(agent, "go")
    assert_rejected(result.messages)
    assert_received :effect
    refute_received {:result_hook, _, _}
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
    config = %{config(store) | lease_ms: 1_000}
    agent = agent(tool(self(), @invalid), [blocking_result_hook(self())])
    resume = recover_raw_result(agent, config, store)

    assert {:ok, result} = ExAgent.resume(agent, resume, continuation: config)
    assert_rejected(result.messages)
    assert_confirmed(store, "run")
    refute_received :hook_entered
    refute_received :effect
  end

  test "C7 recovery projects a checked raw result to a bounded reference without replaying hooks" do
    owner = self()
    store = store()
    config = %{config(store) | lease_ms: 1_000}
    cache = start_supervised!(Tool.ResultStore.ETS)
    value = %{"text" => String.duplicate("long valid value", 60)}
    offload = OutputLimit.new(max_bytes: 256, offload: {Tool.ResultStore.ETS, cache})

    agent = agent(tool(owner, value), [offload, blocking_result_hook(owner)])
    resume = recover_raw_result(agent, config, store)

    assert {:ok, result} = ExAgent.resume(agent, resume, continuation: config)
    assert_confirmed(store, "run", :succeeded)
    refute_received :effect
    refute_received :hook_entered
    assert_received {:model, history}
    assert [%Part.ToolReturn{status: :succeeded, content: preview}] = returns(history)
    assert is_binary(preview) and byte_size(preview) <= 256
    assert [%Part.ToolReturn{content: ^preview}] = returns(result.messages)

    assert {:ok, json} =
             Tool.ResultStore.ETS.fetch(cache, result.run_id, OutputLimit.reference(preview))

    assert Jason.decode!(json) == value
  end

  test "C7 recovery shortens a checked raw result without calling the host's truncation callback" do
    owner = self()
    store = store()
    config = %{config(store) | lease_ms: 1_000}
    value = %{"text" => String.duplicate("long valid value", 60)}

    limit =
      OutputLimit.new(
        max_bytes: 256,
        on_truncate: fn _ ->
          send(owner, :truncate_hook)
          "Host hint"
        end
      )

    agent = agent(tool(owner, value), [limit, blocking_result_hook(owner)])
    resume = recover_raw_result(agent, config, store)

    assert {:ok, result} = ExAgent.resume(agent, resume, continuation: config)
    assert [%Part.ToolReturn{status: :succeeded, content: preview}] = returns(result.messages)
    assert is_binary(preview) and byte_size(preview) <= 256
    assert preview =~ "bytes omitted"
    refute_received :truncate_hook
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

  test "C7 binds a schema-rejected reconciliation receipt to its normalized proposal" do
    store = store()
    config = config(store)
    agent = agent(tool(self(), {:unknown, :lost_reply}))
    assert {:error, _} = ExAgent.run(agent, "go", continuation: config)
    assert_received :effect

    assert {:ok, %{record: record, status: :uncertain, effects: effects}} =
             Continuation.get(store, "run", diagnostics: true)

    effect = Enum.find(effects, &(&1.kind == :tool))
    proposal = %{"status" => "succeeded", "data" => @invalid}
    opts = [diagnostics: true] ++ admin(record, "reconcile")

    assert {:ok, %{continuation: ref, revision: revision, replayed: false, record: stored}} =
             Continuation.reconcile(store, "run", effect.effect_id, proposal, opts)

    refute Record.canonical(stored) |> elem(1) =~ @private

    normalized_equivalent = %{proposal | "data" => %{text: @invalid["text"]}}

    assert {:ok, %{continuation: ^ref, revision: ^revision, replayed: true}} =
             Continuation.reconcile(store, "run", effect.effect_id, normalized_equivalent, opts)

    changed = put_in(proposal, ["data", "text", "private-key"], "another rejected value")

    assert {:error, :operation_conflict} =
             Continuation.reconcile(store, "run", effect.effect_id, changed, opts)

    assert {:ok, result} = ExAgent.resume(agent, ref, continuation: config)
    assert_rejected(result.messages)
    assert_confirmed(store, "run")
    refute_received :effect

    assert {:ok, %{continuation: nil, revision: ^revision, replayed: true, status: :completed}} =
             Continuation.reconcile(store, "run", effect.effect_id, proposal, opts)
  end

  for {workflow, options} <- [{Composition, []}, {Flow, [kind: :parallel]}] do
    test "#{inspect(workflow)} withholds an unchecked raw value when accounting fails" do
      store = store()
      owner = self()
      usage = %Usage{input_tokens: -1, output_tokens: nil}
      agent = agent(tool(owner, {:ok, @invalid, usage}), [%ObserveResult{owner: owner}])
      workflow = unquote(workflow)
      step = Map.merge(descriptors("step"), %{id: "step", agent: agent, output_ref: ref("out")})
      definition = workflow.new([id: "workflow", version: "1", steps: [step]] ++ unquote(options))
      config = config(store) |> Map.drop([:definition, :model_ref, :model_codec])

      progress = fn
        %{status: :failed, messages: messages} -> send(owner, {:failed_progress, messages})
        _ -> :ok
      end

      assert {:error, _} =
               workflow.run(definition, "go",
                 continuation: config,
                 step_options: %{"step" => [on_progress: progress]}
               )

      assert_received :effect
      refute_received :effect
      refute_received {:result_hook, _, _}
      refute_received {:model, _}
      assert {:ok, %{effects: effects}} = Continuation.get(store, "run")
      assert [%{phase: :raw, state: :confirmed}] = Enum.filter(effects, &(&1.kind == :tool))
      assert_received {:failed_progress, messages}
      assert [%Part.ToolReturn{status: :tool_error, content: @withheld}] = returns(messages)
      refute Message.to_json(messages) =~ @private
    end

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

  defp blocking_result_hook(owner) do
    %Transform{
      apply: fn _ ->
        send(owner, :hook_entered)

        receive do
          :release -> %{"text" => "too late"}
        end
      end
    }
  end

  defp recover_raw_result(agent, config, store) do
    {pid, ref} = spawn_monitor(fn -> ExAgent.run(agent, "go", continuation: config) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive :effect, config.lease_ms
    assert_receive :hook_entered, config.lease_ms

    assert {:ok, %{record: raw, effects: effects}} =
             Continuation.get(store, "run", diagnostics: true)

    assert Enum.any?(effects, &match?(%{kind: :tool, phase: :raw, state: :confirmed}, &1))
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, config.lease_ms
    Process.sleep(max(raw["execution"]["lease_until"] - System.system_time(:millisecond) + 1, 0))

    assert {:ok, %{continuation: resume}} =
             Continuation.recover(store, "run", admin(raw, "recover"))

    resume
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
    {:ok, hash} = Record.digest(Map.drop(data, ~w(result_schema effect)))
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
