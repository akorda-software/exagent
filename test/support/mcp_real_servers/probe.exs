defmodule ExAgent.MCPRealServers.Probe do
  @moduledoc false
  import ExUnit.Assertions
  alias ExAgent.Continuation.Frame
  alias ExAgent.MCP.Client
  alias ExAgent.Message.Part
  alias ExAgent.Models.Test
  alias ExAgent.{Permissions, Tool}

  @identity %{
    endpoint: %{"id" => "official-server", "version" => "1"},
    principal: %{"id" => "acceptance", "version" => "1"}
  }

  def run(server, artifacts) do
    assert System.get_env("EXAGENT_OFFLINE") == "1"
    {client, os_pid} = start(server, [])
    assert :sys.get_state(client).protocol_version == "2025-06-18"

    checks =
      try do
        {:ok, tools} = Client.tools(client)
        names = Enum.map(tools, & &1.name)
        # Every real schema passes the local schema boundary unchanged.
        prepared = Map.new(tools, fn tool -> {tool.name, ok!(Tool.prepare(tool))} end)
        checks = check(server["name"], client, prepared)
        %{tools: names, checks: checks}
      after
        stop(client, os_pid)
      end

    bound = Enum.map([nil, "2024-11-05"], &bound(server, &1))

    result =
      Map.merge(checks, %{
        server: server["name"],
        package: server["package"],
        version: server["version"],
        unbound_protocol: "2025-06-18",
        bound: bound,
        runtime: %{elixir: System.version(), otp: System.otp_release()}
      })

    File.write!(
      Path.join(artifacts, server["name"] <> ".json"),
      Jason.encode!(result, pretty: true) <> "\n"
    )

    IO.puts("MCP REAL SERVER PASS " <> server["name"])
  end

  defp check("everything", client, tools) do
    text = "synthetic á🙂\nsecond line"
    assert {:ok, "Echo: " <> ^text} = Client.call_tool(client, "echo", %{"message" => text})

    assert {:ok, "The sum of 2 and 3 is 5."} =
             Client.call_tool(client, "get-sum", %{"a" => 2, "b" => 3})

    location = %{"location" => "Chicago"}
    assert {:ok, weather_text} = Client.call_tool(client, "get-structured-content", location)
    assert %{"temperature" => _, "conditions" => _} = Jason.decode!(weather_text)

    assert {:ok, %{"temperature" => _, "conditions" => _}} =
             tools["get-structured-content"].call.(location)

    # A non-text block becomes a notice, never inlined base64.
    {:ok, image} = Client.call_tool(client, "get-tiny-image", %{})
    assert image =~ "Here's the image you requested:"
    assert image =~ "[image"
    assert byte_size(image) < 1_000

    # The server's own validation error is a tool error, not a transport failure.
    assert {:tool_error, invalid} = Client.call_tool(client, "get-sum", %{"a" => "x"})
    assert invalid =~ "Input validation error"

    echo = tools["echo"]
    sum = tools["get-sum"]

    for decision <- [:deny, :ask] do
      before = sent(client)
      assert %{status: :denied} = runtime(echo, %{"message" => "blocked"}, decision)
      assert sent(client) == before
    end

    before = sent(client)
    assert %{status: :validation_error} = runtime(sum, %{"a" => "x", "b" => 1}, :allow)
    assert sent(client) == before

    assert %{status: :succeeded, content: "Echo: allowed"} =
             runtime(echo, %{"message" => "allowed"}, :allow)

    assert sent(client) == before + 1

    assert %{status: :succeeded, content: "The sum of 4 and 5 is 9."} =
             runtime(sum, %{"a" => 4, "b" => 5}, :ask, approve: fn _ -> :approve end)

    assert sent(client) == before + 2
    assert %{pending: pending} = :sys.get_state(client)
    assert pending == %{}

    ~w(echo sum structured-content image-notice server-tool-error deny ask approve allow local-validation)
  end

  defp check("time", client, tools) do
    {:ok, now} = Client.call_tool(client, "get_current_time", %{"timezone" => "Europe/Madrid"})
    assert %{"timezone" => "Europe/Madrid", "datetime" => _} = Jason.decode!(now)

    {:ok, converted} =
      Client.call_tool(client, "convert_time", %{
        "source_timezone" => "Europe/Madrid",
        "time" => "12:00",
        "target_timezone" => "Asia/Tokyo"
      })

    assert %{"target" => %{"timezone" => "Asia/Tokyo"}} = Jason.decode!(converted)

    assert {:tool_error, message} =
             Client.call_tool(client, "get_current_time", %{"timezone" => "Not/AZone"})

    assert message =~ "Invalid timezone"

    # The run sees the server's isError as a tool error and continues to its answer.
    assert %{status: :tool_error, content: content} =
             runtime(tools["get_current_time"], %{"timezone" => "Not/AZone"}, :allow)

    assert content =~ "Invalid timezone"
    ~w(current-time convert-time server-tool-error run-continues-after-tool-error)
  end

  # A bound client pins its revision; the real server must answer with it.
  defp bound(server, pinned) do
    binding = if pinned, do: Map.put(@identity, :protocol_version, pinned), else: @identity
    {client, os_pid} = start(server, continuation_binding: binding)

    try do
      expected = pinned || "2025-06-18"
      assert :sys.get_state(client).protocol_version == expected
      {:ok, [tool | _]} = Client.tools(client)
      assert tool.execution_binding["protocol_version"] == expected
      assert {:ok, _} = Frame.fingerprint(tool)
      %{protocol_version: expected}
    after
      stop(client, os_pid)
    end
  end

  defp start(server, extra) do
    {:ok, client} =
      Client.start_link(
        [command: server["command"], args: server["args"], timeout: 15_000] ++ extra
      )

    Process.unlink(client)
    port = :sys.get_state(client).transport_ref
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    {client, os_pid}
  end

  # Closing the Port ends the sandbox; no server process may survive the client.
  defp stop(client, os_pid) do
    monitor = Process.monitor(client)
    assert :ok = Client.close(client)
    assert_receive {:DOWN, ^monitor, :process, ^client, :normal}, 5_000
    assert gone?(os_pid, 50)
  end

  defp gone?(_pid, 0), do: false

  defp gone?(pid, tries) do
    if File.exists?("/proc/#{pid}") do
      Process.sleep(100)
      gone?(pid, tries - 1)
    else
      true
    end
  end

  # Request IDs advance only when a request reaches the server.
  defp sent(client), do: :sys.get_state(client).id

  defp runtime(tool, args, decision, options \\ []) do
    model = %Test{
      script: [
        {:tool_calls, [%Part.ToolCall{tool_name: tool.name, tool_call_id: "real", args: args}]},
        "done"
      ]
    }

    agent = ExAgent.new(model: model, tools: [tool])
    permissions = Permissions.new!(rules: [{tool.name, decision}])

    assert {:ok, %{output: "done", messages: messages}} =
             ExAgent.run(agent, "acceptance", Keyword.put(options, :permissions, permissions))

    [result] = Enum.filter(ExAgent.Message.parts(messages), &match?(%Part.ToolReturn{}, &1))
    result
  end

  defp ok!({:ok, value}), do: value
end

defmodule ExAgent.MCPRealServers.AcceptanceTest do
  use ExUnit.Case, async: false
  @moduletag timeout: 120_000

  # Not a *_test.exs file: only run.py selects it, after preparing the sandbox.
  config = System.fetch_env!("EXAGENT_MCP_REAL_CONFIG") |> File.read!() |> Jason.decode!()

  for server <- config["servers"] do
    @server server
    test "official MCP server #{server["name"]} over stdio" do
      config = System.fetch_env!("EXAGENT_MCP_REAL_CONFIG") |> File.read!() |> Jason.decode!()
      ExAgent.MCPRealServers.Probe.run(@server, config["artifacts"])
    end
  end
end
