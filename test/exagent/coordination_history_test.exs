defmodule ExAgent.CoordinationHistoryTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Coordination, Message, Model, Retention}
  alias ExAgent.Message.Part
  alias ExAgent.Models.Test
  alias ExAgent.Test.{Image, WAV}

  test "the finite transcript preserves recent turns and the entire subtask prompt" do
    prompt = "Exact subtask " <> String.duplicate("λ", 62)
    limit = 840

    history = [
      request(String.duplicate("ancient context ", 180)),
      answer("old answer"),
      request("prior relevant question"),
      Message.new_response(
        [
          %Part.Thinking{content: "prior reasoning", signature: "prior signature"},
          %Part.ToolCall{
            tool_name: "past_lookup",
            tool_call_id: "prior-call-id",
            args: %{"private" => "old arguments"}
          }
        ],
        finish_reason: :tool_calls
      ),
      Message.new_request([
        %Part.ToolReturn{
          tool_name: "past_lookup",
          tool_call_id: "prior-call-id",
          content: "confirmed lookup",
          status: :succeeded
        }
      ]),
      answer("prior relevant answer")
    ]

    assert Retention.bytes(history) > limit
    child = recording_child(self())

    parent =
      parent(
        Coordination.delegation_tool(child, history: :transcript, max_history_bytes: limit),
        prompt,
        [
          %Part.Text{content: "ongoing response commentary", phase: :commentary},
          %Part.Thinking{content: "ongoing reasoning", signature: "ongoing signature"}
        ]
      )

    assert {:ok, %{output: "parent finished"}} =
             ExAgent.run(parent, "latest parent turn", message_history: history)

    assert_received {:child_input, [%Part.User{content: view}]}
    assert Retention.bytes(view) <= limit
    assert String.ends_with?(view, prompt)
    assert view =~ "latest parent turn"
    assert view =~ "prior relevant question"
    assert view =~ "prior relevant answer"
    assert view =~ "confirmed lookup"
    assert view =~ "bytes omitted"

    for omitted <- [
          "old arguments",
          "prior-call-id",
          "prior reasoning",
          "prior signature",
          "ongoing response commentary",
          "ongoing reasoning",
          "ongoing signature",
          "Assistant called",
          "delegate-call-id"
        ] do
      refute view =~ omitted
    end
  end

  test "a subtask prompt above the history budget still reaches the child intact" do
    prompt = String.duplicate("same task ✓\n", 40)
    child = recording_child(self())
    tool = Coordination.delegation_tool(child, history: :transcript, max_history_bytes: 256)
    assert Retention.bytes(prompt) > 256

    assert {:ok, _} = ExAgent.run(parent(tool, prompt), "omit this history")
    assert_received {:child_input, [%Part.User{content: ^prompt}]}
  end

  test "attachment grants are opt-in, use the latest input, and respect child image support" do
    image = %{"type" => "image", "media_type" => "image/png", "data" => Image.png_base64()}

    audio = %{
      "type" => "file",
      "media_type" => "audio/wav",
      "data" => Base.encode64(WAV.mono(<<128, 132>>)),
      "filename" => "private.wav"
    }

    clip = Map.delete(audio, "filename")
    reference = Part.User.file_reference(:test, "files/latest", "application/pdf", 17)
    previous = Part.User.file_reference(:test, "files/previous", "application/pdf", 17)
    history = [request([previous]), answer("earlier answer")]

    input = [
      %{"type" => "text", "text" => "inspect the current attachments"},
      image,
      audio,
      reference
    ]

    profile = %{
      Model.profile(%Test{})
      | supports_audio_input: true,
        file_references: [{"test", "application/pdf"}]
    }

    grants = [share_images: true, share_audio: true, share_file_references: true]
    limit = 2_048

    for {child_profile, opts, attachments} <- [
          {profile, [], []},
          {profile, grants, [image, clip, reference]},
          {%{profile | supports_image_input: false}, grants, [clip, reference]}
        ] do
      child = recording_child(self(), child_profile)

      tool =
        Coordination.delegation_tool(
          child,
          [history: :transcript, max_history_bytes: limit] ++ opts
        )

      assert {:ok, _} =
               ExAgent.run(parent(tool, "child task", [], profile), input,
                 message_history: history
               )

      assert_received {:child_input, [%Part.User{content: view}]}

      {text, passed} =
        case view do
          [%{"type" => "text", "text" => text} | passed] -> {text, passed}
          text when is_binary(text) -> {text, []}
        end

      assert passed == attachments
      assert Retention.bytes(view) <= limit
      assert text =~ "inspect the current attachments"
      assert String.ends_with?(text, "child task")

      for marker <- [
            "private.wav",
            "files/latest",
            "files/previous",
            image["data"],
            audio["data"]
          ] do
        refute text =~ marker
      end
    end
  end

  test "delegation validates history, every grant and the same byte range as Handoff" do
    child = recording_child(self())

    for {opts, key} <- [
          {[history: :fork], :history},
          {[share_images: :yes], :share_images},
          {[share_audio: nil], :share_audio},
          {[share_file_references: 1], :share_file_references},
          {[max_history_bytes: 255], :max_history_bytes},
          {[max_history_bytes: 1_048_577], :max_history_bytes}
        ] do
      assert_raise ArgumentError, ~r/option #{inspect(key)}/, fn ->
        Coordination.delegation_tool(child, opts)
      end
    end

    for bytes <- [256, 1_048_576] do
      assert %ExAgent.Tool{} = Coordination.delegation_tool(child, max_history_bytes: bytes)
    end

    for option <- [
          history: :transcript,
          share_images: true,
          share_audio: true,
          share_file_references: true
        ] do
      assert_raise ArgumentError, ~r/option :continuation/, fn ->
        Coordination.delegation_tool(child, [option, continuation: %{}])
      end
    end

    assert_raise ArgumentError, ~r/option :continuation/, fn ->
      Coordination.delegation_tool(child, history: :transcript, continuation: nil)
    end
  end

  defp recording_child(owner, profile \\ nil) do
    model = %Test{
      profile: profile,
      script: [
        fn messages, _ ->
          send(owner, {:child_input, Message.parts(messages)})
          "child finished"
        end
      ]
    }

    ExAgent.new(model: model)
  end

  defp parent(tool, prompt, extra_parts \\ [], profile \\ nil) do
    call = %Part.ToolCall{
      tool_name: tool.name,
      tool_call_id: "delegate-call-id",
      args: %{"prompt" => prompt}
    }

    response = Message.new_response(extra_parts ++ [call], finish_reason: :tool_calls)

    ExAgent.new(
      model: %Test{script: [response, "parent finished"], profile: profile},
      tools: [tool]
    )
  end

  defp request(content), do: Message.new_request([%Part.User{content: content}])

  defp answer(content),
    do: Message.new_response([%Part.Text{content: content}], finish_reason: :stop)
end
