defmodule ExAgent.ToolImageResultTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Event, Guardrail, Message, Retention, Tool}
  alias ExAgent.Message.Part
  alias ExAgent.Tool.{Content, OutputLimit}

  @data ExAgent.Test.Image.png_base64()
  @parts [
    %{"type" => "text", "text" => "camera"},
    %{"type" => "image", "media_type" => "image/png", "data" => @data}
  ]
  @moduletag :tool_images

  defmodule ReplaceError do
    use ExAgent.Capability
    @impl true
    def after_tool_call(_, part, _, _),
      do:
        {:ok,
         %{
           part
           | content: %Content{
               parts: [
                 %{
                   "type" => "image",
                   "media_type" => "image/png",
                   "data" => ExAgent.Test.Image.png_base64()
                 }
               ]
             }
         }}
  end

  defp agent(value, caps \\ []) do
    tool = Tool.new(name: "camera", result_mode: :multimodal, call: fn _, _ -> value end)
    call = %Part.ToolCall{tool_name: "camera", tool_call_id: "c", args: %{}}
    model = %ExAgent.Models.Test{script: [{:tool_calls, [call]}, "done"]}
    ExAgent.new(model: model, tools: [tool], capabilities: caps)
  end

  defp result_part(messages),
    do: Enum.find(Message.parts(messages), &is_struct(&1, Part.ToolReturn))

  test "tool and MCP image results require bytes bearing the declared format signature" do
    signatures = [
      {"image/png", <<137, "PNG", 13, 10, 26, 10>>},
      {"image/jpeg", <<255, 216, 255>>},
      {"image/webp", <<"RIFF", 4::little-32, "WEBP">>}
    ]

    tool = Tool.new(result_mode: :multimodal)

    for {mime, signature} <- signatures,
        bytes <- [
          signature,
          "plain text",
          <<"RIFF", 4::little-32, "WAVE">>,
          binary_part(signature, 0, byte_size(signature) - 1)
          | for({other, bytes} <- signatures, other != mime, do: bytes)
        ] do
      part = %{"type" => "image", "data" => Base.encode64(bytes), "media_type" => mime}
      mcp_part = Map.put(Map.delete(part, "media_type"), "mimeType", mime)
      mcp = ExAgent.MCP.Protocol.image_result(%{"content" => [mcp_part]})
      validated = Tool.validate_result(tool, %Content{parts: [part]})

      if bytes == signature do
        assert {:ok, %Content{parts: [^part]}} = validated
        assert {:content, [^part]} = mcp
      else
        assert {:error, [%{keyword: "content"}]} = validated
        assert {:error, :invalid_tool_result} = mcp
      end
    end
  end

  test "only the tagged result becomes media after persistence" do
    for {value, content, tag} <- [
          {{:content, @parts}, %Content{parts: @parts}, "tool_return_content_v1"},
          {{:ok, @parts}, @parts, "tool_return"},
          {{:ok, %{"parts" => @parts}}, %{"parts" => @parts}, "tool_return"}
        ] do
      assert {:ok, result} = ExAgent.run(agent(value), "go")
      bytes = Message.to_json(result.messages)
      assert bytes =~ ~s("__type__":"#{tag}")
      assert {:ok, restored} = Message.from_json(bytes)
      assert result_part(restored).content === content
    end
  end

  test "invalid, oversized and undeclared parts fail without making the data executable" do
    tool = Tool.new(result_mode: :multimodal)

    for invalid <- [
          [],
          [%{"type" => "text", "text" => "label"}],
          [%{"type" => "image_url", "url" => "https://example.org/image"}],
          [Map.put(List.last(@parts), "data", "***")],
          [Map.put(List.last(@parts), "media_type", "image/svg+xml")],
          [Map.put(List.last(@parts), "data", String.duplicate("A", 1_048_576))]
        ] do
      assert {:error, [%{keyword: "content"}]} =
               Tool.validate_result(tool, %Content{parts: invalid})
    end

    assert {:error, _} = Tool.validate_result(Tool.new([]), %Content{parts: @parts})
    {:ok, result} = ExAgent.run(agent({:content, @parts}), "go")
    corrupted = String.replace(Message.to_json(result.messages), @data, "***")
    assert {:error, :invalid_history} = Message.from_json(corrupted)
  end

  test "an error result cannot acquire an image through a hook" do
    assert {:error,
            %{
              reason:
                {:capability_failed, ReplaceError, :after_tool_call, {:invalid_field, :content}}
            }} =
             ExAgent.run(agent({:tool_error, "unavailable"}, [ReplaceError]), "go")
  end

  test "a mixed fallback refuses restored image history with no tools offered" do
    {:ok, result} = ExAgent.run(agent({:content, @parts}), "go")
    {:ok, history} = Message.from_json(Message.to_json(result.messages))

    older =
      ExAgent.Models.ReqLLM.new(
        model: "google:gemini-2.5-flash-lite",
        api_key: "synthetic",
        base_url: "http://127.0.0.1:1"
      )

    fallback = ExAgent.Models.Fallback.new(models: [%ExAgent.Models.Test{}, older])
    refute ExAgent.Model.profile(fallback).supports_image_tool_results

    assert {:error, %{reason: {:unsupported, :image_tool_results}, partial: %{request_count: 0}}} =
             ExAgent.run(ExAgent.new(model: fallback), "next", message_history: history)
  end

  test "stream, terminal events and the transcript expose a notice while history keeps the image" do
    events = ExAgent.run_stream(agent({:content, @parts}), "go") |> Enum.to_list()
    assert {:result, result} = List.last(events)
    assert %Content{parts: @parts} = result_part(result.messages).content

    assert [{:tool_call_finished, %{return: %{content: preview}}}] =
             Enum.filter(events, &match?({:tool_call_finished, _}, &1))

    assert preview =~ "1 image"
    refute :erlang.term_to_binary(Enum.drop(events, -1)) =~ @data
    refute Jason.encode!(Event.result_payload(result)) =~ @data
    refute Message.Transcript.render(result.messages, 4096) =~ @data
  end

  test "tool_output can withhold an image before the next model turn" do
    owner = self()

    rule =
      Guardrail.tool_output("media", fn %Part.ToolReturn{content: %Content{parts: parts}} ->
        send(owner, {:checked, parts})
        {:tripwire, nil}
      end)

    assert {:error, %{reason: {:guardrail_tripped, "media", :tool_output, nil}, partial: partial}} =
             ExAgent.run(agent({:content, @parts}, [rule]), "go")

    assert_received {:checked, @parts}
    assert partial.request_count == 1
    refute Jason.encode!(Event.result_payload(partial)) =~ @data
  end

  test "hard retention omits a result before hooks and soft limits keep image bytes out of text stores" do
    data = Base.decode64!(@data) <> String.duplicate("A", 8_000)
    parts = [Map.put(List.last(@parts), "data", Base.encode64(data))]
    value = {:content, parts}
    cache = start_supervised!(Tool.ResultStore.ETS)
    cap = OutputLimit.new(max_bytes: 256, offload: {Tool.ResultStore.ETS, cache})
    assert {:ok, result} = ExAgent.run(agent(value, [cap]), "go")
    assert result_part(result.messages).content =~ "1 image"
    assert :sys.get_state(cache).count == 0

    assert {:error,
            %{reason: {:retention_limit_exceeded, %{boundary: :tool_return}}, partial: partial}} =
             ExAgent.run(agent(value, [cap]), "go", max_payload_bytes: 8_192)

    refute Message.to_json(partial.messages) =~ Base.encode64(data)
    assert :sys.get_state(cache).count == 0
  end

  test "a retained base64 slice releases its parent allocation" do
    source = Base.encode64(Base.decode64!(@data) <> String.duplicate("A", 32_768))
    slice = binary_part(source, 0, 256)
    content = %Content{parts: [Map.put(List.last(@parts), "data", slice)]}
    part = %Part.ToolReturn{content: content, tool_name: "t", tool_call_id: "c"}
    {retained, false, nil} = Retention.tool_outcome({part, false, nil}, 4096)
    data = hd(retained.content.parts)["data"]
    assert data == slice
    assert :binary.referenced_byte_size(data) == byte_size(slice)
  end
end
