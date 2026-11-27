---
name: exagent-mcp
description: >
  Use this skill to import or publish an MCP tool in an ExAgent 3.0 app with
  MCP.Client or MCP.Server. Covers tools/list, structuredContent, object
  schemas, initialized sessions, authorization and local protocol tests.
---

# Connect or publish MCP tools

Read `deps/exagent/docs/guides/mcp.md` from the application root. Decide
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
HTTP pool. Obtain `{:ok, tools}` with `ExAgent.MCP.Client.tools/1` and
pass the selected tools to the agent. Bind durable approvals to the pinned
catalogue as described in the guide. Reconcile an unconfirmed remote result
before retrying an effect. Close the client when its owner is done.
