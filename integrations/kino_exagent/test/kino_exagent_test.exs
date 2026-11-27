defmodule KinoExAgentTest do
  use ExUnit.Case, async: true
  import Kino.Test

  alias ExAgent.{Event, Guardrail, Models.Test, Server}
  alias ExAgent.Message.{Response, Part, Usage}

  setup :configure_livebook_bridge

  test "the Kino protocol projects results, model responses, and content-free events" do
    assert {:ok, result} =
             ExAgent.run(ExAgent.new(model: %Test{script: ["Final answer"]}), "User input")

    result = %{result | model: "private-model-state"}
    output = Kino.Render.to_livebook(result)
    assert inspect(output) =~ "Final answer"
    assert inspect(output) =~ "input unknown · output unknown"
    assert inspect(output) =~ "Estimated cost · unknown"
    refute inspect(output) =~ "private-model-state"
    refute inspect(output) =~ "User input"

    response = %Response{
      parts: [
        %Part.Text{content: "Answer"},
        %Part.Text{content: "Narration", phase: :commentary},
        %Part.Thinking{content: "Private reasoning"},
        %Part.ToolCall{tool_name: "lookup", tool_call_id: "1", args: %{"secret" => "tool args"}}
      ],
      continuation: %{"private" => "backend state"}
    }

    rendered = response |> Kino.Render.to_livebook() |> inspect()
    assert rendered =~ "Answer"
    refute rendered =~ "Narration"
    refute rendered =~ "Private reasoning"
    refute rendered =~ "tool args"
    refute rendered =~ "backend state"

    event =
      Event.new(
        type: :text_delta,
        seq: 1,
        payload: %{text: "private delta", step: 2},
        metadata: %{secret: "private metadata"}
      )

    rendered = event |> Kino.Render.to_livebook() |> inspect()
    assert rendered =~ "text_delta"
    assert rendered =~ "step"
    refute rendered =~ "private delta"
    refute rendered =~ "private metadata"
  end

  test "a form submission streams the draft and then replaces it with server history" do
    {server, ref, transcript} = mount("Preview only", "Confirmed final", [])
    submit(ref, "My question")
    assert_receive {:model_waiting, worker}, 2_000

    assert_output(
      %{
        type: :frame_update,
        update: {:replace, [%{type: :plain_text, text: "Generating…\n\nPreview only"}]}
      },
      2_000
    )

    send(worker, :finish)

    assert_output(
      %{
        type: :frame_update,
        ref: ^transcript,
        update: {:replace, [%{type: :plain_text, text: text}]}
      },
      2_000
    )

    assert text =~ "My question"
    assert text =~ "Confirmed final"
    refute text =~ "Preview only"
    assert {:ok, %{status: :idle}} = Server.history_page(server)
  end

  test "guarded content never enters a provisional widget frame" do
    guard = Guardrail.output("accept", fn _ -> :ok end)

    {_server, ref, transcript} =
      mount("Private candidate", "Accepted output", capabilities: [guard])

    submit(ref, "Check")
    assert_receive {:model_waiting, worker}, 2_000
    send(worker, :finish)

    assert_output(
      %{
        type: :frame_update,
        ref: ^transcript,
        update: {:replace, [%{type: :plain_text, text: text}]}
      },
      2_000
    )

    assert text =~ "Accepted output"
    refute text =~ "Private candidate"

    refute_receive {:livebook_put_output,
                    %{update: {:replace, [%{text: "Generating…\n\nPrivate candidate"}]}}}
  end

  test "the result renderer labels an incomplete cost as a known subtotal" do
    usage =
      Usage.with_estimated_cost(%Usage{input_tokens: 0, output_tokens: nil}, {:partial, 0.5})

    agent = ExAgent.new(model: %Test{script: ["Answer"], usage: usage})
    assert {:ok, %{cost_cents: nil, cost_status: :unknown} = result} = ExAgent.run(agent, "Ask")
    assert %{outputs: [%{text: summary}, _]} = Kino.Render.to_livebook(result)
    assert summary =~ "input 0 · output unknown · partial"
    assert summary =~ "Estimated cost · 0.5 cents (known subtotal)"
  end

  defp mount(preview, answer, opts) do
    parent = self()

    await = fn ->
      send(parent, {:model_waiting, self()})

      receive do
        :finish -> :ok
      after
        4_000 -> :timeout
      end
    end

    response = %Response{parts: [%Part.Text{content: answer}], finish_reason: :stop}
    script = Test.stream([{:text_delta, preview}, {:await, await}], {:finish, response})
    agent = ExAgent.new([model: %Test{script: [script]}] ++ opts)
    server = start_supervised!({Server, agent: agent, agent_id: "notebook"})

    %{outputs: [%{ref: transcript}, _activity, %{ref: form}]} =
      server |> KinoExAgent.chat() |> Kino.Render.to_livebook()

    assert_output(%{type: :frame_update, update: {:replace, [%{text: "Ready"}]}}, 2_000)
    {server, form, transcript}
  end

  defp submit(ref, prompt) do
    send(
      Kino.SubscriptionManager,
      {:event, ref, %{origin: "test", type: :submit, data: %{prompt: prompt}}}
    )
  end
end
