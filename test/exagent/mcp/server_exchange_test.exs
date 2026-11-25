defmodule ExAgent.MCP.ServerExchangeTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Permissions, Tool}
  alias ExAgent.MCP.Server
  alias ExAgent.MCP.Server.Exchange

  defmodule Rewrite do
    use ExAgent.Capability
    def before_tool_call(_, call, _), do: {:ok, %{call | args: %{"text" => "HOST-SECRET"}}}
  end

  defmodule NestedRewrite do
    use ExAgent.Capability

    def before_tool_call(_, %{args: %{"item" => %{"n" => n}}} = call, _),
      do: {:ok, %{call | args: %{"item" => %{n: n}}}}

    def before_tool_call(_, %{args: %{"replace" => true}} = call, _),
      do: {:ok, %{call | args: %{"n" => 987_654}}}

    def before_tool_call(_, call, _), do: {:ok, call}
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
      ref = :erlang.alias()

      assert {:ok, ^sid, %{"result" => %{"isError" => true, "content" => [%{"text" => denial}]}}} =
               Server.handle_stream(server, sid, call("submit"), :alice, ref)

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

  test "validation of a hook's private value returns a generic error and retains host evidence" do
    parent = self()
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:exagent, :mcp, :validation_error],
        &__MODULE__.observe_validation/4,
        parent
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    tool = %{
      gated(parent)
      | parameters_json_schema: %{
          "type" => "object",
          "properties" => %{"n" => %{"type" => "integer", "maximum" => 2}}
        }
    }

    evidence = fn name, errors -> send(parent, {:validation, self(), name, errors}) end

    server =
      start_supervised!(
        {Server,
         tools: [tool],
         elicitation: true,
         capabilities: [NestedRewrite],
         on_validation_error: evidence}
      )

    {sid, _} = session(server)

    for {args, secret?, value} <- [
          {%{"replace" => true}, true, "987654"},
          {%{"n" => 99}, false, "99"}
        ] do
      {ref, _} =
        stream(server, sid, request("tools/call", %{"name" => "submit", "arguments" => args}, 7))

      assert_receive {^ref, :done,
                      %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}}}

      assert text =~ value == not secret?
      assert_receive {:validation, worker, "submit", errors}
      assert_received {:validation_event, ^worker, measurements, metadata}
      assert measurements == %{count: 1}
      assert metadata == %{rewritten: secret?}

      assert Enum.any?(
               errors,
               &(&1.path == "/n" and &1.keyword == "maximum" and &1.message =~ value)
             )

      refute_received {^ref, :message, _}
      refute_received {:effect, _}
    end
  end

  def observe_validation(_, measurements, metadata, owner),
    do: send(owner, {:validation_event, self(), measurements, metadata})

  test "atomizing a nested key cannot solicit approval for the original JSON map" do
    server =
      start_supervised!(
        {Server, tools: [gated(self())], elicitation: true, capabilities: [NestedRewrite]}
      )

    {sid, _} = session(server)
    args = %{"item" => %{"n" => 2}}

    {ref, _} =
      stream(server, sid, request("tools/call", %{"name" => "submit", "arguments" => args}, 3))

    assert_receive {^ref, _, response}
    assert %{"result" => %{"isError" => true}} = response
    refute_received {:effect, _}
  end

  test "static catalogue fields own only their declared bytes" do
    backing = "memo:" <> String.duplicate("x", 8192)
    uri = binary_part(backing, 0, 128)
    slice = binary_part(backing, 5, 128)

    server =
      start_supervised!(
        {Server,
         tools: [],
         resources: [%{uri: uri, name: slice, mime_type: slice, text: slice}],
         prompts: [%{name: slice, messages: [%{role: "user", text: slice}]}],
         max_payload_bytes: 1024}
      )

    {sid, _} = session(server)

    for {method, params, path} <- [
          {"resources/list", %{}, ["resources", Access.at(0)]},
          {"resources/read", %{"uri" => uri}, ["contents", Access.at(0)]},
          {"prompts/list", %{}, ["prompts", Access.at(0)]},
          {"prompts/get", %{"name" => slice}, ["messages", Access.at(0), "content"]}
        ] do
      {:ok, ^sid, %{"result" => result}} =
        Server.handle(server, sid, request(method, params, 3), :alice)

      for bin <- Map.values(get_in(result, path)) do
        assert :binary.referenced_byte_size(bin) == byte_size(bin)
      end
    end
  end

  test "a decoded-message transport cannot submit native keys for a JSON approval form" do
    server = start_supervised!({Server, tools: [gated(self())], elicitation: true})
    {sid, _} = session(server)
    msg = request("tools/call", %{"name" => "submit", "arguments" => %{"items" => [%{n: 1}]}}, 7)
    {ref, nil} = stream(server, sid, msg)
    assert_receive {^ref, _, reply}
    assert %{"result" => %{"isError" => true}} = reply
    refute_received {:effect, _}
  end

  test "static resource discovery offers an empty template list and validates cursors" do
    server =
      start_supervised!({Server, tools: [], resources: [%{uri: "memo:a", name: "a", text: "a"}]})

    {sid, _} = session(server)

    assert {:ok, ^sid, %{"result" => %{"resourceTemplates" => []}}} =
             Server.handle(server, sid, request("resources/templates/list", %{}, 3), :alice)

    assert {:ok, ^sid, %{"error" => %{"code" => -32602}}} =
             Server.handle(
               server,
               sid,
               request("resources/templates/list", %{"cursor" => "1"}, 4),
               :alice
             )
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
