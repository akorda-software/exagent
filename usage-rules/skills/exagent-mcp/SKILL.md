---
name: exagent-mcp
description: >
  Use this skill to import or publish an MCP tool in an ExAgent 3.0 app with
  MCP.Client or MCP.Server. Covers tools/list, structuredContent, object
  schemas, initialized sessions, authorization and local protocol tests.
---

# Connect or publish MCP tools

From the ExAgent dependency root, read `docs/guides/mcp.md`. Decide
whether the host consumes someone else's tool or serves its own catalogue.

## Publish a typed local tool

```elixir
defmodule Example.MCPCatalog do
  alias ExAgent.{MCP.Server, Tool}

  def child_spec do
    schema = %{
      type: "object",
      properties: %{text: %{type: "string"}},
      required: ["text"],
      additionalProperties: false
    }

    echo =
      Tool.new(
        name: "echo",
        description: "Return the supplied text.",
        parameters_json_schema: schema,
        result_schema: schema,
        takes_ctx: false,
        call: fn %{"text" => text} -> %{"text" => text} end
      )

    {Server, tools: [echo]}
  end
end
```

Supervise the child. With `ExAgent.MCP.Server.handle/4`, test the current
session protocol offline. Initialize, send `notifications/initialized`,
list tools and verify the advertised `outputSchema`. Call with valid input
and assert `structuredContent`. Send an invalid argument and assert the tool
error. Use the same authenticated actor and returned session ID for each
request. Supply an object result schema for structured output.

For HTTP use the optional `ExAgent.MCP.Server.Plug` before body parsing.
Authenticate the principal in the host and pass a stable authorized actor
identifier. Scope the catalogue and enforce origins. Verify the negotiated
revision and session headers with the target transport.

## Consume a remote tool

Supervise `ExAgent.MCP.Client` with the chosen stdio command or the host's
HTTP pool. The following stdio example uses a saved MCP lock and the
host's endpoint and principal references. Select a tool from
`Client.tools/1` and set the local approval flag on the imported tool.

**Candidate API.** The example uses the pinned catalogue option.

```elixir
alias ExAgent.MCP.Client

{:ok, client} = Client.start_link(
  command: server_path,
  args: server_args,
  pinned: File.read!(lock_path),
  continuation_binding: %{
    endpoint: %{"id" => "notes-service", "version" => "1"},
    principal: %{"id" => "notes-writer", "version" => "1"}
  }
)

:ok = Client.reconnect(client)
{:ok, tools} = Client.tools(client)
%ExAgent.Tool{} = tool = Enum.find(tools, &(&1.name == "create_note"))
agent = ExAgent.new(model: model, tools: [%{tool | requires_approval: true}])
```

Verify the peer against the lock before serving calls, including after a
client restart. Keep the pinned lock and binding when rebuilding the agent
for resume.
Use `docs/guides/mcp.md#pin-an-mcp-tool-catalogue` to capture the lock and
`docs/guides/recipes/mcp-continuation-binding.md` to configure persisted
approval. Reconcile an unconfirmed remote result before retrying an effect.
Close the client when its owner is done.

Use the public `Message.parts/1` to inspect messages. In a model script,
read a text prompt from `Part.User` in the current request. Build string
arguments only when a text prompt is present. For a tool with an object
result schema, read the structured map from the successful `Part.ToolReturn`
with the matching call ID.

```elixir
alias ExAgent.Message
alias ExAgent.Message.Part.{ToolReturn, User}

text =
  Enum.find_value(Message.parts([request]), fn
    %User{content: text} when is_binary(text) -> text
    _ -> nil
  end)

content =
  Enum.find_value(Message.parts(result.new_messages), fn
    %ToolReturn{tool_call_id: ^call_id, status: :succeeded, content: %{} = content} -> content
    _ -> nil
  end)
```
