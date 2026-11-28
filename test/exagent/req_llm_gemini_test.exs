defmodule ExAgent.ReqLLMGeminiTest do
  # K7.5 (Gemini) on stock ReqLLM, offline. Every wire body follows Google's
  # published generateContent and streamGenerateContent (`alt=sse`) formats as
  # stock 1.31 decodes them; a loopback HTTP fixture serves them buffered,
  # streamed one chunk per frame, or fragmented into one-codepoint text deltas
  # split across HTTP chunks.
  use ExUnit.Case, async: false
  # Stock's stream server crashes (logged) on a non-object `args`; the run still fails closed.
  @moduletag :capture_log
  alias ExAgent.{Continuation, Handoff, Message, Model, ModelRequestParameters, ModelSettings}
  alias ExAgent.{Event, Permissions, PubSub, RequestError, Server, Store, Tool}
  alias ExAgent.Continuation.{Frame, Record}
  alias ExAgent.Message.Part
  alias ExAgent.Message.Part.User
  alias ExAgent.Models.Fallback
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Models.ReqLLM, as: Adapter
  alias ExAgent.Test.{MCPHTTPServer, NamedModel, WAV}

  @modes [:buffered, :stream, :fragmented]
  @model_id "gemini-3.5-flash-lite"
  @audio_mimes ~w(
    audio/wav audio/mp3 audio/aiff audio/aac audio/ogg audio/flac audio/mpeg
    audio/m4a audio/l16 audio/opus audio/alaw audio/mulaw audio/webm
  )
  @audio_limit 1_048_576
  @pdf_uri "https://generativelanguage.googleapis.com/v1beta/files/private-fixture-pdf"
  @pdf_reference %{
    "type" => "file_reference",
    "version" => 1,
    "provider" => "google",
    "file_id" => @pdf_uri,
    "media_type" => "application/pdf",
    "size_bytes" => 40_000_000
  }
  @empty %{"type" => "object", "properties" => %{}, "additionalProperties" => false}
  @object %{
    "type" => "object",
    "properties" => %{"value" => %{"type" => "integer"}},
    "required" => ["value"],
    "additionalProperties" => false
  }
  # Gemini sends `args` as a JSON value, so a truncated object cannot reach the
  # wire; every other R1.2 envelope can.
  @invalid [
    "[]",
    "[{}]",
    "null",
    "\"text\"",
    "1",
    "true",
    "{}",
    "{\"arguments\":[]}",
    "{\"other\":{}}",
    "{\"arguments\":{},\"extra\":1}",
    "{\"arguments\":null}"
  ]
  @signature "CiIBVKhc7vX+/thought==é"
  @dummy Base.encode64("skip_thought_signature_validator")

  defmodule Answer do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:value, :integer)
    end

    def changeset(data, attrs), do: data |> cast(attrs, [:value]) |> validate_required([:value])
  end

  defmodule SelectReferenceModel do
    use ExAgent.Capability
    defstruct [:model]

    @impl true
    def before_model_request(cap, request, _ctx), do: {:ok, %{request | model: cap.model}}
  end

  # --- fixtures ---------------------------------------------------------------

  defp model(url, opts \\ []) do
    Adapter.new(
      [
        model: "google:" <> @model_id,
        base_url: url <> "/v1beta",
        api_key: "synthetic",
        total_timeout: 8000,
        http_options: [receive_timeout: 5000]
      ]
      |> Keyword.merge(opts)
    )
  end

  defp tool(schema \\ @object, name \\ "effect") do
    owner = self()

    Tool.new(
      name: name,
      description: "Synthetic effect",
      parameters_json_schema: schema,
      call: fn ctx, args ->
        send(owner, {:effect, ctx.tool_call_id, args})
        %{"done" => true}
      end
    )
  end

  # A Gemini candidate: thought parts (`{text, signature | nil}`), text with an
  # optional signature, function calls and `finish` (a finishReason or nil).
  defp turn(fields) do
    Map.merge(
      %{thinking: [], text: nil, text_signature: nil, calls: [], raw: nil, finish: "STOP"},
      Map.new(fields)
    )
  end

  defp call(arguments, fields \\ []),
    do:
      Map.merge(%{id: nil, name: "effect", arguments: arguments, signature: nil}, Map.new(fields))

  defp final(text \\ "done"), do: turn(text: text)

  defp serve(mode, turns) do
    owner = self()
    queue = start_supervised!({Agent, fn -> turns end}, id: make_ref())

    handler = fn request ->
      send(owner, {:wire, request.path, request.json, request.headers})
      turn = Agent.get_and_update(queue, fn [next | rest] -> {next, rest} end)
      render(mode, turn)
    end

    server = start_supervised!({MCPHTTPServer, owner: owner, handler: handler}, id: make_ref())
    String.replace_suffix(MCPHTTPServer.url(server), "/mcp", "")
  end

  defp run(agent, mode, opts \\ []),
    do: ExAgent.run(agent, "go", Keyword.put(opts, :stream_text, mode != :buffered))

  test "Google RetryInfo on a quota error sets the shared cooldown without exporting the body" do
    key = "google"
    clock = :atomics.new(1, [])
    owner = self()

    start_supervised!(
      {ExAgent.RateLimiter,
       name: __MODULE__,
       limits: %{key => [concurrency: 1]},
       clock: fn -> :atomics.get(clock, 1) end}
    )

    handler = fn _ ->
      send(owner, :quota_wire)

      body = %{
        "error" => %{
          "code" => 429,
          "message" => "private fixture message",
          "details" => [
            %{"@type" => "type.googleapis.com/google.rpc.RetryInfo", "retryDelay" => "30.000001s"}
          ]
        }
      }

      if :atomics.get(clock, 1) == 0 do
        {429, [{"content-type", "application/json"}], Jason.encode!(body)}
      else
        {503, [{"content-type", "application/json"}, {"retry-after", "5"}],
         Jason.encode!(%{"error" => %{"code" => 503, "message" => "busy"}})}
      end
    end

    server = start_supervised!({MCPHTTPServer, owner: owner, handler: handler})
    url = String.replace_suffix(MCPHTTPServer.url(server), "/mcp", "")
    agent = ExAgent.new(model: model(url), rate_limiter: __MODULE__)

    assert {:error,
            %{
              reason:
                {:model_request_failed, %RequestError{status: 429, retry_after_ms: 30_001} = e}
            }} = ExAgent.run(agent, "go")

    refute inspect(e) =~ "private fixture"
    assert_receive :quota_wire

    assert {:error, %{reason: {:rate_limited, ^key, 30_001}, partial: %{request_count: 0}}} =
             ExAgent.run(agent, "go", deadline: System.monotonic_time(:millisecond) + 5000)

    refute_received :quota_wire

    :atomics.put(clock, 1, 30_001)

    assert {:error,
            %{reason: {:model_request_failed, %RequestError{status: 503, retry_after_ms: 5000}}}} =
             ExAgent.run(agent, "go", stream_text: true)

    assert_receive :quota_wire

    assert {:error, %{reason: {:rate_limited, ^key, 5000}, partial: %{request_count: 0}}} =
             ExAgent.run(agent, "go", deadline: System.monotonic_time(:millisecond) + 1000)

    refute_received :quota_wire
  end

  defp render(:buffered, turn),
    do: {200, [{"content-type", "application/json"}], Jason.encode!(body(turn, parts(turn)))}

  defp render(mode, turn) do
    pieces = if mode == :fragmented, do: &String.codepoints/1, else: &List.wrap/1
    events = Enum.map(chunks(turn, pieces), &"data: #{Jason.encode!(&1)}\r\n\r\n")

    if mode == :stream do
      {200, [{"content-type", "text/event-stream"}], Enum.join(events)}
    else
      # Each SSE frame also arrives split across two HTTP chunks.
      {:stream, Enum.flat_map(events, &halves/1), :done}
    end
  end

  defp halves(bytes) do
    half = div(byte_size(bytes), 2)
    [binary_part(bytes, 0, half), binary_part(bytes, half, byte_size(bytes) - half)]
  end

  defp signed(part, nil), do: part
  defp signed(part, signature), do: Map.put(part, "thoughtSignature", signature)

  defp function_call(call) do
    args =
      case Jason.decode(call.arguments) do
        {:ok, value} -> value
      end

    function = if call.id, do: %{"id" => call.id}, else: %{}

    signed(
      %{"functionCall" => Map.merge(function, %{"name" => call.name, "args" => args})},
      call.signature
    )
  end

  # https://ai.google.dev/api/generate-content#v1beta.GenerateContentResponse
  defp parts(%{raw: raw}) when is_list(raw), do: raw

  defp parts(turn) do
    Enum.map(turn.thinking, fn {text, signature} ->
      signed(%{"text" => text, "thought" => true}, signature)
    end) ++
      if(turn.text, do: [signed(%{"text" => turn.text}, turn.text_signature)], else: []) ++
      Enum.map(turn.calls, &function_call/1)
  end

  defp body(turn, parts, finish? \\ true) do
    candidate = %{"content" => %{"role" => "model", "parts" => parts}, "index" => 0}

    candidate =
      if finish? and turn.finish,
        do: Map.put(candidate, "finishReason", turn.finish),
        else: candidate

    base = %{"candidates" => [candidate], "modelVersion" => @model_id, "responseId" => "fixture"}

    case Map.get(turn, :usage, %{
           "promptTokenCount" => 11,
           "candidatesTokenCount" => 7,
           "totalTokenCount" => 18
         }) do
      :none -> base
      usage when finish? -> Map.put(base, "usageMetadata", usage)
      _ -> base
    end
  end

  # One chunk per part (text and thoughts split into pieces, the signature on
  # the last piece) and a final chunk with the finish reason and usage.
  defp chunks(%{raw: raw} = turn, pieces) when is_list(raw) do
    parts =
      Enum.flat_map(raw, fn
        %{"text" => text} = part ->
          signature = part["thoughtSignature"]
          plain = Map.delete(part, "thoughtSignature")
          texted(text, pieces, &Map.put(plain, "text", &1), signature)

        part ->
          [[part]]
      end)

    Enum.map(parts, &body(turn, &1, false)) ++ [body(turn, [], true)]
  end

  defp chunks(turn, pieces) do
    thought =
      Enum.flat_map(turn.thinking, fn {text, signature} ->
        texted(text, pieces, fn piece -> %{"text" => piece, "thought" => true} end, signature)
      end)

    text =
      if turn.text,
        do: texted(turn.text, pieces, &%{"text" => &1}, turn.text_signature),
        else: []

    calls = Enum.map(turn.calls, &[function_call(&1)])
    body = Enum.map(thought ++ text ++ calls, &body(turn, &1, false))
    body ++ [body(turn, [], true)]
  end

  defp texted(text, pieces, part, signature) do
    split = pieces.(text)
    last = length(split) - 1

    split
    |> Enum.with_index()
    |> Enum.map(fn {piece, index} ->
      [if(index == last, do: signed(part.(piece), signature), else: part.(piece))]
    end)
  end

  defp requests do
    receive do
      {:wire, path, json, headers} -> [{path, json, headers} | requests()]
    after
      0 -> []
    end
  end

  defp prompt, do: Message.new_request([%Part.User{content: "go"}])

  defp model_parts(body, role \\ "model"),
    do: for(%{"role" => ^role, "parts" => parts} <- body["contents"], part <- parts, do: part)

  @tag :job_notice
  test "gemini: a restored job notice stays an unprivileged turn input" do
    notice = %Part.JobNotice{
      job_id: "job_fixture",
      tool_name: ~s(lookup "résumé"),
      status: :failed
    }

    text = Part.JobNotice.text(notice)
    url = serve(:buffered, [final("Observed"), final("Continued")])
    agent = ExAgent.new(model: model(url))
    server = start_supervised!({ExAgent.Server, agent: agent})
    assert {:ok, %{output: "Observed", messages: messages}} = ExAgent.Server.chat(server, notice)

    assert {:ok, [%Message.Request{parts: [^notice]}, %Message.Response{}] = restored} =
             messages |> Message.to_json() |> Message.from_json()

    assert {:ok, %{output: "Continued"}} =
             ExAgent.run(agent, "Carry on", message_history: restored)

    assert [{_, first, _}, {_, replay, _}] = requests()
    wire = %{"role" => "user", "parts" => [%{"text" => text}]}
    assert first["contents"] == [wire]
    assert [^wire, %{"role" => "model"}, %{"role" => "user"}] = replay["contents"]
    refute first["systemInstruction"]
    refute replay["systemInstruction"]
  end

  defp params(tools \\ [tool()]), do: %ModelRequestParameters{function_tools: tools}

  defp observe_requests do
    owner = self()
    handler = "gemini-usage-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler,
      [[:exagent, :model, :request, :stop], [:exagent, :model, :request, :exception]],
      fn [_, _, _, kind], measurements, metadata, _ ->
        send(owner, {:request, kind, Map.delete(measurements, :duration), metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp accounting(result), do: List.last(result.messages).usage.accounting

  # --- Provider file references -----------------------------------------------

  for mode <- [:buffered, :stream] do
    @file_reference_mode mode
    @tag :file_reference
    test "gemini #{mode}: the stock encoder accepts a hosted PDF reference" do
      url = serve(@file_reference_mode, [final("read"), final("read again")])
      agent = ExAgent.new(model: model(url))
      stream? = @file_reference_mode == :stream
      reference = %{@pdf_reference | "media_type" => "Application/PDF"}

      assert {:ok, %{output: "read", messages: history}} =
               ExAgent.run(agent, [reference],
                 stream_text: stream?,
                 max_history_bytes: 8192
               )

      assert [%Message.Request{parts: [%Part.User{content: [@pdf_reference]}]} | _] = history
      assert {:ok, ^history} = history |> Message.to_json() |> Message.from_json()

      assert {:ok, %{output: "read again"}} =
               ExAgent.run(agent, "Read the same document.",
                 message_history: history,
                 stream_text: stream?,
                 max_history_bytes: 8192
               )

      assert [{_, first, _}, {_, second, _}] = requests()

      assert model_parts(first, "user") == [pdf_wire()]
      assert model_parts(second, "user") == [pdf_wire(), %{"text" => "Read the same document."}]
    end
  end

  @tag :file_reference
  test "direct model dispatch canonicalizes atom labels in a projected reference" do
    gemini = model(serve(:buffered, [final("read")]))

    reference = %{
      type: :file_reference,
      version: 1,
      provider: :google,
      file_id: @pdf_uri,
      media_type: "application/PDF",
      size_bytes: 40_000_000
    }

    history = [Message.new_request([%User{content: [reference]}])]

    assert {:ok, %Message.Response{}, ^gemini} =
             Model.request(gemini, history, %ModelSettings{}, %ModelRequestParameters{})

    assert [{_, request, _}] = requests()
    assert model_parts(request, "user") == [pdf_wire()]
  end

  @tag :file_reference
  test "file references are versioned and spend the retained metadata budget" do
    agent = ExAgent.new(model: model(serve(:buffered, [])))
    assert User.file_reference(:google, @pdf_uri, "application/pdf", 40_000_000) == @pdf_reference
    assert User.file_reference(:google, @pdf_uri, "Application/PDF", 40_000_000) == @pdf_reference

    atoms = %{@pdf_reference | "type" => :file_reference, "provider" => :google}
    assert {:ok, [@pdf_reference]} = User.normalize_content([atoms])

    for bad <- [
          %{@pdf_reference | "version" => 2},
          %{@pdf_reference | "provider" => nil},
          %{@pdf_reference | "file_id" => "private\nURI"},
          %{@pdf_reference | "media_type" => "invalid"},
          %{@pdf_reference | "media_type" => "application/PDF; charset=utf-8"},
          %{@pdf_reference | "size_bytes" => 0},
          %{@pdf_reference | "size_bytes" => 9_007_199_254_740_992},
          Map.put(@pdf_reference, "data", "cGRm"),
          Map.put(@pdf_reference, :provider, :google),
          %{"type" => "file", "file_id" => @pdf_uri}
        ] do
      assert {:error, %{reason: {:invalid_prompt_part, 1}, partial: %{request_count: 0}}} =
               ExAgent.run(agent, [%{"type" => "text", "text" => "Read it."}, bad])
    end

    history = [Message.new_request([%User{content: [@pdf_reference]}])]

    for {prompt, options} <- [{[@pdf_reference], []}, {"Read it.", [message_history: history]}] do
      assert {:error,
              %{
                reason: {:retention_limit_exceeded, %{boundary: :input, bytes: bytes, limit: 64}},
                partial: %{request_count: 0}
              }} = ExAgent.run(agent, prompt, [{:max_history_bytes, 64} | options])

      assert bytes < @pdf_reference["size_bytes"]
    end

    assert [] = requests()
  end

  @tag :file_reference
  test "custom adapters normalize MIME declarations for their own system in both modes" do
    pairs = [{"google", "application/pdf"}]
    default = Model.profile(%TestModel{})
    profile = %{default | file_references: [{"google", "Application/PDF"}]}
    owner = self()

    google = %NamedModel{
      provider: "google",
      profile: profile,
      script: [
        fn messages, _ ->
          send(owner, {:custom_reference, messages})
          "read by custom adapter"
        end
      ]
    }

    gemini = model(serve(:buffered, []))
    group = Fallback.new(models: [google, Fallback.new(models: [gemini, google])])
    undeclared = %{google | profile: nil}
    incompatible = Fallback.new(models: [google, Fallback.new(models: [gemini, undeclared])])

    for stream? <- [false, true] do
      for selected <- [google, group] do
        assert {:ok, %{output: "read by custom adapter", request_count: 1}} =
                 ExAgent.run(ExAgent.new(model: selected), [@pdf_reference], stream_text: stream?)

        assert_received {:custom_reference,
                         [%Message.Request{parts: [%User{content: [@pdf_reference]}]}]}
      end

      for {selected, reason} <- [
            {incompatible, {:unsupported, :file_reference}},
            {%{google | provider: "other"}, :file_reference_provider_mismatch}
          ] do
        assert {:error,
                %{
                  reason: {:model_request_failed, %RequestError{reason: ^reason}},
                  partial: %{request_count: 0}
                }} =
                 ExAgent.run(ExAgent.new(model: selected), [@pdf_reference], stream_text: stream?)

        refute_received {:custom_reference, _}
      end
    end

    assert Model.profile(google).file_references == pairs
    assert Model.profile(gemini).file_references == pairs
    assert Model.profile(group).file_references == pairs
    assert Model.profile(incompatible).file_references == []

    history = [Message.new_request([%User{content: [@pdf_reference]}])]
    params = %ModelRequestParameters{}
    assert :ok = Model.validate_resume(group, history, nil, params)

    assert {:error, %RequestError{reason: {:unsupported, :file_reference}}} =
             Model.validate_resume(incompatible, history, nil, params)

    assert [] = requests()
  end

  @tag :file_reference
  test "TestModel admits only declared MIME types for test references" do
    pdf = User.file_reference(:test, "files/fixture", "application/pdf", 17)
    default = Model.profile(%TestModel{})
    profile = %{default | file_references: [{"test", "APPLICATION/Pdf"}]}
    agent = ExAgent.new(model: %TestModel{label: "read", profile: profile})

    assert {:ok, %{output: "read", request_count: 1}} =
             ExAgent.run(agent, [pdf], stream_text: true)

    for {candidate, prompt} <- [
          {%TestModel{}, [pdf]},
          {agent.model, [pdf, %{pdf | "media_type" => "text/plain"}]}
        ] do
      assert {:error,
              %{
                reason:
                  {:model_request_failed, %RequestError{reason: {:unsupported, :file_reference}}},
                partial: %{request_count: 0}
              }} = ExAgent.run(ExAgent.new(model: candidate), prompt)
    end
  end

  @tag :file_reference
  test "file reference construction names the invalid field" do
    for {args, field} <- [
          {["bad provider", @pdf_uri, "application/pdf", 1], :provider},
          {[:google, "", "application/pdf", 1], :file_id},
          {[:google, @pdf_uri, "application/pdf; charset=utf-8", 1], :media_type},
          {[:google, @pdf_uri, "application/pdf", 0], :size_bytes}
        ] do
      assert_raise ArgumentError, ~r/#{inspect(field)}/, fn ->
        apply(User, :file_reference, args)
      end
    end
  end

  @tag :file_reference
  test "file references reject the effective provider and mixed Fallback trees before dispatch" do
    url = serve(:buffered, [])
    gemini = model(url)
    other = Adapter.new(model: "openai:gpt-6-luna", base_url: url <> "/v1", api_key: "synthetic")
    mixed = Fallback.new(models: [gemini, Fallback.new(models: [gemini, other])])
    mismatch = :file_reference_provider_mismatch

    for {candidate, index} <- [{other, 0}, {mixed, 2}], streamed? <- [false, true] do
      agent = ExAgent.new(model: gemini, capabilities: [%SelectReferenceModel{model: candidate}])

      assert {:error,
              %{
                reason: {:model_request_failed, %RequestError{reason: ^mismatch} = error},
                partial: %{request_count: 0}
              }} = ExAgent.run(agent, [@pdf_reference], stream_text: streamed?)

      assert Map.get(error, :details) == %{leaf_index: index, provider: "openai"}
    end

    history = [Message.new_request([%User{content: [@pdf_reference]}])]
    params = %ModelRequestParameters{}

    for candidate <- [other, mixed] do
      assert {:error, %RequestError{reason: ^mismatch}} =
               Model.request(candidate, history, %ModelSettings{}, params)

      assert [{:error, %RequestError{reason: ^mismatch}}] =
               candidate
               |> Model.request_stream(history, %ModelSettings{}, params)
               |> Enum.to_list()

      assert {:error, %RequestError{reason: ^mismatch}} =
               Model.validate_resume(candidate, history, %ModelSettings{}, params)
    end

    assert {:error, %RequestError{reason: ^mismatch} = error} =
             Fallback.request(mixed, history, %ModelSettings{}, params)

    assert Map.get(error, :details) == %{leaf_index: 2, provider: "openai"}
    assert [] = requests()
  end

  @tag :file_reference
  test "a same-provider reference still requires a qualified profile, input modality and MIME" do
    url = serve(:buffered, [])
    gemini = model(url)
    {:ok, resolved} = ReqLLM.model(gemini.model)
    no_pdf = %{gemini | model: %{resolved | modalities: %{input: [:text], output: [:text]}}}

    for {candidate, reference} <- [
          {model(url, profile: :text_v1), @pdf_reference},
          {no_pdf, @pdf_reference},
          {gemini, %{@pdf_reference | "media_type" => "audio/wav"}}
        ] do
      assert {:error,
              %{
                reason:
                  {:model_request_failed, %RequestError{reason: {:unsupported, :file_reference}}},
                partial: %{request_count: 0}
              }} = ExAgent.run(ExAgent.new(model: candidate), [reference])
    end

    assert [] = requests()
  end

  @tag :file_reference
  test "a same-provider Fallback sends the reference and exported events redact it" do
    gemini = model(serve(:buffered, [final("read")]))
    fallback = Fallback.new(models: [gemini, Fallback.new(models: [gemini])])
    agent = ExAgent.new(model: fallback)

    server = start_supervised!({Server, agent: agent, pubsub: :local})
    assert {:ok, %{agent_id: id, namespace: ns}} = Server.health(server)
    :ok = PubSub.subscribe(PubSub.normalize(:local), Event.agent_topic(id, ns))

    assert {:ok, %{output: "read", request_count: 1}} = Server.chat(server, [@pdf_reference])
    assert_received {:exagent_event, %Event{type: :run_started} = started}
    assert_received {:exagent_event, %Event{type: :run_finished} = finished}

    for event <- [started, finished] do
      assert Jason.encode!(event) =~ @pdf_uri
      refute Jason.encode!(Event.strip_content(event)) =~ @pdf_uri
    end

    assert [%{"parts" => []}] =
             ExAgent.Observability.OpenTelemetry.prompt_messages([@pdf_reference])

    assert [{_, request, _}] = requests()
    assert model_parts(request, "user") == [pdf_wire()]
  end

  @tag :file_reference
  test "a handoff forwards only explicitly granted file references that fit the view" do
    for {options, forwarded?} <- [
          {[share_images: true, share_audio: true], false},
          {[share_file_references: true, max_history_bytes: 256], false},
          {[share_file_references: true], true}
        ] do
      gemini = model(serve(:buffered, [route_pdf(), final("read")]))
      agent = pdf_router(gemini, ExAgent.new(model: gemini), options)

      assert {:ok, %{output: "read", handoff_target: "pdf", request_count: 2}} =
               ExAgent.run(agent, [@pdf_reference])

      assert [{_, first, _}, {_, second, _}] = requests()
      assert model_parts(first, "user") == [pdf_wire()]
      assert [text | parts] = model_parts(second, "user")
      assert text["text"] =~ "[file attachment]"
      refute text["text"] =~ @pdf_uri
      assert parts == if(forwarded?, do: [pdf_wire()], else: [])
    end
  end

  @tag :file_reference
  test "an authorized handoff checks a model substituted by the destination's hook" do
    url = serve(:buffered, [route_pdf()])
    gemini = model(url)
    other = Adapter.new(model: "openai:gpt-6-luna", base_url: url <> "/v1", api_key: "synthetic")
    target = ExAgent.new(model: gemini, capabilities: [%SelectReferenceModel{model: other}])
    agent = pdf_router(gemini, target, share_file_references: true)

    assert {:error,
            %{
              reason:
                {:model_request_failed, %RequestError{reason: :file_reference_provider_mismatch}},
              partial: %{request_count: 1}
            }} = ExAgent.run(agent, [@pdf_reference])

    assert [{_, first, _}] = requests()
    assert model_parts(first, "user") == [pdf_wire()]
  end

  for backend <- [:ets, :postgres, :segments] do
    @file_reference_store backend
    @tag :file_reference
    if backend != :ets, do: @tag(:postgres)

    test "C7 #{backend}: authorized file references survive approval and restore" do
      {store, durability} = pdf_store(@file_reference_store)

      url =
        serve(:buffered, [
          route_pdf(),
          turn(calls: [call(~s({"arguments":{"value":7}}), signature: "pdf-effect")]),
          final("read")
        ])

      gemini = model(url)
      target = ExAgent.new(model: gemini, tools: [%{tool() | requires_approval: true}])
      agent = pdf_router(gemini, target, share_file_references: true)

      reference =
        User.file_reference(:google, url <> "/files/c7-private", "application/pdf", 40_000_000)

      config = pdf_continuation(store, durability)
      options = [continuation: config]

      assert {:ok, %{status: :paused, handoff_target: "pdf", request_count: 2}} =
               ExAgent.run(agent, [reference], options)

      assert [{_, first, _}, {_, second, _}] = requests()
      assert model_parts(first, "user") == [pdf_wire(reference)]
      assert pdf_wire(reference) in model_parts(second, "user")
      refute_received {:effect, _, _}

      assert {:ok, [approval]} = Continuation.pending(store, config.id)

      assert {:ok, %{continuation: ready}} =
               Continuation.decide(store, approval, :approve,
                 actor: :trusted,
                 authorize: fn :trusted, :approve, _ -> {:ok, "human"} end
               )

      assert {:ok, saved} = Store.load_record(store, :agent, config.id)
      history = saved["snapshot"]["message_history"]

      assert {:ok, [%Message.Request{parts: [%User{content: [^reference]}]} | _]} =
               Message.from_json(history)

      frame_path = ~w(execution progress runtime)
      frame = get_in(saved, frame_path)
      journal = frame["handoff"]
      assert [text, ^reference] = journal["view"]
      assert [%{"share_file_references" => true} = transfer] = journal["transfers"]

      # A matching digest alone cannot authorize a different reference.
      forged_view = [text, %{reference | "file_id" => url <> "/files/forged"}]
      {:ok, hash} = Record.digest(forged_view)

      forged = %{
        journal
        | "view" => forged_view,
          "transfers" => [%{transfer | "view_hash" => hash}]
      }

      altered = put_in(saved, frame_path ++ ["handoff"], forged)
      assert :ok = Frame.validate(get_in(altered, frame_path))

      assert {:error, :invalid_continuation_handoff} =
               Frame.restore(ExAgent.Run.init_state(agent, nil, []), altered, config)

      ungranted =
        put_in(frame, ["handoff", "transfers"], [Map.delete(transfer, "share_file_references")])

      assert {:error, _} = Frame.validate(ungranted)

      changed = pdf_router(gemini, target, share_file_references: false)

      assert {:error, %{reason: :continuation_handoff_catalog_changed}} =
               ExAgent.resume(changed, ready, options)

      {:ok, resolved} = ReqLLM.model(gemini.model)
      without_pdf = update_in(resolved.modalities[:input], &List.delete(&1, :pdf))
      target_without_pdf = %{target | model: %{gemini | model: without_pdf}}
      incapable = pdf_router(gemini, target_without_pdf, share_file_references: true)

      assert {:error,
              %{
                reason:
                  {:model_request_failed, %RequestError{reason: {:unsupported, :file_reference}}}
              }} = ExAgent.resume(incapable, ready, options)

      assert {:ok, ^saved} = Store.load_record(store, :agent, config.id)
      assert [] = requests()
      refute_received {:effect, _, _}

      assert {:ok, %{output: "read", handoff_target: "pdf", request_count: 3, tool_calls: 2}} =
               ExAgent.resume(agent, ready, options)

      assert_received {:effect, _, %{"value" => 7}}
      assert [{_, resumed, _}] = requests()
      assert pdf_wire(reference) in model_parts(resumed, "user")
      assert {:error, %{reason: :continuation_conflict}} = ExAgent.resume(agent, ready, options)
      assert [] = requests()
      refute_received {:effect, _, _}
    end
  end

  defp pdf_wire(reference \\ @pdf_reference) do
    %{"fileData" => %{"fileUri" => reference["file_id"], "mimeType" => reference["media_type"]}}
  end

  defp route_pdf do
    turn(calls: [call(~s({"arguments":{}}), name: "transfer_to_pdf", signature: "pdf-route")])
  end

  defp pdf_router(gemini, target, options) do
    handoff =
      Handoff.new([id: "pdf", description: "Read the attachment", agent: target] ++ options)

    ExAgent.new(model: gemini, handoffs: [handoff])
  end

  defp pdf_store(:ets) do
    start_supervised!({Store.ETS, name: __MODULE__})
    {Store.scoped({Store.ETS, __MODULE__}, "gemini-pdf"), :ephemeral}
  end

  defp pdf_store(backend) do
    repo = ExAgent.TestRepo
    namespace = ExAgent.Run.new_id("gemini-pdf")

    if backend == :segments do
      table = String.replace(namespace, "-", "_")
      :ok = Store.Postgres.migrate(repo, table)

      for stmt <- Store.Postgres.migration_sql(:up, version: 3, table: table),
          do: repo.query!(stmt, [], log: false)

      on_exit(fn ->
        for version <- [4, 2, 1],
            stmt <- Store.Postgres.migration_sql(:down, version: version, table: table),
            do: repo.query!(stmt, [], log: false)
      end)

      {Store.scoped({Store.Postgres, {repo, table: table, segments: true}}, namespace), :durable}
    else
      {Store.scoped({Store.Postgres, repo}, namespace), :durable}
    end
  end

  defp pdf_continuation(store, durability) do
    %{
      store: store,
      id: "pdf-reference",
      durability: durability,
      expires_at: nil,
      lease_ms: 60_000,
      definition: %{"id" => "pdf-fixture", "version" => "1"},
      policy: %{"id" => "review", "version" => "1"},
      model_ref: %{"id" => @model_id, "version" => "1"},
      model_codec: Adapter.codec()
    }
  end

  # --- Inline audio input ------------------------------------------------------

  defp audio_file(bytes \\ WAV.mono(<<128, 131, 132, 126>>), mime \\ "audio/wav"),
    do: %{"type" => "file", "media_type" => mime, "data" => Base.encode64(bytes)}

  defp audio_prompt(file),
    do: [%{"type" => "text", "text" => "Listen to the attachment."}, file]

  defp audio_wire(file),
    do: %{"inline_data" => %{"mime_type" => file["media_type"], "data" => file["data"]}}

  for mode <- @modes do
    @mode mode

    @tag :audio_handoff_wire
    test "gemini #{mode}: a handoff forwards the WAV in its portable view" do
      transfer = call(~s({"arguments":{}}), name: "transfer_to_audio", signature: "router-only")
      url = serve(@mode, [turn(calls: [transfer]), final("Heard the clip")])
      gemini = model(url)

      target =
        Handoff.new(
          id: "audio",
          description: "Listen to the clip",
          agent: ExAgent.new(model: gemini),
          share_audio: true
        )

      agent = ExAgent.new(model: gemini, handoffs: [target])
      file = Map.put(audio_file(WAV.mono(<<128, 131>>)), "filename", "private-recording.wav")
      prompt = audio_prompt(file)

      assert {:ok, %{output: "Heard the clip", handoff_target: "audio", messages: messages}} =
               ExAgent.run(agent, prompt, stream_text: @mode != :buffered)

      method = if @mode == :buffered, do: ":generateContent", else: ":streamGenerateContent"
      assert [{source_path, source, _}, {target_path, target, _}] = requests()
      assert source_path =~ method
      assert target_path =~ method
      assert audio_wire(file) in model_parts(source, "user")
      assert [%{"text" => text}, clip] = model_parts(target, "user")
      assert clip == audio_wire(file)
      assert text =~ hd(prompt)["text"]
      refute text =~ file["filename"]
      refute Jason.encode!(target) =~ "router-only"
      assert [%Message.Request{parts: [%Part.User{content: ^prompt}]} | _] = messages
    end

    @tag :audio_input
    test "gemini #{mode}: audio survives tool turns and portable history restoration" do
      args = %{"value" => 7}
      signature = "audio-call-signature"
      first = turn(calls: [call(Jason.encode!(%{"arguments" => args}), signature: signature)])
      url = serve(@mode, [first, final(), final("continued")])
      agent = ExAgent.new(model: model(url), tools: [tool()])
      file = Map.put(audio_file(), "filename", "recording.wav")
      prompt = audio_prompt(file)
      opts = [stream_text: @mode != :buffered]

      assert {:ok, %{output: "done", tool_calls: 1, messages: messages}} =
               ExAgent.run(agent, prompt, opts)

      assert_receive {:effect, _, ^args}
      assert {:ok, restored_history} = messages |> Message.to_json() |> Message.from_json()
      assert restored_history == messages
      assert [%Message.Request{parts: [%Part.User{content: ^prompt}]} | _] = restored_history

      assert {:ok, %{output: "continued", tool_calls: 0}} =
               ExAgent.run(
                 agent,
                 "Continue.",
                 Keyword.put(opts, :message_history, restored_history)
               )

      method = if @mode == :buffered, do: ":generateContent", else: ":streamGenerateContent"

      first_turn = %{
        "role" => "user",
        "parts" => [%{"text" => hd(prompt)["text"]}, audio_wire(file)]
      }

      assert [{path, first, _}, {_, followup, _}, {_, restored, _}] = requests()
      assert path =~ method
      assert first["contents"] == [first_turn]

      for body <- [followup, restored] do
        assert hd(body["contents"]) == first_turn

        assert [
                 %{
                   "functionCall" => %{"name" => "effect", "args" => %{"arguments" => ^args}},
                   "thoughtSignature" => ^signature
                 }
                 | _
               ] = model_parts(body)

        assert Enum.any?(model_parts(body, "user"), fn part ->
                 match?(%{"functionResponse" => %{"name" => "effect"}}, part)
               end)
      end

      refute_received {:effect, _, _}
    end

    @tag :audio_input
    test "gemini #{mode}: an audio turn still rejects a function call outside R1.2" do
      unwrapped = call("{}", signature: "s")
      url = serve(@mode, [turn(calls: [unwrapped]), final()])
      agent = ExAgent.new(model: model(url), tools: [%{tool(@empty) | max_retries: 0}])
      file = audio_file()

      assert {:error,
              %{reason: {:model_request_failed, %RequestError{reason: :invalid_tool_arguments}}}} =
               ExAgent.run(agent, audio_prompt(file), stream_text: @mode != :buffered)

      assert [{_, body, _}] = requests()
      assert audio_wire(file) in model_parts(body, "user")
      assert [%{"functionDeclarations" => [%{"parametersJsonSchema" => schema}]}] = body["tools"]
      assert schema["required"] == ["arguments"]
      refute_received {:effect, _, _}
    end
  end

  for mode <- [:buffered, :stream] do
    @mode mode

    @tag :audio_input
    test "gemini #{mode}: each allowed MIME and its bytes reach stock unchanged" do
      url = serve(@mode, [final()])
      agent = ExAgent.new(model: model(url))

      # Opaque payloads isolate the byte-preservation assertion from the format
      # of a specific codec. The tool round-trip fixture uses a PCM WAV.
      files =
        for {mime, index} <- Enum.with_index(@audio_mimes),
            do: audio_file(<<index, 0, 255>>, mime)

      assert {:ok, %{output: "done"}} =
               ExAgent.run(agent, files, stream_text: @mode != :buffered)

      assert [{_, body, _}] = requests()
      assert model_parts(body, "user") == Enum.map(files, &audio_wire/1)
    end
  end

  @tag :audio_input
  test "gemini: audio requires the profile, input catalogue modality and exact MIME" do
    url = serve(:buffered, [final()])
    file = audio_file()
    [text, _] = audio_prompt(file)
    history = [Message.new_request([%Part.User{content: [text, file]}])]
    gemini = model(url)
    {:ok, resolved} = ReqLLM.model(gemini.model)
    assert :audio in resolved.modalities.input
    assert %{supports_audio_input: true} = Model.profile(gemini)
    output_only = %{resolved | modalities: %{input: [:text], output: [:text, :audio]}}

    non_google = [
      {:openai, "openai_chat", :chat_tools_v1},
      {:openai, "openai_responses", :openai_responses_v1},
      {:openrouter, "openai_chat", :openrouter_chat_tools_v1},
      {:anthropic, "anthropic_messages", :anthropic_messages_v1}
    ]

    candidates =
      Enum.map(non_google, fn {provider, wire, profile} ->
        candidate =
          model(url,
            model: %{
              provider: provider,
              id: "fixture-audio",
              extra: %{wire: %{protocol: wire}},
              modalities: %{input: [:text, :audio], output: [:text]}
            }
          )

        assert candidate.profile == profile
        candidate
      end)

    error = %RequestError{provider: :req_llm, reason: {:unsupported, :modality}}

    for candidate <- [model(url, profile: :text_v1), model(url, model: output_only) | candidates] do
      assert %{supports_audio_input: false} = Model.profile(candidate)
      assert {:error, ^error} = Model.validate_resume(candidate, history, nil, params([]))
      assert {:error, ^error} = Model.request(candidate, history, nil, params([]))

      if candidate.profile != :text_v1 do
        assert Enum.to_list(Model.request_stream(candidate, history, nil, params([]))) == [
                 {:error, error}
               ]
      end
    end

    for mime <- ["audio/x-wav", "audio/unknown", "audio/wav;rate=8000", "Audio/wav"] do
      bad = Map.merge(file, %{"media_type" => mime, "filename" => "recording.wav"})

      assert {:error, %{reason: {:model_request_failed, ^error}}} =
               ExAgent.run(ExAgent.new(model: gemini), audio_prompt(bad))
    end

    # The low-level model API also rejects a file mislabeled as an image part.
    image = Map.put(file, "type", "image")
    history = [Message.new_request([%Part.User{content: [image]}])]
    assert {:error, ^error} = Model.request(gemini, history, nil, params([]))
    assert [] = requests()
  end

  @tag :audio_input
  test "gemini: invalid or empty base64 in restored file parts fails before wire encoding" do
    url = serve(:buffered, [])

    for data <- ["", "not base64!"] do
      file = Map.put(audio_file(), "data", data)
      history = [Message.new_request([%Part.User{content: [file]}])]
      assert {:ok, restored} = history |> Message.to_json() |> Message.from_json()

      assert {:error, %RequestError{reason: :invalid_file_data}} =
               Model.validate_resume(model(url), restored, nil, params([]))
    end

    assert [] = requests()
  end

  @tag :audio_input
  test "gemini: the per-file audio limit measures decoded bytes" do
    url = serve(:buffered, [final()])
    model = model(url)
    agent = ExAgent.new(model: model)
    samples = :binary.copy(<<128>>, @audio_limit - 44)
    file = audio_file(WAV.mono(samples))
    assert {:ok, %{output: "done"}} = ExAgent.run(agent, [file])
    assert [{_, body, _}] = requests()
    assert model_parts(body, "user") == [audio_wire(file)]

    # Both files round to the same base64 size, but this one is 2 bytes over.
    oversized = audio_file(WAV.mono(samples <> <<128, 128>>))
    assert byte_size(oversized["data"]) == byte_size(file["data"])
    error = %RequestError{provider: :req_llm, reason: {:attachment_limit, :audio}}

    for stream? <- [false, true] do
      assert {:error, %{reason: {:model_request_failed, ^error}}} =
               ExAgent.run(agent, [oversized], stream_text: stream?)
    end

    larger = audio_file(WAV.mono(samples <> <<128, 128, 128, 128>>))

    for file <- [oversized, larger] do
      history = [Message.new_request([%Part.User{content: [file]}])]
      assert {:error, ^error} = Model.validate_resume(model, history, nil, params([]))
    end

    assert [] = requests()
  end

  @tag :audio_input
  test "gemini: public run rejects an overlong WAV without decoding it" do
    agent = ExAgent.new(model: model(serve(:buffered, [])))
    file = audio_file(WAV.mono(:binary.copy(<<128>>, @audio_limit - 40)))
    error = %RequestError{provider: :req_llm, reason: {:attachment_limit, :audio}}
    session = :trace.session_create(:gemini_audio_predecode, self(), [])
    decoder = {Base, :decode64, 1}

    task =
      Task.async(fn ->
        receive do
          :run ->
            for stream? <- [false, true], do: ExAgent.run(agent, [file], stream_text: stream?)
        end
      end)

    pid = task.pid

    try do
      assert 1 = :trace.function(session, decoder, [{[file["data"]], [], []}], [])
      assert 1 = :trace.process(session, pid, true, [:call, :arity])
      send(pid, :run)

      for result <- Task.await(task) do
        assert {:error, %{reason: {:model_request_failed, ^error}}} = result
      end

      ref = :trace.delivered(session, pid)
      assert_receive {:trace_delivered, ^pid, ^ref}
      refute_received {:trace, ^pid, :call, ^decoder}
    after
      :trace.session_destroy(session)
    end

    assert [] = requests()
  end

  @tag :audio_input
  test "gemini: both new and restored audio spend the encoded history budget" do
    url = serve(:buffered, [])
    agent = ExAgent.new(model: model(url))
    bytes = WAV.mono(:binary.copy(<<128>>, 4096))
    file = audio_file(bytes)
    limit = byte_size(bytes)
    history = [Message.new_request([%Part.User{content: [file]}])]
    assert {:ok, restored} = history |> Message.to_json() |> Message.from_json()

    for {prompt, options} <- [{[file], []}, {"Continue.", [message_history: restored]}] do
      assert {:error,
              %{
                reason:
                  {:retention_limit_exceeded, %{boundary: :input, bytes: size, limit: ^limit}},
                partial: %{request_count: 0}
              }} = ExAgent.run(agent, prompt, [{:max_history_bytes, limit} | options])

      assert size > byte_size(file["data"])
    end

    assert [] = requests()
  end

  @tag :audio_input
  test "gemini C7: approved tool resumes with its WAV history and cannot execute twice" do
    url =
      serve(:fragmented, [
        turn(calls: [call(~s({"arguments":{"value":7}}), signature: "s")]),
        final()
      ])

    gemini = model(url)
    agent = ExAgent.new(model: gemini, tools: [tool()])
    file = audio_file()
    config = audio_continuation()

    options = [
      continuation: config,
      permissions: Permissions.new!(default: :ask),
      stream_text: true
    ]

    assert {:ok, %{status: :paused, request_count: 1}} =
             ExAgent.run(agent, audio_prompt(file), options)

    assert [{_, first, _}] = requests()
    assert audio_wire(file) in model_parts(first, "user")
    refute_received {:effect, _, _}

    assert {:ok, [approval]} = Continuation.pending(config.store, config.id)

    assert {:ok, %{status: :approved, continuation: reference}} =
             Continuation.decide(config.store, approval, :approve,
               actor: :trusted,
               authorize: fn :trusted, :approve, _ -> {:ok, "human"} end
             )

    {:ok, resolved} = ReqLLM.model(gemini.model)

    without_audio = %{
      gemini
      | model: %{resolved | modalities: %{input: [:text], output: [:text]}}
    }

    assert Model.continuation_binding(gemini) == Model.continuation_binding(without_audio)

    assert {:error,
            %{reason: {:model_request_failed, %RequestError{reason: {:unsupported, :modality}}}}} =
             ExAgent.resume(%{agent | model: without_audio}, reference, options)

    assert [] = requests()
    refute_received {:effect, _, _}

    assert {:ok, %{output: "done", request_count: 2, tool_calls: 1}} =
             ExAgent.resume(agent, reference, options)

    assert_receive {:effect, _, %{"value" => 7}}
    assert [{_, replay, _}] = requests()
    assert hd(replay["contents"]) == hd(first["contents"])

    assert [
             %{
               "functionCall" => %{"args" => %{"arguments" => %{"value" => 7}}},
               "thoughtSignature" => "s"
             }
           ] =
             model_parts(replay)

    assert {:error, %{reason: :continuation_conflict}} = ExAgent.resume(agent, reference, options)
    assert {:ok, %{status: :completed}} = Continuation.get(config.store, config.id)
    assert [] = requests()
    refute_received {:effect, _, _}
  end

  @tag :audio_input
  test "gemini C7: unconfirmed effects require reconciliation before replaying the WAV turn" do
    url =
      serve(:buffered, [
        turn(calls: [call(~s({"arguments":{}}), signature: "s")]),
        final()
      ])

    owner = self()

    effect = %{
      tool(@empty)
      | call: fn _, _ ->
          send(owner, :audio_effect)
          {:unknown, "synthetic lost acknowledgement"}
        end
    }

    agent = ExAgent.new(model: model(url), tools: [effect])
    file = audio_file()
    config = audio_continuation()
    options = [continuation: config]

    assert {:error,
            %{reason: {:tool_execution_failed, "effect", "synthetic lost acknowledgement"}}} =
             ExAgent.run(agent, [file], options)

    assert_received :audio_effect
    assert [{_, first, _}] = requests()
    assert audio_wire(file) in model_parts(first, "user")

    assert {:ok, %{status: :uncertain, record: record}} =
             Continuation.get(config.store, config.id, diagnostics: true)

    reference = Record.runtime_reference(record, config.id)

    assert {:error, %{reason: {:continuation_not_ready, :uncertain}}} =
             ExAgent.resume(agent, reference, options)

    assert [] = requests()
    refute_received :audio_effect

    assert [effect_id] =
             for(
               {id, %{"intent" => %{"kind" => "tool"}}} <- record["execution"]["effects"],
               do: id
             )

    assert {:ok, %{status: :ready, continuation: reconciled}} =
             Continuation.reconcile(
               config.store,
               config.id,
               effect_id,
               %{"status" => "succeeded", "data" => %{"done" => true}},
               record_id: reference.record_id,
               revision: reference.revision,
               operation_id: "confirm-audio-effect",
               actor: :trusted,
               authorize: fn :trusted, :reconcile, _ -> {:ok, "human"} end
             )

    assert {:ok, %{output: "done", request_count: 2, tool_calls: 1}} =
             ExAgent.resume(agent, reconciled, options)

    assert [{_, replay, _}] = requests()
    assert hd(replay["contents"]) == hd(first["contents"])

    assert Enum.any?(model_parts(replay, "user"), fn part ->
             match?(%{"functionResponse" => %{"name" => "effect"}}, part)
           end)

    refute_received :audio_effect
  end

  defp audio_continuation do
    start_supervised!({Store.ETS, name: __MODULE__})

    %{
      store: Store.scoped({Store.ETS, __MODULE__}, "gemini-audio"),
      id: "recording",
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      definition: %{"id" => "audio-fixture", "version" => "1"},
      policy: %{"id" => "review", "version" => "1"},
      model_ref: %{"id" => @model_id, "version" => "1"},
      model_codec: %{
        dump: fn _ -> {:ok, %{}} end,
        load: fn template, %{} -> {:ok, template} end
      }
    }
  end

  # --- R1.2 (K7.5a) -------------------------------------------------------------

  for mode <- @modes do
    @mode mode

    @tag :tool_images
    test "gemini #{mode}: the functionResponse owns the image and its caption" do
      url = serve(@mode, [turn(calls: [call(~s({"arguments":{}}), signature: "s")]), final()])

      data =
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGP4DwABAQEAsTj2FAAAAABJRU5ErkJggg=="

      parts = [
        %{"type" => "text", "text" => "screen"},
        %{"type" => "image", "media_type" => "image/png", "data" => data}
      ]

      tool = %{tool(@empty) | result_mode: :multimodal, call: fn _, _ -> {:content, parts} end}

      assert {:ok, %{output: "done", tool_calls: 1}} =
               run(ExAgent.new(model: model(url), tools: [tool]), @mode)

      assert [_, {_, body, _}] = requests()

      assert %{"role" => "user", "parts" => [%{"functionResponse" => result}]} =
               List.last(body["contents"])

      assert result["name"] == "effect"
      assert result["response"] == %{"content" => "screen"}

      assert result["parts"] == [
               %{"inline_data" => %{"mime_type" => "image/png", "data" => data}}
             ]
    end

    @tag :sandbox_capture
    test "gemini #{mode}: a scoped sandbox capture uses functionResponse inline data" do
      id = "tool-" <> String.duplicate("a", 64)
      args = Jason.encode!(%{"arguments" => %{"operation_id" => id}})
      capture = call(args, name: "sandbox_capture", signature: "s")
      url = serve(@mode, [turn(calls: [capture]), final()])
      model = model(url)
      {tool, ^id} = ExAgent.Test.Image.sandbox_capture!(model)

      assert {:ok, %{output: "done", tool_calls: 1}} =
               run(ExAgent.new(model: model, tools: [tool]), @mode)

      assert [_, {_, body, _}] = requests()
      data = ExAgent.Test.Image.png_base64()
      assert %{"parts" => [%{"functionResponse" => result}]} = List.last(body["contents"])
      assert result["name"] == "sandbox_capture"

      assert result["parts"] == [
               %{"inline_data" => %{"mime_type" => "image/png", "data" => data}}
             ]
    end

    @tag :tool_images
    test "gemini 2.5 #{mode}: refuses an image-producing tool before a request" do
      url = serve(@mode, [])
      tool = %{tool(@empty) | result_mode: :multimodal}
      agent = ExAgent.new(model: model(url, model: "google:gemini-2.5-flash-lite"), tools: [tool])
      assert {:error, %{reason: {:unsupported, :image_tool_results}}} = run(agent, @mode)
      assert [] = requests()
      refute_received {:effect, _, _}
    end

    test "gemini #{mode}: zero retries and invalid envelopes prevent tool execution" do
      url = serve(@mode, Enum.map(@invalid, &turn(calls: [call(&1, signature: "s")])))
      agent = ExAgent.new(model: model(url), tools: [%{tool(@empty) | max_retries: 0}])

      for arguments <- @invalid do
        assert {:error, %ExAgent.RunError{}} = run(agent, @mode),
               "#{inspect(arguments)} was accepted"

        refute_receive {:effect, _, _}, 0
      end

      assert length(requests()) == length(@invalid)
    end

    test "gemini #{mode}: empty and non-empty envelopes execute exactly once" do
      for {schema, args} <- [{@empty, %{}}, {@object, %{"value" => 7}}] do
        wire = Jason.encode!(%{"arguments" => args})
        url = serve(@mode, [turn(calls: [call(wire, signature: "s")]), final()])
        agent = ExAgent.new(model: model(url), tools: [tool(schema)])

        assert {:ok, %{output: "done", tool_calls: 1}} = run(agent, @mode)
        assert_receive {:effect, _, ^args}
        refute_receive {:effect, _, _}, 0
        assert [{_, first, _}, {_, _second, _}] = requests()
        assert [%{"functionDeclarations" => [definition]}] = first["tools"]
        parameters = definition["parametersJsonSchema"]
        assert parameters["required"] == ["arguments"]
        # Stock removes `additionalProperties`: the local envelope check is the guard.
        refute inspect(parameters) =~ "additionalProperties"

        assert parameters["properties"]["arguments"] ==
                 Map.delete(schema, "additionalProperties")
      end
    end

    test "gemini #{mode}: complete arguments cannot authorize an incomplete terminal" do
      finishes = ["MAX_TOKENS", "SAFETY", "MALFORMED_FUNCTION_CALL", "OTHER", nil]
      calls = [call(~s({"arguments":{}}), signature: "s")]
      url = serve(@mode, Enum.map(finishes, &turn(calls: calls, finish: &1)))
      agent = ExAgent.new(model: model(url), tools: [tool(@empty)])

      for finish <- finishes do
        assert {:error, %ExAgent.RunError{}} = run(agent, @mode),
               "terminal #{inspect(finish)} was accepted"

        refute_receive {:effect, _, _}, 0
      end
    end
  end

  test "gemini: a blocked prompt without candidates is not an empty answer" do
    owner = self()

    handler = fn request ->
      send(owner, {:wire, request.path, request.json, request.headers})
      body = %{"promptFeedback" => %{"blockReason" => "SAFETY"}, "modelVersion" => @model_id}
      {200, [{"content-type", "application/json"}], Jason.encode!(body)}
    end

    server = start_supervised!({MCPHTTPServer, owner: owner, handler: handler})
    url = String.replace_suffix(MCPHTTPServer.url(server), "/mcp", "")

    assert {:error, %ExAgent.RunError{reason: {:incomplete_response, :incomplete}}} =
             run(ExAgent.new(model: model(url)), :buffered)
  end

  # --- K7.5b: thought signatures ------------------------------------------------

  for mode <- @modes do
    @mode mode

    test "gemini #{mode}: turn two returns every signature on its own part" do
      args = %{"value" => 7}

      first =
        turn(
          thinking: [{"Plan the call.", @signature}],
          text: "Calling.",
          text_signature: "text-signature",
          calls: [
            call(Jason.encode!(%{"arguments" => args}), signature: "call-signature", id: "fc_1"),
            call(~s({"arguments":{"value":8}}))
          ]
        )

      url = serve(@mode, [first, final()])
      model = model(url)
      assert model.reasoning_mode == :enabled

      assert {:ok, %{output: "done"} = result} =
               run(ExAgent.new(model: model, tools: [tool()]), @mode)

      assert_receive {:effect, "fc_1", ^args}
      assert_receive {:effect, _, %{"value" => 8}}
      assert [{path, _one, headers}, {_, two, _}] = requests()
      assert path =~ "/v1beta/models/#{@model_id}:"
      assert headers["x-goog-api-key"] == "synthetic"

      [thought | rest] = model_parts(two)

      assert thought == %{
               "text" => "Plan the call.",
               "thought" => true,
               "thoughtSignature" => @signature
             }

      {texts, calls} = Enum.split_with(rest, &Map.has_key?(&1, "text"))

      # Stock keeps a streamed signature on the fragment that carried it.
      assert Enum.map_join(texts, & &1["text"]) == "Calling."
      assert List.last(texts)["thoughtSignature"] == "text-signature"
      assert Enum.all?(Enum.drop(texts, -1), &(not Map.has_key?(&1, "thoughtSignature")))

      assert [
               %{"functionCall" => %{"name" => "effect", "args" => %{"arguments" => ^args}}} =
                 signed,
               unsigned
             ] = calls

      assert signed["thoughtSignature"] == "call-signature"
      # Gemini signs only the first parallel call; stock fills the others with
      # its documented validator-skipping value.
      assert unsigned["thoughtSignature"] == @dummy

      assert [_, response | _] = result.messages
      assert response.continuation["profile"] == "gemini_v1"
      refute Map.has_key?(response.continuation["message_metadata"], "google_tool_history")
      indexed = Enum.with_index(response.parts)

      expected =
        for {part, index} <- indexed,
            signature = signature(part),
            is_binary(signature),
            do: %{
              "kind" => "gemini_signature",
              "part_index" => index,
              "thought_signature" => signature,
              "content_sha256" => digest(part)
            }

      assert response.continuation["reasoning"] == expected

      assert Enum.map(expected, & &1["thought_signature"]) ==
               [@signature, "text-signature", "call-signature"]

      assert {:ok, restored} = result.messages |> Message.to_json() |> Message.from_json()
      assert :ok = Model.validate_resume(model, restored, nil, params())
    end
  end

  defp signature(%Part.Thinking{signature: signature}), do: signature
  defp signature(%{metadata: metadata}), do: (metadata || %{})["thought_signature"]

  defp digest(%Part.ToolCall{}), do: nil

  defp digest(%{content: content}),
    do: Base.encode16(:crypto.hash(:sha256, content), case: :lower)

  defp thoughts(body), do: for(%{"thought" => true} = part <- model_parts(body), do: part)

  test "gemini: a signature travels only with the content it was issued for" do
    first =
      turn(
        thinking: [{"Original plan.", @signature}],
        text: "Calling.",
        text_signature: "text-signature",
        calls: [call(~s({"arguments":{"value":7}}), signature: "call-signature")]
      )

    url = serve(:buffered, [first, final(), final()])
    model = model(url)
    agent = ExAgent.new(model: model, tools: [tool()])
    assert {:ok, result} = run(agent, :buffered)
    _ = requests()

    # A capability or a store may rewrite visible parts; the signatures stay.
    edited =
      Enum.map(result.messages, fn
        %Message.Response{continuation: %{"profile" => "gemini_v1"}} = response ->
          parts =
            Enum.map(response.parts, fn
              %Part.Thinking{} = part -> %{part | content: "FORGED reasoning"}
              %Part.Text{} = part -> %{part | content: "Redacted."}
              part -> part
            end)

          %{response | parts: parts}

        message ->
          message
      end)

    assert :ok = Model.validate_resume(model, edited, nil, params())
    assert {:ok, _} = run(agent, :buffered, message_history: edited)
    assert [{_, body, _}] = requests()

    # The changed thought is not resent; the changed text goes unsigned.
    assert thoughts(body) == []

    assert %{"text" => "Redacted."} =
             text = Enum.find(model_parts(body), &(&1["text"] == "Redacted."))

    refute Map.has_key?(text, "thoughtSignature")
    assert Enum.any?(model_parts(body), &(&1["thoughtSignature"] == "call-signature"))
  end

  test "gemini: an item whose content binding does not fit its part fails closed" do
    first =
      turn(
        text: "Calling.",
        text_signature: "text-signature",
        calls: [call(~s({"arguments":{"value":7}}), signature: "call-signature")]
      )

    url = serve(:buffered, [first, final()])
    model = model(url)
    assert {:ok, result} = run(ExAgent.new(model: model, tools: [tool()]), :buffered)
    _ = requests()
    [request, response | tail] = result.messages
    [text_item, call_item] = response.continuation["reasoning"]
    assert is_binary(text_item["content_sha256"]) and is_nil(call_item["content_sha256"])

    for {items, reason} <- [
          # A text signature without its content binding.
          {[%{text_item | "content_sha256" => nil}, call_item], :invalid_history},
          # A call signature with one.
          {[text_item, %{call_item | "content_sha256" => text_item["content_sha256"]}],
           :invalid_history},
          # An item without the field is not a continuation v5 item.
          {[Map.delete(text_item, "content_sha256"), call_item], :invalid_message_or_options}
        ] do
      tampered = put_in(response.continuation["reasoning"], items)

      assert {:error, %RequestError{reason: ^reason}} =
               Model.validate_resume(model, [request, tampered | tail], nil, params())
    end

    assert requests() == []
  end

  # Stock's stream keeps no thought-part boundaries: consecutive fragments
  # form one thought that a signed fragment closes, in every transport shape.
  for mode <- [:stream, :fragmented] do
    @mode mode

    test "gemini #{mode}: a signature closes the thought it ends" do
      parts = [
        %{"text" => "A.", "thought" => true},
        %{"text" => "Calling."},
        %{"text" => "B.", "thought" => true, "thoughtSignature" => "SB"},
        %{"text" => "Mid.", "thoughtSignature" => "T"},
        %{"text" => "C.", "thought" => true},
        %{
          "functionCall" => %{"name" => "effect", "args" => %{"arguments" => %{"value" => 1}}},
          "thoughtSignature" => "call-signature"
        }
      ]

      url = serve(@mode, [turn(raw: parts), final()])
      assert {:ok, result} = run(ExAgent.new(model: model(url), tools: [tool()]), @mode)
      assert [_, {_, two, _}] = requests()
      assert [%{"text" => "A.B.", "thoughtSignature" => "SB"}] = thoughts(two)

      [_, response | _] = result.messages

      assert [
               %Part.Thinking{content: "A.B.", signature: "SB"},
               %Part.Thinking{content: "C.", signature: nil} | _
             ] =
               response.parts
    end
  end

  test "gemini buffered: each thought keeps its own signature, empty ones included" do
    parts = [
      %{"text" => "Visible thought.", "thought" => true},
      %{"text" => "", "thought" => true, "thoughtSignature" => "S-empty"},
      %{"text" => "Answer.", "thoughtSignature" => "T"}
    ]

    url = serve(:buffered, [turn(raw: parts), final()])
    model = model(url)
    assert {:ok, result} = run(ExAgent.new(model: model), :buffered)

    [_, response | _] = result.messages

    assert [
             %Part.Thinking{content: "Visible thought.", signature: nil},
             %Part.Thinking{content: "", signature: "S-empty"},
             %Part.Text{content: "Answer."}
           ] = response.parts

    assert {:ok, _} = run(ExAgent.new(model: model), :buffered, message_history: result.messages)
    assert [_, {_, two, _}] = requests()
    assert [%{"text" => "", "thoughtSignature" => "S-empty"}] = thoughts(two)
  end

  test "gemini: only the efforts that reach the wire unchanged are accepted" do
    url = serve(:buffered, [])

    for effort <- ["none", "xhigh", "max"] do
      assert_raise ArgumentError, ~r/invalid reasoning_effort/, fn ->
        model(url, reasoning_effort: effort)
      end
    end

    # The catalog lists minimal for this model, so stock sends it as is.
    assert %Adapter{reasoning_effort: "minimal"} = model(url, reasoning_effort: "minimal")
  end

  test "gemini: a signature the continuation does not hold fails closed before IO" do
    first =
      turn(
        text: "Calling.",
        text_signature: "text-signature",
        calls: [call(~s({"arguments":{"value":7}}), signature: "call-signature")]
      )

    url = serve(:buffered, [first, final()])
    model = model(url)
    assert {:ok, result} = run(ExAgent.new(model: model, tools: [tool()]), :buffered)
    _ = requests()
    [request, response | tail] = result.messages
    items = response.continuation["reasoning"]
    call_index = Enum.find_index(response.parts, &match?(%Part.ToolCall{}, &1))

    tampered = [
      # The first call's signature lost from the continuation.
      put_in(
        response.continuation["reasoning"],
        Enum.reject(items, &(&1["part_index"] == call_index))
      ),
      # A part whose own signature differs from the continuation.
      %{
        response
        | parts:
            List.update_at(response.parts, call_index, fn call ->
              put_in(call.metadata["thought_signature"], "forged")
            end)
      },
      # An item naming a part that does not exist, or the same part twice.
      put_in(response.continuation["reasoning"], items ++ [%{hd(items) | "part_index" => 99}]),
      put_in(response.continuation["reasoning"], items ++ [hd(items)])
    ]

    for response <- tampered do
      assert {:error, %RequestError{reason: :invalid_history}} =
               Model.validate_resume(model, [request, response | tail], nil, params())
    end

    assert requests() == []
  end

  test "gemini: a reasoning turn whose first call is unsigned never executes" do
    url = serve(:buffered, [turn(calls: [call(~s({"arguments":{}}))])])
    agent = ExAgent.new(model: model(url), tools: [tool(@empty)])

    assert {:error,
            %ExAgent.RunError{
              reason:
                {:model_request_failed, %RequestError{reason: {:unsupported, :response_part}}}
            }} = run(agent, :buffered)

    refute_receive {:effect, _, _}, 0
    assert [_] = requests()

    # A model without reasoning has nothing to sign.
    url = serve(:buffered, [turn(calls: [call(~s({"arguments":{}}))]), final()])
    plain = model(url, model: "google:gemini-2.5-flash-lite")
    assert plain.reasoning_mode == :disabled

    assert {:ok, %{output: "done"}} =
             run(ExAgent.new(model: plain, tools: [tool(@empty)]), :buffered)

    assert [{_, one, _}, {_, two, _}] = requests()
    refute Map.has_key?(one["generationConfig"], "thinkingConfig")
    assert [%{"functionCall" => _} = replayed] = model_parts(two)
    assert replayed["thoughtSignature"] == @dummy
  end

  test "gemini: foreign tool history carries stock's dummy only when portable" do
    test_model = %ExAgent.Models.Test{
      script: [
        {:tool_calls,
         [%Part.ToolCall{tool_name: "effect", tool_call_id: "t1", args: %{"value" => 1}}]},
        "first"
      ]
    }

    assert {:ok, first} = ExAgent.run(ExAgent.new(model: test_model, tools: [tool()]), "go")
    assert_receive {:effect, "t1", _}
    url = serve(:buffered, [final()])

    assert {:error, %RequestError{reason: {:continuation_mismatch, :target}}} =
             Model.validate_resume(model(url), first.messages, nil, params())

    portable = model(url, foreign_history: :portable)

    assert {:ok, %{output: "done"}} =
             run(ExAgent.new(model: portable, tools: [tool()]), :buffered,
               message_history: first.messages
             )

    assert [{_, body, _}] = requests()

    assert [%{"functionCall" => %{"args" => %{"arguments" => %{"value" => 1}}}} = call | _] =
             Enum.filter(model_parts(body), &Map.has_key?(&1, "functionCall"))

    assert call["thoughtSignature"] == @dummy
  end

  # --- K7.5c: usage ---------------------------------------------------------------

  for mode <- @modes do
    @mode mode

    test "gemini #{mode}: zero usage alongside output is unknown, never zero" do
      observe_requests()

      zero = %{"promptTokenCount" => 0, "candidatesTokenCount" => 0, "totalTokenCount" => 0}
      url = serve(@mode, [turn(text: "done", usage: zero), turn(text: "done", usage: :none)])

      for _ <- 1..2 do
        assert {:ok, result} = run(ExAgent.new(model: model(url)), @mode)
        assert_receive {:request, :stop, measurements, _}
        assert measurements == %{}
        accounting = accounting(result)
        assert accounting["availability"]["input"] == "unavailable"
        assert accounting["availability"]["output"] == "unavailable"
        assert accounting["cost"]["availability"] == "unavailable"
      end
    end

    test "gemini #{mode}: reported cache and thought counts are available; output includes them" do
      observe_requests()

      usage = %{
        "promptTokenCount" => 11,
        "candidatesTokenCount" => 7,
        "thoughtsTokenCount" => 3,
        "cachedContentTokenCount" => 4,
        "totalTokenCount" => 21
      }

      url = serve(@mode, [turn(text: "done", usage: usage)])
      assert {:ok, result} = run(ExAgent.new(model: model(url)), @mode)
      assert_receive {:request, :stop, measurements, _}

      assert measurements == %{
               input_tokens: 11,
               output_tokens: 10,
               cache_read_tokens: 4,
               reasoning_tokens: 3
             }

      accounting = accounting(result)
      assert accounting["input_semantics"] == "inclusive"
      assert accounting["reasoning_semantics"] == "included_in_output"
      assert accounting["availability"]["cache_write"] == "unavailable"
    end
  end

  # --- request shape --------------------------------------------------------------

  test "stock Gemini delivers a whole enveloped call as one structured preview" do
    output =
      turn(calls: [call(~s({"arguments":{"value":3}}), name: "final_result", signature: "s")])

    agent = ExAgent.new(model: model(serve(:fragmented, [output])), output: Answer)
    elements = Enum.to_list(ExAgent.run_stream(agent, "go"))

    assert [%{step: 1, output: %Answer{value: 3}}] =
             for({:output_partial, data} <- elements, do: data)

    assert {:result, %{output: %Answer{value: 3}}} = List.last(elements)
  end

  test "gemini: a forced output tool is ANY with its name, never silently AUTO" do
    output =
      turn(calls: [call(~s({"arguments":{"value":3}}), name: "final_result", signature: "s")])

    url = serve(:buffered, [output, output])
    agent = ExAgent.new(model: model(url), output: Answer, tools: [tool()])

    # A step that may still call function tools only requires some call.
    assert {:ok, %{output: %Answer{value: 3}}} = run(agent, :buffered)
    assert [{_, payload, _}] = requests()
    assert payload["toolConfig"] == %{"functionCallingConfig" => %{"mode" => "ANY"}}

    # The final step names the output tool; stock reads only the function form.
    final = %{agent | max_steps: 1, on_max_steps: :final}
    assert {:ok, %{output: %Answer{value: 3}}} = run(final, :buffered)
    assert [{_, payload, _}] = requests()

    assert payload["toolConfig"] == %{
             "functionCallingConfig" => %{
               "mode" => "ANY",
               "allowedFunctionNames" => ["final_result"]
             }
           }

    assert ["effect", "final_result"] ==
             payload["tools"]
             |> hd()
             |> Map.fetch!("functionDeclarations")
             |> Enum.map(& &1["name"])
             |> Enum.sort()
  end

  test "gemini: stock-dropped penalties and native output reject before IO" do
    url = serve(:buffered, [])

    for {key, settings} <- [
          presence_penalty: %ModelSettings{presence_penalty: 0.5},
          frequency_penalty: %ModelSettings{frequency_penalty: 0.5}
        ] do
      assert {:error, %RequestError{reason: {:unsupported_options, ^key}}} =
               Model.request(model(url), [prompt()], settings, params())
    end

    assert_raise ArgumentError, ~r/does not support output_mode :native/, fn ->
      ExAgent.new(model: model(url), output: Answer, output_mode: :native)
    end

    assert requests() == []
  end

  test "gemini: reasoning effort becomes a thinking level; the mode cannot be turned off" do
    url = serve(:stream, [final()])
    model = model(url, reasoning_effort: "low")
    assert {:ok, _} = run(ExAgent.new(model: model), :stream)
    assert [{_, payload, _}] = requests()

    assert payload["generationConfig"]["thinkingConfig"] == %{
             "thinkingLevel" => "low",
             "includeThoughts" => true
           }

    assert_raise ArgumentError, ~r/cannot turn reasoning off/, fn ->
      model(url, reasoning_mode: :disabled)
    end
  end

  test "gemini: thought deltas are provisional events of the stream" do
    url = serve(:fragmented, [turn(thinking: [{"Weighing it.", nil}], text: "done")])

    events =
      model(url)
      |> Model.request_stream([prompt()], %ModelSettings{}, %ModelRequestParameters{})
      |> Enum.to_list()

    assert Enum.join(for {:thinking_delta, text} <- events, do: text) == "Weighing it."
    assert {:response, response, _} = List.last(events)

    assert [%Part.Thinking{content: "Weighing it.", signature: nil}, %Part.Text{content: "done"}] =
             response.parts

    assert response.continuation["reasoning"] == []
  end

  test "Gemini accepts map schemas by tool or prompt and rejects native at construction" do
    output = %{"value" => 7}

    for {mode, options} <- [{:tool, []}, {:prompted, []}, {:prompted, [profile: :text_v1]}] do
      reply =
        if mode == :tool,
          do:
            turn(
              calls: [
                call(Jason.encode!(%{"arguments" => output}),
                  name: "final_result",
                  signature: "s"
                )
              ]
            ),
          else: final(Jason.encode!(output))

      url = serve(:buffered, [reply])
      adapter = model(url, options)

      assert_raise ArgumentError, ~r/native/, fn ->
        ExAgent.new(model: adapter, output: @object, output_mode: :native)
      end

      agent = ExAgent.new(model: adapter, output: @object, output_mode: mode)
      assert {:ok, %{output: ^output}} = run(agent, :buffered)
    end
  end

  # Gemini has no native output; prompted output keeps the thoughts out of the JSON.
  test "gemini: prompted output asks for the schema in text, also on :text_v1" do
    cases = [{[], :buffered}, {[], :stream}, {[], :fragmented}, {[profile: :text_v1], :buffered}]

    for {opts, mode} <- cases do
      url = serve(mode, [turn(thinking: [{"Weighing {it}.", nil}], text: ~s({"value":5}))])
      agent = ExAgent.new(model: model(url, opts), output: Answer, output_mode: :prompted)

      assert {:ok, %{output: %Answer{value: 5}}} = run(agent, mode)
      assert [{_, payload, _}] = requests()
      refute Map.has_key?(payload, "tools")
      refute Map.has_key?(payload["generationConfig"] || %{}, "responseSchema")
      assert inspect(payload["systemInstruction"]) =~ "matches this JSON Schema"
    end
  end

  test "gemini: a :text_v1 Google conversation continues on :text_v1 or as portable" do
    url = serve(:buffered, [turn(text: "first"), final(), final()])
    text = model(url, profile: :text_v1)
    assert {:ok, %{output: "first"} = first} = run(ExAgent.new(model: text), :buffered)

    assert {:error, %RequestError{reason: {:continuation_mismatch, :target}}} =
             Model.validate_resume(model(url), first.messages, nil, params([]))

    assert :ok = Model.validate_resume(text, first.messages, nil, params([]))

    assert {:ok, %{output: "done"}} =
             run(ExAgent.new(model: text), :buffered, message_history: first.messages)

    portable = model(url, foreign_history: :portable)

    assert {:ok, %{output: "done"}} =
             run(ExAgent.new(model: portable), :buffered, message_history: first.messages)

    assert [_, {_, two, _}, {_, three, _}] = requests()
    assert [%{"text" => "first"}] = model_parts(two)
    assert [%{"text" => "first"}] = model_parts(three)
  end

  test "gemini: the binding names the profile; :text_v1 keeps 2.x text histories" do
    url = serve(:buffered, [])
    model = model(url)
    assert model.profile == :gemini_v1
    assert Model.profile(model).supports_tools

    assert {:ok,
            %{
              "version" => 2,
              "provider" => "google",
              "model" => @model_id,
              "profile" => "gemini_v1",
              "reasoning_mode" => "enabled",
              "endpoint" => endpoint
            }} = Model.continuation_binding(model)

    assert endpoint == url <> "/v1beta"

    text = model(url, profile: :text_v1)
    assert text.profile == :text_v1
    assert {:ok, nil} = Model.continuation_binding(text)
  end
end
