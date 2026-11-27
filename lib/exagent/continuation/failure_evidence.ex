defmodule ExAgent.Continuation.FailureEvidence do
  @moduledoc false

  alias ExAgent.Message
  alias ExAgent.Continuation.{Frame, Record}

  # A failed turn rolls the conversation back. An opted-in writer can keep the
  # current turn separately, using only bodies from the preceding checkpoint.
  def capture(
        %{
          "snapshot" => %{"message_history" => history},
          "execution" => %{
            "effects" => effects,
            "progress" => %{
              "runtime" => %{"frame_version" => 3, "first_new_message_index" => first} = frame
            }
          }
        },
        progress
      ) do
    with true <- frame["children"] in [nil, %{}] and is_nil(frame["handoff"]),
         true <- progress["runtime"]["first_new_message_index"] == first,
         true <- is_nil(progress["guardrail_terminal"]["stream"]),
         {:ok, messages} <- Message.from_json(history),
         [_ | _] = turn <- Enum.drop(messages, first) do
      request = frame["model_request_id"]

      calls =
        for %{
              "state" => "confirmed",
              "intent" => %{
                "kind" => "tool",
                "call_id" => id,
                "payload" => %{"phase" => "dispatch", "model_request_id" => ^request}
              },
              "outcome" => %{"data" => %{"phase" => "final"}}
            } <- Map.values(effects),
            do: id

      %{
        "history" => Message.to_json(turn),
        "outcomes" => Map.take(frame["outcomes"], calls)
      }
    else
      _ -> nil
    end
  end

  def capture(_, _), do: nil

  def matches?(record, %{"failure_evidence" => evidence} = progress, state),
    do: state == "failed" and is_map(evidence) and evidence === capture(record, progress)

  def matches?(_, _, _), do: true

  def valid?(%{
        "state" => "failed",
        "progress" => %{"runtime" => %{"frame_version" => 3}, "failure_evidence" => evidence}
      }) do
    Record.exact?(evidence, ~w(history outcomes)) and
      match?({:ok, [_ | _]}, Message.from_json(evidence["history"])) and
      is_map(evidence["outcomes"]) and
      Enum.all?(evidence["outcomes"], fn {id, _} ->
        Record.text?(id) and
          match?(%Message.Part.ToolReturn{}, Frame.outcome_evidence(evidence, id))
      end)
  end

  def valid?(%{"progress" => %{"failure_evidence" => _}}), do: false
  def valid?(_), do: true

  def history(%{"snapshot" => %{"message_history" => history}, "execution" => execution}) do
    with {:ok, messages} <- Message.from_json(history),
         {:ok, turn} <- turn(execution["progress"]["failure_evidence"]) do
      {:ok, messages ++ turn}
    end
  end

  def turn(%{"history" => history}), do: Message.from_json(history)
  def turn(nil), do: {:ok, []}
end
