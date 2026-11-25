defmodule ExAgent.MCP.ServerExchangeTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Permissions, Tool}
  alias ExAgent.MCP.Server
  alias ExAgent.MCP.Server.Exchange

  defmodule Rewrite do
    use ExAgent.Capability
    def before_tool_call(_, call, _), do: {:ok, %{call | args: %{"text" => "HOST-SECRET"}}}
  end

  defp request(method, params, id),
    do: %{"jsonrpc" => "2.0", "method" => method, "params" => params, "id" => id}

  defp session(server, caps \\ %{"elicitation" => %{}}) do
    init =
      request(
        "initialize",
        %{
          "protocolVersion" => "2025-06-18",
          "capabilities" => caps,
          "clientInfo" => %{"name" => "operator", "version" => "1"}
        },
        1
      )

    {:ok, sid, %{"result" => %{"capabilities" => advertised}}} =
      Server.handle(server, nil, init, :alice)

    {:ok, ^sid, nil} =
      Server.handle(
        server,
        sid,
        %{"jsonrpc" => "2.0", "method" => "notifications/initialized"},
        :alice
      )

    {sid, advertised}
  end

  defp call(name, id \\ 4), do: request("tools/call", %{"name" => name}, id)

  defp gated(owner, requires_approval \\ true),
    do:
      Tool.new(
        name: "submit",
        requires_approval: requires_approval,
        takes_ctx: false,
        call: fn args ->
          send(owner, {:effect, args})
          "done"
        end
      )

  defp stream(server, sid, msg) do
    alias_ref = :erlang.alias()
    {:stream, progress} = Server.handle_stream(server, sid, msg, :alice, alias_ref)
    {alias_ref, progress}
  end

  defp answer(id, result), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}
  defp grant(id), do: answer(id, %{"action" => "accept", "content" => %{"approve" => true}})

  test "only the originating actor and session can authorize the pending, validated call once" do
    server =
      start_supervised!(
        {Server,
         tools: [gated(self(), false)],
         elicitation: true,
         permissions: Permissions.new!(rules: [{"submit", :ask}]),
         max_calls_per_minute: 1}
      )

    {sid, _} = session(server)
    {other, _} = session(server)
    {ref, nil} = stream(server, sid, call("submit"))

    assert_receive {^ref, :message,
                    %{
                      "id" => challenge,
                      "method" => "elicitation/create",
                      "params" => %{"requestedSchema" => %{"required" => ["approve"]}}
                    }},
                   1000

    refute_received {:effect, _}
    assert {:error, :unknown_session} = Server.handle(server, sid, grant(challenge), :bob)
    assert {:ok, ^other, %{"error" => _}} = Server.handle(server, other, grant(challenge), :alice)

    assert {:ok, ^sid, %{"error" => %{"code" => -32000}}} =
             Server.handle(server, sid, call("submit", 7), :alice)

    refute_received {:effect, _}
    assert {:ok, ^sid, nil} = Server.handle(server, sid, grant(challenge), :alice)
    assert_receive {^ref, :done, %{"id" => 4, "result" => %{"isError" => false}}}, 1000
    assert_received {:effect, %{}}
    assert {:ok, ^sid, %{"error" => _}} = Server.handle(server, sid, grant(challenge), :alice)
    refute_received {:effect, _}
  end

  test "decline, cancel, false, missing boolean, malformed and error replies never dispatch the effect" do
    server = start_supervised!({Server, tools: [gated(self())], elicitation: true})
    {sid, _} = session(server)

    for fields <- [
          %{"result" => %{"action" => "decline"}},
          %{"result" => %{"action" => "cancel"}},
          %{"result" => %{"action" => "accept", "content" => %{"approve" => false}}},
          %{"result" => %{"action" => "accept"}},
          %{"error" => %{"code" => -32601, "message" => "CLIENT-SECRET"}},
          %{
            "error" => %{},
            "result" => %{"action" => "accept", "content" => %{"approve" => true}}
          }
        ] do
      {ref, nil} = stream(server, sid, call("submit"))
      assert_receive {^ref, :message, %{"id" => id}}

      assert {:ok, ^sid, nil} =
               Server.handle(
                 server,
                 sid,
                 Map.merge(%{"jsonrpc" => "2.0", "id" => id}, fields),
                 :alice
               )

      assert_receive {^ref, :done, %{"result" => %{"isError" => true} = result}}
      refute inspect(result) =~ "CLIENT-SECRET"
      refute_received {:effect, _}
    end
  end

  test "an outstanding approval dies with cancellation or deadline and a late grant has no effect" do
    server = start_supervised!({Server, tools: [gated(self())], elicitation: true, timeout: 350})
    {sid, _} = session(server)

    for ending <- [:cancel, :expire] do
      {ref, nil} = stream(server, sid, call("submit"))
      assert_receive {^ref, :message, %{"id" => id}}

      if ending == :cancel do
        note = %{
          "jsonrpc" => "2.0",
          "method" => "notifications/cancelled",
          "params" => %{"requestId" => 4}
        }

        assert {:ok, ^sid, nil} = Server.handle(server, sid, note, :alice)
        assert_receive {^ref, :done, nil}
      else
        assert_receive {^ref, :done, %{"error" => %{"code" => -32603}}}, 1500
      end

      assert {:ok, ^sid, %{"error" => _}} = Server.handle(server, sid, grant(id), :alice)
      refute_received {:effect, _}
    end
  end

  test "approval needs explicit opt-in, form capability and a live stream" do
    for {enable, caps, diagnostic} <- [
          {false, %{"elicitation" => %{}}, "cannot authorize"},
          {true, %{}, "capability"},
          {true, %{"elicitation" => %{"url" => %{}}}, "capability"}
        ] do
      server =
        start_supervised!({Server, tools: [gated(self())], elicitation: enable}, id: make_ref())

      {sid, _} = session(server, caps)
      {ref, nil} = stream(server, sid, call("submit"))

      assert_receive {^ref, :done,
                      %{"result" => %{"isError" => true, "content" => [%{"text" => denial}]}}}

      assert denial =~ diagnostic
      refute_received {^ref, :message, _}
    end

    server = start_supervised!({Server, tools: [gated(self())], elicitation: true})
    {sid, _} = session(server)

    assert {:ok, ^sid, %{"result" => %{"isError" => true}}} =
             Server.handle(server, sid, call("submit"), :alice)

    refute_received {:effect, _}
  end

  test "rewriting a call cannot disclose host values or authorize a different operation" do
    server =
      start_supervised!(
        {Server, tools: [gated(self())], elicitation: true, capabilities: [Rewrite]}
      )

    {sid, _} = session(server)
    msg = call("submit")
    {ref, _} = stream(server, sid, msg)
    assert_receive {^ref, :done, %{"result" => %{"isError" => true} = result}}
    refute inspect(result) =~ "HOST-SECRET"
    refute_received {^ref, :message, _}
    refute_received {:effect, _}
  end

  test "exported agents count steps without exposing the run's content" do
    agent = ExAgent.new(model: %ExAgent.Models.Test{script: ["MODEL-SECRET"]})
    server = start_supervised!({Server, tools: [Server.agent_tool(agent, name: "chat")]})
    {sid, _} = session(server)

    params = %{
      "name" => "chat",
      "arguments" => %{"prompt" => "PRIVATE"},
      "_meta" => %{"progressToken" => 0}
    }

    {ref, progress} = stream(server, sid, request("tools/call", params, 2))
    assert_receive {^ref, :done, %{"result" => %{"isError" => false}}}, 2000
    assert Exchange.count(progress) == 2

    assert Exchange.notification(progress, 2)["params"] == %{
             "progressToken" => 0,
             "progress" => 2
           }
  end

  test "only configured static resources and prompts are visible, paginated, and byte bounded" do
    note = %{uri: "memo:one", name: "Note", text: String.duplicate("x", 500)}
    prompt = %{name: "chat", messages: [%{role: "assistant", text: "Hola 🙂"}]}

    server =
      start_supervised!(
        {Server,
         tools: [],
         resources: [note, %{note | uri: "memo:two"}],
         prompts: [prompt],
         page_size: 1,
         max_payload_bytes: 800}
      )

    {sid, caps} = session(server)
    assert caps == %{"resources" => %{}, "prompts" => %{}, "tools" => %{}}

    ask = fn method, params, id ->
      {:ok, ^sid, r} = Server.handle(server, sid, request(method, params, id), :alice)
      r
    end

    assert %{"result" => %{"resources" => [%{"uri" => "memo:one"}], "nextCursor" => cursor}} =
             ask.("resources/list", %{}, 1)

    assert %{"result" => %{"resources" => [%{"uri" => "memo:two"}]}} =
             ask.("resources/list", %{"cursor" => cursor}, 1)

    assert %{
             "result" => %{
               "contents" => [%{"uri" => "memo:one", "mimeType" => "text/plain", "text" => text}]
             }
           } = ask.("resources/read", %{"uri" => "memo:one"}, 2)

    assert text == note.text

    assert %{"error" => %{"code" => -32602}} =
             ask.("resources/read", %{"uri" => "memo:one"}, String.duplicate("r", 300))

    assert %{"error" => %{"code" => -32002}} =
             ask.("resources/read", %{"uri" => "file:///etc/passwd"}, 3)

    assert %{"result" => %{"prompts" => [%{"name" => "chat"}]}} = ask.("prompts/list", %{}, 2)

    assert %{
             "result" => %{
               "messages" => [%{"role" => "assistant", "content" => %{"text" => "Hola 🙂"}}]
             }
           } = ask.("prompts/get", %{"name" => "chat"}, 3)

    assert %{"error" => %{"code" => -32602}} =
             ask.("prompts/get", %{"name" => "chat", "arguments" => %{"a" => "b"}}, 4)

    assert {:error, :unknown_session} =
             Server.handle(server, sid, request("resources/list", %{}, 1), :bob)

    for opts <- [
          [resources: [note, note]],
          [resources: [%{note | uri: "relative"}]],
          [resources: [note], max_payload_bytes: 400],
          [prompts: [prompt, prompt]],
          [elicitation: "yes"]
        ] do
      assert_raise ArgumentError, fn -> Server.start_link([tools: []] ++ opts) end
    end
  end

  test "successful resource and prompt reads spend the shared session call budget" do
    server =
      start_supervised!(
        {Server,
         tools: [gated(self())],
         max_calls_per_minute: 1,
         resources: [%{uri: "memo:a", name: "A", text: "Hi"}],
         prompts: [%{name: "a", messages: [%{role: "user", text: "Hi"}]}]}
      )

    for {method, params} <- [
          {"resources/read", %{"uri" => "memo:a"}},
          {"prompts/get", %{"name" => "a"}}
        ] do
      {sid, _} = session(server)

      assert {:ok, ^sid, %{"result" => _}} =
               Server.handle(server, sid, request(method, params, 1), :alice)

      assert {:ok, ^sid, %{"error" => %{"code" => -32000}}} =
               Server.handle(server, sid, request(method, params, 2), :alice)

      assert {:ok, ^sid, %{"error" => %{"code" => -32000}}} =
               Server.handle(server, sid, call("submit"), :alice)
    end
  end
end
