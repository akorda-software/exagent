defmodule BackgroundAgentScoreTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Jobs, Message.Part, Models.Test}
  alias Example.Background

  test "returns a job ID before the worker completes and resolves it in scope" do
    owner = self()
    jobs = start_supervised!({Jobs, namespace: "mine"}, id: :mine)
    other = start_supervised!({Jobs, namespace: "other"}, id: :other)

    worker_model = %Test{
      script: [
        fn messages, _params ->
          send(owner, {:work, self(), messages})

          receive do
            :finish -> "Summary ready"
          after
            5_000 -> raise "Worker was not released"
          end
        end
      ]
    }

    start = %Part.ToolCall{
      tool_name: "summarize",
      tool_call_id: "summarize-1",
      args: %{"prompt" => "Summarize this note."}
    }

    query = fn messages, _params ->
      [%Part.ToolReturn{content: %{"job_id" => id}}] = returns(messages, "summarize")

      status = %Part.ToolCall{
        tool_name: "job_status",
        tool_call_id: "status-1",
        args: %{"job_id" => id}
      }

      {:tool_calls, [status]}
    end

    model = %Test{script: [{:tool_calls, [start]}, query, "Submitted."]}
    parent = Background.agent(model, jobs, ExAgent.new(model: worker_model))

    assert {:ok, %{status: :succeeded, output: "Submitted."} = result} =
             ExAgent.run(parent, "Send this note for summarization.")

    assert [%Part.ToolReturn{status: :succeeded, content: %{"job_id" => id}}] =
             returns(result.new_messages, "summarize")

    assert [
             %Part.ToolReturn{
               status: :succeeded,
               content: %{"job_id" => ^id, "status" => "running"}
             }
           ] = returns(result.new_messages, "job_status")

    assert_receive {:work, worker, messages}, 1_000

    assert Enum.any?(
             Enum.flat_map(messages, & &1.parts),
             &match?(%Part.User{content: "Summarize this note."}, &1)
           )

    assert {:ok, %{status: :running}} = Jobs.status(jobs, id)
    assert {:error, :not_found} = Jobs.status(other, id)

    send(worker, :finish)
    assert {:ok, %{status: :succeeded, result: "Summary ready"}} = Jobs.wait(jobs, id, 1_000)
  end

  defp returns(messages, name) do
    for message <- messages,
        %Part.ToolReturn{tool_name: ^name} = part <- message.parts,
        do: part
  end
end
