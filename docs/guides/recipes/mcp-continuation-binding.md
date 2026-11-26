# MCP tools with persisted approval

Ordinary MCP calls need no new options. To use a discovered tool with persisted
continuation, give Client explicit, non-secret host identity references:

```elixir
{:ok, client} = ExAgent.MCP.Client.start_link(
  transport: :streamable_http,
  url: "https://mcp.example.invalid/service",
  finch: MyHTTP1Pool,
  headers: [{"authorization", "Bearer " <> credential}],
  continuation_binding: %{
    endpoint: %{"id" => "inventory-service", "version" => "1"},
    principal: %{"id" => "tenant-account-123", "version" => "1"}
  }
)

{:ok, tools} = ExAgent.MCP.Client.tools(client)
agent = ExAgent.new(model: model, tools: tools)
```

Configure Finch's application-owned HTTP1-only pools and the ordinary transport
limits as before. Run/pause/get/decide/resume use the existing Continuation API and
host definition/policy/model refs and codecs. A committed approval is checked
against the currently reconstructed tools before new model/tool IO. A changed
endpoint, principal, transport, protocol or bound result schema rejects with
`:continuation_tools_changed`, leaving the approved record available to its
original trusted definition. An older approval without a schema keeps the
original text or image projection when the current catalogue advertises an
object schema. Resolve an uncertain effect through Continuation reconciliation.

The host chooses identity. `endpoint` identifies an externally stable service
definition; `principal` identifies the authority under which remote tools execute,
not the human approving the call. Use explicit id/version strings and update the
reference when its semantics change. A reference does not authenticate a peer or
establish that credentials belong to that principal; the host must enforce those
associations. Never put secrets in these references, infer a principal from an
Authorization header, or strip the private Tool metadata.

To rotate credentials for the same principal, start a new Client with the same
endpoint URL and identity references and new headers, discover tools, reconstruct
the trusted definition and resume with the existing reference. The new Client PID
and HTTP session do not change the persisted fingerprint. If credentials now
represent another principal, update its reference and obtain a new approval under
a new execution. A completed or uncertain call is not automatically replayed.

HTTP binds the effective public URL through SHA256 independently of the declared
endpoint reference. It normalizes URI host case, default ports and an empty path
to `/`, without DNS lookup or broader path equivalence. Binding rejects userinfo,
query and fragment before transport startup to keep URL credentials out of
authority. Move auth to headers for this mode. Ordinary unbound HTTP keeps its
existing query support. No URL literal, headers, secrets, Finch name, PID or session
ID enters the binding.

Stdio uses the same `continuation_binding` option. The host endpoint reference must
identify the command/arguments/environment's semantics because those values may
contain secrets and are not persisted. Stdio binds protocol revision
`2025-06-18`, or the `protocol_version:` given in the binding (`2025-06-18`,
`2025-03-26` or `2024-11-05`), requests it and requires it in the initialize
reply before completing the handshake. A mismatch returns
`:mcp_protocol_binding_mismatch`. This equality check does not authenticate the
executable. HTTP rejects `protocol_version:`.

Records persisted by 2.x bound `2024-11-05`. Restore them with a client whose
binding adds `protocol_version: "2024-11-05"`; new executions can use the default.

```elixir
{:ok, legacy} = ExAgent.MCP.Client.start_link(
  command: server_path,
  args: server_args,
  continuation_binding: %{
    endpoint: %{"id" => "files-server", "version" => "1"},
    principal: %{"id" => "tenant-42", "version" => "1"},
    protocol_version: "2024-11-05"
  }
)
```

Discovered tools without a trusted reference remain usable for ordinary
calls; persisted selection fails `:tool_continuation_binding_required` before
model/tool IO. Initial Store create/claim may already have occurred, following
existing tool-selection order. Malformed explicit identity options raise
`ArgumentError` before transport startup. Local tools keep their existing
fingerprint rules.

Historical MCP approval rows did not identify the target/principal. They cannot
be silently upgraded by assigning the current target: a bound tool has a different
fingerprint. Start a new bound execution and obtain its explicit approval. Existing
local snapshots/descriptors do not require migration. Tool schemas, descriptions,
argument validation, permissions and effective-argument checks remain independent
authority and are still revalidated on resume.

Binding validation does not authenticate the peer or establish your OAuth/TLS
deployment. Verify those application transport boundaries separately. Use
[MCP](../mcp.md) for ordinary connections and
[Durability](../durability-and-approvals.md) for persisted execution.
