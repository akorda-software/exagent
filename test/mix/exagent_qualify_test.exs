Code.require_file("../support/live_qualification/wire.exs", __DIR__)

defmodule ExAgent.QualifyTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  alias ExAgent.Qualification.{Cost, Probe}
  alias ExAgent.Test.{MCPHTTPServer, QualificationWire}
  alias Mix.Tasks.Exagent.Qualify

  @openai "openai:gpt-4o-mini"
  @responses "openai:gpt-5.5"
  @messages "anthropic:claude-sonnet-4-5"
  @openrouter "openrouter:openai/gpt-4o-mini"
  @local_chat "vllm:fixture-private-reasoner"
  @text_only "fireworks_ai:accounts/fireworks/models/llama-v3p1-8b-instruct"
  @truncated ~s({"arguments":{"marker":"mango orbit)

  test "prints help successfully with either help flag and no model" do
    for flag <- ["--help", "-h"] do
      assert {out, 0} = cli([flag])
      assert out =~ "Run seven small checks with stock ReqLLM"
      assert out =~ "mix exagent.qualify --model openai:gpt-4o-mini"
      assert out =~ "--suite structured_output"
    end
  end

  for {model, wire, profile, output_mode} <- [
        {@responses, :responses, "openai_responses_v1", "native"},
        {@messages, :messages, "anthropic_messages_v1", "native"},
        {@openrouter, :chat, "openrouter_chat_tools_v1", "tool"}
      ] do
    @model model
    @wire wire
    @profile profile
    @mode output_mode

    test "qualifies on loopback with #{profile}" do
      {server, url} = server(@wire, script(@mode))
      {json, 0} = cli(@model, url)
      report = Jason.decode!(json)

      assert Enum.sort(Map.keys(report)) ==
               ~w(cases cost model output_mode profile request_limit requests status version)

      assert %{
               "version" => 1,
               "model" => @model,
               "profile" => @profile,
               "output_mode" => @mode,
               "status" => "pass",
               "requests" => 10,
               "request_limit" => 10,
               "cost" => %{"currency" => "USD", "upper_bound" => nil, "basis" => "unknown"},
               "cases" => cases
             } = report

      assert Enum.map(cases, & &1["id"]) ==
               ~w(tool_simple tool_parallel tool_stream typed_output truncated_envelope cancellation reported_usage)

      assert Enum.map(cases, &{&1["status"], &1["requests"], &1["effects"]}) ==
               for(
                 {requests, effects} <- [{2, 1}, {2, 2}, {2, 1}, {1, 0}, {1, 0}, {1, 0}, {1, 0}],
                 do: {"pass", requests, effects}
               )

      assert Enum.all?(Enum.take(cases, 6), & &1["required"])
      refute row(report, "reported_usage")["required"]

      assert %{"input_tokens" => input, "output_tokens" => output, "quality" => "normalized"} =
               row(report, "reported_usage")["usage"]

      assert input > 0 and output > 0
      refute json =~ "synthetic-key"
      refute json =~ Probe.receipt()
      refute json =~ url

      requests = MCPHTTPServer.journal(server)
      assert length(requests) == 10
      assert_output_mode(@wire, @mode, Enum.at(requests, 6).json)
      assert_closed_stream(server, Enum.at(requests, 8))
    end
  end

  test "reports the mandatory envelope rejection of a positive case and exits nonzero" do
    {server, url} = server(:chat, script("tool", :truncated))
    {json, 1} = cli(@openrouter, url)
    report = Jason.decode!(json)

    assert %{
             "status" => "fail",
             "required" => true,
             "requests" => 1,
             "effects" => 0,
             "diagnostic" => %{"code" => "invalid_tool_arguments"}
           } = row(report, "tool_simple")

    assert row(report, "truncated_envelope")["status"] == "pass"
    assert length(MCPHTTPServer.journal(server)) == 9
    assert report["requests"] == 9
  end

  test "reports calls collapsed into one receipt and exits nonzero" do
    {server, url} = server(:chat, script("tool", :collapsed))
    {json, 1} = cli(@openrouter, url)
    report = Jason.decode!(json)

    assert %{
             "status" => "fail",
             "required" => true,
             "requests" => 2,
             "effects" => 1,
             "diagnostic" => %{
               "code" => "parallel_calls_collapsed",
               "expected_calls" => 2,
               "observed_calls" => 1
             }
           } = row(report, "tool_parallel")

    assert report["requests"] == length(MCPHTTPServer.journal(server))
  end

  for {trial, truncated_reply} <- [
        {:thinking_only, %{text: "", thinking: "Still reasoning.", finish: :length}},
        {:complete_envelope,
         %{
           calls: [
             %{
               id: "call_complete",
               name: "record_marker",
               json: ~s({"arguments":{"marker":"mango"}})
             }
           ],
           finish: :length
         }},
        {:invalid_envelope,
         %{
           calls: [%{id: "call_incomplete", name: "record_marker", json: @truncated}],
           finish: :length
         }}
      ] do
    @trial trial
    @truncated_reply truncated_reply

    test "Chat thinking uses the advertised budget and checks truncation evidence for #{trial}" do
      turns =
        script("tool")
        |> Enum.map(&Map.put(&1, :thinking, "Reasoning before output."))
        |> List.replace_at(-3, @truncated_reply)

      {server, url} = server(:chat, turns)
      {json, exit} = cli(@local_chat, url)
      report = Jason.decode!(json)

      assert report["profile"] == "chat_tools_v1"
      assert report["requests"] == 10

      for id <- ~w(tool_simple tool_parallel tool_stream typed_output cancellation reported_usage) do
        assert row(report, id)["status"] == "pass", id
      end

      truncated = row(report, "truncated_envelope")
      assert truncated["effects"] == 0
      assert truncated["requests"] == 1

      if @trial == :invalid_envelope do
        assert exit == 0
        assert truncated["status"] == "pass"
        assert truncated["diagnostic"] == %{"code" => "incomplete_tool_arguments"}
      else
        assert exit == 1
        assert truncated["status"] == "fail"
        assert truncated["diagnostic"] == %{"code" => "length_without_tool_evidence"}
      end

      assert Enum.map(MCPHTTPServer.journal(server), & &1.json["max_tokens"]) ==
               List.duplicate(2048, 7) ++ [32, 2048, 2048]
    end
  end

  test "a missing usage report stays unknown and leaves a passing required matrix" do
    turns = List.replace_at(script("tool"), -1, %{text: "Hello.", finish: "stop", usage: :none})
    {_server, url} = server(:chat, turns)
    {json, 0} = cli(@openrouter, url)
    report = Jason.decode!(json)

    assert report["status"] == "pass"

    assert %{
             "status" => "fail",
             "required" => false,
             "usage" => %{"input_tokens" => nil, "output_tokens" => nil},
             "diagnostic" => %{"code" => "usage_unavailable"}
           } = row(report, "reported_usage")
  end

  test "a buffered text profile checks prompted output and skips unsupported cases" do
    {server, url} = server(:chat, [final(Jason.encode!(Probe.output())), final("Hello.")])
    {json, 0} = cli(@text_only, url)
    report = Jason.decode!(json)

    assert %{
             "profile" => "text_v1",
             "output_mode" => "prompted",
             "status" => "pass",
             "requests" => 2
           } = report

    for id <- ~w(tool_simple tool_parallel tool_stream truncated_envelope cancellation) do
      assert %{"status" => "not_applicable", "required" => false, "requests" => 0} =
               row(report, id)
    end

    assert length(MCPHTTPServer.journal(server)) == 2
  end

  test "declining the confirmation sends no requests, even with JSON output selected" do
    {server, url} = server(:chat, [])

    prompt =
      capture_io(:stderr, fn ->
        assert capture_io("n\n", fn ->
                 assert_raise Mix.Error, ~r/Qualification declined/, fn ->
                   Qualify.run(["--model", @openai, "--base-url", url, "--json"])
                 end
               end) == ""
      end)

    assert prompt =~ "up to 10 model requests"
    assert prompt =~ url
    assert prompt =~ "send any configured provider credential to this endpoint"
    assert MCPHTTPServer.journal(server) == []
  end

  test "structured output consent reflects its profile and the selected suite" do
    {server, url} = server(:chat, [])

    for {suite, limit} <- [{"structured_output", 40}, {"all", 42}, {"protocol", 10}] do
      prompt =
        capture_io(:stderr, fn ->
          assert capture_io("n\n", fn ->
                   assert_raise Mix.Error, ~r/Qualification declined/, fn ->
                     Qualify.run([
                       "--model",
                       @text_only,
                       "--base-url",
                       url,
                       "--suite",
                       suite,
                       "--json"
                     ])
                   end
                 end) == ""
        end)

      assert prompt =~ "up to #{limit} model requests"
      assert prompt =~ url
      assert MCPHTTPServer.journal(server) == []
    end
  end

  test "the full Responses matrix reports supported cells, repairs and retries on loopback" do
    {:ok, seen} = Agent.start_link(fn -> %{} end)

    {server, url} =
      start_server(:responses, fn request ->
        [_, id, schema, mode] =
          Regex.run(
            ~r/structured_output ((flat|nested_optional|enum|union|object_list)_(tool|native|prompted)_\w+)/,
            request.body
          )

        attempt =
          Agent.get_and_update(seen, fn seen ->
            next = Map.get(seen, id, 0) + 1
            {next, Map.put(seen, id, next)}
          end)

        render(:responses, request.json, structured_turn(id, schema, mode, attempt))
      end)

    {json, 0} =
      cli([
        "--model",
        @responses,
        "--base-url",
        url,
        "--suite",
        "structured_output",
        "--json",
        "--yes"
      ])

    assert %{
             "version" => 1,
             "suite" => "structured_output",
             "status" => "pass",
             "requests" => 57,
             "request_limit" => 112,
             "cases" => [],
             "structured_output" => rows
           } = Jason.decode!(json)

    assert length(rows) == 120
    assert length(Enum.uniq_by(rows, & &1["id"])) == 120
    assert Enum.frequencies_by(rows, & &1["status"]) == %{"pass" => 56, "not_applicable" => 64}
    assert length(MCPHTTPServer.journal(server)) == 57

    assert MapSet.new(Enum.map(rows, & &1["schema"])) ==
             MapSet.new(~w(flat nested_optional enum union object_list))

    for row <- rows do
      assert Enum.sort(Map.keys(row)) ==
               ~w(diagnostic first_attempt_valid id latency_ms mode repair repair_kinds repaired_valid requests retries schema schema_format schema_instruction_bytes status strict)

      assert is_integer(row["latency_ms"]) and row["latency_ms"] >= 0

      if row["status"] == "not_applicable" do
        assert row["requests"] == 0
        assert row["schema_instruction_bytes"] == 0
        assert row["diagnostic"]["code"] != nil
      else
        assert row["requests"] == row["retries"] + 1
        assert row["schema_instruction_bytes"] > 0 == (row["mode"] == "prompted")
      end
    end

    cells = Map.new(rows, &{&1["id"], &1})

    assert %{
             "first_attempt_valid" => false,
             "repaired_valid" => true,
             "repair_kinds" => ["string_to_integer"],
             "retries" => 0
           } =
             cells["flat_tool_json_schema_lenient_default"]

    assert %{
             "first_attempt_valid" => false,
             "repaired_valid" => true,
             "repair_kinds" => ["leading_think_block", "enum_normalization"]
           } =
             cells["enum_prompted_compact_lenient_default"]

    assert %{
             "first_attempt_valid" => false,
             "repaired_valid" => false,
             "retries" => 1,
             "diagnostic" => %{"code" => "valid_after_retry"}
           } =
             cells["flat_prompted_json_schema_none_default"]

    assert %{"status" => "pass", "first_attempt_valid" => true, "strict" => true} =
             cells["nested_optional_native_json_schema_none_strict"]

    assert cells["flat_prompted_compact_none_default"]["schema_instruction_bytes"] <
             cells["flat_prompted_json_schema_none_default"]["schema_instruction_bytes"]

    refute json =~ "synthetic-key"
    refute json =~ url
  end

  test "all runs the protocol and caps failing structured cells at two requests" do
    turns =
      [final(Jason.encode!(Probe.output())), final("Hello.")] ++
        List.duplicate(final("invalid"), 40)

    {server, url} = server(:chat, turns)

    {json, 1} =
      cli(["--model", @text_only, "--base-url", url, "--suite", "all", "--json", "--yes"])

    assert %{
             "version" => 1,
             "suite" => "all",
             "status" => "fail",
             "requests" => 42,
             "request_limit" => 42,
             "cases" => protocol,
             "structured_output" => structured
           } = Jason.decode!(json)

    assert Enum.sum(Enum.map(protocol, & &1["requests"])) == 2

    assert Enum.frequencies_by(structured, & &1["status"]) == %{
             "fail" => 20,
             "not_applicable" => 100
           }

    assert length(MCPHTTPServer.journal(server)) == 42

    for %{"status" => "fail"} = cell <- structured do
      assert %{
               "mode" => "prompted",
               "requests" => 2,
               "retries" => 1,
               "diagnostic" => %{"code" => "output_retries_exhausted"}
             } = cell
    end
  end

  test "rejects an off-loopback HTTP override before asking for consent" do
    prompt =
      capture_io(:stderr, fn ->
        capture_io("n\n", fn ->
          for url <- [
                "http://gateway.example/v1",
                "http://192.0.2.1/v1",
                "http://[2001:db8::1]/v1"
              ] do
            assert_raise Mix.Error, ~r/requires HTTPS outside loopback/, fn ->
              Qualify.run(["--model", @openai, "--base-url", url])
            end
          end
        end)
      end)

    assert prompt == ""
  end

  test "accepts HTTPS and loopback HTTP overrides for consent" do
    for url <- [
          "https://gateway.example/v1",
          "http://LOCALHOST/v1",
          "http://127.0.0.2/v1",
          "http://[::1]/v1"
        ] do
      prompt =
        capture_io(:stderr, fn ->
          capture_io("n\n", fn ->
            assert_raise Mix.Error, ~r/Qualification declined/, fn ->
              Qualify.run(["--model", @openai, "--base-url", url])
            end
          end)
        end)

      assert prompt =~ url
    end
  end

  test "requires an explicit model and rejects duplicate switches and URL credentials" do
    assert_raise Mix.Error, ~r/Usage/, fn -> Qualify.run(["--yes"]) end

    assert_raise Mix.Error, ~r/Usage/, fn ->
      Qualify.run(["--model", @openai, "--model", @openai, "--yes"])
    end

    for switches <- [["--suite", "unknown"], ["--suite", "all", "--suite", "protocol"]] do
      assert_raise Mix.Error, ~r/Usage/, fn ->
        Qualify.run(["--model", @openai, "--yes"] ++ switches)
      end
    end

    assert_raise Mix.Error, ~r/without credentials/, fn ->
      Qualify.run(["--model", @openai, "--base-url", "https://private@localhost/v1", "--yes"])
    end
  end

  test "a regional provider rejects an override before sending model requests" do
    {server, url} = server(:chat, [])

    assert_raise Mix.Error, ~r/derives its endpoint from account and region/, fn ->
      Qualify.run([
        "--model",
        "amazon_bedrock:anthropic.claude-3-haiku-20240307-v1:0",
        "--base-url",
        url,
        "--yes"
      ])
    end

    assert MCPHTTPServer.journal(server) == []
  end

  test "without a URL switch the task follows the provider's configured endpoint" do
    {server, url} = server(:responses, script("native"))
    configure_provider(:openai, base_url: url)
    configure_provider(:openai_api_key, "synthetic-key")

    json = capture_io(fn -> Qualify.run(["--model", @responses, "--json", "--yes"]) end)

    assert %{"status" => "pass", "requests" => 10, "cost" => %{"upper_bound" => nil}} =
             Jason.decode!(json)

    assert length(MCPHTTPServer.journal(server)) == 10
  end

  test "a priced direct model has a finite catalogue ceiling and gateways have unknown pricing" do
    assert {:ok, model} = ReqLLM.model(@openai)
    assert %{basis: :catalogue_limits, upper_bound: amount} = Cost.bound(model, true, 10)
    assert is_number(amount) and amount > 0
    assert %{basis: :unknown, upper_bound: nil} = Cost.bound(model, false, 10)
    assert %{basis: :unknown, upper_bound: nil} = Cost.bound(%{model | pricing: nil}, true, 10)
  end

  defp configure_provider(key, value) do
    previous = Application.fetch_env(:req_llm, key)
    Application.put_env(:req_llm, key, value)

    on_exit(fn ->
      case previous do
        :error -> Application.delete_env(:req_llm, key)
        {:ok, old} -> Application.put_env(:req_llm, key, old)
      end
    end)
  end

  defp row(report, id), do: Enum.find(report["cases"], &(&1["id"] == id))

  defp cli(model, url) do
    cli(["--model", model, "--base-url", url, "--json", "--yes"])
  end

  defp cli(args) do
    System.cmd(
      System.find_executable("elixir"),
      ["-S", "mix", "exagent.qualify" | args],
      env: [
        {"ERL_FLAGS", "+S 2:2"},
        {"MIX_ENV", "test"},
        {"OPENAI_API_KEY", "synthetic-key"},
        {"ANTHROPIC_API_KEY", "synthetic-key"},
        {"OPENROUTER_API_KEY", "synthetic-key"},
        {"FIREWORKS_API_KEY", "synthetic-key"}
      ]
    )
  end

  defp script(output_mode, fault \\ nil) do
    simple = if fault == :truncated, do: [calls([@truncated])], else: [calls([valid()]), final()]
    parallel_calls = if fault == :collapsed, do: [valid()], else: [valid(), valid()]

    typed =
      if output_mode == "tool" do
        call = %{id: "call_result", name: "final_result", json: envelope(Probe.output())}
        %{calls: [call]}
      else
        final(Jason.encode!(Probe.output()))
      end

    simple ++
      [
        calls(parallel_calls),
        final(),
        calls([valid()]),
        final(),
        typed,
        Map.put(calls([@truncated]), :finish, :length),
        %{text: "Cancellation starts here.", finish: nil},
        final("Hello.")
      ]
  end

  defp calls(args) do
    %{
      calls:
        Enum.with_index(args, fn json, index ->
          %{id: "call_probe_#{index}", name: "record_marker", json: json}
        end)
    }
  end

  defp valid, do: envelope(Probe.marker())
  defp envelope(args), do: Jason.encode!(%{"arguments" => args})
  defp final(text \\ Probe.receipt()), do: %{text: text, finish: "stop"}

  defp structured_turn("flat_prompted_json_schema_none_default", _, _, 1), do: %{text: "invalid"}

  defp structured_turn("enum_prompted_compact_lenient_default", _, _, _),
    do: %{text: ~s(<think>{"state":"waiting"}</think>{"state":" READY "})}

  defp structured_turn(id, schema, mode, _) do
    flat = %{"label" => "lantern", "count" => 7}

    output =
      case schema do
        "flat" -> flat
        "nested_optional" -> %{"record" => %{"label" => "lumen", "note" => nil}}
        "enum" -> %{"state" => "ready"}
        "union" when mode == "prompted" -> %{"record" => flat}
        "union" -> flat
        "object_list" -> %{"items" => [flat]}
      end

    output =
      if id == "flat_tool_json_schema_lenient_default",
        do: %{output | "count" => "7"},
        else: output

    if mode == "tool" do
      name = if schema == "union", do: "record", else: "final_result"
      %{calls: [%{id: "call_result", name: name, json: envelope(output)}]}
    else
      %{text: Jason.encode!(output)}
    end
  end

  defp server(wire, turns) do
    queue = start_supervised!({Agent, fn -> turns end})

    handler = fn request ->
      case Agent.get_and_update(queue, fn
             [next | rest] -> {next, rest}
             [] -> {nil, []}
           end) do
        nil -> {500, [], ""}
        turn -> render(wire, request.json, turn)
      end
    end

    start_server(wire, handler)
  end

  defp start_server(wire, handler) do
    server = start_supervised!({MCPHTTPServer, owner: self(), handler: handler})
    base = String.replace_suffix(MCPHTTPServer.url(server), "/mcp", "")
    {server, if(wire == :messages, do: base, else: base <> "/v1")}
  end

  defp render(:chat, payload, turn) do
    finish = if turn[:finish] == :length, do: "length", else: Map.get(turn, :finish, "tool_calls")
    render_wire(payload, Map.put(turn, :finish, finish), "gpt-4o-mini")
  end

  defp render(:responses, payload, turn) do
    items =
      case turn do
        %{calls: calls} ->
          for call <- calls do
            %{
              "type" => "function_call",
              "id" => "fc_" <> call.id,
              "call_id" => call.id,
              "name" => call.name,
              "arguments" => call.json,
              "status" => "completed"
            }
          end

        %{text: text} ->
          [
            %{
              "type" => "message",
              "id" => "msg_fixture",
              "role" => "assistant",
              "status" => "completed",
              "phase" => "final_answer",
              "content" => [%{"type" => "output_text", "text" => text}]
            }
          ]
      end

    spec = %{id: "resp_fixture", responses: items, finish: Map.get(turn, :finish, :ok)}
    render_wire(payload, spec, "gpt-5.5")
  end

  defp render(:messages, payload, turn) do
    blocks =
      case turn do
        %{calls: calls} ->
          for call <- calls,
              do: %{type: "tool_use", id: call.id, name: call.name, input: call.json}

        %{text: text} ->
          [%{type: "text", text: text}]
      end

    finish =
      case Map.get(turn, :finish, "tool_use") do
        :length -> "max_tokens"
        "stop" -> "end_turn"
        other -> other
      end

    usage = %{input_tokens: 20, output_tokens: 10}

    message = %{
      id: "msg_fixture",
      type: "message",
      role: "assistant",
      model: "claude-sonnet-4-5",
      content: [],
      stop_reason: nil,
      usage: usage
    }

    if payload["stream"] do
      start = sse("message_start", %{message: message})

      content =
        blocks
        |> Enum.with_index()
        |> Enum.map(fn {block, index} -> messages_block(block, index) end)

      tail =
        if finish do
          [
            sse("message_delta", %{delta: %{stop_reason: finish}, usage: %{output_tokens: 10}}),
            sse("message_stop", %{})
          ]
        else
          []
        end

      {:stream, List.flatten([start, content, tail]), if(finish, do: :done, else: :hold)}
    else
      content =
        Enum.map(blocks, fn
          %{input: input} = block -> %{block | input: Jason.decode!(input)}
          block -> block
        end)

      {200, [{"content-type", "application/json"}],
       Jason.encode!(%{message | content: content, stop_reason: finish})}
    end
  end

  defp messages_block(block, index) do
    {open, delta} =
      case block do
        %{type: "tool_use", input: input} ->
          {%{block | input: %{}}, %{type: "input_json_delta", partial_json: input}}

        %{type: "text", text: text} ->
          {%{block | text: ""}, %{type: "text_delta", text: text}}
      end

    [
      sse("content_block_start", %{index: index, content_block: open}),
      sse("content_block_delta", %{index: index, delta: delta}),
      sse("content_block_stop", %{index: index})
    ]
  end

  defp sse(event, body),
    do: "event: #{event}\ndata: #{Jason.encode!(Map.put(body, :type, event))}\n\n"

  defp render_wire(payload, turn, model) do
    {type, body} = QualificationWire.render(payload, turn, model)

    if payload["stream"],
      do: {:stream, [body], if(turn.finish, do: :done, else: :hold)},
      else: {200, [{"content-type", type}], body}
  end

  defp assert_output_mode(:chat, "tool", body),
    do: assert(get_in(hd(body["tools"]), ["function", "name"]) == "final_result")

  defp assert_output_mode(:responses, "native", body),
    do: assert(body["text"]["format"]["type"] == "json_schema")

  defp assert_output_mode(:messages, "native", body),
    do: assert(body["output_config"]["format"]["type"] == "json_schema")

  defp assert_closed_stream(server, request) do
    assert request.json["stream"]
    assert_receive {:mcp_request, ^server, worker, ^request}
    assert_receive {:mcp_socket_closed, ^server, ^worker}, 2_000
  end
end
