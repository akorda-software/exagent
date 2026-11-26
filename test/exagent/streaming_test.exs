defmodule ExAgent.StreamingTest do
  use ExUnit.Case, async: true

  alias ExAgent
  alias ExAgent.Message.{Part, Request}

  describe "ExAgent.run_stream/3 (offline via TestModel)" do
    test "the test model emits only nonempty chunks and preserves whitespace" do
      for {text, expected} <- [
            {" a  b\tc\r\nd é ", [" ", "a ", " ", "b\t", "c\r", "\n", "d ", "é "]},
            {"", []}
          ] do
        model = %ExAgent.Models.Test{label: text}
        stream = ExAgent.Model.request_stream(model, [], nil, %ExAgent.ModelRequestParameters{})
        chunks = for {:text_delta, chunk} <- stream, do: chunk
        assert chunks == expected
        assert Enum.join(chunks) == text
      end
    end

    test "2048 words in a scripted response fit within the streaming chunk limit" do
      text = String.duplicate("a ", 2_048)
      agent = ExAgent.new(model: %ExAgent.Models.Test{script: [text]})

      assert {:ok, %{output: ^text, request_count: 1}} =
               ExAgent.run(agent, "go", stream_text: true)
    end

    test "emits text deltas then a final :result" do
      model = %ExAgent.Models.Test{
        usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
        label: "hello streaming world"
      }

      agent = ExAgent.new(model: model, instructions: "be brief")

      events = agent |> ExAgent.run_stream("hi") |> Enum.to_list()

      deltas = for {:text_delta, %{step: 1, text: text}} <- events, do: text
      assert Enum.join(deltas) == "hello streaming world"

      result =
        ExAgent.Test.TestingAuditCore.assert_successful_text_stream(
          events,
          "hello streaming world",
          "test"
        )

      assert result.model == model

      assert %ExAgent.Message.Usage{
               input_tokens: 1,
               output_tokens: 1,
               accounting: %{"quality" => "reported"}
             } = result.usage
    end

    test "a full reduction retains the text and successful terminal" do
      model = %ExAgent.Models.Test{label: "one two three"}
      agent = ExAgent.new(model: model)

      {text, terminals} =
        ExAgent.run_stream(agent, "x")
        |> Enum.reduce({"", []}, fn
          {:text_delta, %{text: text}}, {acc, terminals} ->
            {acc <> text, terminals}

          {type, _} = terminal, {acc, terminals} when type in [:result, :error] ->
            {acc, terminals ++ [terminal]}

          _element, acc ->
            acc
        end)

      assert text == "one two three"
      assert [{:result, %{output: "one two three", status: :succeeded}}] = terminals
    end

    test "preserves instructions + user prompt in the streamed history" do
      model = %ExAgent.Models.Test{label: "ok"}
      agent = ExAgent.new(model: model, instructions: "be brief")

      {:result, %{messages: messages}} =
        ExAgent.run_stream(agent, "hi") |> Enum.to_list() |> List.last()

      assert [
               %Request{parts: [%Part.System{content: "be brief"}, %Part.User{content: "hi"}]},
               %ExAgent.Message.Response{}
             ] = messages
    end
  end
end
