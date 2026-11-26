defmodule ExAgent.TestModelStreamTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Fixture, Message, Model, ModelRequestParameters, RequestError, RunError, Tool}
  alias ExAgent.Message.{Part, Response, Usage}
  alias ExAgent.Models.{Fallback, Test}

  defp unavailable, do: %RequestError{provider: :test, reason: :busy, status: 503}

  defp finish(text),
    do: {:finish, Message.new_response([%Part.Text{content: text}], finish_reason: :stop)}

  defp known(input, output), do: %Usage{input_tokens: input, output_tokens: output}
  defp model(item), do: %Test{script: [item]}

  defp run(model, opts \\ []),
    do: Enum.to_list(ExAgent.run_stream(ExAgent.new(model: model), "go", opts))

  test "generated text and tool responses have unknown usage unless the test supplies counts" do
    call = %Part.ToolCall{tool_name: "example", args: %{}}

    for item <- ["answer", {:tool_calls, [call]}], usage <- [:unknown, known(0, 0)] do
      model = %Test{script: [item], usage: usage}
      {:ok, response, _} = Model.request(model, [], nil, %ModelRequestParameters{})

      if usage == :unknown do
        assert %Usage{
                 input_tokens: nil,
                 output_tokens: nil,
                 accounting: %{"quality" => "unknown"}
               } =
                 response.usage
      else
        assert response.usage == Usage.qualify(usage)
      end
    end
  end

  test "a retryable failure before output selects the backup and leaves coverage partial" do
    group =
      Fallback.new(
        models: [
          model(Test.stream([], {:error, unavailable()})),
          %Test{usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1}, label: "backup"}
        ],
        max_retries: 0
      )

    assert [{:result, result}] = Enum.take(run(group), -1)
    assert result.output == "backup"
    assert result.usage_status == :partial
    assert result.usage.accounting["availability"]["input"] == "partial"
    assert result.request_count == 1
  end

  test "a retry consumes the next script item on the same model in both modes" do
    primary = %Test{script: [Test.stream([], {:error, unavailable()}), "recovered"]}
    group = Fallback.new(models: [primary], max_retries: 1, backoff_ms: 0)

    for stream? <- [true, false] do
      assert {:ok, result} = ExAgent.run(ExAgent.new(model: group), "go", stream_text: stream?)
      assert result.output == "recovered"
      assert [%Test{index: 2}] = result.model.models
    end
  end

  test "a buffered timeout with unknown usage takes the same fallback as a bare timeout" do
    timeout = %RequestError{provider: :test, reason: :timeout, transport: :timeout}
    params = %ModelRequestParameters{}

    for previews <- [[], [usage: :unknown]] do
      primary = model(Test.stream(previews, {:error, timeout}))

      assert {:error, %RequestError{reason: :timeout, transport: :timeout, partial_response: nil}} =
               Model.request(primary, [], nil, params)

      group =
        Fallback.new(
          models: [primary, %Test{label: "backup"}],
          retry_transport: true,
          max_retries: 0
        )

      assert {:ok, %{output: "backup"}} =
               ExAgent.run(ExAgent.new(model: group), "go", stream_text: false)
    end

    measured = model(Test.stream([usage: known(0, 0)], {:error, timeout}))

    assert {:error, %RequestError{partial_response: %Response{usage: %Usage{input_tokens: 0}}}} =
             Model.request(measured, [], nil, params)

    partial = Message.new_response([%Part.Text{content: "partial"}])

    explicit =
      model(Test.stream([usage: :unknown], {:error, %{timeout | partial_response: partial}}))

    assert {:error, %RequestError{partial_response: %Response{} = reported}} =
             Model.request(explicit, [], nil, params)

    assert Response.text(reported) == "partial"
    assert %Usage{input_tokens: nil, output_tokens: nil} = reported.usage
  end

  test "a committed stream keeps its chunks and unknown usage on a late retryable failure" do
    script =
      Test.stream([text_delta: "ca", text_delta: "fé", usage: :unknown], {:error, unavailable()})

    backup = %Test{script: [fn -> flunk("retried a committed stream") end]}
    group = Fallback.new(models: [model(script), backup], max_retries: 1, backoff_ms: 0)
    events = run(group)
    assert for({:text_delta, data} <- events, do: data.text) == ["ca", "fé"]

    assert {:error,
            %RunError{reason: {:model_request_failed, %RequestError{status: 503}}, partial: p}} =
             List.last(events)

    assert p.status == :failed and p.output == nil and p.request_count == 1
    assert Response.text(p.pending_response) == "café"
    refute Enum.any?(p.messages, &is_struct(&1, Response))
    assert p.usage_status == :unknown and p.cost_status == :unknown
    assert {p.usage.input_tokens, p.usage.output_tokens} == {nil, nil}
    assert p.usage.accounting["availability"]["output"] == "unavailable"
  end

  @tag :tmp_dir
  test "timeout mid-arguments never dispatches a tool or writes the failed cassette", %{
    tmp_dir: dir
  } do
    owner = self()
    path = Path.join(dir, "calls.json")
    tool = Tool.new(name: "write", takes_ctx: false, call: fn _ -> send(owner, :live) end)
    timeout = %RequestError{provider: :test, reason: :timeout, transport: :timeout}

    script =
      Test.stream(
        [
          tool_call_delta: %{index: 0, name: "write", fragment: "{"},
          tool_call_delta: %{index: 0, fragment: ~s("key":)}
        ],
        {:error, timeout}
      )

    agent = ExAgent.new(model: model(script), tools: [tool])

    {:ok, fixture} =
      Fixture.open(path, mode: :record, tool_stubs: %{"write" => fn _ -> send(owner, :stub) end})

    events =
      Enum.to_list(ExAgent.run_stream(agent, "go", fixture: fixture, tool_call_deltas: true))

    assert for({:tool_call_delta, d} <- events, do: {d.tool, d.fragment}) == [
             {"write", "{"},
             {nil, ~s("key":)}
           ]

    assert {:error, %RunError{reason: {:model_request_failed, ^timeout}, partial: partial}} =
             List.last(events)

    assert partial.tool_calls == 0 and partial.pending_response == nil
    assert {:error, :not_written} = Fixture.close(fixture)
    refute File.exists?(path)
    refute_received :live
    refute_received :stub
  end

  test "usage snapshots replace one another and the terminal response owns the final text" do
    script =
      Test.stream(
        [
          usage: known(2, nil),
          thinking_delta: "planning",
          text_delta: "draft",
          usage: known(2, 3)
        ],
        finish("final")
      )

    events = run(model(script))
    assert {:thinking_delta, %{step: 1, text: "planning"}} in events
    assert {:result, result} = List.last(events)
    assert result.output == "final" and result.usage_status == :complete
    assert {result.usage.input_tokens, result.usage.output_tokens} == {2, 3}
  end

  test "the guardian reconstructs the active request's acknowledged phases after worker loss" do
    narration = %Response{
      parts: [%Part.Text{content: "earlier", phase: :commentary}],
      finish_reason: :stop,
      usage: known(2, 1)
    }

    first = Test.stream([commentary_delta: "earlier"], {:finish, narration})

    second =
      Test.stream(
        [
          usage: known(3, nil),
          text_delta: "un",
          commentary_delta: "second ",
          thinking_delta: "plan",
          commentary_delta: "request",
          text_delta: "finished",
          usage: known(4, 0),
          await: fn -> Process.exit(self(), :kill) end
        ],
        finish("unreached")
      )

    assert {:error, %RunError{reason: {:worker_exit, :killed}, partial: partial}} =
             %Test{script: [first, second]} |> run() |> List.last()

    assert partial.request_count == 2
    assert partial.usage_status == :partial and partial.cost_status == :unknown
    assert %Usage{input_tokens: 6, output_tokens: 1} = partial.usage
    narration_parts = narration.parts
    assert Enum.any?(partial.new_messages, &match?(%Response{parts: ^narration_parts}, &1))

    assert %Response{
             parts: [
               %Part.Text{content: "second request", phase: :commentary},
               %Part.Text{content: "unfinished", phase: nil},
               %Part.Thinking{content: "plan"}
             ],
             usage: %Usage{input_tokens: 4, output_tokens: 0}
           } = partial.pending_response
  end

  test "public progress snapshots keep complete binary prefixes across later deltas" do
    owner = self()

    script =
      Test.stream(
        [usage: known(4, nil), commentary_delta: "note", text_delta: "pre", text_delta: "fix"],
        finish("final")
      )

    assert {:result, %{output: "final"}} =
             model(script)
             |> run(
               on_progress: fn
                 %{status: :running, pending_response: %Response{parts: parts}} ->
                   send(owner, {:parts, parts})

                 _ ->
                   :ok
               end
             )
             |> List.last()

    assert_received {:parts, [%Part.Text{content: ""}]}
    assert_received {:parts, [%Part.Text{content: "note", phase: :commentary}]}
    assert_received {:parts, [%Part.Text{content: "note"}, %Part.Text{content: "pre"}]}
    assert_received {:parts, [%Part.Text{content: "note"}, %Part.Text{content: "prefix"}]}
    refute_received {:parts, _}
  end

  test "acknowledged text after worker loss still has unknown usage when nothing was measured" do
    script =
      Test.stream(
        [text_delta: "visible", await: fn -> Process.exit(self(), :kill) end],
        finish("unreached")
      )

    assert {:error, %RunError{reason: {:worker_exit, :killed}, partial: partial}} =
             script |> model() |> run() |> List.last()

    assert Response.text(partial.pending_response) == "visible"
    assert partial.usage_status == :unknown and partial.cost_status == :unknown
    assert %Usage{input_tokens: nil, output_tokens: nil} = partial.usage
  end

  test "fragmented output tools expose completed fields before a failed finish" do
    schema = %{type: "object", properties: %{n: %{type: "integer"}, label: %{type: "string"}}}
    truncated = Message.new_response([], finish_reason: :length)

    item =
      Test.stream(
        [
          tool_call_delta: %{index: 0, name: "final_result", fragment: ~s({"n":3,"label":)},
          tool_call_delta: %{index: 0, fragment: ~s("unfin)}
        ],
        {:finish, truncated}
      )

    agent = ExAgent.new(model: model(item), output: schema)
    events = Enum.to_list(ExAgent.run_stream(agent, "go"))
    assert {:output_partial, %{step: 1, output: %{"n" => 3}}} in events
    refute Enum.any?(events, &match?({:tool_call_delta, _}, &1))

    assert {:error, %RunError{reason: {:incomplete_response, :length}, partial: partial}} =
             List.last(events)

    assert partial.output == nil and partial.tool_calls == 0
    assert partial.pending_response.finish_reason == :length
  end

  test "buffered delivery skips previews and gates, streaming honors demand and preview opt-in" do
    parent = self()

    script =
      Test.stream(
        [
          tool_call_delta: %{index: 0, name: "write", fragment: "{}"},
          text_delta: "started",
          await: fn -> send(parent, :inspected) end
        ],
        finish("done")
      )

    params = %ModelRequestParameters{}
    assert {:ok, %Response{}, %Test{index: 1}} = Model.request(model(script), [], nil, params)
    stream = Model.request_stream(model(script), [], nil, params)
    assert Enum.take(stream, 1) == [text_delta: "started"]
    refute_received :inspected
    assert [{:text_delta, "started"}, {:response, _, %Test{index: 1}}] = Enum.to_list(stream)
    assert_received :inspected
  end

  test "malformed scripts fail at construction without running gates" do
    gate = {:await, fn -> flunk("ran a gate in the constructor") end}

    for bad <- [
          {:text_delta, <<255>>},
          {:tool_call_delta, %{index: -1, fragment: ""}},
          {:usage, known(-1, 0)},
          {:error, :timeout},
          {:finish, nil}
        ] do
      assert_raise ArgumentError, fn -> Test.stream([gate, bad], finish("done")) end
    end

    assert_raise ArgumentError, fn -> Test.stream([], {:error, :timeout}) end
  end
end
