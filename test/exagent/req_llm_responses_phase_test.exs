defmodule ExAgent.ReqLLMResponsesPhaseTest do
  use ExUnit.Case, async: false

  alias ExAgent.{
    Continuation,
    Event,
    Fixture,
    Message,
    RequestError,
    Result,
    Store,
    TestRepo,
    Tool
  }

  alias ExAgent.Continuation.Record
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.Models.ReqLLM, as: Adapter
  alias ExAgent.Test.MCPHTTPServer

  @model "openai:gpt-6-luna"
  @comment "I will check. "
  @answer "Here is the answer."
  @schema %{
    "type" => "object",
    "properties" => %{"count" => %{"type" => "integer"}},
    "required" => ["count"],
    "additionalProperties" => false
  }

  for mode <- [:buffered, :stream] do
    @mode mode

    test "Responses #{mode} keeps both phases in history and publishes only the answer" do
      first = item(0, "commentary", @comment, "https://example.test/comment")
      last = item(1, "final_answer", @answer, "https://example.test/answer")
      {agent, peer} = serve(@mode, [[first, last], [last]])

      assert {:ok, %Result{output: @answer} = result} = run(agent, @mode)

      assert [
               _,
               %Response{
                 parts: [
                   %{__struct__: Part.Text, phase: :commentary, content: @comment},
                   %{__struct__: Part.Text, phase: :final_answer, content: @answer}
                 ]
               } = response
             ] = result.messages

      assert Response.text(response) == @answer

      assert {:ok, [^response]} =
               response |> List.wrap() |> Message.to_json() |> Message.from_json()

      # Stock's annotations have no phase or item association.
      assert Result.citations(result) == []

      assert {:ok, history} = result.messages |> Message.to_json() |> Message.from_json()

      assert {:ok, next} =
               ExAgent.run(agent, "Continue",
                 message_history: history,
                 stream_text: @mode == :stream
               )

      assert [%{source: "https://example.test/answer"}] = Result.citations(next)

      assert [_, %{json: %{"input" => input}}] = MCPHTTPServer.journal(peer)

      assert assistant_items(input) == [
               assistant_item("commentary", @comment),
               assistant_item("final_answer", @answer)
             ]
    end

    test "Responses #{mode} continues on narration and sends the native phases back" do
      {agent, peer} =
        serve(
          @mode,
          [[item(0, "commentary", @comment)], [item(0, "final_answer", @answer)]],
          output_retries: 0,
          max_steps: 2
        )

      assert {:ok, %Result{output: @answer, request_count: 2} = result} = run(agent, @mode)

      assert [
               _,
               %Response{parts: [%{phase: :commentary, content: @comment}]},
               %Response{parts: [%{phase: :final_answer, content: @answer}]}
             ] = result.messages

      assert [_, %{path: "/v1/responses", json: %{"input" => input}}] =
               MCPHTTPServer.journal(peer)

      assert assistant_items(input) == [assistant_item("commentary", @comment)]
    end

    test "Responses #{mode} stops repeated narration at max_steps, even with a final step" do
      {agent, peer} =
        serve(
          @mode,
          List.duplicate([item(0, "commentary", @comment)], 2),
          output_retries: 0,
          max_steps: 2,
          on_max_steps: :final
        )

      assert {:error, %ExAgent.RunError{reason: {:max_steps_exceeded, 2}, partial: partial}} =
               run(agent, @mode)

      assert partial.request_count == 2
      assert length(MCPHTTPServer.journal(peer)) == 2
    end

    test "Responses #{@mode} cannot advance a narration without a completed envelope" do
      incomplete = body([item(0, "commentary", @comment)]) |> Map.delete("status")
      {agent, peer} = serve(@mode, [incomplete])

      assert {:error, %ExAgent.RunError{reason: {:incomplete_response, :incomplete}} = error} =
               run(agent, @mode)

      assert %Response{} = error.partial.pending_response
      assert [_] = MCPHTTPServer.journal(peer)
    end

    test "Responses #{@mode} checks the arguments envelope beside commentary" do
      owner = self()

      effect =
        Tool.new(
          name: "effect",
          max_retries: 0,
          parameters_json_schema: %{"type" => "object"},
          call: fn _, _ -> send(owner, :effect) end
        )

      call = %{
        "type" => "function_call",
        "id" => "fc_effect",
        "call_id" => "call_effect",
        "name" => "effect",
        "arguments" => "{}",
        "status" => "completed"
      }

      {agent, peer} = serve(@mode, [[item(0, "commentary", @comment), call]], tools: [effect])

      assert {:error, %ExAgent.RunError{reason: {:model_request_failed, reason}}} =
               run(agent, @mode)

      assert reason.reason == :invalid_tool_arguments
      assert [_] = MCPHTTPServer.journal(peer)
      refute_received :effect
    end
  end

  test "Responses SSE streams narration independently of native output and its preview" do
    {agent, _} =
      serve(
        :stream,
        [
          [item(0, "commentary", ~s({"count":999}))],
          [item(0, "commentary", ~s({"count":888})), item(1, "final_answer", ~s({"count":7}))]
        ],
        output: @schema,
        output_mode: :native,
        output_retries: 0
      )

    events = agent |> ExAgent.run_stream("Count") |> Enum.to_list()

    assert {:commentary_delta, %{step: 1, text: ~s({"count":999})}} in events
    assert {:commentary_delta, %{step: 2, text: ~s({"count":888})}} in events
    assert {:run_step_finished, %{step: 1, outcome: :continued}} in events
    assert for({:text_delta, %{text: text}} <- events, do: text) == [~s({"count":7})]

    assert for({:output_partial, %{output: value}} <- events, do: value) == [%{"count" => 7}]
    assert {:result, %Result{output: %{"count" => 7}, request_count: 2}} = List.last(events)
  end

  test "the terminal uses stock message phases first exposed at SSE completion" do
    {agent, _} =
      serve(:late_stream, [[item(0, "commentary", @comment), item(1, "final_answer", @answer)]])

    events = agent |> ExAgent.run_stream("Check") |> Enum.to_list()

    assert deltas(events) == [text_delta: @comment, text_delta: @answer]
    assert {:result, %Result{output: @answer, messages: [_, response]}} = List.last(events)
    assert [%Part.Text{phase: :commentary}, %Part.Text{phase: :final_answer}] = response.parts
  end

  test "buffered stock collapses identical adjacent narration and answer items" do
    {agent, _} =
      serve(:buffered, [[item(0, "commentary", @answer), item(1, "final_answer", @answer)]])

    assert {:ok, %Result{output: @answer, messages: [_, response]}} = run(agent, :buffered)
    assert [%Part.Text{phase: :final_answer, content: @answer}] = response.parts
  end

  @tag :tmp_dir
  test "the cassette keeps exact commentary chunks and the phased terminal", %{tmp_dir: dir} do
    {agent, peer} =
      serve(:stream, [[item(0, "commentary", @comment), item(1, "final_answer", @answer)]])

    path = Path.join(dir, "phases.json")
    {:ok, fixture} = Fixture.open(path, mode: :record, stream_events: :verbatim)
    recorded = agent |> ExAgent.run_stream("Check", fixture: fixture) |> Enum.to_list()
    assert {:ok, %{recorded: 1}} = Fixture.close(fixture)
    assert deltas(recorded) == [commentary_delta: @comment, text_delta: @answer]
    assert {:result, %Result{output: @answer, messages: [_, response]}} = List.last(recorded)

    assert %{
             "version" => 1,
             "attempts" => [
               %{
                 "interactions" => [
                   %{"events" => [["commentary_delta", @comment], ["text_delta", @answer]]}
                 ]
               }
             ]
           } = path |> File.read!() |> Jason.decode!()

    {:ok, fixture} = Fixture.open(path)
    replayed = agent |> ExAgent.run_stream("Check", fixture: fixture) |> Enum.to_list()
    assert deltas(replayed) == deltas(recorded)
    assert {:result, %Result{output: @answer, messages: [_, ^response]}} = List.last(replayed)
    assert {:ok, %{hits: 1}} = Fixture.close(fixture)
    assert [_] = MCPHTTPServer.journal(peer)
  end

  test "narration event export removes its content" do
    event =
      %{step: 2, text: @comment}
      |> then(&Event.payload(:commentary_delta, &1))
      |> then(&Event.new(type: :commentary_delta, seq: 1, emitter_id: "phase-test", payload: &1))

    assert event.payload == %{step: 2, text: @comment}
    assert Event.strip_content(event).payload == %{step: 2, text: nil}
  end

  test "a failed stream keeps delivered narration as diagnostic content" do
    alias ExAgent.Models.Test

    scripted = Test.stream([commentary_delta: @comment], {:error, RequestError.wrap(:timeout)})
    agent = ExAgent.new(model: %Test{script: [scripted]})
    events = agent |> ExAgent.run_stream("Check") |> Enum.to_list()

    assert {:error, %ExAgent.RunError{partial: %{pending_response: response}}} = List.last(events)
    assert %Response{parts: [%Part.Text{phase: :commentary, content: @comment}]} = response
    assert Response.text(response) == ""
  end

  test "historical phase metadata alone leaves the old answer projection intact" do
    part = %Part.Text{content: @comment, metadata: %{"phase" => "commentary"}}
    response = Message.new_response([part], finish_reason: :stop)
    json = Message.to_json([response])

    assert [%{"parts" => [%{"metadata" => %{"phase" => "commentary"}} = encoded]}] =
             Jason.decode!(json)

    refute Map.has_key?(encoded, "phase")
    assert {:ok, [^response]} = Message.from_json(json)
    assert Response.text(response) == @comment
  end

  for backend <- [:ets, :inline, :segmented] do
    @backend backend
    if backend != :ets, do: @tag(:postgres)

    test "#{backend} C7 resumes the confirmed narration response without replaying its request" do
      {agent, peer} =
        serve(:buffered, [[item(0, "commentary", @comment)], [item(1, "final_answer", @answer)]])

      owner = self()
      continuation = durable_config(store(@backend), "agent")

      on_event = fn
        %{type: :commentary_delta, data: %{text: text}} ->
          send(owner, {:buffered_commentary, text})

        %{type: :model_response, data: %{response: response}} ->
          send(owner, {:confirmed, response})
          receive do: (:finish -> :ok)

        _ ->
          :ok
      end

      {runner, monitor} =
        spawn_monitor(fn ->
          ExAgent.run_internal(agent, "Check", continuation: continuation, on_event: on_event)
        end)

      assert_receive {:confirmed, %Response{parts: [%Part.Text{phase: :commentary}]}}, 3_000
      assert_received {:buffered_commentary, @comment}
      Process.exit(runner, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^runner, :killed}

      {:ok, %{record: record}} =
        Continuation.get(continuation.store, continuation.id, diagnostics: true)

      assert get_in(record, ~w(execution progress runtime cursor)) == "response"
      assert [%{"state" => "confirmed"}] = Map.values(record["execution"]["effects"])
      assert [_] = MCPHTTPServer.journal(peer)
      assert {:ok, %{status: :ready, continuation: ref}} = recover(continuation, record)

      assert {:ok, %Result{output: @answer, request_count: 2}} =
               ExAgent.resume(agent, ref, continuation: continuation)

      assert [_, %{json: %{"input" => input}}] = MCPHTTPServer.journal(peer)
      assert assistant_items(input) == [assistant_item("commentary", @comment)]
    end

    if backend != :ets, do: @tag(:postgres)

    test "#{backend} structural C7 advances from narration with a certified history" do
      store = store(@backend)

      for {module, kind} <- [{Composition, :sequence}, {Flow, :parallel}] do
        {agent, peer} =
          serve(
            :buffered,
            [
              [item(0, "commentary", @comment)],
              [item(0, "commentary", @comment), item(1, "final_answer", @answer)]
            ],
            output_retries: 0,
            max_steps: 2
          )

        id = Atom.to_string(kind)
        continuation = workflow_config(store, id)
        workflow = workflow(module, kind, agent)

        assert {:ok, %{status: :succeeded, request_count: 2, continuation: ref}} =
                 module.run(workflow, "Check", continuation: continuation)

        assert {:ok, %{status: :succeeded}} =
                 module.resume(workflow, ref, continuation: continuation)

        {:ok, record} = Store.load_record(store, :agent, id)
        assert :ok = Record.validate(record, {store.namespace, :agent, id})
        assert [child] = Map.values(get_in(record, ~w(execution progress runtime children)))
        assert child["result"] == @answer

        assert {:ok, [_, %Response{}, %Response{}]} =
                 Message.from_json(child["snapshot"]["message_history"])

        assert [_, _] = MCPHTTPServer.journal(peer)
      end
    end
  end

  test "structural C7 ends at max_steps if the last model response is narration" do
    {agent, peer} = serve(:buffered, [[item(0, "commentary", @comment)]], max_steps: 1)
    continuation = workflow_config(store(:ets), "bounded")
    workflow = workflow(Composition, :sequence, agent)

    assert {:error, %ExAgent.RunError{reason: {:max_steps_exceeded, 1}}} =
             Composition.run(workflow, "Check", continuation: continuation)

    assert {:ok, %{status: :failed}} = Continuation.get(continuation.store, continuation.id)
    assert [_] = MCPHTTPServer.journal(peer)
  end

  defp store(:ets) do
    start_supervised!({Store.ETS, name: __MODULE__})
    Store.scoped({Store.ETS, __MODULE__}, "phases")
  end

  defp store(backend) do
    table = "responses_phase_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    :ok = Store.Postgres.migrate(TestRepo, table)
    segments? = backend == :segmented

    if segments? do
      for sql <- Store.Postgres.migration_sql(:up, version: 3, table: table),
          do: TestRepo.query!(sql)
    end

    on_exit(fn ->
      # This table is created per test. The down migration checks that it
      # holds no segmented snapshots.
      if segments?, do: TestRepo.query!(~s(TRUNCATE TABLE "#{table}"))

      for version <- if(segments?, do: [3, 2, 1], else: [2, 1]),
          sql <- Store.Postgres.migration_sql(:down, version: version, table: table),
          do: TestRepo.query!(sql)
    end)

    Store.scoped({Store.Postgres, {TestRepo, table: table, segments: segments?}}, "phases")
  end

  defp durable_config(store, id) do
    %{
      store: store,
      id: id,
      durability: Store.capabilities(store).durability,
      policy: ref("phase-policy"),
      definition: ref("phase-agent"),
      model_ref: ref("phase-provider"),
      model_codec: model_codec(),
      lease_ms: 1_500,
      expires_at: nil
    }
  end

  defp workflow_config(store, id),
    do:
      Map.take(durable_config(store, id), [
        :id,
        :store,
        :durability,
        :policy,
        :lease_ms,
        :expires_at
      ])

  defp workflow(module, kind, agent) do
    module.new(
      kind: kind,
      id: "phases",
      version: "1",
      steps: [
        %{
          id: "leaf",
          agent: agent,
          definition: ref("phase-agent"),
          policy: ref("phase-policy"),
          model_ref: ref("phase-provider"),
          output_ref: ref("phase-answer"),
          model_codec: model_codec()
        }
      ]
    )
  end

  defp ref(id), do: %{"id" => id, "version" => "1"}

  defp model_codec,
    do: %{
      dump: fn %Adapter{} -> {:ok, %{}} end,
      load: fn %Adapter{} = model, %{} -> {:ok, model} end
    }

  defp recover(config, record) do
    Process.sleep(
      max(record["execution"]["lease_until"] - System.system_time(:millisecond) + 15, 0)
    )

    Continuation.recover(config.store, config.id,
      record_id: record["record_id"],
      revision: record["revision"],
      operation_id: "recover-narration",
      actor: "operator",
      authorize: fn actor, :recover, _ -> {:ok, actor} end
    )
  end

  defp deltas(events) do
    for {kind, %{text: text}} <- events,
        kind in [:commentary_delta, :text_delta],
        do: {kind, text}
  end

  defp assistant_items(input), do: Enum.filter(input, &(&1["role"] == "assistant"))

  defp assistant_item(phase, text),
    do: %{
      "role" => "assistant",
      "phase" => phase,
      "content" => [%{"type" => "output_text", "text" => text}]
    }

  defp serve(mode, outputs, opts \\ []) do
    counter = :atomics.new(1, [])

    handler = fn request ->
      if request.path == "/v1/responses" do
        case Enum.at(outputs, :atomics.add_get(counter, 1, 1) - 1) do
          nil -> {400, [], ""}
          output when is_list(output) -> payload(mode, body(output))
          %{} = response -> payload(mode, response)
        end
      else
        {404, [], ""}
      end
    end

    peer =
      start_supervised!(
        Supervisor.child_spec({MCPHTTPServer, owner: self(), handler: handler}, id: make_ref())
      )

    base_url = peer |> MCPHTTPServer.url() |> String.replace_suffix("/mcp", "/v1")
    adapter = Adapter.new(model: @model, base_url: base_url, api_key: "fixture")
    {ExAgent.new([model: adapter] ++ opts), peer}
  end

  defp run(agent, mode), do: ExAgent.run(agent, "Check", stream_text: mode == :stream)

  defp item(index, phase, text, url \\ nil) do
    annotations =
      if url,
        do: [%{"type" => "url_citation", "url" => url, "start_index" => 0, "end_index" => 1}],
        else: []

    %{
      "id" => "msg_#{index}",
      "type" => "message",
      "role" => "assistant",
      "phase" => phase,
      "status" => "completed",
      "content" => [%{"type" => "output_text", "text" => text, "annotations" => annotations}]
    }
  end

  defp body(output) do
    %{
      "id" => "resp_fixture",
      "object" => "response",
      "status" => "completed",
      "model" => "gpt-6-luna",
      "output" => output,
      "usage" => %{"input_tokens" => 11, "output_tokens" => 7, "total_tokens" => 18}
    }
  end

  defp payload(:buffered, body),
    do: {200, [{"content-type", "application/json"}], Jason.encode!(body)}

  defp payload(mode, body) when mode in [:stream, :late_stream] do
    chunks =
      body["output"]
      |> Enum.with_index()
      |> Enum.map(fn {item, index} -> stream_item(item, index, mode) end)

    bytes =
      IO.iodata_to_binary([
        event("response.created", %{"response" => %{body | "output" => []}}),
        chunks,
        event("response.completed", %{"response" => body})
      ])

    {200, [{"content-type", "text/event-stream"}], bytes}
  end

  defp stream_item(%{"type" => "function_call"} = item, index, _mode) do
    event("response.output_item.done", %{"output_index" => index, "item" => item})
  end

  defp stream_item(%{"content" => [%{"text" => text}]} = item, index, mode) do
    added =
      if mode == :stream do
        event("response.output_item.added", %{
          "output_index" => index,
          "item" => %{item | "content" => [], "status" => "in_progress"}
        })
      else
        []
      end

    [
      added,
      event("response.output_text.delta", %{
        "output_index" => index,
        "content_index" => 0,
        "item_id" => item["id"],
        "delta" => text
      }),
      event("response.output_item.done", %{"output_index" => index, "item" => item})
    ]
  end

  defp event(type, data),
    do: "event: #{type}\ndata: #{Jason.encode!(Map.put(data, "type", type))}\n\n"
end
