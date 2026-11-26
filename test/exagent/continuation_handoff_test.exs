defmodule ExAgent.ContinuationHandoffTest do
  use ExUnit.Case, async: true

  alias ExAgent.{
    Continuation,
    ContinuationBindingModel,
    Guardrail,
    Handoff,
    Message,
    Server,
    Store,
    Tool
  }

  alias ExAgent.Continuation.{Frame, Record, ToolEvidence}
  alias ExAgent.Message.{Part, Request, Usage}
  alias ExAgent.Models.Test, as: TestModel

  @transfer "transfer_to_specialist"
  @auth [actor: "human", authorize: &__MODULE__.authorize/3]

  def authorize(actor, _, _), do: {:ok, actor}

  defmodule BoundaryStore do
    def capabilities(_), do: %{continuation: :atomic, durability: :ephemeral}
    def load_record({table, _}, key), do: Store.ETS.load_record(table, key)

    def scan_records({table, _}, namespace, query),
      do: Store.ETS.scan_records(table, namespace, query)

    def transition({table, fault}, key, revision, %{"operation" => "handoff"} = command) do
      case Agent.get_and_update(fault, fn mode -> {mode, nil} end) do
        {owner, :before} ->
          send(owner, {:handoff_boundary, self()})
          receive do: (:pass -> Store.ETS.transition(table, key, revision, command))

        {owner, :after} ->
          {:ok, %{replayed: false}} = Store.ETS.transition(table, key, revision, command)
          send(owner, {:handoff_boundary, self()})
          {:error, :ack_lost}

        nil ->
          Store.ETS.transition(table, key, revision, command)
      end
    end

    def transition({table, _}, key, revision, command),
      do: Store.ETS.transition(table, key, revision, command)
  end

  defmodule WaitAfterTool do
    use ExAgent.Capability
    defstruct [:owner]

    @impl true
    def after_tool_call(cap, %Part.ToolReturn{tool_name: "sibling"} = part, _call, _ctx) do
      send(cap.owner, :wrapping)
      receive do: (:release -> {:ok, part})
    end

    def after_tool_call(_, part, _, _), do: {:ok, part}
  end

  setup do
    table = :"handoffc7_#{System.unique_integer([:positive])}"
    start_supervised!({Store.ETS, name: table})
    %{table: table, store: Store.scoped({Store.ETS, table}, "handoff")}
  end

  test "restores edited transfer arguments, a settled sibling and an approval inside a restarted Server",
       %{store: store} do
    owner = self()
    source_tool = effect("origin", owner)
    target_tool = effect("reserve", owner, requires_approval: true)

    target =
      specialist(owner, [calls([call("reserve", "target-call")]), "successor answer"], [
        target_tool
      ])

    root =
      source(
        owner,
        target,
        [
          calls([
            call(@transfer, "transfer", %{"note" => "private original"}),
            call("origin", "origin-call")
          ]),
          "source answers a new turn"
        ],
        [source_tool]
      )

    c = config(store)
    permissions = ExAgent.Permissions.new!(rules: [{@transfer, :ask}])

    opts = [
      agent: root,
      agent_id: c.id,
      namespace: "handoff",
      store: store,
      continuation: Map.drop(c, [:store, :id])
    ]

    server = start_supervised!({Server, opts}, id: :runtime)

    assert {:ok, %{status: :paused, run_id: run, handoff_target: nil}} =
             Server.chat(server, "initial", permissions: permissions)

    assert_received :source_request
    assert_received {:effect, "origin"}
    refute_received {:target_request, _}
    assert {:ok, [approval]} = Continuation.pending(store, c.id)
    assert approval.args == %{"note" => "private original"}

    assert {:ok, _} =
             Continuation.decide(
               store,
               approval,
               {:approve, args: %{"note" => "reviewed"}},
               [tool: Handoff.tool(hd(root.handoffs))] ++ @auth
             )

    stop_supervised!(:runtime)

    server = start_supervised!({Server, opts}, id: :runtime)

    assert {:ok, %{status: :paused, run_id: ^run, handoff_target: "specialist"}} =
             Server.resume(server, permissions: permissions)

    assert_received {:target_request, [%Request{} = seed]}
    assert [%Part.System{}, %Part.User{content: view}] = seed.parts
    assert view =~ "reviewed"
    assert view =~ "confirmed origin"
    refute view =~ "private original"
    refute_received :source_request
    refute_received {:effect, _}

    assert {:ok, pending} = Store.load_record(store, :agent, c.id)
    assert %{"frame_version" => 3, "handoff" => journal} = frame(pending)

    assert [
             %{
               "to" => "specialist",
               "fingerprint" => fingerprint,
               "args" => %{"note" => "reviewed"},
               "batch_hash" => hash,
               "index" => 3
             }
           ] = journal["transfers"]

    assert byte_size(fingerprint) == 64 and byte_size(hash) == 64
    assert %{"adapter" => "specialist"} = frame(pending)["model_binding"]
    assert journal["origin_model"]["model_data"] == %{"index" => 1}

    assert {:ok, [%{tool_name: "reserve"} = approval]} = Continuation.pending(store, c.id)
    assert {:ok, _} = Continuation.decide(store, approval, :approve, @auth)
    stop_supervised!(:runtime)

    server = start_supervised!({Server, opts}, id: :runtime)

    assert {:ok,
            %{
              run_id: ^run,
              output: "successor answer",
              handoff_target: "specialist",
              request_count: 3,
              tool_calls: 3,
              model: %TestModel{index: 1}
            } = result} = Server.resume(server)

    assert_received {:effect, "reserve"}
    refute_received {:effect, _}
    refute_received {:target_request, _}
    refute_received :source_request
    assert result.usage.input_tokens == 3
    assert length(result.messages) == 6
    refute Message.to_json(result.messages) =~ "specialist instructions"

    assert {:ok, %{items: ["initial", nil, nil, nil, nil, "successor answer"]}} =
             Server.history_page(server, projection: :chat)

    stop_supervised!(:runtime)
    server = start_supervised!({Server, opts}, id: :runtime)

    assert {:ok, %{items: ["initial", nil, nil, nil, nil, "successor answer"]}} =
             Server.history_page(server, projection: :chat)

    assert {:ok, %{output: "source answers a new turn", handoff_target: nil}} =
             Server.chat(server, "next")

    assert {:ok, %{items: ["successor answer", "next", "source answers a new turn"]}} =
             Server.history_page(server, projection: :chat, limit: 3)
  end

  test "a changed or removed catalog rejects a saved decision before a new claim", %{store: store} do
    owner = self()
    c = config(store)
    target = specialist(owner, ["answer"])
    root = source(owner, target, [calls([call(@transfer, "transfer")])])
    permissions = ExAgent.Permissions.new!(rules: [{@transfer, :ask}])
    opts = [continuation: c, permissions: permissions]
    assert {:ok, %{status: :paused}} = ExAgent.run(root, "go", opts)
    assert_received :source_request
    assert {:ok, [approval]} = Continuation.pending(store, c.id)
    assert {:ok, %{continuation: ref}} = Continuation.decide(store, approval, :approve, @auth)
    assert {:ok, saved} = Store.load_record(store, :agent, c.id)

    for handoffs <- [
          [],
          [entry(%{target | instructions: [%Part.System{content: "changed"}]})],
          [entry(target, share_images: true)]
        ] do
      assert {:error, %{reason: :continuation_handoff_catalog_changed}} =
               ExAgent.resume(%{root | handoffs: handoffs}, ref, opts)

      assert {:ok, ^saved} = Store.load_record(store, :agent, c.id)
    end

    refute_received {:target_request, _}
    refute_received :source_request
    assert {:ok, %{output: "answer"}} = ExAgent.resume(root, ref, opts)
  end

  test "a lost owner at the transition reuses final batch evidence on either side of the CAS",
       %{table: table} do
    owner = self()
    target = specialist(owner, ["answer"])
    sibling = effect("sibling", owner)

    root =
      source(owner, target, [calls([call(@transfer, "transfer"), call("sibling", "sibling")])], [
        sibling
      ])

    for boundary <- [:before, :after] do
      fault = start_supervised!({Agent, fn -> {owner, boundary} end}, id: boundary)
      store = Store.scoped({BoundaryStore, {table, fault}}, to_string(boundary))
      c = config(store, lease_ms: 1_000)

      {runner, monitor} =
        spawn_monitor(fn ->
          send(owner, {:terminal, ExAgent.run(root, "go", continuation: c)})
        end)

      assert_receive {:handoff_boundary, writer}, 2_000
      assert_received :source_request
      assert_received {:effect, "sibling"}

      if boundary == :before do
        writer_monitor = Process.monitor(writer)
        Process.exit(runner, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^runner, :killed}
        assert_receive {:DOWN, ^writer_monitor, :process, ^writer, _}
      else
        assert_receive {:terminal,
                        {:error,
                         %{
                           reason: {:continuation_checkpoint_failed, :ack_lost},
                           partial: %{continuation_checkpoint: token}
                         }}}

        assert {:ok, %{replayed: true}} = Continuation.retry_checkpoint(store, token)
        assert_receive {:DOWN, ^monitor, :process, ^runner, :normal}
      end

      assert {:ok, claimed} = Store.load_record(store, :agent, c.id)
      assert frame(claimed)["cursor"] == if(boundary == :before, do: "batch", else: "request")
      refute_received {:target_request, _}
      ref = recover(store, c.id, claimed)

      assert {:ok,
              %{output: "answer", handoff_target: "specialist", request_count: 2, tool_calls: 2}} =
               ExAgent.resume(root, ref, continuation: c)

      assert_received {:target_request, _}
      refute_received :source_request
      refute_received {:effect, _}
      assert {:ok, completed} = Store.load_record(store, :agent, c.id)
      assert 1 == Enum.count(completed["receipts"], fn {_, r} -> r["operation"] == "handoff" end)
    end
  end

  test "a successor's unconfirmed tool waits for explicit reconciliation after losing its owner",
       %{store: store} do
    owner = self()

    tool =
      Tool.new(
        name: "apply",
        call: fn _, _ ->
          send(owner, {:effect_started, self()})
          receive do: (:finish -> "applied")
        end
      )

    target = specialist(owner, [calls([call("apply", "apply")]), "answer"], [tool])
    root = source(owner, target, [calls([call(@transfer, "transfer")])])
    c = config(store, lease_ms: 1_000)
    {runner, monitor} = spawn_monitor(fn -> ExAgent.run(root, "go", continuation: c) end)
    assert_receive {:effect_started, _}, 2_000
    Process.exit(runner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^runner, :killed}
    assert {:ok, claimed} = Store.load_record(store, :agent, c.id)
    assert [transfer] = frame(claimed)["handoff"]["transfers"]
    assert transfer["to"] == "specialist"
    assert_received :source_request
    assert_received {:target_request, _}
    _ = recover(store, c.id, claimed)

    assert {:ok, %{status: :uncertain, record: uncertain}} =
             Continuation.get(store, c.id, diagnostics: true)

    e = uncertain["execution"]
    id = ToolEvidence.effect_id(e["run_id"], frame(uncertain)["model_request_id"], "apply")

    assert {:error, %{reason: :continuation_conflict}} =
             ExAgent.resume(root, Record.runtime_reference(uncertain, c.id), continuation: c)

    assert {:ok, %{continuation: ref}} =
             Continuation.reconcile(
               store,
               c.id,
               id,
               %{"status" => "succeeded", "data" => "applied"},
               @auth ++
                 [
                   record_id: uncertain["record_id"],
                   revision: uncertain["revision"],
                   operation_id: "proof"
                 ]
             )

    assert {:ok, %{output: "answer", handoff_target: "specialist", tool_calls: 2}} =
             ExAgent.resume(root, ref, continuation: c)

    refute_received {:effect_started, _}
    refute_received :source_request
    refute_received {:target_request, _}
  end

  test "stream emits the confirmed transfer before a successor request", %{store: store} do
    target = ExAgent.new(model: %TestModel{script: ["answer"]})
    root = source(self(), target, [calls([call(@transfer, "transfer")])])
    events = ExAgent.run_stream(root, "go", continuation: config(store)) |> Enum.to_list()

    assert {:tool_call_started, %{call_ref: reference}} =
             List.keyfind(events, :tool_call_started, 0)

    assert {:tool_call_finished, %{call_ref: ^reference}} =
             List.keyfind(events, :tool_call_finished, 0)

    assert [{:run_handoff, %{to: "specialist", step: 1, call_ref: ^reference}}] =
             Enum.filter(events, &match?({:run_handoff, _}, &1))

    assert {:result, %{output: "answer", handoff_target: "specialist"}} = List.last(events)
  end

  test "ordered transfers restore the image grant, canonical history and limits from earlier phases",
       %{store: store} do
    owner = self()

    image = %{
      "type" => "image",
      "media_type" => "image/png",
      "data" => ExAgent.Test.Image.png_base64()
    }

    gated = effect("verify", owner, requires_approval: true)

    leaf =
      ExAgent.new(
        model: %TestModel{
          script: [
            fn messages, _ ->
              send(owner, {:leaf, messages})
              calls([call("verify", "verify")])
            end,
            fn messages, _ ->
              send(owner, {:leaf_after_resume, messages})
              "completed"
            end
          ]
        },
        tools: [gated]
      )

    bridge =
      ExAgent.new(
        model: %TestModel{script: [calls([call("transfer_to_final", "go-final")])]},
        usage_limits: %ExAgent.UsageLimits{request_limit: 4},
        handoffs: [
          Handoff.new(id: "final", description: "Resolve", agent: leaf, share_images: true)
        ]
      )

    root = source(owner, bridge, [calls([call(@transfer, "go-bridge")])])
    root = %{root | handoffs: [entry(bridge, share_images: true)]}
    c = config(store)
    prompt = [%{"type" => "text", "text" => "Help with the picture"}, image]

    assert {:ok, %{status: :paused, handoff_target: "final"}} =
             ExAgent.run(root, prompt, continuation: c)

    assert_receive {:leaf, [%Request{parts: [%Part.User{content: [text, ^image]}]}]}
    assert text["text"] =~ "Help with the picture"
    assert {:ok, [approval]} = Continuation.pending(store, c.id)
    assert {:ok, %{continuation: ref}} = Continuation.decide(store, approval, :approve, @auth)
    assert {:ok, saved} = Store.load_record(store, :agent, c.id)
    entries = frame(saved)["handoff"]["transfers"]
    assert [%{"to" => "specialist", "index" => 3}, %{"to" => "final", "index" => 5}] = entries

    [first, last] = entries

    corrupted =
      put_in(saved, ~w(execution progress runtime handoff transfers), [
        %{first | "args" => %{"note" => "forged"}},
        last
      ])

    assert {:error, :invalid_continuation_handoff} =
             Frame.restore(ExAgent.Run.init_state(root, nil, []), corrupted, c)

    assert {:ok, %{output: "completed", run_step: 4, tool_calls: 3, request_count: 4} = result} =
             ExAgent.resume(root, ref, continuation: c)

    assert_received {:leaf_after_resume,
                     [%Request{parts: [%Part.User{content: [^text, ^image]}]} | _]}

    assert_received {:effect, "verify"}
    assert length(result.new_messages) == 8

    limited_bridge = %{bridge | usage_limits: %ExAgent.UsageLimits{request_limit: 3}}
    limited_root = %{root | handoffs: [entry(limited_bridge, share_images: true)]}
    limited_config = %{c | id: "limited"}

    assert {:ok, %{status: :paused}} =
             ExAgent.run(limited_root, prompt, continuation: limited_config)

    assert {:ok, [approval]} = Continuation.pending(store, limited_config.id)
    assert {:ok, %{continuation: ref}} = Continuation.decide(store, approval, :approve, @auth)

    assert {:error, %{reason: {:usage_limit_exceeded, :request_limit, 3}}} =
             ExAgent.resume(limited_root, ref, continuation: limited_config)

    refute_received {:leaf_after_resume, _}
  end

  test "an interrupted result hook cannot turn a raw sibling effect into permission to transfer",
       %{store: store} do
    owner = self()
    sibling = effect("sibling", owner, concurrency: :exclusive)

    root =
      source(
        owner,
        specialist(owner, ["answer"]),
        [
          calls([call(@transfer, "transfer"), call("sibling", "sibling")])
        ],
        [sibling]
      )

    root = %{root | capabilities: [%WaitAfterTool{owner: owner}]}
    c = config(store, lease_ms: 1_000)
    {runner, monitor} = spawn_monitor(fn -> ExAgent.run(root, "go", continuation: c) end)
    assert_receive :wrapping, 2_000
    Process.exit(runner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^runner, :killed}
    assert {:ok, claimed} = Store.load_record(store, :agent, c.id)
    ref = recover(store, c.id, claimed)

    assert {:error, %{reason: :continuation_handoff_control_unconfirmed}} =
             ExAgent.resume(root, ref, continuation: c)

    assert_received {:effect, "sibling"}
    refute_received {:effect, "sibling"}
    refute_received :wrapping
    refute_received {:target_request, _}
  end

  test "a destination input guard remains rejected before any effect", %{store: store} do
    guard = Guardrail.input("external-policy", fn _ -> :ok end)
    target = %{specialist(self(), ["answer"]) | capabilities: [guard]}
    root = source(self(), target, [calls([call(@transfer, "transfer")])])
    c = config(store)

    assert {:error, %{reason: {:unsupported, {:guardrail, :input, :agent_continuation_handoff}}}} =
             ExAgent.run(root, "go", continuation: c)

    assert {:error, :not_found} = Store.load_record(store, :agent, c.id)
    refute_received :source_request
  end

  defp recover(store, id, record) do
    wait = max(record["execution"]["lease_until"] - System.system_time(:millisecond) + 10, 0)
    Process.sleep(wait)

    opts =
      [
        record_id: record["record_id"],
        revision: record["revision"],
        operation_id: "recover"
      ] ++ @auth

    assert {:ok, %{continuation: ref}} = Continuation.recover(store, id, opts)
    ref
  end

  defp source(owner, target, [first | script], tools \\ []) do
    model = %TestModel{
      script: [
        fn _, _ ->
          send(owner, :source_request)
          first
        end
        | script
      ]
    }

    ExAgent.new(model: model, handoffs: [entry(target)], tools: tools)
  end

  defp specialist(owner, [first | script], tools \\ []) do
    model = %ContinuationBindingModel{
      binding: %{"adapter" => "specialist"},
      script: [
        fn messages, _ ->
          send(owner, {:target_request, messages})
          first
        end
        | script
      ]
    }

    ExAgent.new(model: model, tools: tools, instructions: "specialist instructions")
  end

  defp entry(agent, opts \\ []),
    do: Handoff.new([id: "specialist", description: "Handle this turn", agent: agent] ++ opts)

  defp frame(record), do: get_in(record, ~w(execution progress runtime))

  defp effect(name, owner, opts \\ []) do
    Tool.new(
      [
        name: name,
        call: fn _, _ ->
          send(owner, {:effect, name})
          "confirmed " <> name
        end
      ] ++ opts
    )
  end

  defp call(name, id, args \\ %{}),
    do: %Part.ToolCall{tool_name: name, tool_call_id: id, args: args}

  defp calls(parts),
    do:
      Message.new_response(parts,
        finish_reason: :tool_calls,
        usage: %Usage{input_tokens: 1, output_tokens: 1}
      )

  defp config(store, opts \\ []) do
    ref = %{"id" => "handoff", "version" => "1"}

    Map.merge(
      %{
        id: "execution",
        store: store,
        durability: :ephemeral,
        lease_ms: 60_000,
        expires_at: nil,
        definition: ref,
        policy: ref,
        model_ref: ref,
        model_codec: %{
          dump: fn model -> {:ok, %{"index" => model.index}} end,
          load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
        }
      },
      Map.new(opts)
    )
  end
end
