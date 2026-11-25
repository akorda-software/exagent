defmodule ExAgent.ReqLLMCitationsTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Message, Result}
  alias ExAgent.Message.{Citation, Part, Response}
  alias Citation.Range
  alias ExAgent.Models.ReqLLM, as: Adapter
  alias ExAgent.Models.ReqLLM.Citations
  alias ExAgent.Test.MCPHTTPServer
  alias ReqLLM.Message.ContentPart

  @url "https://docs.example.test/report"
  @file_id "file_fixture_report"
  @prefix "Résultat ⚗️ "
  @marker "[report](#{@url})"
  @answer @prefix <> @marker <> "."
  @start byte_size(@prefix)
  @stop @start + byte_size(@marker)
  @anthropic "anthropic:claude-sonnet-4-5"
  @openai "openai:gpt-5.5"
  @gemini "google:gemini-3.5-flash-lite"

  for mode <- [:buffered, :stream] do
    @mode mode

    test "OpenAI Responses #{mode} normalizes URL and file annotations" do
      annotations = [
        url_annotation(),
        Map.put(url_annotation(), "ignored_raw_data", "raw duplicate"),
        %{
          "type" => "file_citation",
          "file_id" => @file_id,
          "filename" => "report.pdf",
          "index" => 0
        },
        %{"type" => "file_path", "file_id" => "not_a_citation", "index" => 1}
      ]

      body = openai([text_part(@answer, annotations)])
      payload = if @mode == :buffered, do: json(body), else: openai_stream(body)
      agent = agent(@openai, "/v1", payload)

      assert {:ok, %Result{output: @answer} = result} = run(agent, @mode)
      assert [_, %Response{} = response] = result.messages

      assert [
               %Citation{
                 kind: :url,
                 source: @url,
                 title: "Private title",
                 answer_range: nil,
                 quote: nil
               },
               %Citation{
                 kind: :attachment,
                 source: @file_id,
                 title: "report.pdf",
                 answer_range: nil,
                 source_range: nil
               }
             ] = citations = Response.citations(response)

      assert citations == Result.citations(result)
      refute Message.to_json(result.messages) =~ "raw duplicate"
    end

    test "Responses #{@mode} cannot anchor an annotation to an earlier copy of its link" do
      first = @marker <> " is unrelated to this claim. "
      second = @marker <> " supports the finding."

      annotation = %{url_annotation() | "start_index" => 0, "end_index" => byte_size(@marker)}
      body = openai([text_part(first, []), text_part(second, [annotation])])
      payload = if @mode == :buffered, do: json(body), else: openai_stream(body)

      assert {:ok, %Result{output: output} = result} =
               @openai |> agent("/v1", payload) |> run(@mode)

      assert output == first <> second
      assert [%Citation{source: @url, answer_range: nil}] = Result.citations(result)
    end

    test "Gemini #{mode} checks the grounding segment and its original chunk index" do
      other = "https://docs.example.test/unanchored"
      unsafe = "data:text/plain;base64,cHJpdmF0ZQ=="
      body = gemini(other, unsafe)

      payload =
        if @mode == :buffered,
          do: json(body),
          else: sse_reply(["data: #{Jason.encode!(body)}\r\n\r\n"])

      assert {:ok, %Result{output: @answer} = result} =
               @gemini |> agent("/v1beta", payload) |> run(@mode)

      assert [
               %Citation{
                 kind: :url,
                 source: @url,
                 title: "Grounded",
                 quote: nil,
                 answer_range: %Range{unit: :byte, start: @start, end: @stop}
               },
               %Citation{kind: :url, source: ^other, answer_range: nil}
             ] = Result.citations(result)

      bytes = Message.to_json(result.messages)
      refute bytes =~ "groundingSupports"
      refute bytes =~ unsafe
    end

    test "Anthropic Messages #{mode} loses native document citations in stock 1.31" do
      source = anthropic_source()
      body = anthropic(source)
      payload = if @mode == :buffered, do: json(body), else: anthropic_stream(body, source)

      assert {:ok, %Result{output: @answer} = result} =
               @anthropic |> agent("", payload) |> run(@mode)

      assert [_, %Response{} = response] = result.messages
      assert Response.citations(response) == []
      refute Message.to_json(result.messages) =~ source["cited_text"]
    end
  end

  test "Responses source survives a flattened or unverifiable answer span" do
    local_annotation = %{
      url_annotation()
      | "start_index" => 0,
        "end_index" => String.length(@marker)
    }

    preceding = String.duplicate("unrelated ", 10)
    body = openai([text_part(preceding, []), text_part(@marker, [local_annotation])])

    assert {:ok, %{output: output} = result} =
             @openai |> agent("/v1", json(body)) |> run(:buffered)

    assert output == preceding <> @marker
    assert [%Citation{source: @url, answer_range: nil}] = Result.citations(result)
  end

  test "Responses retains file citations through history without replaying annotations or copying input" do
    annotation = %{"type" => "file_citation", "file_id" => @file_id, "filename" => "report.pdf"}
    payload = openai([text_part("A finding", [annotation])]) |> json()
    {agent, peer} = serve(@openai, "/v1", payload)
    pdf = Base.encode64("%PDF-1.4 citation fixture with unique content")
    image = ExAgent.Test.Image.png_base64()

    prompt = [
      %{type: "text", text: "Summarize"},
      %{type: "file", media_type: "application/pdf", data: pdf, filename: "report.pdf"},
      %{type: "image", media_type: "image/png", data: image}
    ]

    assert {:ok, result} = ExAgent.run(agent, prompt)
    assert [%Citation{kind: :attachment, source: @file_id}] = Result.citations(result)
    history = Message.to_json(result.messages)
    assert [_] = :binary.matches(history, pdf)
    assert [_] = :binary.matches(history, image)
    assert {:ok, messages} = Message.from_json(history)

    assert {:ok, _} = ExAgent.run(agent, "Continue", message_history: messages)
    assert [_, %{json: replay}] = MCPHTTPServer.journal(peer)
    wire = Jason.encode!(replay)
    assert [_] = :binary.matches(wire, pdf)
    assert [_] = :binary.matches(wire, image)
    refute wire =~ @file_id
    refute wire =~ "citations"
  end

  test "references that cannot fit are omitted whole and the number of citations is bounded" do
    body =
      openai([
        text_part("answer", [
          %{"type" => "file_citation", "file_id" => String.duplicate("id", 1025)}
          | for id <- 1..40 do
              %{"type" => "file_citation", "file_id" => "file_#{id}", "filename" => "report"}
            end
        ])
      ])

    assert {:ok, result} = @openai |> agent("/v1", json(body)) |> run(:buffered)
    assert Enum.map(Result.citations(result), & &1.source) == Enum.map(1..32, &"file_#{&1}")
  end

  test "normalized Anthropic document locations retain bounded UTF-8 excerpts" do
    excerpt = "é" <> String.duplicate("界", 10_000)
    source = %{anthropic_source() | "cited_text" => excerpt}

    char = %{
      "type" => "char_location",
      "document_index" => 2,
      "start_char_index" => 3,
      "end_char_index" => 8
    }

    block = %{
      "type" => "content_block_location",
      "document_index" => 3,
      "start_block_index" => 0,
      "end_block_index" => 1
    }

    stock = %ReqLLM.Response{
      id: "fixture",
      model: @anthropic,
      context: %ReqLLM.Context{messages: []},
      message: %ReqLLM.Message{
        role: :assistant,
        content: [ContentPart.text(@answer, %{"citations" => [source, char, block]})]
      }
    }

    assert [
             %Citation{
               kind: :document,
               source: 1,
               title: "Source PDF",
               quote: quote,
               source_range: %Range{unit: :page, start: 2, end: 3},
               answer_range: nil
             },
             %Citation{source: 2, source_range: %Range{unit: :character, start: 3, end: 8}},
             %Citation{source: 3, source_range: %Range{unit: :content_block, start: 0, end: 1}}
           ] = Citations.project(:anthropic_messages_v1, stock, [%Part.Text{content: @answer}])

    assert quote == "é" <> String.duplicate("界", 340)
    assert :binary.referenced_byte_size(quote) == byte_size(quote)
  end

  defp agent(model, suffix, payload) do
    {agent, _peer} = serve(model, suffix, payload)
    agent
  end

  defp serve(model, suffix, payload) do
    handler = fn _request -> payload end
    server = start_supervised!({MCPHTTPServer, owner: self(), handler: handler})
    base_url = String.replace_suffix(MCPHTTPServer.url(server), "/mcp", suffix)

    {ExAgent.new(model: Adapter.new(model: model, base_url: base_url, api_key: "fixture")),
     server}
  end

  defp run(agent, mode), do: ExAgent.run(agent, "Read the report", stream_text: mode == :stream)

  defp url_annotation do
    start = @prefix |> String.codepoints() |> length()

    %{
      "type" => "url_citation",
      "url" => @url,
      "title" => "Private title",
      "start_index" => start,
      "end_index" => start + String.length(@marker)
    }
  end

  defp text_part(text, annotations),
    do: %{"type" => "output_text", "text" => text, "annotations" => annotations}

  defp openai(content) do
    %{
      "id" => "resp_fixture",
      "object" => "response",
      "status" => "completed",
      "model" => "gpt-5.5",
      "output" => [
        %{
          "id" => "msg_fixture",
          "type" => "message",
          "role" => "assistant",
          "status" => "completed",
          "content" => content
        }
      ],
      "usage" => %{"input_tokens" => 11, "output_tokens" => 7, "total_tokens" => 18}
    }
  end

  defp openai_stream(%{"output" => [%{"content" => parts}]} = body) do
    events =
      parts
      |> Enum.with_index()
      |> Enum.flat_map(fn {part, index} ->
        location = %{"item_id" => "msg_fixture", "output_index" => 0, "content_index" => index}
        delta = event("response.output_text.delta", Map.put(location, "delta", part["text"]))

        [
          delta
          | Enum.map(part["annotations"], fn annotation ->
              event(
                "response.output_text.annotation.added",
                Map.put(location, "annotation", annotation)
              )
            end)
        ]
      end)

    sse_reply([
      event("response.created", %{"response" => Map.put(body, "output", [])})
      | events ++ [event("response.completed", %{"response" => body})]
    ])
  end

  defp gemini(other, unsafe) do
    segment = %{"startIndex" => @start, "endIndex" => @stop, "text" => @marker}

    grounding = %{
      "groundingChunks" => [
        %{"retrievedContext" => %{"uri" => "gs://fixture"}},
        %{"web" => %{"uri" => @url, "title" => "Grounded"}},
        %{"web" => %{"uri" => other}},
        %{"web" => %{"uri" => unsafe}}
      ],
      "groundingSupports" => [
        %{"groundingChunkIndices" => [1, 1], "segment" => segment},
        %{"groundingChunkIndices" => [2], "segment" => %{segment | "text" => "wrong text"}},
        %{"groundingChunkIndices" => [2], "segment" => Map.put(segment, "partIndex", 1)},
        %{"groundingChunkIndices" => [2], "segment" => %{segment | "startIndex" => 2}}
      ]
    }

    %{
      "candidates" => [
        %{
          "content" => %{"role" => "model", "parts" => [%{"text" => @answer}]},
          "finishReason" => "STOP",
          "groundingMetadata" => grounding
        }
      ],
      "usageMetadata" => %{"promptTokenCount" => 11, "candidatesTokenCount" => 7}
    }
  end

  defp anthropic_source do
    %{
      "type" => "page_location",
      "document_index" => 1,
      "document_title" => "Source PDF",
      "start_page_number" => 2,
      "end_page_number" => 3,
      "cited_text" => "private PDF quotation"
    }
  end

  defp anthropic(source) do
    %{
      "type" => "message",
      "id" => "msg_fixture",
      "role" => "assistant",
      "model" => "claude-sonnet-4-5",
      "content" => [%{"type" => "text", "text" => @answer, "citations" => [source]}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 11, "output_tokens" => 7}
    }
  end

  defp anthropic_stream(body, source) do
    sse_reply([
      event("message_start", %{"message" => %{body | "content" => [], "stop_reason" => nil}}),
      event("content_block_start", %{
        "index" => 0,
        "content_block" => %{"type" => "text", "text" => "", "citations" => []}
      }),
      event("content_block_delta", %{
        "index" => 0,
        "delta" => %{"type" => "text_delta", "text" => @answer}
      }),
      event("content_block_delta", %{
        "index" => 0,
        "delta" => %{"type" => "citations_delta", "citation" => source}
      }),
      event("content_block_stop", %{"index" => 0}),
      event("message_delta", %{"delta" => %{"stop_reason" => "end_turn", "stop_sequence" => nil}}),
      event("message_stop", %{})
    ])
  end

  defp json(body), do: {200, [{"content-type", "application/json"}], Jason.encode!(body)}
  defp sse_reply(events), do: {200, [{"content-type", "text/event-stream"}], Enum.join(events)}

  defp event(type, data),
    do: "event: #{type}\ndata: #{Jason.encode!(Map.put(data, "type", type))}\n\n"
end
