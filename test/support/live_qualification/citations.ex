defmodule ExAgent.Test.LiveCitations do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias ExAgent.{Continuation, Event, Message, Result, Server, Store, UsageLimits}
  alias ExAgent.Message.{Citation, Part, Response}
  alias ExAgent.Models.ReqLLM.Citations
  alias ExAgent.Models.Test
  alias ExAgent.Test.MCPHTTPServer
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Response, as: StockResponse
  alias ReqLLM.Streaming.SSE

  @host "jsonplaceholder.typicode.com"
  @url "https://#{@host}/posts/1"
  @title "sunt aut facere repellat provident occaecati excepturi optio reprehenderit"
  @document "The title of fake post 1 in JSONPlaceholder is #{@title}."
  @question "What is the exact title of fake post 1 in JSONPlaceholder? " <>
              "Answer in one short sentence and cite the source."
  @web_prompt "Use one web search for the source at #{@url} or its example in the " <>
                "JSONPlaceholder Guide on #{@host}. " <> @question

  def qualify(spec, mode) do
    assert Application.spec(:req_llm, :vsn) == ~c"1.32.0"
    key = System.fetch_env!(spec.key)
    stock = fetch(spec, mode, key)
    assert %StockResponse{finish_reason: :stop} = stock
    answer = StockResponse.text(stock)
    assert String.downcase(answer) =~ @title

    # ReqLLM supplies the hosted retrieval. Qualify the citation projector
    # on stock's actual terminal and carry the projection through the normal
    # host paths with a one-response script.
    parts = [%Part.Text{content: answer}]
    citations = Citations.project(spec.profile, stock, parts)
    evidence = assert_provider_citations(spec.provider, stock, citations, answer)
    response = Message.new_response(parts, citations: citations, finish_reason: :stop)
    assert_persistence_and_export(response, mode)

    IO.puts("Citations #{spec.provider}/#{mode} — #{evidence}")
  end

  defp fetch(%{provider: "openai", model: model}, mode, key) do
    web_search = %{
      type: "web_search",
      filters: %{allowed_domains: [@host]},
      search_context_size: "low"
    }

    request(mode, model, @web_prompt,
      api_key: key,
      max_completion_tokens: 1024,
      reasoning_effort: :low,
      tools: [web_search],
      tool_choice: :required,
      provider_options: [store: false, openai_max_tool_calls: 1]
    )
  end

  defp fetch(%{provider: "google", model: model}, mode, key) do
    request(mode, model, @web_prompt,
      api_key: key,
      max_tokens: 2048,
      reasoning_effort: :low,
      provider_options: [google_grounding: %{enable: true}, google_include_thoughts: false]
    )
  end

  defp fetch(%{provider: "anthropic", model: model}, mode, key) do
    document =
      ContentPart.provider_block(:anthropic, %{
        type: "document",
        source: %{type: "text", media_type: "text/plain", data: @document},
        title: "Synthetic JSONPlaceholder post 1",
        citations: %{enabled: true}
      })

    owner = self()

    # Capture the native citation before stock decodes the very same bytes.
    # Only the HTTPS request uses the real key.
    handler = fn %{path: "/v1/messages", body: body, headers: headers} ->
      {:plug, fn _socket -> forward_anthropic(owner, body, headers, key) end}
    end

    relay = start_supervised!({MCPHTTPServer, owner: owner, handler: handler})
    base_url = String.replace_suffix(MCPHTTPServer.url(relay), "/mcp", "")
    prompt = [ReqLLM.Context.user([document, ContentPart.text(@question)])]

    stock =
      request(mode, model, prompt,
        api_key: "loopback",
        base_url: base_url,
        max_tokens: 256,
        reasoning_effort: :none
      )

    assert_received {:anthropic_body, body}

    assert Enum.any?(anthropic_citations(mode, body), &cites_document?/1),
           "Anthropic did not emit a native citation for the document"

    assert [_] = MCPHTTPServer.journal(relay)
    stock
  end

  defp request(mode, model, prompt, opts) do
    opts = opts ++ [max_retries: 0, total_timeout: 60_000, req_http_options: [redirect: false]]

    case mode do
      :buffered ->
        assert {:ok, response} = ReqLLM.generate_text(model, prompt, opts)
        response

      :streaming ->
        assert {:ok, stream} = ReqLLM.stream_text(model, prompt, opts)
        assert {:ok, response} = ReqLLM.StreamResponse.process_stream(stream)
        response
    end
  end

  defp forward_anthropic(owner, body, headers, key) do
    upstream_headers =
      Map.take(headers, ["accept", "anthropic-version", "content-type"])
      |> Map.put("x-api-key", key)
      |> Map.to_list()

    response =
      Req.post!("https://api.anthropic.com/v1/messages",
        body: body,
        headers: upstream_headers,
        decode_body: false,
        receive_timeout: 50_000,
        redirect: false,
        retry: false
      )

    send(owner, {:anthropic_body, response.body})
    content_type = Req.Response.get_header(response, "content-type") |> List.first()
    {response.status, [{"content-type", content_type}], response.body}
  end

  defp anthropic_citations(:buffered, body) do
    for %{"type" => "text", "citations" => citations} <- Jason.decode!(body)["content"],
        citation <- citations,
        do: citation
  end

  defp anthropic_citations(:streaming, body) do
    for %{
          data: %{
            "type" => "content_block_delta",
            "delta" => %{"type" => "citations_delta", "citation" => citation}
          }
        } <- SSE.parse_sse_binary(body),
        do: citation
  end

  defp cites_document?(%{
         "type" => "char_location",
         "document_index" => 0,
         "cited_text" => quote,
         "start_char_index" => start,
         "end_char_index" => stop
       })
       when is_integer(start) and is_integer(stop) and start >= 0 and stop > start and
              stop <= byte_size(@document) do
    # The source text is ASCII. Its character and byte offsets coincide.
    quote == binary_part(@document, start, stop - start) and quote =~ @title
  end

  defp cites_document?(_), do: false

  defp assert_provider_citations("openai", stock, citations, _answer) do
    annotations = StockResponse.annotations(stock)

    assert Enum.any?(annotations, fn
             %{
               "type" => "url_citation",
               "url" => url,
               "start_index" => start,
               "end_index" => stop
             }
             when is_integer(start) and is_integer(stop) and start >= 0 and stop > start ->
               document_url?(url) and
                 Enum.any?(citations, &match?(%Citation{kind: :url, source: ^url}, &1))

             _ ->
               false
           end),
           "Responses did not retain a ranged native annotation and its source reference"

    assert Enum.all?(citations, &is_nil(&1.answer_range))
    "native range observed, #{length(citations)} accepted references without answer ranges"
  end

  defp assert_provider_citations("google", stock, citations, answer) do
    assert Enum.any?(citations, fn
             %Citation{
               kind: :url,
               source: url,
               title: title,
               answer_range: %Citation.Range{unit: :byte} = range
             } ->
               excerpt = Citation.answer_slice(answer, range)

               gemini_document?(url, title) and is_binary(excerpt) and
                 String.downcase(excerpt) =~ "sunt aut facere"

             _ ->
               false
           end),
           "Gemini did not ground the title in the expected source with a valid byte range"

    queries = get_in(stock.provider_meta, ["google", "grounding_metadata", "webSearchQueries"])
    query_count = if is_list(queries) and queries != [], do: length(queries), else: "unknown"

    "#{length(citations)} accepted references and a verified grounded range (#{query_count} search queries)"
  end

  defp assert_provider_citations("anthropic", stock, citations, _answer) do
    assert StockResponse.sources(stock) == []
    assert StockResponse.annotations(stock) == []
    assert citations == []
    "native document citation observed, zero citations retained by stock ReqLLM 1.32.0"
  end

  defp document_url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: @host, path: path} ->
        path in [nil, "/", "/index.html", "/guide", "/guide/", "/posts/1"]

      _ ->
        false
    end
  end

  defp document_url?(_), do: false

  defp gemini_document?(url, title) do
    document_url?(url) or
      (google_redirect?(url) and is_binary(title) and
         String.contains?(String.downcase(title), "jsonplaceholder"))
  end

  defp google_redirect?(url) do
    match?(
      %URI{
        scheme: "https",
        host: "vertexaisearch.cloud.google.com",
        path: "/grounding-api-redirect/" <> _
      },
      URI.parse(url)
    )
  end

  defp assert_persistence_and_export(response, mode) do
    store_name = __MODULE__
    start_supervised!({Store.ETS, name: store_name})
    store = {Store.ETS, store_name}
    id = "live-citations"
    namespace = "qualification"

    agent =
      ExAgent.new(model: %Test{script: [response]}, usage_limits: %UsageLimits{request_limit: 1})

    continuation = %{
      durability: :ephemeral,
      lease_ms: 60_000,
      expires_at: nil,
      definition: %{"id" => id, "version" => "1"},
      policy: %{"id" => id, "version" => "1"},
      model_ref: %{"id" => "script", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }

    opts = [
      agent: agent,
      agent_id: id,
      namespace: namespace,
      store: store,
      continuation: continuation
    ]

    {:ok, server} = Server.start_link(opts)

    assert {:ok, %Result{status: :succeeded, output_mode: :text, request_count: 1} = result} =
             Server.chat(server, @question, stream_text: mode == :streaming)

    output = result.output
    assert output == Response.text(response)
    assert Result.citations(result) == Response.citations(response)
    stored_response = List.last(result.new_messages)
    assert Response.citations(stored_response) == Result.citations(result)
    assert_export(server, result)

    assert {:ok, %{record: %{"execution" => %{"state" => "completed"}, "snapshot" => snapshot}}} =
             Continuation.get(Store.scoped(store, namespace), id, diagnostics: true)

    assert {:ok, history} = Message.from_json(snapshot["message_history"])
    assert List.last(history) == stored_response

    assert :ok = GenServer.stop(server)
    {:ok, restored} = Server.start_link(Keyword.put(opts, :missing, :error))
    assert {:ok, %{items: [^stored_response]}} = Server.history_page(restored, limit: 1)
    assert {:ok, %{items: [^output]}} = Server.history_page(restored, limit: 1, projection: :chat)
    assert :ok = GenServer.stop(restored)
  end

  defp assert_export(server, result) do
    assert {:ok, %{items: events}} = Server.events_since(server, nil)
    assert [model_event] = Enum.filter(events, &(&1.type == :model_response))
    assert [terminal] = Enum.filter(events, &(&1.type == :run_finished))

    citations = Result.citations(result)
    encoded = citations |> Jason.encode!() |> Jason.decode!()
    assert (model_event.payload.response["citations"] || []) == encoded
    assert (terminal.payload[:citations] || []) == encoded

    assert Event.strip_content(model_event).payload.response == nil
    stripped = Event.strip_content(terminal)
    assert stripped.payload[:citations] == nil
    assert stripped.payload[:new_messages] == nil
    assert stripped.payload[:output] == nil

    export = Jason.encode!([Event.strip_content(model_event), stripped])
    refute export =~ @title
    for %Citation{kind: :url, source: url} <- citations, do: refute(export =~ url)
  end
end
