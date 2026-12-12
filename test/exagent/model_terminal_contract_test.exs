defmodule ExAgent.ModelTerminalContractTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Continuation, Coordination, Fixture, Message, RequestError, RunError}
  alias ExAgent.{Permissions, Server, Session, Store, Tool}
  alias ExAgent.Message.{Part, Request, Response, Usage}
  alias ExAgent.Models.{Fallback, Test}
  alias ExAgent.Session.Participant

  @incomplete [:length, :content_filter, :cancelled, :error, :incomplete, :unknown, nil]
  @sparse %Usage{input_tokens: 7, output_tokens: nil}

  defmodule Observe do
    use ExAgent.Capability
    defstruct [:owner]

    def after_model_request(cap, response, _, _) do
      send(cap.owner, {:hook, :after_model})
      {:ok, response}
    end

    def on_model_request_error(cap, _, _, _) do
      send(cap.owner, {:hook, :on_error})
      {:recover, Message.new_response([%Part.Text{content: "recovered"}], finish_reason: :stop)}
    end

    def before_tool_call(cap, call, _) do
      send(cap.owner, {:hook, :before_tool})
      {:ok, call}
    end

    def after_run(cap, %RunError{} = error), do: send(cap.owner, {:failed_run, error})
    def after_run(_, _), do: :ok
  end

  defmodule StreamModel do
    @behaviour ExAgent.Model
    defstruct [:response, :usage]
    def model_name(_), do: "usage-before-finish"
    def system(_), do: "synthetic"
    def request(_, _, _, _), do: {:error, :stream_only}

    def request_stream(model, _, _, _),
      do: [{:usage, model.usage}, {:response, model.response, model}]
  end

  defmodule RawTerminal do
    @behaviour ExAgent.Model
    defstruct [:response]
    def model_name(_), do: "raw-terminal"
    def system(_), do: "synthetic"
    def profile(_), do: %ExAgent.ModelProfile{supports_tools: true}

    def request(%{response: nil} = model, _, _, _),
      do: {:ok, Message.new_response([%Part.Text{content: "done"}], finish_reason: :stop), model}

    def request(model, _, _, _), do: {:ok, model.response, %{model | response: nil}}

    def request_stream(model, messages, settings, params) do
      {:ok, response, next} = request(model, messages, settings, params)
      [{:response, response, next}]
    end
  end

  test "a malformed terminal cannot authorize its other parts or enter history" do
    original = response(:tool_calls)
    [text, effect] = original.parts

    for terminal <- [
          %{original | parts: [:foreign, effect]},
          %{original | parts: [%{text | content: <<255>>}, effect]},
          %{original | parts: [%{text | phase: :unknown}, effect]},
          %{original | parts: [%Part.Thinking{content: 1}, effect]},
          %{original | parts: [%{effect | kind: :unknown}]},
          %{original | parts: [%{effect | metadata: nil}]},
          %{original | parts: [Map.delete(effect, :args)]},
          %{original | parts: [Map.put(effect, :undocumented, "private")]},
          %{original | parts: [effect | :improper]},
          %{original | parts: :invalid},
          %{original | payload_omitted: ExAgent.Retention.marker(:response, 5000, 1000)},
          %{original | payload_omitted: false},
          %{original | payload_omitted: %{"unknown" => true}},
          %{original | model_name: 100},
          %{original | timestamp: :yesterday},
          %{original | timestamp: Map.delete(DateTime.utc_now(), :hour)},
          %{original | timestamp: %{DateTime.utc_now() | day: 32}},
          %{original | timestamp: %{DateTime.utc_now() | microsecond: {1, 7}}},
          %{original | timestamp: %{DateTime.utc_now() | time_zone: "Local", utc_offset: 86_400}},
          Map.delete(original, :citations),
          Map.put(original, :undocumented, "private")
        ],
        mode <- [:run, :stream] do
      agent =
        ExAgent.new(model: %RawTerminal{response: terminal}, tools: [tool("effect", self())])

      assert {:error,
              %RunError{
                reason:
                  {:model_request_failed,
                   %RequestError{provider: nil, reason: :invalid_model_result}},
                partial: partial
              }} = run(mode, agent)

      assert partial.request_count == 1
      assert partial.tool_calls == 0
      assert partial.usage.input_tokens == 7
      assert partial.model.response == nil
      assert is_nil(partial.output)
      assert Enum.all?(partial.messages, &is_struct(&1, Request))
      assert partial.pending_response.parts == []
      refute_received {:effect, _}
    end
  end

  test "malformed answer text is not coerced or handed to Server and Session" do
    for content <- [42, <<255>>], mode <- [:run, :stream, :server, :session] do
      terminal = %Response{parts: [%Part.Text{content: content}], finish_reason: :stop}
      agent = ExAgent.new(model: %RawTerminal{response: terminal})

      assert {:error,
              %RunError{
                reason: {:model_request_failed, %RequestError{reason: :invalid_model_result}}
              }} = run(mode, agent)
    end
  end

  test "an incomplete finish survives even when the remaining parts cannot be retained" do
    for mode <- [:run, :stream] do
      terminal = %{response(:length) | parts: [:unknown, call("effect")]}

      agent =
        ExAgent.new(model: %RawTerminal{response: terminal}, tools: [tool("effect", self())])

      assert {:error, %RunError{reason: {:incomplete_response, :length}, partial: partial}} =
               run(mode, agent)

      assert partial.usage.input_tokens == 7
      assert partial.pending_response.parts == []
      refute_received {:effect, _}
    end
  end

  for surface <- [:run, :stream, :server, :session, :delegation] do
    test "#{surface} rejects every incomplete terminal before hooks and effects" do
      for finish <- @incomplete do
        agent = agent(response(finish))
        outcome = run(unquote(surface), agent)

        if unquote(surface) == :delegation do
          reason = {:incomplete_response, finish}

          assert {:error,
                  %RunError{
                    reason: {:tool_execution_failed, "delegate", ^reason},
                    partial: %{usage: usage, request_count: 2, tool_calls: 1}
                  }} = outcome

          assert usage.input_tokens == 8
          assert usage.output_tokens == 1
          assert usage.accounting["availability"]["output"] == "partial"
          assert_received {:failed_run, error}
          assert_rejected({:error, error}, finish)
        else
          assert_rejected(outcome, finish)
          assert_received {:failed_run, %RunError{reason: {:incomplete_response, ^finish}}}
        end

        refute_received {:hook, _}
        refute_received {:effect, _}
      end
    end
  end

  test "explicitly finished Test text and tool batches continue through hooks and history" do
    owner = self()
    model = %Test{script: [{:tool_calls, [call("effect")]}, "done"]}
    agent = ExAgent.new(model: model, tools: [tool("effect", owner)], capabilities: [observe()])
    assert {:ok, result} = ExAgent.run(agent, "go")
    assert %{output: "done", status: :succeeded, tool_calls: 1, request_count: 2} = result

    assert for(%Response{finish_reason: finish} <- result.messages, do: finish) ==
             [:tool_calls, :stop]

    assert_received {:hook, :after_model}
    assert_received {:hook, :before_tool}
    assert_received {:effect, "effect"}
  end

  test "unrecognized live values stay incomplete even when they spell a success atom" do
    for finish <- ["stop", :arbitrary_provider_stop, %{"reason" => "tool_calls"}] do
      assert_rejected(run(:run, agent(response(finish))), :unknown)
      refute_received {:hook, _}
      refute_received {:effect, _}
    end
  end

  test "the history reader distinguishes legacy nil from an unrecognized finish" do
    [stored] = Jason.decode!(Message.to_json([response(:stop)]))

    for {encoded, finish} <- [
          {"nil", nil},
          {nil, nil},
          {"unknown-finish-that-was-never-an-atom", :unknown}
        ] do
      history = Jason.encode!([%{stored | "finish_reason" => encoded}])
      assert {:ok, [%Response{finish_reason: ^finish}]} = Message.from_json(history)
    end

    history = Jason.encode!([Map.delete(stored, "finish_reason")])
    assert {:ok, [%Response{finish_reason: nil}]} = Message.from_json(history)
  end

  test "rejected oversized responses keep their finish and qualified usage in both modes" do
    for surface <- [:run, :stream], finish <- [:cancelled, nil] do
      text = %Part.Text{content: String.duplicate("oversized", 4096)}
      response = %{response(finish) | parts: [text, call("effect")]}
      agent = %{agent(response) | max_payload_bytes: 8192}
      partial = assert_rejected(run(surface, agent), finish)

      assert %Response{parts: [], payload_omitted: %{"boundary" => "response"}} =
               partial.pending_response

      refute_received {:hook, _}
      refute_received {:effect, _}
    end
  end

  test "an incomplete terminal without a final usage report keeps the earlier subtotal" do
    model = %StreamModel{response: %{response(:cancelled) | usage: nil}, usage: @sparse}
    stream = ExAgent.run_stream(ExAgent.new(model: model), "go")

    assert {:error, %RunError{reason: {:incomplete_response, :cancelled}, partial: partial}} =
             Enum.at(stream, -1)

    for usage <- [partial.usage, partial.pending_response.usage] do
      assert %Usage{input_tokens: 7, output_tokens: nil} = usage
      assert usage.accounting["availability"]["input"] == "partial"
      assert usage.accounting["availability"]["output"] == "unavailable"
    end

    absent = %{model | usage: %Usage{input_tokens: nil, output_tokens: nil}}

    assert {:error, %RunError{partial: %{usage: usage, usage_status: :unknown}}} =
             ExAgent.run(ExAgent.new(model: absent), "go", stream_text: true)

    assert %Usage{input_tokens: nil, output_tokens: nil} = usage
  end

  test "invalid terminal usage is unavailable and preserves the rejection reason" do
    response = %{response(:cancelled) | usage: %Usage{input_tokens: -1, output_tokens: nil}}
    agent = agent(response)

    for surface <- [:run, :stream] do
      assert {:error, %RunError{reason: {:incomplete_response, :cancelled}, partial: partial}} =
               run(surface, agent)

      assert %Usage{input_tokens: nil, output_tokens: nil} = partial.usage
      assert partial.usage_status == :unknown
      refute_received {:hook, _}
      refute_received {:effect, _}
    end
  end

  test "Frame 3 cannot record or dispatch a malformed tool batch as a successful response" do
    store = open_store()
    terminal = %{response(:tool_calls) | parts: [%Part.Text{content: <<255>>}, call("effect")]}
    events = [{:usage, %Usage{input_tokens: 3, output_tokens: nil}}]
    model = %Test{script: [Test.stream(events, {:finish, terminal}), "done"]}
    agent = ExAgent.new(model: model, tools: [tool("effect", self())])

    for mode <- [:run, :stream] do
      config = config(store, "malformed-#{mode}")

      assert {:error, %RunError{reason: :invalid_checkpoint_response, partial: partial}} =
               run(mode, agent, continuation: config)

      assert partial.usage.input_tokens == 7

      assert %Response{parts: [], payload_omitted: %{"boundary" => "checkpoint"}} =
               partial.pending_response

      assert {:ok, record} = Store.load_record(store, :agent, config.id)

      assert [%{"state" => "running", "intent" => %{"kind" => "model"}}] =
               Map.values(record["execution"]["effects"])

      assert {:ok, [%Request{}]} = Message.from_json(record["snapshot"]["message_history"])
      assert {:ok, []} = Continuation.pending(store, config.id)
      refute_received {:effect, _}
    end
  end

  test "Frame 3 rejects each new incomplete response without writing a model outcome" do
    store = open_store()

    for finish <- @incomplete do
      config = config(store, "terminal-#{finish || "nil"}")
      outcome = ExAgent.run(agent(response(finish)), "go", continuation: config)
      assert_rejected(outcome, finish)

      assert {:ok, record} = Store.load_record(store, :agent, config.id)
      assert record["execution"]["progress"]["runtime"]["frame_version"] == 3

      assert [%{"state" => "running", "intent" => %{"kind" => "model"}}] =
               Map.values(record["execution"]["effects"])

      assert {:ok, [%Request{}]} = Message.from_json(record["snapshot"]["message_history"])
      refute_received {:hook, _}
      refute_received {:effect, _}
    end
  end

  test "Frame 3 resume keeps the approved effect and rejects a new cancelled tool batch" do
    store = open_store()
    config = config(store, "after-approval")
    owner = self()

    model = %Test{
      usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
      script: [{:tool_calls, [call("approved")]}, response(:cancelled), "done"]
    }

    agent = ExAgent.new(model: model, tools: [tool("approved", owner), tool("effect", owner)])
    permissions = Permissions.new!(rules: [{"approved", :ask}])
    opts = [continuation: config, permissions: permissions]

    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "go", opts)
    assert {:ok, [request]} = Continuation.pending(store, config.id)

    assert {:ok, %{continuation: reference}} =
             Continuation.decide(store, request, :approve,
               actor: :test,
               authorize: fn :test, :approve, _ -> {:ok, "tester"} end
             )

    assert {:error, %RunError{reason: {:incomplete_response, :cancelled}, partial: partial}} =
             ExAgent.resume(agent, reference, opts)

    assert partial.status == :failed
    assert {partial.request_count, partial.tool_calls} == {2, 1}
    assert {partial.usage.input_tokens, partial.usage.output_tokens} == {8, 1}
    assert partial.usage.accounting["availability"]["output"] == "partial"
    assert for(%Response{finish_reason: finish} <- partial.messages, do: finish) == [:tool_calls]
    assert_received {:effect, "approved"}
    refute_received {:effect, _}

    assert {:ok, record} = Store.load_record(store, :agent, config.id)

    assert Enum.count(record["execution"]["effects"], fn {_, effect} ->
             effect["intent"]["kind"] == "tool"
           end) == 1
  end

  test "a typed incomplete terminal commits the fallback attempt even with a retryable status" do
    owner = self()

    for stream? <- [false, true], finish <- [:content_filter, :cancelled, nil] do
      error = %RequestError{
        provider: :test,
        reason: {:incomplete_response, finish},
        status: 503,
        partial_response: %Response{parts: [], usage: @sparse}
      }

      first = %Test{script: [Test.stream([], {:error, error})]}

      backup = %Test{
        script: [
          fn ->
            send(owner, :retried)
            "backup"
          end
        ]
      }

      model = Fallback.new(models: [first, backup], max_retries: 0)
      agent = ExAgent.new(model: model, capabilities: [observe()])

      assert_rejected(ExAgent.run(agent, "go", stream_text: stream?), finish)
      refute_received :retried
      refute_received {:hook, _}
    end
  end

  test "a typed cancellation settles a complete report, including a reported zero" do
    error = %RequestError{
      provider: :test,
      reason: {:incomplete_response, :cancelled},
      partial_response: %Response{
        parts: [],
        finish_reason: :cancelled,
        usage: %Usage{input_tokens: 7, output_tokens: 0}
      }
    }

    script = [Test.stream([], {:error, error})]
    agent = ExAgent.new(model: %Test{script: script})

    for stream? <- [false, true] do
      assert {:error, %RunError{reason: {:incomplete_response, :cancelled}, partial: partial}} =
               ExAgent.run(agent, "go", stream_text: stream?)

      assert %{usage_status: :complete, usage: %Usage{input_tokens: 7, output_tokens: 0}} =
               partial
    end
  end

  @tag :tmp_dir
  test "recording cannot promote an incomplete reply through the cassette redactor", %{
    tmp_dir: dir
  } do
    owner = self()

    for surface <- [:run, :stream], finish <- [:cancelled, nil] do
      path = Path.join(dir, "recording.json")

      redact = fn response ->
        send(owner, :redacted)
        %{response | finish_reason: :tool_calls}
      end

      {:ok, fixture} = Fixture.open(path, mode: :record, redact_response: redact)
      assert_rejected(run(surface, agent(response(finish)), fixture: fixture), finish)
      assert {:error, :not_written} = Fixture.close(fixture)
      refute File.exists?(path)
      refute_received :redacted
      refute_received {:hook, _}
      refute_received {:effect, _}
    end
  end

  @tag :tmp_dir
  test "a cassette entry is a new reply even when its finish is historical", %{tmp_dir: dir} do
    path = Path.join(dir, "replay.json")
    agent = agent(response(:tool_calls))

    {:ok, fixture} =
      Fixture.open(path, mode: :record, redact_response: &%{&1 | finish_reason: nil})

    assert {:ok, %{output: "done"}} = ExAgent.run(agent, "go", fixture: fixture)
    assert {:ok, %{recorded: 2}} = Fixture.close(fixture)
    assert_received {:effect, "effect"}
    assert_received {:hook, :after_model}
    assert_received {:hook, :after_model}
    assert_received {:hook, :before_tool}

    doc = Jason.decode!(File.read!(path))
    [attempt] = doc["attempts"]
    [first, second] = attempt["interactions"]
    assert first["response"]["finish_reason"] == "tool_calls"
    assert second["response"]["finish_reason"] == "stop"

    for surface <- [:run, :stream],
        {stored, finish} <- [
          {"nil", nil},
          {nil, nil},
          {"cancelled", :cancelled},
          {"true", :unknown}
        ] do
      altered = put_in(first["response"]["finish_reason"], stored)

      File.write!(
        path,
        Jason.encode!(%{doc | "attempts" => [%{attempt | "interactions" => [altered, second]}]})
      )

      {:ok, fixture} = Fixture.open(path)
      assert_rejected(run(surface, agent, fixture: fixture), finish)
      assert {:ok, %{hits: 1}} = Fixture.close(fixture)
      refute_received {:hook, _}
      refute_received {:effect, _}
    end
  end

  defp assert_rejected(outcome, finish) do
    assert {:error, %RunError{reason: {:incomplete_response, ^finish}, partial: partial}} =
             outcome

    assert partial.status == :failed
    assert partial.request_count == 1
    assert partial.tool_calls == 0

    assert %Response{finish_reason: ^finish, usage: %Usage{input_tokens: 7}} =
             partial.pending_response

    assert {partial.usage.input_tokens, partial.usage.output_tokens} == {7, nil}
    assert partial.usage_status == :partial

    assert %{"input" => "available", "output" => "unavailable"} =
             partial.usage.accounting["availability"]

    assert Enum.all?(partial.messages, &is_struct(&1, Request))
    partial
  end

  defp run(surface, agent, opts \\ [])
  defp run(:run, agent, opts), do: ExAgent.run(agent, "go", opts)

  defp run(:stream, agent, opts) do
    events = Enum.to_list(ExAgent.run_stream(agent, "go", opts))
    refute Enum.any?(events, fn {type, _} -> type in [:model_response, :tool_call_started] end)

    assert [{:error, _} = terminal] =
             Enum.filter(events, fn {type, _} -> type in [:error, :result] end)

    terminal
  end

  defp run(:server, agent, []) do
    server = start_supervised!({Server, agent: agent}, id: make_ref())
    outcome = Server.chat(server, "go", stream_text: true)
    assert {:ok, history} = Server.history(server)
    assert Enum.all?(history, &is_struct(&1, Request))
    assert {:ok, %{items: events}} = Server.events_since(server, nil)
    assert Enum.any?(events, &(&1.type == :run_failed))
    refute Enum.any?(events, &(&1.type in [:model_response, :tool_call_started, :run_finished]))
    outcome
  end

  defp run(:session, agent, []) do
    server = start_supervised!({Server, agent: agent}, id: make_ref())
    participant = Participant.new(id: "assistant", kind: :agent, ref: server)
    next = Participant.new(id: "human")
    session = start_supervised!({Session, participants: [participant, next]}, id: make_ref())
    assert {:ok, "assistant"} = Session.start(session)
    assert {:ok, before} = Session.read_state(session)

    outcome =
      Session.take_turn(session, "assistant", fn _ ->
        with {:ok, result} <- Server.chat(server, "go"),
             do: {:ok, result.output}
      end)

    assert {:ok, ^before} = Session.read_state(session)
    assert {:ok, "assistant"} = Session.current(session)
    assert {:ok, history} = Server.history(server)
    assert Enum.all?(history, &is_struct(&1, Request))
    outcome
  end

  defp run(:delegation, child, []) do
    delegation = Coordination.delegation_tool(child, name: "delegate")
    call = %{call("delegate") | args: %{"prompt" => "child"}}

    model = %Test{
      usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
      script: [{:tool_calls, [call]}, "parent done"]
    }

    ExAgent.run(ExAgent.new(model: model, tools: [delegation]), "go")
  end

  defp agent(response) do
    script = [Test.stream([], {:finish, response}), "done"]

    ExAgent.new(
      model: %Test{script: script},
      tools: [tool("effect", self())],
      capabilities: [observe()]
    )
  end

  defp response(finish),
    do: %Response{
      parts: [%Part.Text{content: "draft"}, call("effect")],
      finish_reason: finish,
      usage: @sparse
    }

  defp call(name), do: %Part.ToolCall{tool_name: name, tool_call_id: name, args: %{}}
  defp observe, do: %Observe{owner: self()}

  defp tool(name, owner) do
    Tool.new(
      name: name,
      call: fn _, _ ->
        send(owner, {:effect, name})
        "receipt"
      end
    )
  end

  defp open_store do
    start_supervised!({Store.ETS, name: __MODULE__})
    Store.scoped({Store.ETS, __MODULE__}, "model-terminals")
  end

  defp config(store, id) do
    ref = %{"id" => "model-terminal-contract", "version" => "1"}

    %{
      store: store,
      id: id,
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
    }
  end
end
