defmodule ExAgent.Mix.MCPLockTest do
  use ExUnit.Case, async: false

  alias ExAgent.MCP.Snapshot
  alias ExAgent.Test.MCPHTTPServer
  alias Mix.Tasks.Exagent.Doctor
  alias Mix.Tasks.Exagent.Mcp.Lock

  @tag :tmp_dir
  test "the Mix task captures once and Doctor verifies the lock without running its source", %{
    tmp_dir: dir
  } do
    peer = start_supervised!({MCPHTTPServer, owner: self()})
    config = Application.fetch_env(:exagent, :exagent_mcp_lock)
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(shell)

      case config do
        {:ok, sources} -> Application.put_env(:exagent, :exagent_mcp_lock, sources)
        :error -> Application.delete_env(:exagent, :exagent_mcp_lock)
      end
    end)

    opts = [
      transport: :streamable_http,
      url: MCPHTTPServer.url(peer),
      protocol_version: "2025-06-18",
      finch: __MODULE__.Pool
    ]

    Application.put_env(:exagent, :exagent_mcp_lock, %{
      "inventory" => {__MODULE__, :source, [self(), opts]}
    })

    # The task requires a compiled host. Satisfy that prerequisite at the real
    # project root before using a temporary directory for the lock and Doctor.
    Mix.Task.run("compile")

    File.cd!(dir, fn ->
      assert_raise Mix.Error, ~r/endpoint ID/, fn -> Lock.run(["../inventory"]) end
      refute_received :read_source
      assert :ok = Lock.run(["inventory"])
      assert_received :read_source
      assert_received {:mix_shell, :info, ["Recorded priv/exagent/mcp/inventory.lock.json"]}
      assert Process.whereis(__MODULE__.Pool) == nil
      path = "priv/exagent/mcp/inventory.lock.json"
      bytes = File.read!(path)

      assert {:ok, %{"revision" => "2025-06-18", "tools" => [%{"name" => "echo"}]}} =
               Snapshot.decode(bytes)

      requests = MCPHTTPServer.journal(peer)
      Doctor.run(["--model", "test", "--check-mcp-lock", "--json"])
      assert_received {:mix_shell, :info, [report]}
      assert %{"status" => "ok", "details" => %{"locks" => 1}} = check(report)
      assert MCPHTTPServer.journal(peer) == requests
      refute_received :read_source

      File.write!(path, String.replace(bytes, "echo", "fake"))

      assert_raise Mix.Error, ~r/installation checks failed/, fn ->
        Doctor.run(["--check-mcp-lock", "--json"])
      end

      assert_received {:mix_shell, :info, [report]}

      assert %{
               "status" => "missing",
               "details" => %{"endpoint" => "inventory"},
               "action" => action
             } = check(report)

      assert action =~ "Restore"

      File.rm!(path)

      assert_raise Mix.Error, ~r/installation checks failed/, fn ->
        Doctor.run(["--check-mcp-lock", "--json"])
      end

      assert_received {:mix_shell, :info, [report]}
      assert %{"status" => "missing", "action" => action} = check(report)
      assert action =~ "mix exagent.mcp.lock"
      assert MCPHTTPServer.journal(peer) == requests
      refute_received :read_source
    end)
  end

  def source(test, opts) do
    send(test, :read_source)
    opts
  end

  defp check(report), do: Enum.find(Jason.decode!(report)["checks"], &(&1["id"] == "mcp.lock"))
end
