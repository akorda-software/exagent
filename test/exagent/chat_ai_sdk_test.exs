defmodule ExAgent.Chat.AISDKTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Chat, Event}
  alias ExAgent.Chat.AISDK

  test "v7 message framing keeps narration transient and replaces the provisional answer" do
    assert Map.new(AISDK.headers()) == %{
             "content-type" => "text/event-stream",
             "cache-control" => "no-cache",
             "connection" => "keep-alive",
             "x-vercel-ai-ui-message-stream" => "v1",
             "x-accel-buffering" => "no"
           }

    events =
      [
        event(1, :run_started),
        event(2, :commentary_delta, %{text: "Progress", output_guarded?: false}),
        event(3, :text_delta, %{text: "Draft", output_guarded?: false}),
        event(3, :text_delta, %{text: "Duplicate", output_guarded?: false}),
        event(4, :thinking_delta, %{text: "Private reasoning"}),
        %{
          event(5, :text_delta, %{text: "Child", output_guarded?: false})
          | parent_run_id: "ancestor",
            root_run_id: "ancestor"
        },
        event(6, :run_finished, terminal("Accepted"))
      ]

    {state, chunks} = encode(encoder(), events)
    assert {_, ^chunks} = encode(encoder(), events)

    assert [
             %{"type" => "start", "messageId" => "turn"},
             %{"type" => "start-step"},
             %{
               "type" => "data-exagent-commentary",
               "id" => "owner:2",
               "data" => %{"delta" => "Progress"},
               "transient" => true
             },
             %{"type" => "text-start", "id" => id},
             %{"type" => "text-delta", "id" => id, "delta" => "Draft"},
             %{"type" => "reset-step"},
             %{"type" => "text-start", "id" => id},
             %{"type" => "text-delta", "id" => id, "delta" => "Accepted"},
             %{"type" => "text-end", "id" => id},
             %{"type" => "finish-step"},
             %{"type" => "finish"},
             :done
           ] = chunks

    assert AISDK.finished?(state)
    assert {^state, []} = AISDK.push(state, event(7, :run_finished, terminal("Duplicate")))
  end

  test "guarded output exposes only a confirmed projection" do
    {_, chunks} =
      encode(encoder(true), [
        event(1, :run_started),
        event(2, :text_delta, %{text: "Private candidate", output_guarded?: true}),
        event(3, :commentary_delta, %{text: "Private narration", output_guarded?: true}),
        event(4, :run_finished, %{
          status: :succeeded,
          output_kind: :structured,
          output: %{"value" => 7},
          persistence: %{status: :confirmed}
        })
      ])

    assert Enum.map(chunks, &type/1) == [
             "start",
             "start-step",
             "text-start",
             "text-delta",
             "text-end",
             "finish-step",
             "finish",
             :done
           ]

    assert %{"delta" => ~s({"value":7})} = Enum.at(chunks, 3)

    {state, chunks} =
      encode(encoder(true), [
        event(1, :run_finished, %{
          terminal("Unconfirmed secret")
          | persistence: %{status: :unconfirmed}
        })
      ])

    assert AISDK.finished?(state)
    assert Enum.map(chunks, &type/1) == ["start", "start-step", "error", :done]
    refute inspect(chunks) =~ "Unconfirmed secret"
  end

  test "each cancellation has its own acknowledgement semantics" do
    for {status, persistence, expected, finished?} <- [
          {:cancelled_before_start, :confirmed,
           ["start", "start-step", "data-exagent-status", "abort", :done], true},
          {:uncertain, :confirmed,
           ["start", "start-step", "data-exagent-status", "finish-step", "finish", :done], true},
          {:cancelled, :unconfirmed, ["start", "start-step", "data-exagent-status"], false}
        ] do
      event =
        event(1, :server_request_cancelled, %{
          status: status,
          persistence: %{mode: :atomic, status: persistence, revision: 2}
        })

      {state, chunks} = encode(encoder(), [event])
      assert AISDK.finished?(state) == finished?
      assert Enum.map(chunks, &type/1) == expected
    end
  end

  defp encoder(guarded? \\ false) do
    chat = %{Chat.new("tenant", "chat") | emitter_id: "owner", guarded?: guarded?}
    AISDK.new(chat, "turn")
  end

  defp event(seq, type, payload \\ %{}) do
    Event.new(
      seq: seq,
      type: type,
      run_id: "turn",
      root_run_id: "turn",
      namespace: "tenant",
      agent_id: "chat",
      emitter_id: "owner",
      payload: payload
    )
  end

  defp terminal(text),
    do: %{status: :succeeded, output_text: text, persistence: %{status: :confirmed}}

  defp encode(state, events) do
    {frames, state} =
      Enum.map_reduce(events, state, fn event, state ->
        {state, frame} = AISDK.push(state, event)
        {frame, state}
      end)

    chunks =
      frames
      |> IO.iodata_to_binary()
      |> String.split("\n\n", trim: true)
      |> Enum.map(fn
        "data: [DONE]" -> :done
        "data: " <> json -> Jason.decode!(json)
      end)

    {state, chunks}
  end

  defp type(:done), do: :done
  defp type(part), do: part["type"]
end
