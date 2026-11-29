Code.require_file("../support/req_llm_cloud_wire.exs", __DIR__)

defmodule ExAgent.ReqLLMEnvelopeRetryTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias ExAgent.{Continuation, Coordination, Message, RequestError, RunError, Store, Tool}
  alias ExAgent.Continuation.Record
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.Models.ReqLLM, as: Adapter
  alias ExAgent.Test.{MCPHTTPServer, ReqLLMCloudWire}

  @shape ~s({"arguments": {...}})
  @raw "exagent.raw_arguments/1"
  @enveloped "exagent.arguments/1"
  @args %{"value" => 7}
  @flat ~s({"value":7})
  @wrapped ~s({"arguments":{"value":7}})
  @schema %{
    "type" => "object",
    "properties" => %{"value" => %{"type" => "integer"}},
    "required" => ["value"],
    "additionalProperties" => false
  }
  @output_schema %{
    "type" => "object",
    "properties" => %{"label" => %{"type" => "string"}, "count" => %{"type" => "integer"}},
    "required" => ["label", "count"],
    "additionalProperties" => false
  }
  @before "callAA001"
  @sibling "callAA002"
  @corrected "callBB001"
  @after_sibling "callBB002"
  @profiles [
    {:chat_tools_v1, :chat, "vllm:fixture-local", "/v1"},
    {:openrouter_chat_tools_v1, :chat, "openrouter:openai/gpt-4o-mini", "/v1"},
    {:openai_responses_v1, :responses, "openai:gpt-5.5", "/v1"},
    {:anthropic_messages_v1, :messages, "anthropic:claude-sonnet-4-5", ""},
    {:gemini_v1, :gemini, "google:gemini-2.5-flash-lite", "/v1beta"}
  ]

  defmodule Observe do
    use ExAgent.Capability
    defstruct [:owner]

    def after_model_request(cap, response, _, _) do
      send(cap.owner, {:model_hook, Enum.map(Response.tool_calls(response), & &1.tool_call_id)})
      {:ok, response}
    end

    def before_tool_call(cap, call, _) do
      send(cap.owner, {:tool_hook, call.tool_call_id})
      {:ok, call}
    end
  end

  defmodule Recover do
    use ExAgent.Capability
    defstruct [:owner]

    def on_model_request_error(cap, reason, request, ctx) do
      send(
        cap.owner,
        {:envelope_request, {:error_hook, reason, request.step, ctx.model_request_id}}
      )

      {:recover, %Response{finish_reason: :stop, parts: [%Part.Text{content: "recovered"}]}}
    end
  end

  for profile <- @profiles, mode <- [:buffered, :stream] do
    @profile profile
    @mode mode

    test "#{elem(profile, 0)} #{mode} rejects the mixed batch and replays both original shapes" do
      mixed = batch([call(@before, @flat), call(@sibling, @wrapped)])
      corrected = batch([call(@corrected, @wrapped), call(@after_sibling, @wrapped)])
      effects = :atomics.new(1, [])
      {model, peer} = serve(@profile, @mode, [mixed, corrected, final()], effects)

      agent =
        ExAgent.new(model: model, tools: [tool(effects)], capabilities: [%Observe{owner: self()}])

      assert {:ok, %{output: "done", request_count: 3, tool_calls: 2} = result} =
               run(agent, @mode)

      assert_receive {:effects_at_request, ^peer, 1, 0}
      assert_receive {:effects_at_request, ^peer, 2, 2}
      assert_received {:model_hook, [@corrected, @after_sibling]}
      assert_received {:model_hook, []}
      refute_received {:model_hook, _}
      for id <- [@corrected, @after_sibling], do: assert_received({:tool_hook, ^id})
      refute_received {:tool_hook, _}

      assert Enum.sort(collect_effects()) ==
               Enum.sort([{@corrected, @args}, {@after_sibling, @args}])

      assert {:ok, [_, first, correction | _] = restored} =
               Message.from_json(Message.to_json(result.messages))

      assert restored == result.messages
      assert first.continuation["version"] == 5
      assert first.continuation["arguments_codec"] == @enveloped

      assert [
               %Part.ToolCall{args: @args, metadata: %{"arguments_codec" => @raw}},
               %Part.ToolCall{args: @args, metadata: %{"arguments_codec" => @enveloped}}
             ] =
               Response.tool_calls(first)

      assert [
               %Part.Retry{tool_call_id: @before, content: notice},
               %Part.Retry{tool_call_id: @sibling, content: sibling_notice}
             ] =
               correction.parts

      assert notice == sibling_notice
      assert notice =~ @shape

      assert [_, %{json: retry}, _] = MCPHTTPServer.journal(peer)
      {arguments, returns} = exchange(elem(@profile, 1), retry)
      assert arguments == [@args, %{"arguments" => @args}]
      assert length(returns) == 2
      assert Enum.all?(returns, &(&1 =~ @shape))
    end
  end

  test "all complete objects outside the exact envelope are correctable" do
    for raw <- [
          @flat,
          "{}",
          ~s({"arguments":{},"extra":1}),
          ~s({"arguments":null}),
          ~s({"arguments":[]})
        ] do
      {model, peer} = serve(hd(@profiles), :buffered, [batch([call(@before, raw)]), final()])
      agent = ExAgent.new(model: model, tools: [tool()])

      assert {:ok, %{tool_calls: 0, request_count: 2, messages: [_, bad, request, _]}} =
               ExAgent.run(agent, "go")

      assert [%Part.ToolCall{args: args, metadata: %{"arguments_codec" => @raw}}] =
               Response.tool_calls(bad)

      assert args == Jason.decode!(raw)
      assert [%Part.Retry{tool_call_id: @before, content: notice}] = request.parts
      assert notice =~ @shape
      assert [_, %{json: retry}] = MCPHTTPServer.journal(peer)
      assert {[args], [notice]} == exchange(:chat, retry)
      refute_received {:effect, _, _}
    end
  end

  test "a malformed function batch spends the existing named retry budget" do
    mixed = batch([call(@before, @flat), call(@sibling, @wrapped)])
    corrected_shape = batch([call(@before, ~s({"arguments":{"value":"invalid"}}))])
    {model, peer} = serve(hd(@profiles), :buffered, [corrected_shape, mixed, final()])
    agent = ExAgent.new(model: model, tools: [tool()])

    assert_invalid(ExAgent.run(agent, "go"), 2, 1)
    assert length(MCPHTTPServer.journal(peer)) == 2
    refute_received {:effect, _, _}

    for {budget, requests} <- [{0, 1}, {1, 2}] do
      {model, peer} = serve(hd(@profiles), :buffered, [mixed, mixed, final()])
      agent = ExAgent.new(model: model, tools: [%{tool() | max_retries: budget}])
      assert_invalid(ExAgent.run(agent, "go"), requests)
      assert length(MCPHTTPServer.journal(peer)) == requests
      refute_received {:effect, _, _}
    end
  end

  for mode <- [:buffered, :stream], budget <- [0, 1] do
    @mode mode
    @budget budget

    test "#{mode} terminal envelope rejection with budget #{budget} closes as an error before recovery" do
      flat = batch([call(@before, @flat), call(@sibling, @wrapped)])
      requests = @budget + 1
      {model, peer} = serve(hd(@profiles), @mode, List.duplicate(flat, requests))
      agent = recovering_agent(model, @budget)
      watch_model_requests(agent.name)

      assert {:ok, %{output: "recovered", request_count: ^requests, tool_calls: 0} = result} =
               run(agent, @mode)

      assert result.usage.input_tokens == requests * 20
      assert result.usage.output_tokens == requests * 10

      if @budget == 1 do
        assert {:start, %{model_request_id: id}} = next_request_event()
        assert {:stop, %{model_request_id: ^id}} = next_request_event()
        assert_saved_retry(%{"message_history" => Message.to_json(result.messages)})
      else
        assert [_, %Response{parts: [%Part.Text{content: "recovered"}]}] = result.messages
      end

      assert_terminal_request_error(requests, @mode == :stream)
      assert length(MCPHTTPServer.journal(peer)) == requests
      refute_received {:effect, _, _}
    end
  end

  for mode <- [:buffered, :stream] do
    @mode mode

    test "typed output #{mode} retries with output_retries and validates only the corrected call" do
      flat = batch([call(@before, ~s({"label":"accepted","count":7}), "final_result")])

      valid =
        batch([
          call(@corrected, ~s({"arguments":{"label":"accepted","count":7}}), "final_result")
        ])

      expected = %{"label" => "accepted", "count" => 7}
      owner = self()

      validate = fn output, _ctx ->
        send(owner, {:validated, output})
        {:ok, output}
      end

      for {budget, turns} <- [{1, [flat, valid]}, {0, [flat, valid]}, {1, [flat, flat, valid]}] do
        {model, peer} = serve(hd(@profiles), @mode, turns)

        agent =
          ExAgent.new(
            model: model,
            output: @output_schema,
            output_retries: budget,
            output_validators: [validate]
          )

        case {budget, turns} do
          {1, [_, ^valid]} ->
            assert {:ok, %{output: ^expected, request_count: 2, tool_calls: 0}} =
                     run(agent, @mode)

            assert_received {:validated, ^expected}

          _ ->
            assert_invalid(run(agent, @mode), budget + 1)
        end

        refute_received {:validated, _}
        assert length(MCPHTTPServer.journal(peer)) == budget + 1
      end
    end
  end

  test "fatal JSON in a mixed batch stops before any correction despite available retries" do
    for mode <- [:buffered, :stream],
        bad <- ["", ~s({"arguments":{}), "{!}", "[]", ~s("text"), "1", "null", "true"] do
      malformed = batch([call(@before, @flat), call(@sibling, bad)])
      {model, peer} = serve(hd(@profiles), mode, [malformed, final()])
      agent = ExAgent.new(model: model, tools: [tool()], capabilities: [%Observe{owner: self()}])

      assert_invalid(run(agent, mode), 1)
      assert length(MCPHTTPServer.journal(peer)) == 1
      refute_received {:model_hook, _}
      refute_received {:tool_hook, _}
      refute_received {:effect, _, _}
    end
  end

  test "buffered Responses keeps duplicate keys fatal even when a sibling merits correction" do
    duplicate = ~S({"arguments":{"value":1,"\u0076alue":7}})
    turns = [batch([call(@before, @flat), call(@sibling, duplicate)]), final()]
    {model, peer} = serve(Enum.at(@profiles, 2), :buffered, turns)
    assert_invalid(ExAgent.run(ExAgent.new(model: model, tools: [tool()]), "go"), 1)
    assert length(MCPHTTPServer.journal(peer)) == 1
    refute_received {:effect, _, _}
  end

  for mode <- [:buffered, :stream] do
    @mode mode

    test "lenient output in #{mode} still rejects fatal R1.2 arguments before output validation" do
      invalid = [
        ~s({"arguments":{"label":"bad","count":"7"}),
        "[]",
        ~s({"arguments":{"label":"bad","count":"7",}})
      ]

      duplicate = ~s({"arguments":{"label":"bad","count":"7","count":"8"}})
      # Only buffered Responses exposes the original string to R1.2.
      invalid = if @mode == :buffered, do: [duplicate | invalid], else: invalid

      for json <- invalid do
        bad = batch([call(@before, json, "final_result")])

        good =
          batch([call(@corrected, ~s({"arguments":{"label":"ok","count":"7"}}), "final_result")])

        {model, peer} = serve(Enum.at(@profiles, 2), @mode, [bad, good])

        agent =
          ExAgent.new(
            model: model,
            output: @output_schema,
            output_repair: :lenient,
            capabilities: [%Observe{owner: self()}]
          )

        assert_invalid(run(agent, @mode), 1)
        assert length(MCPHTTPServer.journal(peer)) == 1
        refute_received {:model_hook, _}
      end
    end

    test "lenient output in #{mode} preserves the Anthropic arguments on corrective replay" do
      original = %{"arguments" => %{"label" => "repeat", "count" => "7"}}
      first = batch([call(@before, Jason.encode!(original), "final_result")])

      second =
        batch([
          call(@corrected, ~s({"arguments":{"label":"accepted","count":"8"}}), "final_result")
        ])

      {model, peer} = serve(Enum.at(@profiles, 3), @mode, [first, second])

      agent =
        ExAgent.new(
          model: model,
          output: @output_schema,
          output_repair: :lenient,
          output_validators: [
            {:pure,
             fn
               %{"label" => "repeat", "count" => 7} -> {:retry, "Choose another label"}
               %{"label" => "accepted", "count" => 8} -> :ok
             end}
          ]
        )

      assert {:ok,
              %{
                output: %{"label" => "accepted", "count" => 8},
                request_count: 2,
                output_repair: %{kinds: [:string_to_integer]}
              } = result} = run(agent, @mode)

      assert [_, %{json: replay, body: body}] = MCPHTTPServer.journal(peer)
      assert {[original], ["Choose another label"]} == exchange(:messages, replay)
      assert body =~ Jason.encode!(original)

      assert {:ok, [_, response | _] = restored} =
               Message.from_json(Message.to_json(result.messages))

      assert restored == result.messages
      assert [saved] = Response.tool_calls(response)
      assert Jason.encode!(saved.args) == Jason.encode!(original["arguments"])
      assert saved.metadata["arguments_codec"] == @enveloped
    end
  end

  test "only admitted output tools align data after normal envelope and function retries" do
    function = batch([call(@before, ~s({"arguments":{"value":"7"}}))])
    flat = batch([call(@sibling, ~s({"label":"kept","count":"7"}), "final_result")])

    valid =
      batch([call(@corrected, ~s({"arguments":{"label":"kept","count":"7"}}), "final_result")])

    {model, peer} = serve(hd(@profiles), :buffered, [function, flat, valid])

    agent =
      ExAgent.new(
        model: model,
        tools: [tool()],
        output: @output_schema,
        output_repair: :lenient,
        capabilities: [%Observe{owner: self()}]
      )

    assert {:ok,
            %{
              output: %{"label" => "kept", "count" => 7},
              request_count: 3,
              output_repair: %{kinds: [:string_to_integer]}
            } = result} = ExAgent.run(agent, "go")

    refute_received {:effect, _, _}
    assert_received {:model_hook, [@before]}
    assert_received {:model_hook, [@corrected]}
    refute_received {:model_hook, _}
    assert [_, _, %{json: replay}] = MCPHTTPServer.journal(peer)
    {arguments, returns} = exchange(:chat, replay)

    assert arguments == [
             %{"arguments" => %{"value" => "7"}},
             %{"label" => "kept", "count" => "7"}
           ]

    assert [function_error, envelope_error] = returns
    assert function_error =~ "/value"
    assert envelope_error =~ @shape

    parts = Message.parts(result.messages)

    assert Enum.any?(
             parts,
             &match?(%Part.ToolReturn{tool_name: "effect", status: :validation_error}, &1)
           )

    assert Enum.any?(parts, &match?(%Part.Retry{tool_name: "final_result"}, &1))
  end

  for backend <- [:ets, :postgres] do
    @backend backend
    if backend == :postgres, do: @tag(:postgres)

    test "#{backend} restores a root Frame 3 model-only correction after owner loss" do
      flat = batch([call(@before, @flat)])
      valid = batch([call(@corrected, @wrapped)])
      {model, peer} = serve(hd(@profiles), :buffered, [flat, valid, final()])
      agent = ExAgent.new(model: model, tools: [tool()])
      config = %{config(store(@backend)) | lease_ms: 1_000}
      owner = self()

      on_event = fn
        %ExAgent.RunEvent{type: :run_step_finished, data: %{outcome: :retry}} ->
          send(owner, :corrective_checkpoint_ack)

          receive do
            :release_correction -> :ok
          end

        _ ->
          :ok
      end

      {runner, monitor} =
        spawn_monitor(fn ->
          ExAgent.run_internal(agent, "go", continuation: config, on_event: on_event)
        end)

      on_exit(fn -> if Process.alive?(runner), do: Process.exit(runner, :kill) end)
      assert_receive :corrective_checkpoint_ack, 5_000

      assert {:ok, %{record: saved}} =
               Continuation.get(config.store, config.id, diagnostics: true)

      assert %{
               "cursor" => "request",
               "model_request_id" => nil,
               "run_step" => 1,
               "tool_retries" => %{"effect" => 1},
               "outcomes" => %{}
             } =
               saved["execution"]["progress"]["runtime"]

      assert [%{"state" => "confirmed", "intent" => %{"kind" => "model"}}] =
               Map.values(saved["execution"]["effects"])

      assert Map.get(saved["execution"]["progress"], "approvals", %{}) == %{}
      assert_saved_retry(saved["snapshot"])
      assert [_] = MCPHTTPServer.journal(peer)
      refute_received {:effect, _, _}

      Process.exit(runner, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^runner, :killed}

      Process.sleep(
        max(saved["execution"]["lease_until"] - System.system_time(:millisecond) + 5, 0)
      )

      assert {:ok, %{record: recovered}} =
               Continuation.recover(config.store, config.id,
                 record_id: saved["record_id"],
                 revision: saved["revision"],
                 operation_id: "recover-correction",
                 actor: :host,
                 authorize: fn :host, _, _ -> {:ok, "operator"} end,
                 diagnostics: true
               )

      reference = Record.runtime_reference(recovered, config.id)

      assert {:ok, %{output: "done", request_count: 3, tool_calls: 1}} =
               ExAgent.resume(agent, reference, continuation: config)

      assert_received {:effect, @corrected, @args}
      refute_received {:effect, _, _}
      assert [_, %{json: retry}, _] = MCPHTTPServer.journal(peer)
      assert {[@args], [notice]} = exchange(:chat, retry)
      assert notice =~ @shape
    end

    if backend == :postgres, do: @tag(:postgres)

    test "#{backend} restores a delegated Frame 3 correction through approval and resume" do
      mixed = batch([call(@before, @flat), call(@sibling, @wrapped)])
      corrected = batch([call(@corrected, @wrapped)])
      {child_model, child_peer} = serve(hd(@profiles), :buffered, [mixed, corrected, final()])
      child = ExAgent.new(model: child_model, tools: [%{tool() | requires_approval: true}])
      delegate = Coordination.delegation_tool(child, continuation: refs("child"))

      delegation = batch([call("delegate001", ~s({"arguments":{"prompt":"check"}}), "delegate")])
      {root_model, root_peer} = serve(hd(@profiles), :buffered, [delegation, final()])
      agent = ExAgent.new(model: root_model, tools: [delegate])
      config = config(store(@backend))

      assert {:ok, %{status: :paused, request_count: 3}} =
               ExAgent.run(agent, "go", continuation: config)

      assert {:ok, %{record: saved}} =
               Continuation.get(config.store, config.id, diagnostics: true)

      assert [{child_id, node}] =
               Map.to_list(saved["execution"]["progress"]["runtime"]["children"])

      assert %{"tool_retries" => %{"effect" => 1}} = node["frame"]
      assert_saved_retry(node["snapshot"])

      assert ["model", "model"] ==
               for(
                 %{"intent" => %{"kind" => kind, "payload" => %{"run_id" => ^child_id}}} <-
                   Map.values(saved["execution"]["effects"]),
                 do: kind
               )

      refute_received {:effect, _, _}
      assert [_] = MCPHTTPServer.journal(root_peer)
      assert [_, %{json: retry}] = MCPHTTPServer.journal(child_peer)
      assert {[@args, %{"arguments" => @args}], [notice, notice]} = exchange(:chat, retry)
      assert notice =~ @shape
      assert {:ok, [approval]} = Continuation.pending(config.store, config.id)
      assert approval.args == @args

      assert {:ok, %{continuation: ready}} =
               Continuation.decide(config.store, approval, :approve,
                 actor: "operator",
                 authorize: fn actor, :approve, _ -> {:ok, actor} end
               )

      assert {:ok, %{output: "done", request_count: 5}} =
               ExAgent.resume(agent, ready, continuation: config)

      assert_received {:effect, @corrected, @args}
      refute_received {:effect, _, _}
      assert [_, _, %{json: resumed}] = MCPHTTPServer.journal(child_peer)

      assert {[@args, %{"arguments" => @args}, %{"arguments" => @args}],
              [^notice, ^notice, "receipt"]} =
               exchange(:chat, resumed)
    end
  end

  for budget <- [0, 1] do
    @budget budget

    test "Frame 3 rejects capability recovery at the terminal envelope attempt with budget #{budget}" do
      flat = batch([call(@before, @flat), call(@sibling, @wrapped)])
      requests = @budget + 1
      {model, peer} = serve(hd(@profiles), :buffered, List.duplicate(flat, requests))
      agent = recovering_agent(model, @budget)
      config = config(store(:ets))
      watch_model_requests(agent.name)

      assert {:error,
              %RunError{
                reason: {:unsupported, {:capability_recover, :continuation}},
                partial: %{request_count: ^requests, tool_calls: 0}
              }} = ExAgent.run(agent, "go", continuation: config)

      if @budget == 1 do
        assert {:start, %{model_request_id: id}} = next_request_event()
        assert {:stop, %{model_request_id: ^id}} = next_request_event()
      end

      failed_request = assert_terminal_request_error(requests, false)
      assert length(MCPHTTPServer.journal(peer)) == requests
      refute_received {:effect, _, _}

      assert {:ok, %{record: saved}} =
               Continuation.get(config.store, config.id, diagnostics: true)

      execution = saved["execution"]
      assert execution["state"] == "claimed"

      assert %{
               "cursor" => "request",
               "model_request_id" => ^failed_request,
               "outcomes" => outcomes,
               "tool_retries" => retries
             } = execution["progress"]["runtime"]

      assert outcomes == %{}

      {states, retries_used} =
        if @budget == 1 do
          assert_saved_retry(saved["snapshot"])
          {["confirmed", "running"], %{"effect" => 1}}
        else
          assert {:ok, [%Message.Request{}]} =
                   Message.from_json(saved["snapshot"]["message_history"])

          {["running"], %{}}
        end

      assert retries == retries_used
      assert Enum.sort(Enum.map(execution["effects"], fn {_, e} -> e["state"] end)) == states
      assert Enum.all?(execution["effects"], fn {_, e} -> e["intent"]["kind"] == "model" end)

      assert Enum.any?(execution["effects"], fn {_, e} ->
               e["intent"]["call_id"] == failed_request and e["outcome"] == nil
             end)
    end
  end

  for {workflow, version, extra} <- [{Composition, 10, []}, {Flow, 11, [kind: :parallel]}] do
    @workflow workflow
    @version version
    @extra extra

    test "Frame #{version} fails the envelope gate in its first model attempt" do
      flat = batch([call(@before, @flat), call(@sibling, @wrapped)])
      {model, peer} = serve(hd(@profiles), :buffered, [flat, final()])
      agent = ExAgent.new(model: model, tools: [tool()])
      {definition, config} = workflow(@workflow, agent, @extra)

      assert {:error,
              %RunError{
                reason: {:model_request_failed, %RequestError{reason: :invalid_tool_arguments}}
              }} = @workflow.run(definition, "go", continuation: config)

      assert [_] = MCPHTTPServer.journal(peer)
      refute_received {:effect, _, _}

      assert {:ok, %{record: saved}} =
               Continuation.get(config.store, config.id, diagnostics: true)

      assert saved["execution"]["progress"]["runtime"]["frame_version"] == @version
      assert [%{"intent" => %{"kind" => "model"}}] = Map.values(saved["execution"]["effects"])
    end

    test "Frame #{version} denies capability recovery without changing the leaf journal" do
      flat = batch([call(@before, @flat), call(@sibling, @wrapped)])
      {model, peer} = serve(hd(@profiles), :buffered, [flat])
      agent = recovering_agent(model, 1)
      {definition, config} = workflow(@workflow, agent, @extra)
      watch_model_requests(agent.name)

      assert {:error, %RunError{reason: {:unsupported, {:capability_recover, :continuation}}}} =
               @workflow.run(definition, "go", continuation: config)

      failed_request = assert_terminal_request_error(1, false)
      assert [_] = MCPHTTPServer.journal(peer)
      refute_received {:effect, _, _}

      assert {:ok, %{record: saved}} =
               Continuation.get(config.store, config.id, diagnostics: true)

      execution = saved["execution"]
      assert execution["state"] == "claimed"

      assert [
               %{
                 "state" => "running",
                 "intent" => %{"kind" => "model", "call_id" => ^failed_request},
                 "outcome" => nil
               }
             ] = Map.values(execution["effects"])

      runtime = execution["progress"]["runtime"]
      assert runtime["frame_version"] == @version

      assert [
               %{
                 "status" => "running",
                 "error" => nil,
                 "result" => nil,
                 "frame" => %{
                   "cursor" => "request",
                   "model_request_id" => ^failed_request,
                   "tool_retries" => retries,
                   "outcomes" => outcomes
                 },
                 "snapshot" => snapshot
               }
             ] = Map.values(runtime["children"])

      assert retries == %{} and outcomes == %{}
      assert {:ok, [%Message.Request{}]} = Message.from_json(snapshot["message_history"])
    end
  end

  defp workflow(module, agent, extra) do
    step =
      Map.merge(refs("leaf"), %{
        id: "leaf",
        agent: agent,
        output_ref: %{"id" => "text", "version" => "1"}
      })

    definition = module.new([id: "envelope-retry", version: "1", steps: [step]] ++ extra)
    config = Map.drop(config(store(:ets)), [:definition, :model_ref, :model_codec])
    {definition, config}
  end

  defp recovering_agent(model, retries) do
    ExAgent.new(
      name: "envelope-recovery",
      model: model,
      tools: [%{tool() | max_retries: retries}],
      capabilities: [%Recover{owner: self()}]
    )
  end

  defp watch_model_requests(name) do
    id = {__MODULE__, make_ref()}
    events = for stage <- [:start, :stop, :exception], do: [:exagent, :model, :request, stage]
    :ok = :telemetry.attach_many(id, events, &__MODULE__.forward_request/4, {self(), name})
    on_exit(fn -> :telemetry.detach(id) end)
  end

  def forward_request(event, _measurements, %{agent: name} = metadata, {owner, name}),
    do: send(owner, {:envelope_request, {List.last(event), metadata}})

  def forward_request(_event, _measurements, _metadata, _config), do: :ok

  defp next_request_event do
    assert_receive {:envelope_request, event}
    event
  end

  defp assert_terminal_request_error(step, stream) do
    assert {:start, %{model_request_id: id, step: ^step, stream: ^stream}} = next_request_event()

    assert {:exception,
            %{
              model_request_id: ^id,
              reason: %{type: "request_error", provider: "req_llm"}
            }} = next_request_event()

    assert {:error_hook,
            {:model_request_failed,
             %RequestError{
               provider: :req_llm,
               reason: :invalid_tool_arguments,
               partial_response: nil
             }}, ^step, ^id} = next_request_event()

    refute_received {:envelope_request, _}
    id
  end

  defp assert_saved_retry(snapshot) do
    assert {:ok, [_, response, %Message.Request{parts: corrections} | _]} =
             Message.from_json(snapshot["message_history"])

    assert response.continuation["version"] == 5

    assert [%Part.ToolCall{metadata: %{"arguments_codec" => @raw}} | _] =
             Response.tool_calls(response)

    assert Enum.all?(corrections, &match?(%Part.Retry{}, &1))
  end

  defp store(:ets) do
    start_supervised!({Store.ETS, name: __MODULE__})
    Store.scoped({Store.ETS, __MODULE__}, "envelope-retry")
  end

  defp store(:postgres), do: Store.scoped({Store.Postgres, ExAgent.TestRepo}, "envelope-retry")

  defp refs(id) do
    binding = %{"id" => id, "version" => "1"}
    %{definition: binding, policy: binding, model_ref: binding, model_codec: Adapter.codec()}
  end

  defp config(store) do
    Map.merge(refs("envelope-retry"), %{
      store: store,
      id: ExAgent.Run.new_id("envelope-retry"),
      durability: Store.capabilities(store).durability,
      expires_at: nil,
      lease_ms: 60_000
    })
  end

  defp serve({profile, wire, spec, suffix}, mode, turns, effects \\ nil) do
    owner = self()
    id = spec |> String.split(":", parts: 2) |> List.last()
    queue = start_supervised!({Agent, fn -> Enum.with_index(turns) end}, id: make_ref())

    handler = fn _request ->
      case Agent.get_and_update(queue, fn
             [next | rest] -> {next, rest}
             [] -> {nil, []}
           end) do
        {turn, index} ->
          if effects,
            do: send(owner, {:effects_at_request, self(), index, :atomics.get(effects, 1)})

          ReqLLMCloudWire.render(wire, mode, id, turn)

        nil ->
          {500, [], ""}
      end
    end

    peer = start_supervised!({MCPHTTPServer, owner: owner, handler: handler}, id: make_ref())
    url = String.replace_suffix(MCPHTTPServer.url(peer), "/mcp", suffix)

    {Adapter.new(
       model: spec,
       profile: profile,
       base_url: url,
       api_key: "synthetic",
       total_timeout: 8_000
     ), peer}
  end

  defp call(id, json, name \\ "effect"), do: %{id: id, json: json, name: name}
  defp batch(calls), do: %{calls: calls, finish: :tool}
  defp final, do: %{text: "done", finish: :stop}

  defp tool(effects \\ nil) do
    owner = self()

    Tool.new(
      name: "effect",
      parameters_json_schema: @schema,
      call: fn ctx, args ->
        if effects, do: :atomics.add(effects, 1, 1)
        send(owner, {:effect, ctx.tool_call_id, args})
        "receipt"
      end
    )
  end

  defp collect_effects do
    receive do
      {:effect, id, args} -> [{id, args} | collect_effects()]
    after
      0 -> []
    end
  end

  defp run(agent, :buffered), do: ExAgent.run(agent, "go")

  defp run(agent, :stream) do
    case Enum.to_list(ExAgent.run_stream(agent, "go")) |> List.last() do
      {:result, result} -> {:ok, result}
      {:error, error} -> {:error, error}
    end
  end

  defp assert_invalid(result, requests, admitted_tools \\ 0) do
    assert {:error,
            %RunError{
              reason: {:model_request_failed, %RequestError{reason: :invalid_tool_arguments}},
              partial: %{request_count: ^requests, tool_calls: ^admitted_tools}
            }} = result
  end

  defp exchange(:chat, body) do
    calls =
      for %{"tool_calls" => calls} <- body["messages"],
          call <- calls,
          do: Jason.decode!(call["function"]["arguments"])

    returns = for %{"role" => "tool", "content" => content} <- body["messages"], do: content
    {calls, returns}
  end

  defp exchange(:responses, body) do
    calls =
      for %{"type" => "function_call", "arguments" => json} <- body["input"],
          do: Jason.decode!(json)

    returns = for %{"type" => "function_call_output", "output" => text} <- body["input"], do: text
    {calls, returns}
  end

  defp exchange(:messages, body) do
    blocks = Enum.flat_map(body["messages"], &List.wrap(&1["content"]))
    calls = for %{"type" => "tool_use", "input" => map} <- blocks, do: map
    returns = for %{"type" => "tool_result", "content" => text} <- blocks, do: text
    {calls, returns}
  end

  defp exchange(:gemini, body) do
    parts = Enum.flat_map(body["contents"], & &1["parts"])
    calls = for %{"functionCall" => %{"args" => args}} <- parts, do: args

    returns =
      for %{"functionResponse" => %{"response" => %{"content" => text}}} <- parts, do: text

    {calls, returns}
  end
end
