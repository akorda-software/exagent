defmodule ExAgent.MCP.ClientTest do
  use ExUnit.Case, async: true

  alias ExAgent.MCP.Client
  alias ExAgent.Test.DocumentationSnippet
  alias ExAgent.Tool
  alias ExAgent.Test.TestingAuditCore

  # A deterministic in-process "MCP server". The client's send_fun routes bytes
  # here as {:sent, bin, from}; it replies with {ref, {:data, resp}} to `from`.
  # `respond` is (method, params) -> {:ok, result} | {:error, err} | {:chunks, fun}.
  defp start_mock(ref, respond) do
    TestingAuditCore.start_owned_mock(fn {:sent, bin, from} ->
      req = bin |> IO.iodata_to_binary() |> String.trim() |> Jason.decode!()

      unless req["id"] == nil do
        case respond.(req["method"], Map.get(req, "params", %{})) do
          {:ok, result} -> send_resp(ref, from, req["id"], result)
          {:error, err} -> send(ref, from, req["id"], "error", err)
          :noreply -> :ok
          {:chunks, fun} -> Enum.each(fun.(req["id"]), &send(from, {ref, {:data, &1}}))
        end
      end
    end)
  end

  defp send_resp(ref, from, id, result), do: send(ref, from, id, "result", result)

  defp send(ref, from, id, kind, body) do
    send(
      from,
      {ref, {:data, Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, kind => body}) <> "\n"}}
    )
  end

  defp client_with(ref, mock, opts \\ []) do
    send_fun = fn _r, bin -> send(mock, {:sent, bin, self()}) end

    Client.start_link(
      Keyword.merge([transport: {send_fun, ref}, command: "mock", timeout: 1_000], opts)
    )
  end

  defp default_respond do
    fn
      "initialize", _ ->
        {:ok, ExAgent.Test.MCPInitialize.result()}

      "tools/list", _ ->
        {:ok,
         %{
           "tools" => [
             %{
               "name" => "greet",
               "description" => "Greet someone",
               "inputSchema" => %{
                 "type" => "object",
                 "properties" => %{"name" => %{"type" => "string"}},
                 "required" => ["name"]
               }
             }
           ]
         }}

      "tools/call", %{"arguments" => %{"name" => name}} ->
        {:ok, %{"content" => [%{"type" => "text", "text" => "hi " <> name}]}}
    end
  end

  # Requests remain unanswered until the test supplies the winning terminal
  # message. The observed request and :sys.get_state form scheduling barriers.
  defp controlled_client(opts \\ []) do
    parent = self()
    ref = make_ref()

    send_fun = fn ^ref, data ->
      request = data |> IO.iodata_to_binary() |> Jason.decode!()

      case request do
        %{"method" => "initialize", "id" => id} ->
          send_resp(ref, self(), id, ExAgent.Test.MCPInitialize.result())

        %{"id" => _} ->
          send(parent, {:outbound, self(), ref, request})

        _ ->
          :ok
      end
    end

    {:ok, client} =
      Client.start_link(Keyword.merge([transport: {send_fun, ref}, timeout: 5_000], opts))

    on_exit(fn -> if Process.alive?(client), do: Client.close(client) end)
    {client, ref}
  end

  defp pending_request(client, request \\ :tools) do
    task =
      Task.async(fn ->
        case request do
          :tools -> Client.tools(client)
          {:call, name} -> Client.call_tool(client, name, %{})
        end
      end)

    assert_receive {:outbound, ^client, ref, %{"id" => id}}, 1_000
    state = :sys.get_state(client)
    {task, ref, id, Map.fetch!(state.pending, id)}
  end

  defp assert_clean(client, entries) do
    assert :sys.get_state(client).pending == %{}
    assert :sys.get_state(client).monitors == %{}

    for entry <- entries do
      assert Process.read_timer(entry.timer) == false
    end

    assert {:monitors, []} = Process.info(client, :monitors)
  end

  defp discovered_agent(client) do
    {listing, ref, id, _} = pending_request(client)
    send_resp(ref, client, id, %{"tools" => [%{"name" => "receipt"}]})
    {:ok, tools} = Task.await(listing)
    call = %ExAgent.Message.Part.ToolCall{tool_name: "receipt", tool_call_id: "one", args: %{}}
    model = %ExAgent.Models.Test{script: [{:tool_calls, [call]}, "done"]}
    ExAgent.new(model: model, tools: tools)
  end

  test "stdio status and crash diagnostics redact partial frames and debug messages" do
    {client, ref} = controlled_client(max_frame_bytes: 512)
    Process.unlink(client)
    marker = "private-stdio-fragment"
    payload = String.duplicate(marker, 5)
    frame = :binary.copy("x", 100_000) <> payload
    fragment = binary_part(frame, byte_size(frame) - byte_size(payload), byte_size(payload))
    send(client, {ref, {:data, fragment}})
    assert %{buffer: ^payload} = :sys.get_state(client)
    assert :binary.referenced_byte_size(:sys.get_state(client).buffer) <= byte_size(payload)

    status = :sys.get_status(client)
    :ok = :sys.log(client, true)
    send(client, {ref, {:data, fragment}})
    log = ExUnit.CaptureLog.capture_log(fn -> GenServer.stop(client, :transport_failure) end)
    refute inspect(status, limit: :infinity, printable_limit: :infinity) =~ marker
    assert log =~ "terminating"
    refute log =~ marker

    assert %{state: :redacted, message: :redacted, log: []} =
             Client.format_status(%{
               state: %{http: nil, buffer: fragment},
               message: {:data, fragment},
               log: [fragment]
             })
  end

  describe "generated tool outcomes" do
    test "the confirmed wire code for an uncertain effect is an unconfirmed receipt" do
      {client, ref} = controlled_client()
      {call, ^ref, id, entry} = pending_request(client, {:call, "receipt"})

      send(ref, client, id, "error", %{
        "code" => -32004,
        "message" => "private remote error",
        "data" => %{"receipt" => "private"}
      })

      assert {:error, :result_unconfirmed} = Task.await(call)
      assert_clean(client, [entry])
    end

    test "missing owners are unavailable for direct calls and pinned discovered tools" do
      {client, ref} = controlled_client(name: __MODULE__.MissingOwner)
      {listing, ^ref, id, _} = pending_request(client)
      send_resp(ref, client, id, %{"tools" => [%{"name" => "receipt"}]})
      {:ok, [tool]} = Task.await(listing)
      :ok = GenServer.stop(client)

      for address <- [
            client,
            __MODULE__.MissingOwner,
            {:via, Registry, {__MODULE__.Absent, :mcp}}
          ] do
        assert {:error, :unavailable} = Client.call_tool(address, "receipt", %{})
        assert {:error, :unavailable} = Client.tools(address)
        assert {:error, :unavailable} = Client.reconnect(address)
        assert {:error, :unavailable} = Client.close(address)
      end

      assert {:error, :unavailable} = tool.call.(%{})
      {_replacement, _ref} = controlled_client(name: __MODULE__.MissingOwner)
      assert {:error, :unavailable} = tool.call.(%{})
      refute_received {:outbound, _, _, _}
    end

    test "client loss after dispatch never turns into a retryable absence" do
      {client, ref} = controlled_client()
      Process.unlink(client)
      {listing, ^ref, id, _} = pending_request(client)
      send_resp(ref, client, id, %{"tools" => [%{"name" => "receipt"}]})
      {:ok, [tool]} = Task.await(listing)

      {direct, ^ref, _, _} = pending_request(client, {:call, "receipt"})
      generated = Task.async(fn -> tool.call.(%{}) end)
      assert_receive {:outbound, ^client, ^ref, %{"method" => "tools/call"}}, 1_000
      Process.exit(client, :kill)
      assert {:error, :result_unconfirmed} = Task.await(direct)
      assert {:unknown, :result_unconfirmed} = Task.await(generated)
      refute_received {:outbound, ^client, _, _}
    end

    test "only a read becomes unavailable when a live client consumes a call then exits" do
      for {call, expected} <- [
            {&Client.tools/1, :unavailable},
            {&Client.reconnect/1, :result_unconfirmed},
            {&Client.close/1, :result_unconfirmed},
            {&Client.call_tool(&1, "receipt", %{}), :result_unconfirmed}
          ],
          reason <- [:noproc, {:shutdown, :idle}] do
        observer = self()

        pid =
          spawn(fn ->
            receive do
              {:"$gen_call", _, request} ->
                send(observer, {:received, self(), request})
                exit(reason)
            end
          end)

        assert {:error, ^expected} = call.(pid)
        assert_received {:received, ^pid, _}
      end
    end

    test "projected image and caption release the discarded JSON-RPC metadata" do
      {client, ref} = controlled_client(image_tools: ["camera"])
      {task, ^ref, id, _} = pending_request(client, {:call, "camera"})
      caption = String.duplicate("caption ", 20)
      data = ExAgent.Test.Image.png_base64()

      send_resp(ref, client, id, %{
        "content" => [
          %{"type" => "image", "mimeType" => "image/png", "data" => data},
          %{"type" => "text", "text" => caption}
        ],
        "_meta" => %{"padding" => String.duplicate("x", 2_000_000)}
      })

      assert {:content, [%{"data" => image}, %{"text" => text}]} = Task.await(task)
      assert {image, text} == {data, caption}

      for value <- [image, text],
          do: assert(:binary.referenced_byte_size(value) == byte_size(value))
    end

    @tag :tool_images
    test "opted-in MCP ImageContent reaches the model as a typed result" do
      data = ExAgent.Test.Image.png_base64()
      {client, ref} = controlled_client(image_tools: ["receipt"])
      agent = discovered_agent(client)
      run = Task.async(fn -> ExAgent.run(agent, "issue a receipt") end)
      assert_receive {:outbound, ^client, ^ref, %{"method" => "tools/call", "id" => id}}, 1_000

      send_resp(ref, client, id, %{
        "content" => [%{"type" => "image", "mimeType" => "image/png", "data" => data}]
      })

      assert {:ok, result} = Task.await(run)

      assert %Tool.Content{parts: [%{"data" => ^data, "media_type" => "image/png"}]} =
               Enum.find(
                 ExAgent.Message.parts(result.messages),
                 &is_struct(&1, ExAgent.Message.Part.ToolReturn)
               ).content
    end

    test "an isError reply reaches the model as a tool error and the run continues" do
      {client, ref} = controlled_client()
      agent = discovered_agent(client)
      run = Task.async(fn -> ExAgent.run(agent, "issue a receipt") end)
      assert_receive {:outbound, ^client, ^ref, %{"method" => "tools/call", "id" => id}}, 1_000

      send_resp(ref, client, id, %{
        "isError" => true,
        "content" => [%{"type" => "text", "text" => "declined"}]
      })

      assert {:ok, %{output: "done", request_count: 2} = result} = Task.await(run)

      assert [%ExAgent.Message.Part.ToolReturn{status: :tool_error, content: "declined"}] =
               for(
                 msg <- result.messages,
                 %ExAgent.Message.Part.ToolReturn{} = part <- msg.parts,
                 do: part
               )
    end

    test "a lost stdio reply records uncertainty" do
      for {reason, status} <- [
            {:timeout, :unknown},
            {:eof, :unknown},
            {:closed, :unknown},
            {{:client_stopped, :normal}, :unknown},
            {{:server_exited, 7}, :unknown}
          ] do
        {client, ref} = controlled_client()
        agent = discovered_agent(client)
        run = Task.async(fn -> ExAgent.run(agent, "issue a receipt") end)
        assert_receive {:outbound, ^client, ^ref, %{"method" => "tools/call", "id" => id}}, 1_000

        case reason do
          :timeout ->
            timer = :sys.get_state(client).pending[id].timer
            send(client, {:timeout, timer, {:request_timeout, id}})

          :eof ->
            send(client, {ref, :eof})

          :closed ->
            assert :ok = Client.close(client)

          {:client_stopped, :normal} ->
            assert :ok = GenServer.stop(client)

          {:server_exited, code} ->
            send(client, {ref, {:exit_status, code}})
        end

        assert {:error,
                %ExAgent.RunError{
                  reason: {:tool_execution_failed, "receipt", ^reason},
                  partial: partial
                }} =
                 Task.await(run)

        assert partial.request_count == 1

        assert [%ExAgent.Message.Part.ToolReturn{status: ^status}] =
                 for(
                   msg <- partial.messages,
                   %ExAgent.Message.Part.ToolReturn{} = part <- msg.parts,
                   do: part
                 )

        refute_received {:outbound, ^client, _, _}
      end
    end

    test "a saturated client rejects a generated tool before sending it" do
      {client, ref} = controlled_client(max_pending: 1)
      agent = discovered_agent(client)
      {waiting, ^ref, id, _} = pending_request(client)

      assert {:error,
              %ExAgent.RunError{
                reason: {:tool_execution_failed, "receipt", :busy},
                partial: partial
              }} =
               ExAgent.run(agent, "issue a receipt")

      assert [%ExAgent.Message.Part.ToolReturn{status: :failed}] =
               for(
                 msg <- partial.messages,
                 %ExAgent.Message.Part.ToolReturn{} = part <- msg.parts,
                 do: part
               )

      refute_received {:outbound, ^client, _, _}
      send_resp(ref, client, id, %{"tools" => []})
      assert Task.await(waiting) == {:ok, []}
    end
  end

  describe "server requests over stdio" do
    test "initialize answers fragmented and coalesced pings on both sides of its response" do
      ref = make_ref()

      send_fun = fn ^ref, data ->
        case Jason.decode!(IO.iodata_to_binary(data)) do
          %{"method" => "initialize", "id" => id} ->
            send(self(), {ref, {:data, ~s({"jsonrpc":"2.0",)}})

            suffix = [
              ~s("method":"ping","id":"early"}),
              Jason.encode!(%{jsonrpc: "2.0", method: "ping", id: id, params: %{}}),
              Jason.encode!(%{
                jsonrpc: "2.0",
                id: id,
                result: ExAgent.Test.MCPInitialize.result()
              }),
              ~s({"jsonrpc":"2.0","method":"ping","id":"late"})
            ]

            send(self(), {ref, {:data, Enum.join(suffix, "\n") <> "\n"}})
            send(self(), {:init_id, id})

          message ->
            send(self(), {:written, message})
        end
      end

      assert {:ok, %{ready: true}} = Client.init(transport: {send_fun, ref})
      assert_received {:init_id, id}

      for expected <- ["early", id, "late"] do
        assert_received {:written, ack}
        assert ack == %{"jsonrpc" => "2.0", "id" => expected, "result" => %{}}
      end

      assert_received {:written, %{"method" => "notifications/initialized"}}
      refute_received {:written, _}
    end

    test "ping has its own ID space while idle and while a tool result is pending" do
      {client, ref} = controlled_client()
      ping = %{"jsonrpc" => "2.0", "method" => "ping"}
      send(client, {ref, {:data, Jason.encode!(Map.put(ping, "id", "idle")) <> "\n"}})
      assert_receive {:outbound, ^client, ^ref, ack}
      assert ack == %{"jsonrpc" => "2.0", "id" => "idle", "result" => %{}}

      {task, ^ref, id, entry} = pending_request(client, {:call, "receipt"})
      request = Map.put(ping, "id", id)

      for message <- [
            request,
            ping,
            Map.put(request, "result", %{}),
            Map.put(request, "params", nil)
          ] do
        send(client, {ref, {:data, Jason.encode!(message) <> "\n"}})
      end

      assert :sys.get_state(client).pending[id] == entry
      assert_received {:outbound, ^client, ^ref, ack}
      assert ack == %{"jsonrpc" => "2.0", "id" => id, "result" => %{}}
      assert_received {:outbound, ^client, ^ref, %{"id" => ^id, "error" => %{"code" => -32600}}}
      refute_received {:outbound, ^client, ^ref, _}
      send_resp(ref, client, id, %{"content" => [%{"type" => "text", "text" => "receipt 42"}]})
      assert Task.await(task) == {:ok, "receipt 42"}
      assert_clean(client, [entry])
    end

    test "unsupported requests receive Method not found without settling a pending call" do
      {client, ref} = controlled_client()
      {task, ^ref, id, entry} = pending_request(client, {:call, "receipt"})

      messages = [
        %{"jsonrpc" => "2.0", "method" => "roots/list", "id" => id},
        %{
          "jsonrpc" => "2.0",
          "method" => "sampling/createMessage",
          "id" => "sample",
          "params" => %{}
        },
        %{"jsonrpc" => "2.0", "method" => "sampling/createMessage"},
        %{"jsonrpc" => "2.0", "method" => "roots/list", "id" => "bad-params", "params" => []},
        %{"jsonrpc" => "2.0", "method" => "roots/list", "id" => 1.5}
      ]

      data = Enum.map(messages, &[Jason.encode!(&1), "\n"]) |> IO.iodata_to_binary()
      send(client, {ref, {:data, data}})

      assert :sys.get_state(client).pending[id] == entry

      for expected <- [id, "sample"] do
        assert_received {:outbound, ^client, ^ref, response}

        assert response == %{
                 "jsonrpc" => "2.0",
                 "id" => expected,
                 "error" => %{"code" => -32601, "message" => "Method not found"}
               }
      end

      for expected <- ["bad-params", nil] do
        assert_received {:outbound, ^client, ^ref,
                         %{
                           "jsonrpc" => "2.0",
                           "id" => ^expected,
                           "error" => %{"code" => -32600, "message" => "Invalid Request"}
                         }}
      end

      refute_received {:outbound, ^client, ^ref, _}
      send_resp(ref, client, id, %{"content" => [%{"type" => "text", "text" => "receipt 42"}]})
      assert Task.await(task) == {:ok, "receipt 42"}
      assert_clean(client, [entry])
    end

    test "a failed ping write stops initialize or fails only unanswered session calls" do
      parent = self()
      ref = make_ref()
      ping = ~s({"jsonrpc":"2.0","method":"ping","id":"alive"})

      for phase <- [:initialize, :ready] do
        send_fun = fn ^ref, data ->
          case Jason.decode!(IO.iodata_to_binary(data)) do
            %{"method" => "initialize", "id" => id} when phase == :initialize ->
              response = %{
                "jsonrpc" => "2.0",
                "id" => id,
                "result" => ExAgent.Test.MCPInitialize.result()
              }

              send(self(), {ref, {:data, ping <> "\n" <> Jason.encode!(response) <> "\n"}})

            %{"method" => "initialize", "id" => id} ->
              send_resp(ref, self(), id, ExAgent.Test.MCPInitialize.result())

            %{"id" => id, "result" => result} when map_size(result) == 0 ->
              send(parent, {:ping_write, id})
              false

            %{"id" => _} = request ->
              send(parent, {:outbound, self(), ref, request})

            _ ->
              :ok
          end
        end

        opts = [transport: {send_fun, ref}]

        case phase do
          :initialize ->
            assert {:stop, {:send_failed, :rejected}} = Client.init(opts)

          :ready ->
            {:ok, client} = Client.start_link(opts)
            {list, ^ref, list_id, list_entry} = pending_request(client)
            {call, ^ref, call_id, call_entry} = pending_request(client, {:call, "receipt"})
            {unanswered, ^ref, _, unanswered_entry} = pending_request(client, {:call, "other"})

            list_reply = %{"jsonrpc" => "2.0", "id" => list_id, "result" => %{"tools" => []}}

            call_reply = %{
              "jsonrpc" => "2.0",
              "id" => call_id,
              "result" => %{"content" => [%{"type" => "text", "text" => "receipt 42"}]}
            }

            extra_ping = ~s({"jsonrpc":"2.0","method":"ping","id":"extra"})

            chunk =
              Enum.join(
                [ping, Jason.encode!(list_reply), Jason.encode!(call_reply), extra_ping, ""],
                "\n"
              )

            send(client, {ref, {:data, chunk}})

            assert Task.await(list) == {:ok, []}
            assert Task.await(call) == {:ok, "receipt 42"}

            assert Task.await(unanswered) ==
                     {:error, {:result_unconfirmed, {:send_failed, :rejected}}}

            assert_clean(client, [list_entry, call_entry, unanswered_entry])
            assert Client.tools(client) == {:error, :not_ready}
            assert :ok = Client.close(client)
        end

        assert_received {:ping_write, "alive"}
        refute_received {:ping_write, _}
      end
    end
  end

  describe "pending ownership" do
    test "an ambiguous stdio response only fails the request with its ID" do
      {client, ref} = controlled_client()
      {call, ^ref, id, call_entry} = pending_request(client, {:call, "receipt"})
      {other, ^ref, other_id, other_entry} = pending_request(client, {:call, "other"})
      result = %{"content" => [%{"type" => "text", "text" => "receipt 42"}]}

      reply = %{
        "jsonrpc" => "2.0",
        "id" => id,
        "result" => result,
        "error" => %{"code" => -32602, "message" => "rejected"}
      }

      send(client, {ref, {:data, Jason.encode!(reply) <> "\n"}})
      assert Task.await(call) == {:error, {:result_unconfirmed, :invalid_jsonrpc}}

      send_resp(ref, client, other_id, result)
      assert Task.await(other) == {:ok, "receipt 42"}

      {list, ^ref, list_id, list_entry} = pending_request(client)
      send_resp(ref, client, list_id, %{"tools" => []})
      assert Task.await(list) == {:ok, []}
      assert_clean(client, [call_entry, other_entry, list_entry])
    end

    test "a duplicate JSON key only fails a stdio reply with one correlatable ID" do
      {client, ref} = controlled_client()
      {call, ^ref, id, call_entry} = pending_request(client, {:call, "receipt"})
      {other, ^ref, other_id, other_entry} = pending_request(client, {:call, "other"})
      result = %{"content" => [%{"type" => "text", "text" => "receipt 42"}]}
      body = Jason.encode!(result)

      ambiguous_id = ~s({"jsonrpc":"2.0","id":#{id},"id":#{other_id},"result":#{body}})
      send(client, {ref, {:data, ambiguous_id <> "\n"}})
      assert :sys.get_state(client).pending == %{id => call_entry, other_id => other_entry}

      duplicate_result = ~s({"jsonrpc":"2.0","id":#{id},"result":#{body},"result":{}})
      send(client, {ref, {:data, duplicate_result <> "\n"}})
      assert Task.await(call) == {:error, {:result_unconfirmed, :duplicate_json_key}}

      send_resp(ref, client, other_id, result)
      assert Task.await(other) == {:ok, "receipt 42"}
      assert_clean(client, [call_entry, other_entry])
    end

    test "internal timeout returns an error and late replies cannot complete another request" do
      {client, ref} = controlled_client()
      {task, ^ref, id, entry} = pending_request(client)
      send(client, {:timeout, entry.timer, {:request_timeout, id}})
      assert {:error, :timeout} = Task.await(task)
      assert_clean(client, [entry])

      {next, ^ref, next_id, next_entry} = pending_request(client)
      assert next_id > id
      send_resp(ref, client, id, %{"tools" => [%{"name" => "late"}]})
      send(client, {:timeout, entry.timer, {:request_timeout, id}})
      assert Map.has_key?(:sys.get_state(client).pending, next_id)
      send_resp(ref, client, next_id, %{"tools" => []})
      assert {:ok, []} = Task.await(next)
      assert_clean(client, [next_entry])
    end

    test "the actual scheduled deadline expires without a GenServer.call timeout exit" do
      {client, ref} = controlled_client()
      # Initialization is setup, not the deadline under test. Confirm it before
      # installing the short request deadline; keep the real scheduled timer.
      assert %{ready: true} = :sys.get_state(client)
      :sys.replace_state(client, &%{&1 | timeout: 50})
      task = Task.async(fn -> Client.tools(client) end)
      assert_receive {:outbound, ^client, ^ref, _}, 1_000
      assert {:error, :timeout} = Task.await(task, 2_000)
      assert_clean(client, [])
    end

    test "a response wins once and stale timers or duplicate replies are ignored" do
      {client, ref} = controlled_client()
      {task, ^ref, id, entry} = pending_request(client)
      send_resp(ref, client, id, %{"tools" => []})
      send(client, {:timeout, entry.timer, {:request_timeout, id}})
      send_resp(ref, client, id, %{"tools" => [%{"name" => "duplicate"}]})
      assert {:ok, []} = Task.await(task)
      assert_clean(client, [entry])
    end

    test "the first processed terminal replies exactly once, even without call-alias filtering" do
      for winner <- [:response, :timeout] do
        {client, ref} = controlled_client()
        tag = make_ref()
        send(client, {:"$gen_call", {self(), tag}, {:tools, nil, :discover, nil}})
        assert_receive {:outbound, ^client, ^ref, %{"id" => id}}, 1_000
        entry = Map.fetch!(:sys.get_state(client).pending, id)

        terminal = fn
          :response -> send_resp(ref, client, id, %{"tools" => []})
          :timeout -> send(client, {:timeout, entry.timer, {:request_timeout, id}})
        end

        terminal.(winner)
        terminal.(:response)
        terminal.(:timeout)

        if winner == :response do
          assert_receive {^tag, {:ok, [], nil, nil, %{client: ^client}, nil}}, 1_000
        else
          assert_receive {^tag, {:error, :timeout}}, 1_000
        end

        assert_clean(client, [entry])
        refute_receive {^tag, _duplicate_reply}, 0
      end
    end

    test "caller death clears its monitor and timer without waiting for the deadline" do
      {client, ref} = controlled_client()
      caller = spawn(fn -> Client.tools(client) end)
      assert_receive {:outbound, ^client, ^ref, %{"id" => id}}, 1_000
      entry = Map.fetch!(:sys.get_state(client).pending, id)
      monitor = entry.monitor
      :erlang.trace(client, true, [:receive])

      Process.exit(caller, :kill)

      assert_receive {:trace, ^client, :receive, {:DOWN, ^monitor, :process, ^caller, :killed}},
                     1_000

      assert_clean(client, [entry])
      :erlang.trace(client, false, [:receive])

      send_resp(ref, client, id, %{"tools" => []})
      assert :sys.get_state(client).pending == %{}
    end

    test "multiple pending requests from one caller have independent cleanup" do
      {client, ref} = controlled_client()

      caller =
        spawn(fn ->
          send(client, {:"$gen_call", {self(), make_ref()}, {:tools, nil, :discover, nil}})
          send(client, {:"$gen_call", {self(), make_ref()}, {:tools, nil, :discover, nil}})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:outbound, ^client, ^ref, %{"id" => first}}, 1_000
      assert_receive {:outbound, ^client, ^ref, %{"id" => second}}, 1_000
      assert first != second
      entries = Map.values(:sys.get_state(client).pending)
      assert length(entries) == 2
      :erlang.trace(client, true, [:receive])
      Process.exit(caller, :kill)

      for %{monitor: monitor} <- entries do
        assert_receive {:trace, ^client, :receive, {:DOWN, ^monitor, :process, ^caller, :killed}},
                       1_000
      end

      assert_clean(client, entries)
      :erlang.trace(client, false, [:receive])
    end

    test "remote calls remain concurrent and out-of-order replies retain ownership" do
      {client, ref} = controlled_client()
      {first, ^ref, first_id, first_entry} = pending_request(client, {:call, "first"})
      {second, ^ref, second_id, second_entry} = pending_request(client, {:call, "second"})
      assert map_size(:sys.get_state(client).pending) == 2

      send_resp(ref, client, second_id, %{"content" => [%{"type" => "text", "text" => "second"}]})
      assert {:ok, "second"} = Task.await(second)
      assert Map.keys(:sys.get_state(client).pending) == [first_id]
      send_resp(ref, client, first_id, %{"content" => [%{"type" => "text", "text" => "first"}]})
      assert {:ok, "first"} = Task.await(first)
      assert_clean(client, [first_entry, second_entry])
    end

    test "error responses finalize once and free request resources" do
      {client, ref} = controlled_client()
      {task, ^ref, id, entry} = pending_request(client)
      send(ref, client, id, "error", %{"code" => -32601, "message" => "unsupported"})
      assert {:error, {:jsonrpc_error, -32601}} = Task.await(task)
      assert_clean(client, [entry])
    end

    test "transport exit drains all pending requests and late data cannot revive readiness" do
      {client, ref} = controlled_client()
      {first, ^ref, first_id, first_entry} = pending_request(client)
      {second, ^ref, second_id, second_entry} = pending_request(client, {:call, "effect"})
      send(client, {ref, {:exit_status, 7}})
      assert {:error, {:server_exited, 7}} = Task.await(first)
      assert {:error, {:result_unconfirmed, {:server_exited, 7}}} = Task.await(second)
      assert_clean(client, [first_entry, second_entry])

      send(client, {ref, {:exit_status, 7}})
      send_resp(ref, client, first_id, %{"tools" => []})
      send_resp(ref, client, second_id, %{"content" => [%{"type" => "text", "text" => "late"}]})
      send(client, {ref, {:data, "partial late data"}})
      assert {:error, :not_ready} = Client.tools(client)
      assert %{ready: false, pending: %{}, buffer: ""} = :sys.get_state(client)
      assert :ok = Client.close(client)
    end

    test "both EOF transport message forms drain pending state" do
      for eof <- [:eof, {:eof, :closed}] do
        {client, ref} = controlled_client()
        {task, ^ref, _id, entry} = pending_request(client)
        send(client, {ref, eof})
        assert {:error, :eof} = Task.await(task)
        assert_clean(client, [entry])
        assert {:error, :not_ready} = Client.tools(client)
      end
    end

    test "close replies to the catalogue leader and waiters before the client terminates" do
      {client, ref} = controlled_client()
      {first, ^ref, _id, first_entry} = pending_request(client)
      :erlang.trace(client, true, [:receive])
      second = Task.async(fn -> Client.tools(client) end)
      second_pid = second.pid

      assert_receive {:trace, ^client, :receive,
                      {:"$gen_call", {^second_pid, _}, {:tools, nil, :discover, _}}},
                     1_000

      :erlang.trace(client, false, [:receive])

      assert [{second_id, second_entry}] =
               Enum.filter(:sys.get_state(client).pending, fn {_, request} ->
                 elem(request.from, 0) == second_pid
               end)

      refute_receive {:outbound, ^client, ^ref, %{"id" => ^second_id}}, 0
      send_resp(ref, client, second_id, %{"tools" => []})
      assert Map.has_key?(:sys.get_state(client).pending, second_id)
      monitor = Process.monitor(client)
      assert :ok = Client.close(client)
      assert {:error, :closed} = Task.await(first)
      assert {:error, :closed} = Task.await(second)
      assert_receive {:DOWN, ^monitor, :process, ^client, :normal}, 1_000
      assert Process.read_timer(first_entry.timer) == false
      assert Process.read_timer(second_entry.timer) == false
    end

    test "max_pending rejects before sending and frees capacity after finalization" do
      {client, ref} = controlled_client(max_pending: 1)
      {task, ^ref, id, entry} = pending_request(client)
      assert {:error, :busy} = Client.tools(client)
      refute_receive {:outbound, ^client, ^ref, _}, 0
      assert :sys.get_state(client).id == id + 1

      send_resp(ref, client, id, %{"tools" => []})
      assert {:ok, []} = Task.await(task)
      assert_clean(client, [entry])
      {next, ^ref, next_id, _entry} = pending_request(client)
      send_resp(ref, client, next_id, %{"tools" => []})
      assert {:ok, []} = Task.await(next)
    end

    test "oversized complete and partial frames close the transport and empty its buffer" do
      for suffix <- ["", "\n"] do
        {client, ref} = controlled_client(max_frame_bytes: 128)
        {task, ^ref, _id, entry} = pending_request(client)
        send(client, {ref, {:data, String.duplicate("x", 100)}})
        assert byte_size(:sys.get_state(client).buffer) == 100
        send(client, {ref, {:data, String.duplicate("x", 29) <> suffix}})
        assert {:error, {:frame_too_large, 128}} = Task.await(task)
        assert_clean(client, [entry])
        assert %{ready: false, buffer: ""} = :sys.get_state(client)
      end
    end

    test "many small frames in one chunk are not mistaken for a single oversized frame" do
      {client, ref} = controlled_client(max_frame_bytes: 128)
      {task, ^ref, id, _entry} = pending_request(client)

      notification =
        Jason.encode!(%{"jsonrpc" => "2.0", "method" => "noop", "params" => %{}}) <> "\n"

      response =
        Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => %{"tools" => []}}) <> "\n"

      send(client, {ref, {:data, String.duplicate(notification, 10) <> response}})
      assert {:ok, []} = Task.await(task)
      assert :sys.get_state(client).ready
    end

    test "complete response prefixes survive an oversized tail regardless of chunk boundaries" do
      for chunked? <- [false, true], suffix <- ["", "\n"] do
        {client, ref} = controlled_client(max_frame_bytes: 128)
        {first, ^ref, first_id, first_entry} = pending_request(client, {:call, "first"})
        {second, ^ref, second_id, second_entry} = pending_request(client, {:call, "second"})
        {waiting, ^ref, _id, waiting_entry} = pending_request(client, {:call, "waiting"})

        prefix =
          Enum.map_join([first_id, second_id], fn id ->
            Jason.encode!(%{
              "jsonrpc" => "2.0",
              "id" => id,
              "result" => %{"content" => [%{"type" => "text", "text" => "committed"}]}
            }) <> "\n"
          end)

        tail = String.duplicate("x", 129) <> suffix

        if chunked? do
          send(client, {ref, {:data, prefix}})
          assert map_size(:sys.get_state(client).pending) == 1
          send(client, {ref, {:data, tail}})
        else
          send(client, {ref, {:data, prefix <> tail}})
        end

        assert {:ok, "committed"} = Task.await(first)
        assert {:ok, "committed"} = Task.await(second)
        assert {:error, {:result_unconfirmed, {:frame_too_large, 128}}} = Task.await(waiting)
        assert_clean(client, [first_entry, second_entry, waiting_entry])
        assert %{ready: false, buffer: ""} = :sys.get_state(client)
      end
    end

    test "foreign transport frames cannot fulfill a pending request" do
      {client, ref} = controlled_client()
      {task, ^ref, id, _entry} = pending_request(client)
      send_resp(make_ref(), client, id, %{"tools" => [%{"name" => "foreign"}]})
      assert Map.has_key?(:sys.get_state(client).pending, id)
      send_resp(ref, client, id, %{"tools" => []})
      assert {:ok, []} = Task.await(task)
    end

    test "encoding failure returns an error without sending or leaking request ownership" do
      {client, ref} = controlled_client()
      assert {:error, {:encode_failed, _}} = Client.call_tool(client, "effect", %{pid: self()})
      refute_receive {:outbound, ^client, ^ref, _}, 0
      assert_clean(client, [])
      assert :sys.get_state(client).id == 2
    end

    test "malformed result mapping still finalizes the pending request" do
      {client, ref} = controlled_client()
      {task, ^ref, id, entry} = pending_request(client)
      send_resp(ref, client, id, %{"tools" => [123]})
      assert {:error, :invalid_tools} = Task.await(task)
      assert_clean(client, [entry])
    end

    test "a nested JSON key collision never reaches the stdio transport" do
      {client, ref} = controlled_client()
      ambiguous = %{rows: [%{"label" => "tea", :label => "coffee"}]}

      assert {:error, {:encode_failed, %Jason.EncodeError{}}} =
               Client.call_tool(client, "menu", ambiguous)

      refute_received {:outbound, ^client, ^ref, _}
      assert_clean(client, [])

      valid = %{rows: [%{"label" => "tea", count: 2}]}
      task = Task.async(fn -> Client.call_tool(client, "menu", valid) end)

      assert_receive {:outbound, ^client, ^ref,
                      %{"id" => id, "params" => %{"arguments" => args}}},
                     1000

      assert args == %{"rows" => [%{"label" => "tea", "count" => 2}]}
      send_resp(ref, client, id, %{"content" => [%{"type" => "text", "text" => "received"}]})
      assert Task.await(task) == {:ok, "received"}
      refute_received {:outbound, ^client, ^ref, _}
    end
  end

  describe "handshake and send boundary" do
    test "initialize before an oversized tail is recognized in one or multiple chunks" do
      parent = self()

      for chunked? <- [false, true] do
        ref = make_ref()

        send_fun = fn ^ref, data ->
          case Jason.decode!(IO.iodata_to_binary(data)) do
            %{"id" => id} ->
              notification = Jason.encode!(%{"method" => "noop", "params" => %{}}) <> "\n"
              result = ExAgent.Test.MCPInitialize.result()

              response =
                Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => result}) <> "\n"

              prefix = notification <> response <> notification
              tail = String.duplicate("x", 129)
              chunks = if chunked?, do: [prefix, tail], else: [prefix <> tail]
              Enum.each(chunks, &send(self(), {ref, {:data, &1}}))

            %{"method" => "notifications/initialized"} ->
              send(parent, {:initialized, ref})
          end
        end

        assert {:ok, client} = Client.start_link(transport: {send_fun, ref}, max_frame_bytes: 128)
        assert_receive {:initialized, ^ref}, 1_000
        assert {:error, :not_ready} = Client.tools(client)
        assert %{ready: false, pending: %{}, buffer: ""} = :sys.get_state(client)
        assert :ok = Client.close(client)
      end
    end

    test "initialize is bound to its ref and leaves foreign messages in the mailbox" do
      ref = make_ref()
      foreign = make_ref()
      marker = make_ref()
      partial = "{\"jsonrpc\""

      send_fun = fn ^ref, data ->
        case Jason.decode!(IO.iodata_to_binary(data)) do
          %{"id" => id} ->
            send_resp(foreign, self(), id, %{"wrong" => true})
            send(self(), {:unrelated, marker})

            response =
              Jason.encode!(%{
                "jsonrpc" => "2.0",
                "id" => id,
                "result" => ExAgent.Test.MCPInitialize.result()
              })

            send(self(), {ref, {:data, response <> "\n" <> partial}})

          _ ->
            :ok
        end
      end

      assert {:ok, state} = Client.init(transport: {send_fun, ref})
      assert state.ready
      assert state.buffer == partial
      assert_receive {^foreign, {:data, _}}, 0
      assert_receive {:unrelated, ^marker}, 0
    end

    test "a foreign initialize response alone cannot complete the handshake" do
      ref = make_ref()
      foreign = make_ref()

      send_fun = fn ^ref, data ->
        %{"id" => id} = Jason.decode!(IO.iodata_to_binary(data))
        send_resp(foreign, self(), id, ExAgent.Test.MCPInitialize.result())
      end

      assert {:stop, :timeout} = Client.init(transport: {send_fun, ref}, timeout: 10)
      assert_receive {^foreign, {:data, _}}, 0
    end

    test "transport exit and oversized input fail initialize promptly" do
      for {message, expected} <- [
            {{:exit_status, 4}, {:server_exited, 4}},
            {:eof, :eof},
            {{:data, String.duplicate("x", 129)}, {:frame_too_large, 128}}
          ] do
        ref = make_ref()
        send_fun = fn ^ref, _data -> send(self(), {ref, message}) end
        assert {:stop, ^expected} = Client.init(transport: {send_fun, ref}, max_frame_bytes: 128)
      end
    end

    test "send errors, false, exceptions, throws and exits clean up and do not reuse IDs" do
      parent = self()
      ref = make_ref()

      send_fun = fn ^ref, data ->
        request = Jason.decode!(IO.iodata_to_binary(data))

        case request do
          %{"method" => "initialize", "id" => id} ->
            send_resp(ref, self(), id, ExAgent.Test.MCPInitialize.result())

          %{"method" => "tools/call", "id" => id, "params" => %{"name" => name}} ->
            send(parent, {:attempted, id})

            case name do
              "error" ->
                {:error, :unconfirmed}

              "false" ->
                false

              "raise" ->
                raise "send failure"

              "throw" ->
                throw(:send_failure)

              "exit" ->
                exit(:send_failure)

              "ok" ->
                send_resp(ref, self(), id, %{"content" => [%{"type" => "text", "text" => "ok"}]})
            end

          _ ->
            :ok
        end
      end

      {:ok, client} = Client.start_link(transport: {send_fun, ref})
      on_exit(fn -> if Process.alive?(client), do: Client.close(client) end)

      for {name, id} <- Enum.with_index(["error", "false", "raise", "throw", "exit"], 1) do
        assert {:error, {:result_unconfirmed, {:send_failed, _}}} =
                 Client.call_tool(client, name, %{})

        assert_receive {:attempted, ^id}, 0
        assert_clean(client, [])
      end

      assert {:ok, "ok"} = Client.call_tool(client, "ok", %{})
      assert_receive {:attempted, 6}, 0
      assert_clean(client, [])
    end

    test "a failed initialized notification does not mark the client ready" do
      ref = make_ref()

      send_fun = fn ^ref, data ->
        case Jason.decode!(IO.iodata_to_binary(data)) do
          %{"id" => id} -> send_resp(ref, self(), id, ExAgent.Test.MCPInitialize.result())
          _ -> {:error, :closed}
        end
      end

      assert {:stop, {:send_failed, :closed}} = Client.init(transport: {send_fun, ref})
    end

    test "invalid lifecycle limits fail before transport sends" do
      parent = self()
      ref = make_ref()
      send_fun = fn _, _ -> send(parent, :unexpected_send) end

      for key <- [:timeout, :max_pending, :max_frame_bytes],
          value <- [nil, 0, -1, :infinity, "5"] do
        assert {:stop, {:invalid_option, ^key}} =
                 Client.init([{key, value}, {:transport, {send_fun, ref}}])
      end

      refute_receive :unexpected_send, 0
    end

    test "an oversized stdio timeout is rejected before initialize" do
      Process.flag(:trap_exit, true)
      owner = self()

      transport = fn _, _ ->
        send(owner, :initialize_sent)
        {:error, :unexpected_send}
      end

      assert_raise ArgumentError, ~r/^invalid MCP.Client option :timeout:/, fn ->
        Client.start_link(timeout: 4_294_967_296, transport: {transport, make_ref()})
      end

      refute_received :initialize_sent
    end
  end

  describe "stdio protocol revision" do
    # Answers initialize with `result.(requested)` and records what was sent.
    defp revision_init(result, opts \\ []) do
      owner = self()
      ref = make_ref()

      send_fun = fn ^ref, data ->
        request = Jason.decode!(IO.iodata_to_binary(data))
        send(owner, {:sent, request["method"], request["params"]})

        if request["method"] == "initialize" do
          response = %{
            "jsonrpc" => "2.0",
            "id" => request["id"],
            "result" => result.(request["params"]["protocolVersion"])
          }

          send(self(), {ref, {:data, Jason.encode!(response) <> "\n"}})
        end
      end

      Client.init(Keyword.merge([transport: {send_fun, ref}, timeout: 1_000], opts))
    end

    test "requests 2025-06-18 and accepts an answer in a revision whose tools it implements" do
      for answered <- ["2025-06-18", "2025-03-26", "2024-11-05"] do
        assert {:ok, %{ready: true, protocol_version: ^answered}} =
                 revision_init(fn _ ->
                   ExAgent.Test.MCPInitialize.result(%{"protocolVersion" => answered})
                 end)

        assert_received {:sent, "initialize", %{"protocolVersion" => "2025-06-18"}}
        assert_received {:sent, "notifications/initialized", _}
      end
    end

    test "rejects another revision and a malformed initialize before initialized" do
      cases = [
        {%{"protocolVersion" => "2025-11-25"}, :unsupported_protocol_version},
        {%{"protocolVersion" => 20_250_618}, :invalid_initialize},
        {%{"capabilities" => []}, :invalid_initialize},
        {%{"serverInfo" => %{"name" => "f"}}, :invalid_initialize},
        {%{"serverInfo" => nil}, :invalid_initialize}
      ]

      for {override, reason} <- cases do
        assert {:stop, ^reason} =
                 revision_init(fn _ -> ExAgent.Test.MCPInitialize.result(override) end)

        assert {:stop, :invalid_initialize} = revision_init(fn _ -> %{} end)
        refute_received {:sent, "notifications/initialized", _}
      end
    end

    test "a bound client requests its pinned revision and requires the same answer" do
      identity = %{
        endpoint: %{"id" => "files", "version" => "1"},
        principal: %{"id" => "tenant", "version" => "1"}
      }

      for {binding, pinned} <- [
            {identity, "2025-06-18"},
            {Map.put(identity, :protocol_version, "2024-11-05"), "2024-11-05"}
          ] do
        assert {:ok, %{ready: true, protocol_version: ^pinned}} =
                 revision_init(
                   &ExAgent.Test.MCPInitialize.result(%{"protocolVersion" => &1}),
                   continuation_binding: binding
                 )

        assert_received {:sent, "initialize", %{"protocolVersion" => ^pinned}}

        assert {:stop, :mcp_protocol_binding_mismatch} =
                 revision_init(
                   fn _ ->
                     ExAgent.Test.MCPInitialize.result(%{"protocolVersion" => "2025-03-26"})
                   end,
                   continuation_binding: binding
                 )
      end

      for bad <- ["2025-11-25", "", nil, 1] do
        assert_raise ArgumentError, ~r/continuation_binding/, fn ->
          Client.start_link(
            command: "mock",
            transport: {fn _, _ -> :ok end, make_ref()},
            continuation_binding: Map.put(identity, :protocol_version, bad)
          )
        end
      end

      assert_raise ArgumentError, ~r/continuation_binding/, fn ->
        Client.start_link(
          transport: :streamable_http,
          url: "https://example.invalid/mcp",
          finch: ExAgent.MCP.ClientTest.Finch,
          continuation_binding: Map.put(identity, :protocol_version, "2025-06-18")
        )
      end

      assert {:ok, stdio} = ExAgent.MCP.Binding.from_options(continuation_binding: identity)
      refute ExAgent.MCP.Binding.valid?(Map.put(stdio, "protocol_version", "2025-11-25"))
      assert ExAgent.MCP.Binding.valid?(Map.put(stdio, "protocol_version", "2024-11-05"))
    end
  end

  describe "stdio client (mock transport)" do
    test "handshakes, lists tools, and calls a tool end-to-end" do
      ref = make_ref()
      mock = start_mock(ref, default_respond())
      {:ok, client} = client_with(ref, mock)

      assert {:ok, [%Tool{name: "greet", description: "Greet someone"} = tool]} =
               Client.tools(client)

      # The discovered tool forwards to the server.
      assert tool.call.(%{"name" => "Ada"}) == {:ok, "hi Ada"}
      assert {:ok, "hi Bo"} = Client.call_tool(client, "greet", %{"name" => "Bo"})
    end

    test "handshake reassembles an initialize response split across chunks" do
      # Regression: await_response used to do `{lines, ""} = split_lines(chunk)`,
      # crashing when the initialize frame was split mid-line (a partial chunk
      # with no trailing newline). Now it buffers like the post-init path.
      ref = make_ref()

      respond = fn
        "initialize", _ ->
          {:chunks,
           fn id ->
             full =
               Jason.encode!(%{
                 "jsonrpc" => "2.0",
                 "id" => id,
                 "result" => ExAgent.Test.MCPInitialize.result()
               }) <> "\n"

             # Split at an arbitrary byte boundary that is NOT a newline.
             <<a::binary-size(20), b::binary>> = full
             [a, b]
           end}

        "tools/list", _ ->
          {:ok, %{"tools" => []}}
      end

      mock = start_mock(ref, respond)
      {:ok, client} = client_with(ref, mock)

      # start_link completed the handshake across the split chunks.
      assert {:ok, []} = Client.tools(client)
    end

    test "reassembles a response split across data chunks (line buffering)" do
      ref = make_ref()

      respond = fn
        "initialize", _ ->
          {:ok, ExAgent.Test.MCPInitialize.result()}

        "tools/list", _ ->
          {:chunks,
           fn id ->
             full =
               Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => %{"tools" => []}}) <>
                 "\n"

             <<a::binary-size(15), b::binary>> = full
             [a, b]
           end}
      end

      mock = start_mock(ref, respond)
      {:ok, client} = client_with(ref, mock)

      assert {:ok, []} = Client.tools(client)
    end

    test "paginated catalogues are followed and checked across pages" do
      ref = make_ref()
      parent = self()
      tool = fn name -> %{"name" => name, "inputSchema" => %{"type" => "object"}} end

      respond = fn
        "initialize", _ ->
          {:ok, ExAgent.Test.MCPInitialize.result()}

        "tools/list", params ->
          send(parent, {:cursor, params["cursor"]})

          case params["cursor"] do
            nil -> {:ok, %{"tools" => [tool.("a")], "nextCursor" => "p2"}}
            "p2" -> {:ok, %{"tools" => [tool.("b"), tool.("c")], "nextCursor" => "p3"}}
            "p3" -> {:ok, %{"tools" => [tool.("d")]}}
          end
      end

      {:ok, client} = client_with(ref, start_mock(ref, respond))
      assert {:ok, tools} = Client.tools(client)
      assert Enum.map(tools, & &1.name) == ["a", "b", "c", "d"]
      assert_receive {:cursor, nil}
      assert_receive {:cursor, "p2"}
      assert_receive {:cursor, "p3"}
    end

    test "discovery distinguishes a malformed page from an empty page" do
      first = %{"tools" => [%{"name" => "first"}], "nextCursor" => "p2"}
      last = %{"tools" => [%{"name" => "last"}]}

      for {second, expected} <- [
            {%{}, {:error, :invalid_tools}},
            {%{"nextCursor" => "p3"}, {:error, :invalid_tools}},
            {%{"tools" => nil}, {:error, :invalid_tools}},
            {%{"tools" => %{}, "nextCursor" => "p3"}, {:error, :invalid_tools}},
            {%{"tools" => [], "nextCursor" => "p3"}, {:ok, ["first", "last"]}}
          ] do
        respond = fn
          "initialize", _ -> {:ok, ExAgent.Test.MCPInitialize.result()}
          "tools/list", %{"cursor" => "p2"} -> {:ok, second}
          "tools/list", %{"cursor" => "p3"} -> {:ok, last}
          "tools/list", %{} -> {:ok, first}
        end

        ref = make_ref()
        {:ok, client} = client_with(ref, start_mock(ref, respond))

        actual =
          with {:ok, tools} <- Client.tools(client) do
            {:ok, Enum.map(tools, & &1.name)}
          end

        assert actual == expected
        assert :ok = Client.close(client)
      end
    end

    test "duplicate names across pages, cursor loops and endless pages are rejected" do
      tool = fn name -> %{"name" => name, "inputSchema" => %{"type" => "object"}} end

      cases = [
        {fn
           nil -> %{"tools" => [tool.("a")], "nextCursor" => "p2"}
           "p2" -> %{"tools" => [tool.("a")]}
         end, :invalid_tools},
        {fn _ -> %{"tools" => [], "nextCursor" => "same"} end, :invalid_tools},
        {fn
           nil ->
             %{"tools" => [], "nextCursor" => "0"}

           cursor ->
             %{"tools" => [], "nextCursor" => Integer.to_string(String.to_integer(cursor) + 1)}
         end, :discovery_limit},
        {fn _ -> %{"tools" => [], "nextCursor" => 7} end, :invalid_tools}
      ]

      for {page, error} <- cases do
        ref = make_ref()

        respond = fn
          "initialize", _ -> {:ok, ExAgent.Test.MCPInitialize.result()}
          "tools/list", params -> {:ok, page.(params["cursor"])}
        end

        {:ok, client} = client_with(ref, start_mock(ref, respond))
        assert {:error, ^error} = Client.tools(client)
      end
    end

    test "an error response surfaces as {:jsonrpc_error, code} without the server message" do
      ref = make_ref()

      respond = fn
        "initialize", _ -> {:ok, ExAgent.Test.MCPInitialize.result()}
        "tools/list", _ -> {:error, %{"code" => -32601, "message" => "not supported"}}
      end

      mock = start_mock(ref, respond)
      {:ok, client} = client_with(ref, mock)

      assert {:error, {:jsonrpc_error, -32601}} = Client.tools(client)
    end

    test "malformed tool results return a fixed error and the client can serve the next call" do
      {client, ref} = controlled_client()
      meta = %{"host_only" => "fixture-marker"}

      for malformed <- [
            %{"structuredContent" => %{"value" => 42}},
            %{"content" => [], "structuredContent" => ["receipt 42"]},
            %{"content" => [], "structuredContent" => nil},
            %{"content" => [], "structuredContent" => 42},
            %{"isError" => true, "content" => nil},
            %{"isError" => "true", "content" => []},
            %{"isError" => nil, "content" => []}
          ] do
        {task, ^ref, id, entry} = pending_request(client, {:call, "lookup"})
        send_resp(ref, client, id, Map.put(malformed, "_meta", meta))
        assert {:error, {:result_unconfirmed, :invalid_tool_result}} = Task.await(task)
        assert_clean(client, [entry])
      end

      {task, ^ref, id, _} = pending_request(client, {:call, "lookup"})
      send_resp(ref, client, id, %{"content" => [%{"type" => "text", "text" => "ready"}]})
      assert {:ok, "ready"} = Task.await(task)
    end

    test "an empty content list returns structured output without envelope metadata" do
      {client, ref} = controlled_client()
      {task, ^ref, id, _} = pending_request(client, {:call, "lookup"})

      send_resp(ref, client, id, %{
        "content" => [],
        "isError" => false,
        "structuredContent" => %{"count" => 2},
        "_meta" => %{"host_only" => "fixture-marker"}
      })

      assert {:ok, ~s({"count":2})} = Task.await(task)
    end

    test "discovered object results take precedence and are checked before returning to the caller" do
      {client, ref} = controlled_client(image_tools: ["lookup"])
      text = [%{"type" => "text", "text" => "different text and private fallback"}]
      success = %{"content" => text, "structuredContent" => %{"count" => 2}}
      notice = ExAgent.Tool.Result.schema_error()

      {direct, ^ref, id, _} = pending_request(client, {:call, "lookup"})
      send_resp(ref, client, id, success)
      assert {:ok, "different text and private fallback"} = Task.await(direct)

      schema = %{
        "type" => "object",
        "properties" => %{"count" => %{"type" => "integer"}},
        "required" => ["count"],
        "additionalProperties" => false
      }

      {listing, ^ref, id, _} = pending_request(client)
      send_resp(ref, client, id, %{"tools" => [%{"name" => "lookup", "outputSchema" => schema}]})

      assert {:ok, [%Tool{result_schema: ^schema, result_mode: :json} = tool]} =
               Task.await(listing)

      refute Map.has_key?(Tool.definition(tool), :result_schema)

      {direct, ^ref, id, entry} = pending_request(client, {:call, "lookup"})
      send_resp(ref, client, id, success)
      assert {:ok, "different text and private fallback"} = Task.await(direct)
      assert_clean(client, [entry])

      png = ExAgent.Test.Image.png_base64()
      image = %{"type" => "image", "mimeType" => "image/png", "data" => png}
      {direct, ^ref, id, entry} = pending_request(client, {:call, "lookup"})
      send_resp(ref, client, id, %{success | "content" => text ++ [image]})
      assert {:content, [_, %{"type" => "image", "data" => ^png}]} = Task.await(direct)
      assert_clean(client, [entry])

      snippet =
        DocumentationSnippet.block("docs/guides/mcp.md", "## Connect a stdio server", 1, "json")

      assert %{"jsonrpc" => "2.0", "id" => 7, "result" => documented} =
               Jason.decode!(snippet.code)

      for {result, expected} <- [
            {documented, {:ok, %{"count" => 2}}},
            {Map.delete(documented, "content"), {:unknown, :invalid_tool_result}},
            {success, {:ok, %{"count" => 2}}},
            {%{"content" => text}, {:tool_error, notice}},
            {%{success | "structuredContent" => [2]}, {:tool_error, notice}},
            {%{documented | "structuredContent" => %{"count" => "private value"}},
             {:tool_error, notice}},
            {Map.put(success, "isError", true), {:tool_error, hd(text)["text"]}},
            {%{success | "content" => nil}, {:unknown, :invalid_tool_result}}
          ] do
        task = Task.async(fn -> tool.call.(%{}) end)
        assert_receive {:outbound, ^client, ^ref, %{"id" => id, "method" => "tools/call"}}, 1_000
        entry = Map.fetch!(:sys.get_state(client).pending, id)
        send_resp(ref, client, id, result)
        assert Task.await(task) == expected
        assert_clean(client, [entry])
      end
    end

    test "discovery rejects an invalid advertised object schema before any tool call" do
      {client, ref} = controlled_client()

      for schema <- [false, %{"type" => "array"}, %{"type" => "object", "required" => "x"}] do
        {listing, ^ref, id, _} = pending_request(client)

        send_resp(ref, client, id, %{"tools" => [%{"name" => "lookup", "outputSchema" => schema}]})

        assert {:error, :invalid_tools} = Task.await(listing)
      end

      refute_received {:outbound, ^client, ^ref, %{"method" => "tools/call"}}
    end

    test "a tools/call with isError becomes a tool error" do
      ref = make_ref()

      respond = fn
        "initialize", _ ->
          {:ok, ExAgent.Test.MCPInitialize.result()}

        "tools/list", _ ->
          {:ok, %{"tools" => [%{"name" => "boom"}]}}

        "tools/call", _ ->
          {:ok, %{"isError" => true, "content" => [%{"type" => "text", "text" => "kaboom"}]}}
      end

      mock = start_mock(ref, respond)
      {:ok, client} = client_with(ref, mock)

      assert {:tool_error, "kaboom"} = Client.call_tool(client, "boom", %{})
    end

    test "transport exit fails pending callers and leaves the client available for close" do
      ref = make_ref()
      parent = self()

      respond = fn
        "initialize", _ ->
          {:ok, ExAgent.Test.MCPInitialize.result()}

        "tools/list", _ ->
          send(parent, {:saw, :tools_list})
          :noreply
      end

      mock = start_mock(ref, respond)
      {:ok, client} = client_with(ref, mock)

      # A tools call that the mock never answers (it only notifies the test).
      task = Task.async(fn -> Client.tools(client) end)
      assert_receive {:saw, :tools_list}, 100

      send(client, {ref, {:exit_status, 1}})

      assert {:error, {:server_exited, 1}} = Task.await(task, 500)
      assert Process.alive?(client)
      Client.close(client)
    end
  end
end
