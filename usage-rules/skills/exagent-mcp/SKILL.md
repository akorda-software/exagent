---
name: exagent-mcp
description: >
  Use this skill when importing or publishing an ExAgent 3.0 MCP tool over
  stdio or HTTP, negotiating a session, validating structuredContent, or
  binding a remote write to a persisted continuation.
---

# Connect or publish MCP tools

## When to use

| Need | Entry |
|---|---|
| Discover remote tools for an agent | `MCP.Client.tools/1` |
| Serve host tools with JSON-RPC | `MCP.Server.handle/4` or host HTTP with `MCP.Server.Plug` |
| Pin a remote tool catalogue | `MCP.Client.snapshot/1` (candidate) and `:pinned` (candidate) |

## Exact APIs

| Client constructor (`MCP.Client.start_link/1`) | Required options | Revision pin location |
|---|---|---|
| Stdio | `command:` (plus optional `args:`, `env:`, `cd:`) | Inside `continuation_binding: %{..., protocol_version: "2025-06-18"}` (no top-level `:protocol_version`). |
| Streamable HTTP (Finch) | `transport: :streamable_http`, `url:`, `finch:` (HTTP/1.1-only pool) | Top-level `protocol_version:` (default probes `2026-07-28`, falls back to legacy). |
| Streamable HTTP (dynamic auth) | `transport: :streamable_http`, `url:`, `headers_provider:` (Mint; omit `:finch` and `:headers`) | Top-level `protocol_version:`. |

- `MCP.Client.tools/1` returns `{:ok, tools}` or `{:error, reason}`. Close with
  `MCP.Client.close/1`. Invalid options raise `ArgumentError`; startup
  failures return `{:error, reason}`.
- `MCP.Client.call_tool/3` returns `{:ok, text}`, `{:content, parts}`,
  `{:tool_error, message}` or `{:error, reason}`. Imported tools can instead
  yield a validated map when the declared output schema is an object.
- `MCP.Server.start_link/1` requires `tools:`. `MCP.Server.handle/4` takes
  owner, session ID (nil for initialize), decoded message and host actor.
  It returns `{:ok, session_id, response_or_nil}` or `{:error, reason}`.

## Canonical complete snippet

```elixir
alias ExAgent.MCP.Server
alias ExAgent.Tool

schema = %{
  "type" => "object",
  "properties" => %{"text" => %{"type" => "string"}},
  "required" => ["text"],
  "additionalProperties" => false
}

echo = Tool.new(
  name: "echo",
  description: "Return the supplied text.",
  parameters_json_schema: schema,
  result_schema: schema,
  effect: :read,
  takes_ctx: false,
  call: fn %{"text" => text} -> %{"text" => text} end
)

{:ok, server} = Server.start_link(tools: [echo])
actor = "test-reader"
request = fn id, method, params ->
  %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}
end

init = request.(1, "initialize", %{
  "protocolVersion" => "2025-06-18",
  "clientInfo" => %{"name" => "offline-test", "version" => "1"},
  "capabilities" => %{}
})

{:ok, sid, %{"result" => %{"protocolVersion" => "2025-06-18"}}} =
  Server.handle(server, nil, init, actor)

notice = %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}
{:ok, ^sid, nil} = Server.handle(server, sid, notice, actor)

list = request.(2, "tools/list", %{})
{:ok, ^sid, %{"result" => %{"tools" => [%{"name" => "echo", "outputSchema" => ^schema}]}}} =
  Server.handle(server, sid, list, actor)

call = request.(3, "tools/call", %{"name" => "echo", "arguments" => %{"text" => "ready"}})
{:ok, ^sid, %{"result" => %{"structuredContent" => %{"text" => "ready"}}}} =
  Server.handle(server, sid, call, actor)

:ok = Server.close(server, sid, actor)
:ok = GenServer.stop(server)
```

## Hard invariants & pitfalls

- Authenticate the actor in the host and keep it fixed for the session. Put
  `MCP.Server.Plug` before body parsing. Enforce origins and catalogue scope.
- A pinned client verifies peer declarations before tool use and after restart.
  Set `continuation_binding:` with the trusted endpoint and principal
  versioned references. Preserve those bindings and the lock on resume.
  Apply local approval to imported writes.
- For a deferred MCP input form (candidate), project the authorized pending item
  with `Chat.InputForm.present/2` and pass the response through the host.
- A complete but invalid structured result is a confirmed `:tool_error`.
  Loss after dispatch means the outcome may be unknown. Reconcile before
  retrying. A cancellation acknowledgement alone does not settle the effect.
- Match remote result parts by call ID and status. Treat remote descriptions,
  arguments and returned data as untrusted.

## Verify

Run initialize, initialized, list and call offline. Assert the advertised
schema, rejection of invalid arguments and isolation of another actor.
Read `docs/guides/mcp.md` and `docs/guides/recipes/mcp-continuation-binding.md`.
