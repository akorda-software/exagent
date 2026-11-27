defmodule ExAgent.MediaTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Continuation, Media, RateLimiter, Run, RunError, Store, Tool, UsageLimits}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Media.{Error, Images, OCR, Speech, Transcription}
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}
  alias ExAgent.Message.Usage
  alias ExAgent.Models.Test
  alias ExAgent.Test.{MCPHTTPServer, ReqTransport}
  alias ExAgent.Tool.ResultStore
  alias ExAgent.UsageLimits.Budget

  @transcription "openai:whisper-1"
  @speech "openai:tts-1"
  @image "openai:gpt-image-1"
  @ocr %{provider: :google_vertex, id: "mistral-ocr-2505"}
  @wave <<82, 73, 70, 70, 0, 255>>
  @png <<137, 80, 78, 71, 13, 10, 26, 10, 255>>

  defmodule SpendProbe do
    @behaviour Budget.Adapter

    @impl true
    def reserve({owner, reply}, request, _timeout) do
      send(owner, {:media_hold, request})
      reply
    end

    @impl true
    def settle({owner, _}, id, outcome, _timeout) do
      send(owner, {:media_charge, id, outcome})
      :ok
    end
  end

  test "direct media refuses before HTTP when a shared monetary account declines" do
    {server, url} = serve()

    budget =
      Budget.new(adapter: {SpendProbe, {self(), {:deny, :unknown}}}, reservation_cents: 0.5)

    assert {:error,
            %Error{reason: {:usage_limit_exceeded, :budget_cents, {:retry_after_ms, :unknown}}}} =
             Media.speak(@speech, "one", [spend_budget: budget] ++ openai(url))

    assert_received {:media_hold, %{amount: 500_000}}
    assert MCPHTTPServer.journal(server) == []
  end

  test "media settles a measured price even when the decoded result exceeds its retention limit" do
    {server, url} = serve()
    budget = Budget.new(adapter: {SpendProbe, {self(), :ok}}, reservation_cents: 0.5)
    opts = [spend_budget: budget, price_per_unit_cents: 0.125, max_output_bytes: 1]

    assert {:error, %Error{reason: :output_limit, usage: usage}} =
             Media.speak(@speech, "é🌍", opts ++ openai(url))

    assert usage.accounting["cost"]["cents"] == 0.25
    assert_received {:media_hold, %{id: id, amount: 500_000}}
    assert_received {:media_charge, ^id, {:priced, 250_000}}
    assert length(MCPHTTPServer.journal(server)) == 1
  end

  test "an explicit free rate still requires a measured quantity for settlement" do
    {server, url} = serve()

    :ok =
      MCPHTTPServer.handler(server, fn _ -> json(200, %{"text" => "hello", "segments" => []}) end)

    budget = Budget.new(adapter: {SpendProbe, {self(), :ok}}, reservation_cents: 0.5)
    opts = [spend_budget: budget, price_per_unit_cents: 0] ++ openai(url)

    assert {:ok, result} = Media.transcribe(@transcription, {:binary, @wave, "audio/wav"}, opts)
    assert unit(result, "audio_input_milliseconds", nil, "unknown")
    assert result.usage.accounting["cost"]["availability"] == "unavailable"
    assert_received {:media_hold, %{id: id, amount: 500_000}}
    refute_received {:media_charge, ^id, _}

    :ok = MCPHTTPServer.handler(server, &reply/1)
    assert {:ok, result} = Media.speak(@speech, "one", opts)
    assert result.usage.accounting["cost"]["cents"] == 0
    assert_received {:media_hold, %{id: id, amount: 500_000}}
    assert_received {:media_charge, ^id, {:priced, 0}}
  end

  test "media tools inherit their account and reserve only their inner provider request" do
    {server, url} = serve()
    store = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
    budget = Budget.new(adapter: {SpendProbe, {self(), :ok}}, reservation_cents: 0.5)

    override =
      Budget.new(adapter: {SpendProbe, {self(), {:deny, :infinity}}}, reservation_cents: 0.9)

    tools =
      Media.tools(
        result_store: store,
        speak:
          [model: @speech, spend_budget: override, price_per_unit_cents: 0.125] ++ openai(url)
      )

    agent =
      ExAgent.new(
        model: %Test{script: [speech_call(), "done"]},
        tools: tools,
        spend_budget: budget
      )

    assert {:ok, %{output: "done"}} = ExAgent.run(agent, "speak")

    assert_received {:media_hold, %{id: id, request_id: "call_v2_" <> _, amount: 500_000}}
    assert_received {:media_charge, ^id, {:priced, 375_000}}
    refute_received {:media_hold, %{request_id: "call_v2_" <> _}}
    refute_received {:media_hold, %{amount: 900_000}}
    assert length(MCPHTTPServer.journal(server)) == 1
  end

  test "strict token limits refuse units-only media before provider IO" do
    {server, url} = serve()
    store = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
    tools = Media.tools(result_store: store, speak: [model: @speech] ++ openai(url))
    usage = %Usage{input_tokens: 1, output_tokens: 1}
    model = %Test{script: [speech_call(), "done"], usage: usage}
    agent = ExAgent.new(model: model, tools: tools)
    limits = %UsageLimits{request_limit: 3, output_tokens_limit: 1000}

    assert {:error,
            %RunError{
              reason:
                {:tool_execution_failed, "media_speak",
                 {:accounting_unavailable, "output", :normalized_only}}
            }} =
             ExAgent.run(agent, "speak", usage_limits: limits)

    assert MCPHTTPServer.journal(server) == []

    assert {:ok, %{output: "done"}} =
             ExAgent.run(agent, "speak", usage_limits: %{limits | accounting: :estimated})

    assert [_] = MCPHTTPServer.journal(server)
  end

  test "stock transcription, speech, image generation and OCR retain their own evidence" do
    {server, url} = serve()
    opts = openai(url)

    assert {:ok,
            %Transcription{text: "hello", duration_in_seconds: 1.234, segments: [segment]} =
              transcript} =
             Media.transcribe(@transcription, {:binary, @wave, "Audio/WAV"}, opts)

    assert segment == %{text: "hello", start_second: 0.0, end_second: 1.234}
    assert unit(transcript, "audio_input_milliseconds", 1234, "normalized")
    assert transcript.usage.input_tokens == nil
    assert transcript.usage.output_tokens == nil

    text = "é🌍"

    assert {:ok,
            %Speech{audio: @wave, media_type: "audio/wav", duration_in_seconds: nil} = speech} =
             Media.speak(@speech, text, openai(url, output_format: :wav))

    assert unit(speech, "input_characters", 2, "measured")
    assert unit(speech, "audio_output_milliseconds", nil, "unknown")

    assert {:ok, %Images{images: [%{data: @png, media_type: "image/png", url: nil}]} = image} =
             Media.generate_image(@image, "A tree", opts)

    assert unit(image, "output_images", 1, "measured")
    assert image.usage.input_tokens == nil

    assert {:ok, %OCR{markdown: "A page", pages: [%{index: 0, markdown: "A page"}]} = ocr} =
             Media.ocr(
               @ocr,
               {:base64, Base.encode64("%PDF-1.7 fixture"), "application/pdf"},
               vertex(url)
             )

    assert unit(ocr, "output_pages", 1, "measured")
    assert ocr.usage.input_tokens == nil

    assert [a, b, c, d] = MCPHTTPServer.journal(server)
    assert a.path == "/v1/audio/transcriptions"
    assert a.headers["content-type"] =~ "multipart/form-data"
    assert :binary.match(a.body, @wave) != :nomatch
    assert a.body =~ "audio/wav"

    assert {b.path, b.json["input"], b.json["response_format"]} ==
             {"/v1/audio/speech", text, "wav"}

    assert {c.path, c.json["prompt"]} == {"/v1/images/generations", "A tree"}
    assert d.path == "/vertex:rawPredict"

    assert d.json["document"]["document_url"] ==
             "data:application/pdf;base64," <> Base.encode64("%PDF-1.7 fixture")

    assert d.json["include_image_base64"] == false
  end

  test "zero duration from stock media is retained as a qualified measurement" do
    {server, url} = serve()
    :ok = MCPHTTPServer.handler(server, fn _ -> json(200, %{"text" => "", "duration" => 0.0}) end)

    assert {:ok, %Transcription{duration_in_seconds: duration} = transcript} =
             Media.transcribe(@transcription, {:binary, @wave, "audio/wav"}, openai(url))

    assert duration == 0.0
    assert unit(transcript, "audio_input_milliseconds", 0, "normalized")
  end

  test "buffered speech finalizes open RIFF and data lengths at the actual chunk offsets" do
    {server, url} = serve()

    fmt =
      <<"fmt ", 16::little-32, 1::little-16, 1::little-16, 24_000::little-32, 48_000::little-32,
        2::little-16, 16::little-16>>

    samples = <<37::little-signed-16, -24::little-signed-16>>
    # The ancillary chunk has an odd size and one byte of RIFF padding.
    chunks = fmt <> <<"JUNK", 3::little-32, "tag", 0>>

    open =
      <<"RIFF", 0xFFFFFFFF::little-32, "WAVE", chunks::binary, "data", 0xFFFFFFFF::little-32,
        samples::binary>>

    closed =
      <<"RIFF", byte_size(open) - 8::little-32, "WAVE", chunks::binary, "data",
        byte_size(samples)::little-32, samples::binary>>

    opts = openai(url, output_format: :wav)

    for {body, expected} <- [{open, closed}, {closed, closed}, {@wave, @wave}] do
      :ok =
        MCPHTTPServer.handler(server, fn _ -> {200, [{"content-type", "audio/wav"}], body} end)

      assert {:ok, %Speech{audio: ^expected}} = Media.speak(@speech, "hello", opts)
    end
  end

  test "input limits and an unquoted TPM bucket reject before dispatch" do
    test = self()

    opts =
      speech_transport(fn req ->
        send(test, {:speech_request, req.url.path})

        {req,
         Req.Response.new(status: 200, headers: [{"content-type", "audio/wav"}], body: @wave)}
      end)

    name = {:via, Registry, {ExAgent.Test.ReqTransport.Registry, make_ref()}}

    quota =
      start_supervised!(
        {RateLimiter, name: name, limits: %{"openai" => [tpm: 5]}, clock: fn -> 0 end}
      )

    assert {:error, %Error{reason: :input_limit}} =
             Media.transcribe(
               @transcription,
               {:base64, Base.encode64(@wave), "audio/wav"},
               [max_input_bytes: byte_size(@wave) - 1] ++ opts
             )

    assert {:error, %Error{reason: :invalid_input}} =
             Media.transcribe(@transcription, "a-local-path.wav", opts)

    assert_raise ArgumentError, ~r/:max_retries/, fn ->
      Media.speak(@speech, "frozen", openai("http://127.0.0.1:1", max_retries: 1))
    end

    assert {:error, %Error{reason: :token_estimate_required}} =
             Media.speak(@speech, "hello", [rate_limiter: quota] ++ opts)

    refute_received {:speech_request, _}
    admitted = [rate_limiter: quota, estimated_tokens: 5] ++ opts
    assert {:ok, %Speech{}} = Media.speak(@speech, "hello", admitted)

    assert {:error, %Error{reason: {:rate_limited, "openai", 60_000}}} =
             Media.speak(@speech, "hello", admitted)

    assert_received {:speech_request, "/v1/audio/speech"}
    refute_received {:speech_request, _}
  end

  test "postdecode overflow preserves usage and an ambiguous rejection is not retried" do
    {server, url} = serve()
    opts = openai(url)

    assert {:error, %Error{reason: :output_limit} = limited} =
             Media.speak(@speech, "hello", [max_output_bytes: 64] ++ opts)

    assert unit(limited, "input_characters", 5, "measured")

    MCPHTTPServer.handler(server, fn _ ->
      json(503, %{"error" => %{"message" => "raw payload"}})
    end)

    assert {:error, %Error{reason: :result_unconfirmed, status: 503} = failed} =
             Media.speak(@speech, "hello", opts)

    assert unit(failed, "input_characters", nil, "unknown")
    refute inspect(failed) =~ "raw payload"

    assert length(MCPHTTPServer.journal(server)) == 2
  end

  test "an unconfirmed speech tool contributes unknown units to known model usage" do
    {server, url} = serve()
    :ok = MCPHTTPServer.handler(server, fn _ -> json(503, %{"error" => "private"}) end)
    results = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
    model = %Test{script: [speech_call()], usage: %Usage{input_tokens: 1, output_tokens: 1}}
    agent = ExAgent.new(model: model, tools: [speaker(results, url)])

    units = %{
      "input_characters" => Usage.unavailable_unit(),
      "audio_output_milliseconds" => Usage.unavailable_unit()
    }

    assert {:error,
            %RunError{
              reason: {:tool_execution_failed, "media_speak", :result_unconfirmed},
              partial: partial
            }} = ExAgent.run(agent, "speak")

    assert partial.usage_status == :partial
    assert %Usage{input_tokens: 1, output_tokens: 1, units: ^units} = partial.usage

    returns = for message <- partial.new_messages, %ToolReturn{} = part <- message.parts, do: part
    assert [%ToolReturn{status: :unknown, usage: %Usage{units: ^units}}] = returns
    assert [%{path: "/v1/audio/speech"}] = MCPHTTPServer.journal(server)
  end

  test "a dispatched transport timeout remains unconfirmed and is not retried" do
    test = self()

    opts =
      speech_transport(fn req ->
        send(test, {:speech_request, req.url.path})
        {req, %Req.TransportError{reason: :timeout}}
      end)

    assert {:error, %Error{reason: :result_unconfirmed} = result} =
             Media.speak(@speech, "hello", opts)

    assert unit(result, "input_characters", nil, "unknown")
    assert_received {:speech_request, "/v1/audio/speech"}
    refute_received {:speech_request, _}
  end

  test "aborting a turn kills the media transport worker" do
    owner = self()

    adapter = fn _ ->
      send(owner, {:media_transport, self()})
      Process.sleep(:infinity)
    end

    transport = openai("http://127.0.0.1:1", req_http_options: [adapter: adapter])

    store = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
    [tool] = Media.tools(result_store: store, speak: [model: @speech] ++ transport)
    agent = ExAgent.new(model: %Test{script: [speech_call(), "done"]}, tools: [tool])
    server = start_supervised!({ExAgent.Server, agent: agent})

    assert {:ok, _} = ExAgent.Server.send_message(server, "speak")
    assert_receive {:media_transport, worker}, 4_000
    on_exit(fn -> Process.exit(worker, :kill) end)
    monitor = Process.monitor(worker)

    assert :ok = ExAgent.Server.abort(server)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 2_000
    refute worker in Task.Supervisor.children(ReqLLM.TaskSupervisor)
  end

  test "media tools prefer the run's quota to their configured fallback" do
    {server, url} = serve()
    store = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
    inherited = limiter(rpm: 1)
    fallback = limiter(rpm: 10)

    tools =
      Media.tools(
        result_store: store,
        speak: [model: @speech, rate_limiter: fallback] ++ openai(url)
      )

    agent =
      ExAgent.new(
        model: %Test{script: [speech_call(), "done"]},
        tools: tools,
        rate_limiter: inherited
      )

    assert {:ok, first} = ExAgent.run(agent, "speak")
    assert [%{"ref" => _}] = tool_returns(first)
    assert {:ok, second} = ExAgent.run(agent, "speak")
    assert ["The media request could not be admitted."] = tool_returns(second)
    assert length(MCPHTTPServer.journal(server)) == 1
  end

  test "HTTP 429 in a tool cools down its inherited model bucket without retrying" do
    {server, url} = serve()
    store = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
    quota = limiter(concurrency: 1)

    :ok =
      MCPHTTPServer.handler(server, fn _ ->
        {429, [{"retry-after", "7"}, {"content-type", "application/json"}], "{}"}
      end)

    agent =
      ExAgent.new(
        model: %Test{script: [speech_call(), "done"]},
        tools: [speaker(store, url)],
        rate_limiter: quota
      )

    assert {:ok, result} = ExAgent.run(agent, "speak")
    assert [message] = tool_returns(result)
    assert message =~ "ended without a deliverable"

    assert {:error, %Error{reason: {:rate_limited, "openai", 7_000}}} =
             Media.speak(@speech, "second", [rate_limiter: quota] ++ openai(url))

    assert [%{path: "/v1/audio/speech"}] = MCPHTTPServer.journal(server)
  end

  test "audio preprocessing is explicit, capability-aware and preserves the user part order" do
    {server, url} = serve()
    a = %{"type" => "text", "text" => "before"}
    b = %{"type" => "file", "data" => Base.encode64(@wave), "media_type" => "audio/wav"}
    c = %{"type" => "text", "text" => "after"}

    audio_model =
      ExAgent.Models.ReqLLM.new(
        model: %{
          provider: :google,
          id: "gemini-audio-fixture",
          modalities: %{input: [:text, :audio]}
        },
        api_key: "offline-only",
        base_url: url
      )

    assert {:ok, [^a, ^b, ^c], %{units: %{}}} =
             Media.preprocess_audio(audio_model, [a, b, c], @transcription, openai(url))

    assert {:error, %Error{reason: :input_limit}} =
             Media.preprocess_audio(
               %Test{},
               [b, b],
               @transcription,
               [max_clips: 1] ++ openai(url)
             )

    larger = %{b | "data" => Base.encode64(@wave <> "a")}

    assert {:error, %Error{reason: :input_limit}} =
             Media.preprocess_audio(
               %Test{},
               [b, larger],
               @transcription,
               [max_input_bytes: byte_size(@wave)] ++ openai(url)
             )

    assert MCPHTTPServer.journal(server) == []

    assert {:ok, [^a, %{"type" => "text", "text" => "Audio transcript:\nhello"}, ^c], usage} =
             Media.preprocess_audio(%Test{}, [a, b, c], @transcription, openai(url))

    assert usage.units["audio_input_milliseconds"]["value"] == 1234
    assert [%{path: "/v1/audio/transcriptions"}] = MCPHTTPServer.journal(server)
  end

  test "tools store only scoped references in history and preserve accounting on store failure" do
    {server, url} = serve()
    store = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
    tool = speaker(store, url)
    agent = ExAgent.new(model: %Test{script: [speech_call(), "done"]}, tools: [tool])

    assert {:ok, result} = ExAgent.run(agent, "send")
    assert unit(result, "input_characters", 3, "measured")

    assert [%{"ref" => ref, "bytes" => size} = reference] = tool_returns(result)
    assert map_size(reference) == 2 and size > byte_size(@wave)

    assert {:ok, %{"operation" => "speak", "result" => %{"audio" => encoded}}} =
             Media.fetch(store, result.run_id, ref)

    assert Base.decode64!(encoded) == @wave
    assert {:error, :expired} = Media.fetch(store, Run.new_id("other"), ref)

    tiny = {ResultStore.ETS, start_supervised!({ResultStore.ETS, max_bytes: 4}, id: :tiny)}
    assert {:ok, failed} = ExAgent.run(%{agent | tools: [speaker(tiny, url)]}, "send")
    assert unit(failed, "input_characters", 3, "measured")
    assert [text] = tool_returns(failed)
    assert text =~ "could not be retained"
    assert length(MCPHTTPServer.journal(server)) == 2
  end

  test "input tools use the authorized resolver and shared RPM covers scope-independent calls" do
    {server, url} = serve()
    store = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
    name = {:via, Registry, {ExAgent.Test.ReqTransport.Registry, make_ref()}}

    quota =
      start_supervised!(
        {RateLimiter, name: name, limits: %{"openai" => [rpm: 1]}, clock: fn -> 0 end}
      )

    owner = self()

    tools =
      Media.tools(
        result_store: store,
        transcribe: [model: @transcription, rate_limiter: quota] ++ openai(url),
        resolve_input: fn ctx, ref ->
          send(owner, {:resolved, ctx.run_id, ref})

          if ref == "authorized",
            do: {:ok, {:binary, @wave, "audio/wav"}},
            else: {:error, :missing}
        end
      )

    plan = fn ref ->
      %Test{script: [call("media_transcribe", %{"input_ref" => ref}), "done"]}
    end

    agent = ExAgent.new(model: plan.("missing"), tools: tools)
    assert {:ok, result} = ExAgent.run(agent, "transcribe")
    assert_received {:resolved, _, "missing"}
    assert [message] = tool_returns(result)
    assert message =~ "unavailable"
    assert MCPHTTPServer.journal(server) == []

    assert {:ok, %{run_id: run_id} = result} =
             ExAgent.run(%{agent | model: plan.("authorized")}, "transcribe")

    assert_received {:resolved, ^run_id, "authorized"}
    assert unit(result, "audio_input_milliseconds", 1234, "normalized")
    assert [%{"ref" => ref}] = tool_returns(result)
    assert {:ok, %{"result" => %{"text" => "hello"}}} = Media.fetch(store, run_id, ref)

    assert {:error, %Error{reason: {:rate_limited, "openai", 60_000}}} =
             Media.speak(@speech, "hello", [rate_limiter: quota] ++ openai(url))

    assert length(MCPHTTPServer.journal(server)) == 1
  end

  test "a streamed tool delivers a reference and contributes the same run usage" do
    {_server, url} = serve()
    store = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}

    agent =
      ExAgent.new(model: %Test{script: [speech_call(), "done"]}, tools: [speaker(store, url)])

    stream = ExAgent.run_stream(agent, "send") |> Enum.to_list()

    assert {:result, result} = List.last(stream)
    assert unit(result, "input_characters", 3, "measured")
    assert [%{"ref" => ref}] = tool_returns(result)
    assert {:ok, %{"operation" => "speak"}} = Media.fetch(store, result.run_id, ref)
  end

  for backend <- [:ets, :postgres, :segments] do
    @backend backend
    if backend != :ets, do: @tag(:postgres)

    test "C7 #{@backend}: media units and reference survive another tool's approval without replay" do
      {server, url} = serve()
      results = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
      config = continuation(@backend)
      review = Tool.new(name: "review", requires_approval: true, call: fn _, _ -> "reviewed" end)

      agent =
        ExAgent.new(
          model: %Test{script: [speech_call(), call("review", %{}), "done"]},
          tools: [speaker(results, url), review]
        )

      options = [continuation: config]
      assert {:ok, %{status: :paused} = paused} = ExAgent.run(agent, "send", options)
      assert [%{"ref" => ref}] = tool_returns(paused)
      assert unit(paused, "input_characters", 3, "measured")
      assert {:ok, %{"operation" => "speak"}} = Media.fetch(results, paused.run_id, ref)
      assert {:ok, saved} = Store.load_record(config.store, :agent, config.id)
      assert saved["snapshot"]["usage"]["units"] == paused.usage.units
      assert {:ok, [pending]} = Continuation.pending(config.store, config.id)

      assert {:ok, %{continuation: ready}} =
               Continuation.decide(config.store, pending, :approve,
                 actor: :host,
                 authorize: fn :host, :approve, _ -> {:ok, "human"} end
               )

      assert {:ok, %{output: "done"} = result} = ExAgent.resume(agent, ready, options)
      assert result.run_id == paused.run_id
      assert unit(result, "input_characters", 3, "measured")
      assert length(MCPHTTPServer.journal(server)) == 1
    end
  end

  test "C7 keeps an ambiguous media request as an unresolved effect" do
    {server, url} = serve()
    :ok = MCPHTTPServer.handler(server, fn _ -> :disconnect end)
    results = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
    config = continuation(:ets)

    agent =
      ExAgent.new(model: %Test{script: [speech_call(), "done"]}, tools: [speaker(results, url)])

    assert {:error,
            %ExAgent.RunError{
              reason: {:tool_execution_failed, "media_speak", :result_unconfirmed}
            }} =
             ExAgent.run(agent, "send", continuation: config)

    assert {:ok, %{status: :uncertain, effects: effects}} =
             Continuation.get(config.store, config.id)

    assert [%{kind: :tool, status: :unknown, state: :uncertain}] =
             Enum.filter(effects, &(&1.kind == :tool))

    assert length(MCPHTTPServer.journal(server)) == 1
  end

  test "C7 leaves a billed image request unconfirmed on a stock response error with HTTP 503" do
    {server, url} = serve()
    :ok = MCPHTTPServer.handler(server, fn _ -> json(503, %{"error" => "private"}) end)
    results = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
    config = continuation(:ets)

    # Stock provider decoders can return API.Response or wrap it in API.Request.
    # Deliver the unwrapped public error to exercise that boundary too.
    provider_error = fn request ->
      Req.Request.prepend_response_steps(request,
        fixture: fn {request, %Req.Response{status: status, body: body}} ->
          Req.Request.halt(
            request,
            ReqLLM.Error.API.Response.exception(status: status, response_body: body)
          )
        end
      )
    end

    tools =
      Media.tools(
        result_store: results,
        generate_image:
          [model: @image] ++ openai(url, req_http_options: [plugins: [provider_error]])
      )

    agent =
      ExAgent.new(
        model: %Test{script: [call("media_generate_image", %{"prompt" => "one"}), "done"]},
        tools: tools
      )

    assert {:error, %RunError{reason: {:tool_execution_failed, "media_generate_image", reason}}} =
             ExAgent.run(agent, "draw", continuation: config)

    assert reason == :result_unconfirmed

    assert {:ok, %{status: :uncertain, effects: effects}} =
             Continuation.get(config.store, config.id)

    assert [%{kind: :tool, status: :unknown, state: :uncertain}] =
             Enum.filter(effects, &(&1.kind == :tool))

    assert [%{path: "/v1/images/generations"}] = MCPHTTPServer.journal(server)
  end

  for workflow <- [Composition, Flow] do
    @workflow workflow

    test "#{inspect(@workflow)} certifies media usage in the leaf and the root" do
      {server, url} = serve()
      results = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
      config = continuation(:ets)

      agent =
        ExAgent.new(model: %Test{script: [speech_call(), "done"]}, tools: [speaker(results, url)])

      step =
        config
        |> Map.take([:definition, :policy, :model_ref, :model_codec])
        |> Map.merge(%{id: "step", agent: agent, output_ref: %{"id" => "text", "version" => "1"}})

      definition = [id: "media", version: "1", steps: [step]]
      definition = if @workflow == Flow, do: [kind: :parallel] ++ definition, else: definition
      workflow = @workflow.new(definition)
      root = Map.take(config, [:store, :id, :durability, :expires_at, :lease_ms, :policy])
      assert {:ok, result} = @workflow.run(workflow, "send", continuation: root)
      assert unit(result, "input_characters", 3, "measured")
      assert {:ok, restored} = @workflow.resume(workflow, result.continuation, continuation: root)
      assert restored.usage == result.usage
      assert length(MCPHTTPServer.journal(server)) == 1
    end
  end

  defp continuation(backend) do
    {store, durability} = continuation_store(backend)

    %{
      store: store,
      id: "media",
      durability: durability,
      expires_at: nil,
      lease_ms: 60_000,
      definition: %{"id" => "media", "version" => "1"},
      policy: %{"id" => "review", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end

  defp continuation_store(:ets) do
    name = __MODULE__.Snapshots
    start_supervised!({Store.ETS, name: name})
    {Store.scoped({Store.ETS, name}, "media"), :ephemeral}
  end

  defp continuation_store(:postgres),
    do: {Store.scoped({Store.Postgres, ExAgent.TestRepo}, Run.new_id("media")), :durable}

  defp continuation_store(:segments) do
    repo = ExAgent.TestRepo
    table = Run.new_id("media") |> String.replace("-", "_")
    :ok = Store.Postgres.migrate(repo, table)

    for stmt <- Store.Postgres.migration_sql(:up, version: 3, table: table),
        do: repo.query!(stmt, [], log: false)

    on_exit(fn ->
      for version <- [4, 2, 1],
          stmt <- Store.Postgres.migration_sql(:down, version: version, table: table),
          do: repo.query!(stmt, [], log: false)
    end)

    {Store.scoped({Store.Postgres, {repo, table: table, segments: true}}, "media"), :durable}
  end

  defp speaker(store, url),
    do: hd(Media.tools(result_store: store, speak: [model: @speech] ++ openai(url)))

  defp speech_call, do: call("media_speak", %{"text" => "one"})

  defp call(name, args),
    do: {:tool_calls, [%ToolCall{tool_name: name, tool_call_id: name, args: args}]}

  defp tool_returns(result) do
    for message <- result.new_messages || [],
        %ExAgent.Message.Part.ToolReturn{content: c} <- message.parts,
        do: c
  end

  defp openai(url, opts \\ []),
    do: [req_llm: [api_key: "offline-only", base_url: url <> "/v1"] ++ opts]

  defp speech_transport(callback) do
    openai("http://127.0.0.1:1", req_http_options: [adapter: ReqTransport.bind(callback)])
  end

  defp limiter(limits) do
    name = {:via, Registry, {ReqTransport.Registry, make_ref()}}

    start_supervised!(
      {RateLimiter, name: name, limits: %{"openai" => limits}, clock: fn -> 0 end},
      id: name
    )
  end

  defp vertex(url),
    do: [
      req_llm: [
        provider_options: [
          access_token: "offline-only",
          project_id: "fixture",
          region: "us-central1"
        ],
        req_http_options: [url: url <> "/vertex:rawPredict"]
      ]
    ]

  defp serve do
    server = start_supervised!({MCPHTTPServer, owner: self(), handler: &reply/1})
    {server, String.replace_suffix(MCPHTTPServer.url(server), "/mcp", "")}
  end

  defp reply(%{path: "/v1/audio/transcriptions"}),
    do:
      json(200, %{
        "text" => "hello",
        "language" => "en",
        "duration" => 1.234,
        "segments" => [%{"text" => "hello", "start" => 0.0, "end" => 1.234}]
      })

  defp reply(%{path: "/v1/audio/speech"}), do: {200, [{"content-type", "audio/wav"}], @wave}

  defp reply(%{path: "/v1/images/generations"}),
    do: json(200, %{"created" => 1, "data" => [%{"b64_json" => Base.encode64(@png)}]})

  defp reply(%{path: "/vertex:rawPredict"}),
    do: json(200, %{"pages" => [%{"index" => 0, "markdown" => "A page"}]})

  defp json(status, data),
    do: {status, [{"content-type", "application/json"}], Jason.encode!(data)}

  defp unit(%{usage: usage}, key, value, quality) do
    availability = if is_nil(value), do: "unavailable", else: "available"
    usage.units[key] == %{"value" => value, "quality" => quality, "availability" => availability}
  end
end
