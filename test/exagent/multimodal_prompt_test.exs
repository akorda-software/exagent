defmodule ExAgent.MultimodalPromptTest do
  use ExUnit.Case, async: true

  alias ExAgent.Message
  alias ExAgent.Message.{Part, Request}
  alias ExAgent.Models.Test

  @pdf Base.encode64(<<"%PDF-1.4 fixture", 255, 254, 0, 1>>)

  defp agent(owner) do
    ExAgent.new(
      model: %Test{
        script: [
          fn messages, _params ->
            send(owner, {:messages, messages})
            "seen"
          end
        ]
      }
    )
  end

  test "a content list becomes canonical string-keyed parts that survive JSON" do
    prompt = [
      %{type: :text, text: "Summarize both. ✓"},
      %{type: "image_url", url: "https://example.com/a.png"},
      %{
        "type" => "file",
        "data" => @pdf,
        "media_type" => "application/pdf",
        "filename" => "a.pdf"
      }
    ]

    assert {:ok, result} = ExAgent.run(agent(self()), prompt)
    assert result.output == "seen"
    assert_receive {:messages, [%Request{parts: [%Part.User{content: content}]}]}

    assert content == [
             %{"type" => "text", "text" => "Summarize both. ✓"},
             %{"type" => "image_url", "url" => "https://example.com/a.png"},
             %{
               "type" => "file",
               "data" => @pdf,
               "media_type" => "application/pdf",
               "filename" => "a.pdf"
             }
           ]

    assert {:ok, decoded} = result.messages |> Message.to_json() |> Message.from_json()
    assert decoded == result.messages
  end

  test "an invalid content part fails before any model request" do
    invalid_text = <<"note ", 255>>

    for {prompt, index} <- [
          {[%{"type" => "text", "text" => "ok"}, %{"type" => "video", "url" => "x"}], 1},
          {[%{"type" => "image", "data" => "not base64!", "media_type" => "image/png"}], 0},
          {[%{"type" => "image_url", "url" => "file:///etc/passwd"}], 0},
          {[%{"type" => "text", "text" => "x", "extra" => "y"}], 0},
          {[%{"type" => "file", "data" => @pdf}], 0},
          {[%{"type" => "image", "data" => @pdf, "media_type" => ""}], 0},
          {[%{"type" => "text", "text" => "x"}, ExAgent.Message.Part.User.__struct__()], 1},
          {[%{{:bad, :key} => "x"}], 0},
          {[%{"type" => "text", :type => "text", "text" => "x"}], 0},
          {["plain string"], 0},
          {[%{type: :text, text: "ok"}, %{type: :text, text: invalid_text}], 1},
          {[%{type: :file, data: @pdf, media_type: "application/pdf", filename: invalid_text}],
           0},
          {[%{type: :file, data: @pdf, media_type: "application/" <> invalid_text}], 0},
          {[%{type: :image_url, url: "https://example.test/" <> invalid_text}], 0}
        ] do
      assert {:error,
              %ExAgent.RunError{
                reason: {:invalid_prompt_part, ^index},
                partial: %{messages: [], request_count: 0, tool_calls: 0}
              }} =
               ExAgent.run(agent(self()), prompt)
    end

    part = %{type: :text, text: "private input"}

    for prompt <- [[], nil, part, 7, [part | :bad_tail], invalid_text] do
      assert {:error,
              %ExAgent.RunError{
                reason: :invalid_prompt,
                partial: %{messages: [], request_count: 0, tool_calls: 0}
              }} = ExAgent.run(agent(self()), prompt)
    end

    refute_receive {:messages, _}, 0
  end

  test "inline files and images still require the standard Base64 alphabet and padding" do
    for {type, mime} <- [{"file", "audio/wav"}, {"image", "image/png"}] do
      for data <- ["YWJj", "AB==", "AAB=", "+//5YWJjYQ=="] do
        part = %{"type" => type, "media_type" => mime, "data" => data}
        assert {:ok, [^part]} = Part.User.normalize_content([part])
      end

      for data <- ["", "YQ", "YQ==YQ==", "YQ==\n", "YQ=_", "Y===", "YWJé", "_w=="] do
        part = %{"type" => type, "media_type" => mime, "data" => data}
        assert {:error, {:invalid_prompt_part, 0}} = Part.User.normalize_content([part])
      end
    end
  end

  test "string prompts are unchanged" do
    assert {:ok, %{output: "seen"}} = ExAgent.run(agent(self()), "hello")
    assert_receive {:messages, [%Request{parts: [%Part.User{content: "hello"}]}]}
  end

  test "prior history must contain messages and parts for their roles before model IO" do
    agent = agent(self())
    prior = Message.new_request([%Part.User{content: "private history"}])
    json = Message.to_json([prior])
    {:ok, restored} = Message.from_json(json)

    error =
      ":message_history must be a list of ExAgent.Message structs; decode persisted history with ExAgent.Message.from_json/1"

    for invalid <- [
          Jason.decode!(json),
          [%Message.Response{parts: prior.parts}],
          nil,
          [prior | :tail]
        ] do
      assert_raise ArgumentError, error, fn ->
        ExAgent.run(agent, "next", message_history: invalid)
      end
    end

    refute_received {:messages, _}

    for history <- [restored, []] do
      assert {:ok, result} = ExAgent.run(agent, "next", message_history: history)
      assert result.messages == history ++ result.new_messages
    end
  end
end
