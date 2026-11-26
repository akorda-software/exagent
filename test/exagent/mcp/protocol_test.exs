defmodule ExAgent.MCP.ProtocolTest do
  use ExUnit.Case, async: true

  alias ExAgent.MCP.Protocol

  describe "encode" do
    test "encode_request produces a JSON-RPC request with an id + newline" do
      bin = IO.iodata_to_binary(Protocol.encode_request(7, "tools/list", %{"a" => 1}))
      assert String.ends_with?(bin, "\n")

      assert %{"jsonrpc" => "2.0", "id" => 7, "method" => "tools/list", "params" => %{"a" => 1}} =
               Jason.decode!(bin)
    end

    test "encode_notification has no id" do
      bin = IO.iodata_to_binary(Protocol.encode_notification("notifications/initialized", %{}))
      decoded = Jason.decode!(bin)
      assert decoded["method"] == "notifications/initialized"
      refute Map.has_key?(decoded, "id")
    end
  end

  describe "decode" do
    test "a result response" do
      line = ~s({"jsonrpc":"2.0","id":3,"result":{"tools":[]}})
      assert Protocol.decode(line) == {:response, 3, %{"tools" => []}}
    end

    test "an error response" do
      error = %{"code" => -32601, "message" => "no such method", "data" => %{"context" => "test"}}
      line = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 3, "error" => error})

      assert Protocol.decode(line) == {:error_response, 3, error}
    end

    test "malformed errors report a fixed reason for the response ID" do
      for error <- [
            "denied",
            nil,
            %{"message" => "denied"},
            %{"code" => -32601},
            %{"code" => -32601.0, "message" => "denied"},
            %{"code" => -32601, "message" => false}
          ] do
        line = Jason.encode!(%{"jsonrpc" => "2.0", "id" => 3, "error" => error})
        assert Protocol.decode(line) == {:error_response, 3, :invalid_jsonrpc}
      end
    end

    test "a message with a method cannot also act as a response" do
      assert Protocol.decode(
               ~s({"jsonrpc":"2.0","id":3,"method":"sampling/createMessage","result":{}})
             ) ==
               :ignore

      assert Protocol.decode(
               ~s({"jsonrpc":"2.0","id":3,"method":"sampling/createMessage","error":null})
             ) ==
               :ignore
    end

    test "a response with both result and error is invalid even if error is null" do
      line = ~s({"jsonrpc":"2.0","id":3,"result":{"tools":[]},"error":null})
      assert Protocol.decode(line) == {:error_response, 3, :invalid_jsonrpc}
    end

    test "a notification (no id)" do
      line = ~s({"jsonrpc":"2.0","method":"notifications/cancelled","params":{"x":1}})
      assert Protocol.decode(line) == {:notification, "notifications/cancelled", %{"x" => 1}}
    end

    test "notifications share the same JSON-RPC grammar across methods" do
      for method <- ["notifications/tools/list_changed", "notifications/cancelled", "custom"] do
        message = %{"jsonrpc" => "2.0", "method" => method}
        assert {:notification, ^method, %{}} = Protocol.decode(Jason.encode!(message))

        assert {:unsupported_request, 3} =
                 Protocol.decode(Jason.encode!(Map.merge(message, %{"id" => 3, "params" => %{}})))

        for invalid <- [
              %{"params" => nil},
              %{"params" => [1]},
              %{"params" => true},
              %{"result" => nil},
              %{"error" => nil},
              %{"jsonrpc" => "1.0", "params" => %{}}
            ] do
          assert :ignore = Protocol.decode(Jason.encode!(Map.merge(message, invalid)))
        end
      end

      assert :ignore =
               Protocol.decode(~s([{"jsonrpc":"1.0","method":"custom","params":[]}]))

      assert {:ping, "probe"} =
               Protocol.decode(~s({"jsonrpc":"2.0","method":"ping","id":"probe"}))
    end

    test "malformed server requests conserve only MCP-compatible IDs" do
      request = %{"jsonrpc" => "2.0", "method" => "ping"}

      for id <- [3, "request"], params <- [nil, [], true] do
        assert {:invalid_request, ^id} =
                 Protocol.decode(
                   Jason.encode!(Map.merge(request, %{"id" => id, "params" => params}))
                 )
      end

      for id <- [1.5, nil, true, %{}] do
        assert {:invalid_request, nil} =
                 Protocol.decode(Jason.encode!(Map.put(request, "id", id)))
      end
    end

    test "duplicate JSON keys in a server request or a message without a terminal are ignored" do
      assert Protocol.decode(~s({"jsonrpc":"2.0","id":3,"method":"ping","result":{},"result":{}})) ==
               :ignore

      assert Protocol.decode(~s({"jsonrpc":"2.0","id":3,"params":{},"params":{}})) == :ignore
    end

    test "a response keeps distinct Unicode keys and reports a duplicate for its own ID" do
      fields = Enum.map_join(1..31, ",", fn i -> ~s("k#{i}":#{i}) end)
      result = ~S("é":1,"e\u0301":2,) <> fields
      line = fn pairs -> ~s({"jsonrpc":"2.0","id":7,"result":{#{pairs}}}) end

      assert {:response, 7, %{"é" => 1, "e\u0301" => 2} = decoded} =
               Protocol.decode(line.(result))

      assert map_size(decoded) == 33

      for duplicate <- [
            ~s({"id":7,"result":{},"result":{}}),
            line.(~S("items":[{"a":1,"\u0061":2}])),
            line.(result <> ~S(,"\u00e9":3))
          ] do
        assert {:error_response, 7, :duplicate_json_key} = Protocol.decode(duplicate)
      end
    end

    test "garbage is ignored" do
      assert Protocol.decode("not json") == :ignore
      assert Protocol.decode("") == :ignore
    end
  end

  describe "to_tool" do
    test "maps an MCP tool spec to an ExAgent.Tool that forwards via call_fun" do
      spec = %{
        "name" => "greet",
        "description" => "Greet someone",
        "inputSchema" => %{"type" => "object", "properties" => %{"name" => %{"type" => "string"}}}
      }

      call_fun = fn "greet", %{"name" => name} -> {:ok, "hi #{name}"} end
      tool = Protocol.to_tool(spec, call_fun)

      assert tool.name == "greet"
      assert tool.description == "Greet someone"
      assert tool.parameters_json_schema == spec["inputSchema"]
      assert tool.takes_ctx == false
      assert tool.call.(%{"name" => "Ada"}) == {:ok, "hi Ada"}
    end
  end

  describe "result_to_text" do
    test "concatenates text content blocks" do
      result = %{
        "content" => [
          %{"type" => "text", "text" => "hello "},
          %{"type" => "text", "text" => "world"}
        ]
      }

      assert Protocol.result_to_text(result) == {:ok, "hello world"}
    end

    test "non-text blocks become explicit notices, never raw payloads" do
      png = Base.encode64(:binary.copy(<<0>>, 3_000))

      result = %{
        "content" => [
          %{"type" => "text", "text" => "Screenshot taken."},
          %{"type" => "image", "data" => png, "mimeType" => "image/png"},
          %{"type" => "resource", "resource" => %{"uri" => "file:///a.txt", "text" => "alpha"}},
          %{"type" => "resource", "resource" => %{"uri" => "file:///b.bin", "blob" => png}},
          %{"type" => "resource_link", "uri" => "file:///c.md", "name" => "c"},
          %{"type" => "hologram"}
        ]
      }

      assert {:ok, text} = Protocol.result_to_text(result)
      refute text =~ png
      assert text =~ "Screenshot taken."
      assert text =~ "[image image/png, about 3000 bytes not shown: tool results are text]"
      assert text =~ "[resource file:///a.txt]\nalpha"
      assert text =~ "[binary resource file:///b.bin (unknown type), about 3000 bytes not shown]"
      assert text =~ "[resource link file:///c.md (c)]"
      assert text =~ "[hologram content not shown]"
    end

    test "structured content is used when there is no content block" do
      result = %{"content" => [], "structuredContent" => %{"temperature" => 21}}
      assert Protocol.result_to_text(result) == {:ok, ~s({"temperature":21})}
    end

    test "an isError result becomes a tool error the model can see" do
      result = %{"isError" => true, "content" => [%{"type" => "text", "text" => "boom"}]}
      assert {:tool_error, "boom"} = Protocol.result_to_text(result)
    end
  end
end
