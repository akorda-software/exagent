defmodule ExAgent.StreamFixtureTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Continuation, Eval, Fixture, Message, Model, ModelRequestParameters, Models.Test}
  alias ExAgent.{Output, RequestError, Run, Store, Tool}
  alias ExAgent.Message.{Part, Response, Usage}
  alias ExAgent.Test.DocumentationSnippet

  @moduletag :tmp_dir

  defmodule StreamSource do
    @behaviour ExAgent.Model
    defstruct [:events]

    @impl true
    def model_name(_), do: "stream-source"
    @impl true
    def system(_), do: "test"
    @impl true
    def request(_, _, _, _), do: {:error, :stream_required}
    @impl true
    def request_stream(model, _, _, _), do: model.events
  end

  test "case names must be UTF-8 strings before recording or replay", %{tmp_dir: dir} do
    path = Path.join(dir, "named.json")

    for mode <- [:record, :replay, :record_missing], name <- [self(), :example, <<255>>] do
      assert_raise ArgumentError, ~r/Fixture.open option :case/, fn ->
        Fixture.open(path, mode: mode, case: name)
      end
    end

    refute File.exists?(path)

    for opts <- [[], [stream_events: :verbatim]] do
      assert {:ok, recording} = Fixture.open(path, [mode: :record, case: "cuóta"] ++ opts)
      assert {:ok, _} = Fixture.close(recording)
      assert {:ok, replay} = Fixture.open(path, case: "cuóta")
      assert {:ok, _} = Fixture.close(replay)
    end
  end

  test "replay preserves the order and boundaries of streamed text and thinking", %{tmp_dir: dir} do
    path = Path.join(dir, "stream.json")

    deltas = [text_delta: "alp", thinking_delta: "a thought", text_delta: "ha beta"]
    response = response("alpha beta")
    request = Test.stream(deltas, {:finish, response})
    agent = ExAgent.new(model: %Test{script: [request]})

    assert {:ok, record} = Fixture.open(path, mode: :record, stream_events: :verbatim)
    recorded = stream(agent, record)
    assert chunks(recorded) == deltas
    assert {:ok, %{recorded: 1}} = Fixture.close(record)

    assert {:ok, replay} = Fixture.open(path)
    replayed = stream(ExAgent.new(model: %Test{script: [:invalid]}), replay)
    assert chunks(replayed) == chunks(recorded)
    assert {:result, %{output: "alpha beta"}} = List.last(replayed)
    assert {:ok, %{hits: 1}} = Fixture.close(replay)
  end

  test "the testing guide records and replays its exact stream", %{tmp_dir: dir} do
    path = Path.join(dir, "documented.json")

    snippet =
      DocumentationSnippet.block("docs/guides/testing.md", "## Record and replay a stream")

    assert {results, _} = DocumentationSnippet.eval(snippet, path: path)
    assert length(results) == 2
    assert document(path)["version"] == 4
  end

  test "captures normalized snapshots and honors the tool preview opt-in at replay", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "usage.json")
    unknown = %Usage{input_tokens: nil, output_tokens: nil}
    known = %Usage{input_tokens: 7, output_tokens: nil, details: %{"cached_tokens" => 2}}
    tool = tool_delta(1, "lookup", ~s({"arguments":{), :arguments_envelope)
    terminal = %{response("final") | usage: %Usage{input_tokens: nil, output_tokens: 3}}
    events = [{:usage, unknown}, tool, {:text_delta, "draft"}, {:usage, known}]
    model = %Test{script: [Test.stream(events, {:finish, terminal})]}

    {:ok, record} = Fixture.open(path, mode: :record, stream_events: :verbatim)
    recorded = model_stream(model, record, true)
    assert {:ok, %{recorded: 1}} = Fixture.close(record)

    assert [
             {:usage, %Usage{input_tokens: nil, output_tokens: nil}},
             ^tool,
             {:text_delta, "draft"},
             {:usage, %Usage{input_tokens: 7, details: %{"cached_tokens" => 2}}},
             {:response, %Response{} = recorded_terminal, _}
           ] = recorded

    for previews? <- [true, false] do
      {:ok, replay} = Fixture.open(path)
      replayed = model_stream(%Test{script: [:invalid]}, replay, previews?)
      expected = if previews?, do: recorded, else: List.delete(recorded, tool)
      assert Enum.drop(replayed, -1) == Enum.drop(expected, -1)
      assert {:response, ^recorded_terminal, %Test{}} = List.last(replayed)
      assert {:ok, %{hits: 1}} = Fixture.close(replay)
    end

    {:ok, replay} = Fixture.open(path)

    assert {:ok, ^recorded_terminal, %Test{}} =
             Model.request(%Test{script: [:invalid]}, [], nil, %ModelRequestParameters{
               fixture: replay
             })

    assert {:ok, %{hits: 1}} = Fixture.close(replay)
  end

  test "buffered v1 entries and new exact streams coexist after record_missing", %{tmp_dir: dir} do
    path = Path.join(dir, "mixed.json")
    agent = ExAgent.new(model: %Test{script: ["alpha beta"]})
    {:ok, original} = Fixture.open(path, mode: :record)
    assert {:ok, %{output: "alpha beta"}} = ExAgent.run(agent, "old", fixture: original)
    assert {:ok, _} = Fixture.close(original)

    assert %{"version" => 4, "attempts" => [%{"interactions" => [entry]} = attempt]} =
             doc = document(path)

    legacy = %{attempt | "interactions" => [Map.drop(entry, ~w(path ordinal))]}
    File.write!(path, Jason.encode!(%{doc | "version" => 1, "attempts" => [legacy]}))

    fresh =
      Test.stream([text_delta: "new", text_delta: " draft"], {:finish, response("new final")})

    agent = %{agent | model: %Test{script: [fresh]}}
    {:ok, mixed} = Fixture.open(path, mode: :record_missing, stream_events: :verbatim)
    assert {:ok, %{output: "alpha beta"}} = ExAgent.run(agent, "old", fixture: mixed)
    events = agent |> ExAgent.run_stream("new", fixture: mixed) |> Enum.to_list()
    assert chunks(events) == [text_delta: "new", text_delta: " draft"]
    assert {:ok, %{hits: 1, recorded: 1}} = Fixture.close(mixed)

    assert %{"version" => 4, "attempts" => [%{"interactions" => [legacy, captured]}]} =
             document(path)

    refute Map.has_key?(legacy, "events")
    assert %{"path" => [], "ordinal" => 1} = legacy
    assert captured["events"] == [["text_delta", "new"], ["text_delta", " draft"]]

    for mode <- [:replay, :record_missing] do
      {:ok, replay} = Fixture.open(path, mode: mode)
      offline = %{agent | model: %Test{script: [:invalid]}}

      assert chunks(ExAgent.run_stream(offline, "old", fixture: replay)) ==
               [text_delta: "alpha ", text_delta: "beta"]

      assert chunks(ExAgent.run_stream(offline, "new", fixture: replay)) == chunks(events)
      assert {:ok, %{hits: 2, recorded: 0}} = Fixture.close(replay)
      assert document(path)["version"] == 4
    end
  end

  test "Eval passes the capture policy to a streamed target in record and replay", %{tmp_dir: dir} do
    owner = self()
    draft = Test.stream([text_delta: "pie", text_delta: "ces"], {:finish, response("pieces")})
    agent = ExAgent.new(model: %Test{script: [draft]})

    target = fn input, opts ->
      events = Enum.to_list(ExAgent.run_stream(agent, input, opts))
      send(owner, {:deltas, chunks(events)})
      {:result, result} = List.last(events)
      {:ok, result}
    end

    for mode <- [:record, :replay] do
      redactor = fn event ->
        send(owner, :redactor)
        event
      end

      assert %{results: [%{fixture: ^mode, error: nil}]} =
               Eval.run(target, [Eval.Case.new("stream", "go")],
                 fixtures: [dir: dir, mode: mode, stream_events: redactor]
               )

      assert_received {:deltas, [text_delta: "pie", text_delta: "ces"]}

      if mode == :record do
        assert_received :redactor
        assert_received :redactor
      end

      refute_received :redactor
    end
  end

  test "redacts before delivery and storage, and gives an empty capture no synthetic deltas",
       %{tmp_dir: dir} do
    path = Path.join(dir, "redact.json")

    assert_raise ArgumentError, ~r/:stream_events/, fn ->
      Fixture.open(path, mode: :record, stream_events: :verbatim, redact_response: & &1)
    end

    for policy <- [true, nil, fn _, _ -> :drop end] do
      assert_raise ArgumentError, ~r/:stream_events/, fn ->
        Fixture.open(path, mode: :record, stream_events: policy)
      end
    end

    secret = "private chunk"
    deltas = [text_delta: secret, thinking_delta: secret]
    agent = ExAgent.new(model: %Test{script: [Test.stream(deltas, {:finish, response(secret)})]})

    for {redactor, expected} <- [
          {fn
             {:text_delta, _} -> {:text_delta, "[removed]"}
             _ -> :drop
           end, [text_delta: "[removed]"]},
          {fn _ -> :drop end, []}
        ] do
      redact_response = &%{&1 | parts: [%Part.Text{content: "safe terminal"}]}

      {:ok, record} =
        Fixture.open(path,
          mode: :record,
          redact_response: redact_response,
          stream_events: redactor
        )

      recorded = stream(agent, record)
      assert chunks(recorded) == expected
      assert {:result, %{output: "safe terminal"}} = List.last(recorded)
      assert {:ok, %{recorded: 1}} = Fixture.close(record)
      refute File.read!(path) =~ secret

      {:ok, replay} = Fixture.open(path)
      replayed = stream(agent, replay)
      assert chunks(replayed) == expected
      assert {:result, %{output: "safe terminal"}} = List.last(replayed)
      assert {:ok, %{hits: 1}} = Fixture.close(replay)
    end
  end

  test "strict tool previews preserve envelope fragments and use the terminal for dispatch",
       %{tmp_dir: dir} do
    path = Path.join(dir, "quote.json")
    owner = self()

    schema = %{
      "type" => "object",
      "properties" => %{"count" => %{"type" => "integer"}, "tail" => %{"type" => "string"}},
      "required" => ["count", "tail"]
    }

    output = Output.function("quote", schema, fn _, _ -> send(owner, :live_output) end)
    other = Tool.new(name: "write", call: fn _, _ -> send(owner, :unconfirmed_write) end)
    final = %{"count" => 9, "tail" => "confirmed"}

    deltas = [
      tool_delta(7, "write", ~s({"count":404})),
      tool_delta(2, "quote", ~s({"arguments":{"count":2,), :arguments_envelope),
      tool_delta(2, nil, ~s("tail":"provisional"}}))
    ]

    terminal = Message.new_response([tool_call("quote", final)], finish_reason: :tool_calls)
    model = %Test{script: [Test.stream(deltas, {:finish, terminal})]}
    agent = ExAgent.new(model: model, output: output, output_mode: :tool, tools: [other])

    stub = fn args ->
      send(owner, {:substitute, args})
      {:ok, args}
    end

    for {mode, stubs, succeeds?} <- [
          {:record, %{"quote" => stub}, true},
          {:replay, %{"quote" => stub}, true},
          {:replay, %{}, false}
        ] do
      {:ok, fixture} =
        Fixture.open(path, mode: mode, stream_events: :verbatim, tool_stubs: stubs)

      current = if mode == :record, do: agent, else: %{agent | model: %Test{script: [:invalid]}}
      events = stream(current, fixture, tool_call_deltas: true)

      assert for({:tool_call_delta, d} <- events, do: {d.index, d.fragment}) ==
               for({:tool_call_delta, d} <- deltas, do: {d.index, d.fragment})

      assert for({:output_partial, %{output: value}} <- events, do: value) ==
               [%{"count" => 2}, %{"count" => 2, "tail" => "provisional"}]

      if succeeds? do
        assert {:result, %{output: ^final}} = List.last(events)
        assert_received {:substitute, ^final}
      else
        assert {:error, %{reason: {:tool_execution_failed, "quote", :missing_tool_stub}}} =
                 List.last(events)
      end

      refute_received {:substitute, _}
      refute_received :live_output
      refute_received :unconfirmed_write
      assert {:ok, _} = Fixture.close(fixture)
    end
  end

  test "a rejected event policy or missing success terminal preserves the previous file",
       %{tmp_dir: dir} do
    path = Path.join(dir, "valid.json")
    agent = ExAgent.new(model: %Test{})
    {:ok, record} = Fixture.open(path, mode: :record)
    assert {:ok, _} = ExAgent.run(agent, "go", fixture: record)
    assert {:ok, _} = Fixture.close(record)
    previous = File.read!(path)

    scenarios = [
      {[text_delta: "private"], {:finish, response("ok")}, fn _ -> {:response, :invalid, nil} end,
       :invalid_fixture_stream_event},
      {[text_delta: "private"], {:finish, response("ok")}, fn _ -> raise "private" end,
       :invalid_fixture_stream_event},
      {[text_delta: "draft"], {:finish, %{response("ok") | finish_reason: :cancelled}}, :verbatim,
       {:incomplete_response, :cancelled}},
      {[text_delta: "draft"], {:error, %RequestError{provider: :test, reason: :timeout}},
       :verbatim, :timeout}
    ]

    for {deltas, terminal, policy, reason} <- scenarios do
      {:ok, fixture} = Fixture.open(path, mode: :record, stream_events: policy)
      model = %Test{script: [Test.stream(deltas, terminal)]}
      events = model_stream(model, fixture, true)
      assert {:error, %RequestError{reason: ^reason}} = List.last(events)

      if reason == :invalid_fixture_stream_event,
        do: assert([{:error, %RequestError{}}] = events)

      assert {:error, :not_written} = Fixture.close(fixture)
      assert File.read!(path) == previous
    end

    {:ok, fixture} = Fixture.open(path, mode: :record, stream_events: :verbatim)
    owner = self()
    notify = fn -> send(owner, :consumed_after_halt) end
    draft = Test.stream([text_delta: "draft", await: notify], {:finish, response("ok")})
    params = %ModelRequestParameters{fixture: fixture}

    assert [{:text_delta, "draft"}] =
             %Test{script: [draft]} |> Model.request_stream([], nil, params) |> Enum.take(1)

    refute_received :consumed_after_halt
    assert {:error, :not_written} = Fixture.close(fixture)
    assert File.read!(path) == previous
  end

  test "capture limits both input event count and escaped JSON bytes", %{tmp_dir: dir} do
    path = Path.join(dir, "budget.json")
    escaped = String.duplicate(<<0>>, 60_000)
    stops = {:finish, response("ok")}

    for {events, policy, reason} <- [
          {List.duplicate({:text_delta, ""}, 4097), fn _ -> :drop end, :stream_events},
          {List.duplicate({:text_delta, escaped}, 3), :verbatim, :stream_bytes}
        ] do
      {:ok, record} = Fixture.open(path, mode: :record, stream_events: policy)
      model = %Test{script: [Test.stream(events, stops)]}

      assert {:error, %RequestError{provider: :fixture, reason: {:fixture_limit, ^reason}}} =
               model |> model_stream(record, true) |> List.last()

      assert {:error, :not_written} = Fixture.close(record)
      refute File.exists?(path)
    end

    {:ok, record} = Fixture.open(path, mode: :record, stream_events: fn _ -> :drop end)
    model = %Test{script: [Test.stream(List.duplicate({:text_delta, ""}, 4096), stops)]}
    assert [{:response, %Response{}, %Test{}}] = model_stream(model, record, true)
    assert {:ok, %{recorded: 1}} = Fixture.close(record)
  end

  test "capture counts unsolicited tool fragments even with previews disabled", %{tmp_dir: dir} do
    path = Path.join(dir, "unsolicited.json")
    fragment = tool_delta(0, "lookup", "{")
    model = %StreamSource{events: Stream.repeatedly(fn -> fragment end) |> Stream.take(4097)}
    {:ok, fixture} = Fixture.open(path, mode: :record, stream_events: :verbatim)

    assert [{:error, %RequestError{reason: {:fixture_limit, :stream_events}}}] =
             model_stream(model, fixture, false)

    assert {:error, :not_written} = Fixture.close(fixture)
  end

  test "the reader rejects oversized or malformed events and a missing complete terminal",
       %{tmp_dir: dir} do
    path = Path.join(dir, "validated.json")
    terminal = Message.new_response([tool_call("write", %{})], finish_reason: :tool_calls)
    model = %Test{script: [Test.stream([text_delta: "draft"], {:finish, terminal})]}
    {:ok, record} = Fixture.open(path, mode: :record, stream_events: :verbatim)
    assert [{:text_delta, "draft"}, {:response, _, _}] = model_stream(model, record, true)
    assert {:ok, _} = Fixture.close(record)
    doc = document(path)
    [attempt] = doc["attempts"]
    [entry] = attempt["interactions"]
    [call] = entry["response"]["parts"]
    altered = fn e -> %{doc | "attempts" => [%{attempt | "interactions" => [e]}]} end

    for {edited, reason} <- [
          {Map.delete(entry, "response"), :invalid_fixture},
          {put_in(entry["response"]["finish_reason"], "incomplete"), :invalid_fixture},
          {put_in(entry["response"]["parts"], [call, call]), :invalid_fixture},
          {%{entry | "events" => [["response", entry["response"]]]}, :invalid_fixture},
          {%{entry | "events" => [["tool_call_delta", -1, nil, "", nil]]}, :invalid_fixture},
          {%{entry | "events" => [["usage", %{}]]}, :invalid_fixture},
          {%{entry | "events" => List.duplicate(["text_delta", ""], 4097)},
           {:fixture_limit, :stream_events}},
          {%{entry | "events" => [["text_delta", String.duplicate(<<0>>, 175_000)]]},
           {:fixture_limit, :stream_bytes}}
        ] do
      File.write!(path, Jason.encode!(altered.(edited)))
      assert {:error, ^reason} = Fixture.open(path)
    end

    File.write!(path, Jason.encode!(%{doc | "version" => 1}))
    assert {:error, :invalid_fixture} = Fixture.open(path)

    version = doc["version"]

    duplicate =
      String.replace(
        Jason.encode!(doc),
        ~s("version":#{version}),
        ~s("version":1,"version":#{version})
      )

    File.write!(path, duplicate)
    assert {:error, :invalid_fixture} = Fixture.open(path)
  end

  for backend <- [:ets, :postgres] do
    if backend == :postgres, do: @tag(:postgres)

    test "C7 on #{backend} confirms the replayed terminal and executes an approved stub once", %{
      tmp_dir: dir
    } do
      backend = unquote(backend)
      path = Path.join(dir, "approved.json")
      owner = self()

      stub = fn args ->
        send(owner, {:executed, args})
        "receipt"
      end

      tool =
        Tool.new(
          name: "write",
          requires_approval: true,
          parameters_json_schema: %{
            "type" => "object",
            "properties" => %{"n" => %{"type" => "integer"}},
            "required" => ["n"]
          },
          call: fn _, _ -> send(owner, :live_write) end
        )

      args = %{"n" => 1}
      terminal = Message.new_response([tool_call("write", args)], finish_reason: :tool_calls)
      provisional = tool_delta(0, "write", ~s({"n":99}))
      first = Test.stream([provisional], {:finish, terminal})
      last = Test.stream([text_delta: "do", text_delta: "ne"], {:finish, response("done")})
      agent = ExAgent.new(model: %Test{script: [first, last]}, tools: [tool])

      for mode <- [:record, :replay] do
        config = c7_config(backend, mode)
        model = if mode == :record, do: agent.model, else: %Test{script: [:invalid]}
        current = %{agent | model: model}
        opts = [mode: mode, stream_events: :verbatim, tool_stubs: %{"write" => stub}]
        {:ok, fixture} = Fixture.open(path, opts)

        stream = stream(current, fixture, continuation: config, tool_call_deltas: true)

        assert for({:tool_call_delta, %{fragment: fragment}} <- stream, do: fragment) ==
                 [~s({"n":99})]

        assert {:result, %{status: :paused}} = List.last(stream)
        refute_received {:executed, _}
        assert {:ok, [approval]} = Continuation.pending(config.store, config.id)
        assert approval.args == args

        assert {:ok, %{continuation: reference}} =
                 Continuation.decide(config.store, approval, :approve,
                   actor: :test,
                   authorize: fn :test, _, _ -> {:ok, "test"} end
                 )

        resumed =
          current
          |> ExAgent.resume_stream(reference, fixture: fixture, continuation: config)
          |> Enum.to_list()

        assert chunks(resumed) == [text_delta: "do", text_delta: "ne"]
        assert {:result, %{status: :succeeded, output: "done"}} = List.last(resumed)
        assert_received {:executed, ^args}

        assert {:error, _} =
                 ExAgent.resume(current, reference, fixture: fixture, continuation: config)

        refute_received {:executed, _}
        refute_received :live_write

        assert {:ok, journal} = Store.load_record(config.store, :agent, config.id)
        effects = Map.values(journal["execution"]["effects"])

        assert Enum.frequencies_by(effects, &{&1["intent"]["kind"], &1["state"]}) ==
                 %{{"model", "confirmed"} => 2, {"tool", "confirmed"} => 1}

        assert {:ok, stats} = Fixture.close(fixture)
        assert stats.hits == if(mode == :replay, do: 2, else: 0)
      end

      previous = File.read!(path)
      incomplete = Test.stream([provisional], {:finish, %{terminal | finish_reason: :cancelled}})
      config = c7_config(backend, :incomplete)

      {:ok, record} =
        Fixture.open(path,
          mode: :record,
          stream_events: :verbatim,
          tool_stubs: %{"write" => stub}
        )

      current = %{agent | model: %Test{script: [incomplete]}}
      stream = stream(current, record, continuation: config, tool_call_deltas: true)
      assert {:error, %{reason: {:incomplete_response, :cancelled}}} = List.last(stream)
      assert {:ok, journal} = Store.load_record(config.store, :agent, config.id)

      assert [%{"state" => "running", "intent" => %{"kind" => "model"}}] =
               Map.values(journal["execution"]["effects"])

      refute_received :live_write
      refute_received {:executed, _}
      assert {:error, :not_written} = Fixture.close(record)
      assert File.read!(path) == previous
    end
  end

  defp c7_config(backend, case_name) do
    store = if backend == :ets, do: :ets, else: {Store.Postgres, ExAgent.TestRepo}
    namespace = Run.new_id("stream-fixture-#{case_name}")
    binding = %{"id" => "cassette-test", "version" => "1"}

    %{
      store: Store.scoped(store, namespace),
      id: "turn",
      definition: binding,
      policy: binding,
      model_ref: binding,
      durability: if(backend == :ets, do: :ephemeral, else: :durable),
      expires_at: nil,
      lease_ms: 30_000,
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end

  defp stream(agent, fixture, opts \\ []) do
    Enum.to_list(ExAgent.run_stream(agent, "go", [fixture: fixture] ++ opts))
  end

  defp chunks(events) do
    for {type, %{text: text}} <- events, type in [:text_delta, :thinking_delta], do: {type, text}
  end

  defp response(text) do
    Message.new_response([%Part.Text{content: text}], finish_reason: :stop)
  end

  defp tool_delta(index, name, fragment, codec \\ nil) do
    delta = %{index: index, name: name, fragment: fragment}
    {:tool_call_delta, if(codec, do: Map.put(delta, :arguments_codec, codec), else: delta)}
  end

  defp tool_call(name, args),
    do: %Part.ToolCall{tool_name: name, tool_call_id: "call", args: args}

  defp model_stream(model, fixture, previews?) do
    params = %ModelRequestParameters{fixture: fixture, tool_call_deltas: previews?}
    Enum.to_list(Model.request_stream(model, [], nil, params))
  end

  defp document(path), do: path |> File.read!() |> Jason.decode!()
end
