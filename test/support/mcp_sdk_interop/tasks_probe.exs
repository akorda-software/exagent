defmodule ExAgent.MCP.TasksSDKProbe do
  use ExUnit.Case, async: false

  alias ExAgent.MCP.Client
  alias ExAgent.MCP.Client.Tasks

  test "an official SDK peer completes one task and confirms cancellation of another" do
    peer =
      Port.open({:spawn_executable, System.find_executable("env")}, [
        :binary,
        :exit_status,
        :use_stdio,
        {:line, 4096},
        {:args, ["-i", System.fetch_env!("MCP_TS_NODE"), System.fetch_env!("MCP_TASKS_PEER")]}
      ])

    assert_receive {^peer, {:data, {:eol, "READY " <> url}}}, 5_000
    start_supervised!({Finch, name: __MODULE__.Finch, pools: %{default: [protocols: [:http1]]}})

    client =
      start_supervised!({
        Client,
        transport: :streamable_http,
        protocol_version: "2026-07-28",
        tasks: true,
        finch: __MODULE__.Finch,
        url: url
      })

    assert {:ok, [%{name: "receipt"}]} = Client.tools(client)
    assert {:ok, "SDK_TASK_OK"} = Client.call_tool(client, "receipt", %{"label" => "complete"})

    assert {:task, %{"taskId" => id, "status" => "working", "pollIntervalMs" => interval}} =
             Tasks.start_tool(client, "receipt", %{"label" => "cancel"})

    assert :ok = Tasks.cancel_task(client, id)
    Process.sleep(interval)
    assert {:ok, %{"taskId" => ^id, "status" => "cancelled"}} = Tasks.get_task(client, id)

    Port.command(peer, "verify\n")
    assert_receive {^peer, {:exit_status, 0}}, 5_000
  end
end
