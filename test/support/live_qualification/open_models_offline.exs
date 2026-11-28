Code.require_file("wire.exs", __DIR__)
ExUnit.start()

defmodule ExAgent.Test.OpenModelsOffline do
  use ExUnit.Case, async: false

  alias ExAgent.Qualification.Probe
  alias ExAgent.Test.{MCPHTTPServer, QualificationWire}

  @moduletag timeout: 180_000
  @valid "fixture-valid:8b"
  @mixed "fixture-mixed:8b"
  @status_model "fixture-unavailable:8b"
  @prompt "Check stock for RIVET-42 at warehouse 3."
  @receipt "Warehouse 3 has 17 units."
  @answer "RIVET-42 is available in warehouse 3 (17 units)."
  @args %{"sku" => "RIVET-42", "warehouse" => 3}
  @classes ~w(correct flattened double_envelope truncated wrong_tool no_call invalid_envelope)
  @broken ~s({"arguments":{"sku":"RIVET-42")
  @version "ollama-loopback"
  @digest String.duplicate("0123456789abcdef", 4)

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "exagent-open-models-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    %{tmp_dir: tmp}
  end

  test "Ollama loopback measures every class and preserves the original stock oracle", %{
    tmp_dir: tmp
  } do
    {server, origin} = fixture()
    plan = %{"models" => [%{"route" => "ollama:#{@valid}"}, %{"route" => "ollama:#{@mixed}"}]}
    {artifacts, 0} = run(tmp, origin, "ollama", plan, length(@classes))
    summary = read_json(artifacts, "summary.json")

    assert %{
             "sampling" => %{"seed" => 198, "temperature" => 0.25},
             "server" => %{"version" => @version, "source" => "ollama_api"},
             "results" => [valid, mixed]
           } = summary

    assert summary["inventory_after"] == summary["server"]
    assert valid["digest"] == @digest
    assert valid["quantization"] == "Q4_K_M"

    for {model, qualification} <- [{valid, "pass"}, {mixed, "fail"}] do
      assert %{"status" => ^qualification} = model["qualify"]
      report = read_json(artifacts, model["artifact_directory"] <> "/qualify.json")
      assert report["status"] == qualification
      assert report["profile"] == "chat_tools_v1"
      assert report["request_limit"] == 10
      assert report["requests"] in 9..10
    end

    for mode <- ~w(buffered stream) do
      assert %{
               "trials" => 7,
               "observed_calls" => 7,
               "envelope_valid_rate" => 1.0,
               "envelope_failures" => 0,
               "oracle_passes" => 7
             } = valid["oracle"]["modes"][mode]

      assert %{
               "trials" => 7,
               "observed_calls" => 6,
               "envelope_failures" => 4,
               "oracle_passes" => 1,
               "counts" => counts
             } = mixed["oracle"]["modes"][mode]

      assert counts == Map.put(Map.new(@classes, &{&1, 1}), "unobserved", 0)

      rows =
        artifacts
        |> Path.join(mixed["artifact_directory"] <> "/trials.ndjson")
        |> File.stream!()
        |> Stream.map(&Jason.decode!/1)
        |> Enum.filter(&(&1["mode"] == mode))

      assert Enum.map(rows, fn %{"initial" => %{"calls" => [%{"class" => class}]}} -> class end) ==
               @classes

      [pass, flattened, double, truncated, wrong, missing, invalid] = rows
      assert pass["followup_receipt_matched"]
      assert pass["oracle_passed"]
      assert pass["oracle"]["effects"] == 1

      refute Enum.any?(
               [flattened, double, truncated, wrong, missing, invalid],
               & &1["oracle_passed"]
             )

      for row <- [flattened, double, truncated, wrong, missing, invalid] do
        assert row["oracle"]["effects"] == 0
      end

      assert flattened["oracle"]["reason"] == "invalid_tool_arguments"

      assert [%{"class" => "flattened", "arguments" => wire_arguments}] =
               flattened["initial"]["calls"]

      assert Jason.decode!(wire_arguments) == @args
    end

    requests = MCPHTTPServer.journal(server)
    assert Enum.count(requests, &(&1.path == "/api/version")) == 2
    assert Enum.count(requests, &(&1.path == "/api/tags")) == 2
    chat = Enum.filter(requests, &(&1.path == "/v1/chat/completions"))
    assert length(chat) <= 2 * (10 + 2 * 2 * length(@classes))

    for request <- chat do
      assert request.json["seed"] == 198
      assert request.json["temperature"] == 0.25
      refute Map.has_key?(request.headers, "authorization")
    end

    for request <- Enum.filter(chat, &(stock?(&1.json) and not followup?(&1.json))) do
      assert [%{"function" => %{"name" => "lookup_stock", "parameters" => envelope}}] =
               request.json["tools"]

      assert %{
               "required" => ["arguments"],
               "additionalProperties" => false,
               "properties" => %{"arguments" => %{"required" => ["sku", "warehouse"]}}
             } = envelope
    end

    for request <-
          Enum.filter(
            chat,
            &(&1.json["model"] == @valid and stock?(&1.json) and followup?(&1.json))
          ) do
      assert [%{"tool_call_id" => "test_call", "content" => @receipt}] =
               Enum.filter(request.json["messages"], &(&1["role"] == "tool"))
    end
  end

  test "the compatible endpoint records supplied identity and does not count a 503 as no_call", %{
    tmp_dir: tmp
  } do
    {server, origin} = fixture()

    plan = %{
      "server_version" => "fixture-vllm-1",
      "models" => [
        %{"route" => "vllm:#{@status_model}", "digest" => @digest, "quantization" => "Q4_K_M"}
      ]
    }

    {artifacts, 1} = run(tmp, origin <> "/v1", "openai-compatible", plan, 1, "fixture-key")
    summary = read_json(artifacts, "summary.json")
    assert %{"version" => "fixture-vllm-1", "source" => "operator_plan"} = summary["server"]
    assert [model] = summary["results"]
    assert model["qualify"]["status"] == "pass"
    assert model["digest"] == @digest

    assert %{
             "trials" => 2,
             "observed_calls" => 0,
             "unobserved" => 2,
             "counts" => %{"no_call" => 0},
             "envelope_failure_rate" => nil
           } = model["oracle"]["total"]

    requests = MCPHTTPServer.journal(server)
    assert Enum.all?(requests, &(&1.path == "/v1/chat/completions"))
    assert Enum.all?(requests, &(&1.headers["authorization"] == "Bearer fixture-key"))
    refute File.read!(Path.join(artifacts, "summary.json")) =~ "fixture-key"
  end

  defp fixture do
    counters = start_supervised!({Agent, fn -> %{} end})
    handler = &reply(&1, counters)
    server = start_supervised!({MCPHTTPServer, owner: self(), handler: handler})
    {server, String.replace_suffix(MCPHTTPServer.url(server), "/mcp", "")}
  end

  defp reply(%{path: "/api/version"}, _), do: json(%{version: @version})

  defp reply(%{path: "/api/tags"}, _) do
    tags =
      for model <- [@valid, @mixed] do
        %{
          name: model,
          digest: @digest,
          size: 1024,
          details: %{quantization_level: "Q4_K_M", parameter_size: "8B"}
        }
      end

    json(%{models: tags})
  end

  defp reply(%{path: "/v1/chat/completions", json: payload}, counters) do
    model = payload["model"]

    if stock?(payload) and model == @status_model do
      {503, [], ""}
    else
      turn = if stock?(payload), do: stock(payload, counters), else: qualify(payload)
      {type, body} = QualificationWire.render(payload, turn, model)

      if payload["stream"],
        do: {:stream, [body], :done},
        else: {200, [{"content-type", type}], body}
    end
  end

  defp stock(payload, counters) do
    cond do
      followup?(payload) ->
        %{text: @answer, finish: "stop"}

      payload["model"] == @valid ->
        stock_call("correct")

      true ->
        key = payload["stream"] == true

        index =
          Agent.get_and_update(
            counters,
            &{Map.get(&1, key, 0), Map.update(&1, key, 1, fn n -> n + 1 end)}
          )

        stock_call(Enum.fetch!(@classes, index))
    end
  end

  defp stock_call("no_call"), do: %{text: "I cannot check stock.", finish: "stop"}
  defp stock_call("wrong_tool"), do: call("different_tool", envelope(@args))
  defp stock_call("correct"), do: call("lookup_stock", envelope(@args))
  defp stock_call("flattened"), do: call("lookup_stock", Jason.encode!(@args))
  defp stock_call("double_envelope"), do: call("lookup_stock", envelope(%{"arguments" => @args}))
  defp stock_call("truncated"), do: call("lookup_stock", @broken)
  defp stock_call("invalid_envelope"), do: call("lookup_stock", ~s({"arguments":null}))

  defp qualify(payload) do
    prompt = Enum.find(payload["messages"], &(&1["role"] == "user"))["content"]

    cond do
      followup?(payload) ->
        %{text: Probe.receipt(), finish: "stop"}

      String.ends_with?(prompt, "tool_simple") and payload["model"] == @mixed ->
        call("record_marker", Jason.encode!(Probe.marker()))

      String.ends_with?(prompt, "tool_parallel") ->
        call = call("record_marker", envelope(Probe.marker()))
        %{calls: [call, %{call | id: "second"}]}

      String.ends_with?(prompt, "typed_output") ->
        call("final_result", envelope(Probe.output()))

      String.ends_with?(prompt, "truncated_envelope") ->
        Map.put(call("record_marker", @broken), :finish, "length")

      String.ends_with?(prompt, "cancellation") ->
        %{text: "Cancelled.", finish: "stop"}

      String.ends_with?(prompt, "reported_usage") ->
        %{text: "Hello.", finish: "stop"}

      true ->
        call("record_marker", envelope(Probe.marker()))
    end
  end

  defp call(name, json), do: %{id: "test_call", name: name, json: json}
  defp envelope(args), do: Jason.encode!(%{"arguments" => args})
  defp json(body), do: {200, [{"content-type", "application/json"}], Jason.encode!(body)}
  defp stock?(payload), do: Enum.any?(payload["messages"], &(&1["content"] == @prompt))
  defp followup?(payload), do: Enum.any?(payload["messages"], &(&1["role"] == "tool"))

  defp run(tmp, origin, backend, plan, repetitions, key \\ nil) do
    plan_path = Path.join(tmp, "plan.json")
    artifacts = Path.join(tmp, "artifacts")
    File.write!(plan_path, Jason.encode!(plan))

    {output, exit} =
      System.cmd(
        "python3",
        [
          Path.join(__DIR__, "open_models.py"),
          "--live",
          "--backend",
          backend,
          "--endpoint",
          origin,
          "--plan",
          plan_path,
          "--repetitions",
          to_string(repetitions),
          "--seed",
          "198",
          "--temperature",
          "0.25",
          "--artifacts",
          artifacts
        ],
        env: [{"EXAGENT_OPEN_MODELS_API_KEY", key}],
        stderr_to_stdout: true
      )

    assert File.exists?(Path.join(artifacts, "summary.json")), output
    {artifacts, exit}
  end

  defp read_json(root, name), do: root |> Path.join(name) |> File.read!() |> Jason.decode!()
end
