# Connect MCP tools

`ExAgent.MCP.Client` discovers tools from a Model Context Protocol server and
exposes them as `ExAgent.Tool` values. Use those tools through the ordinary agent
loop to retain local validation, permissions and scoped accounting.

Exporting a function with `result_mode: :multimodal` maps its image parts to
MCP ImageContent (`type`, `mimeType`, base64 `data`). On the client, set
`image_tools: ["sample_image"]` at startup to import the named tools with
typed image results over either transport. A successful image reply from
`Client.call_tool/3` for those names returns `{:content, parts}`. Other names
keep their existing text projection. Mixed image and unsupported content or
invalid image data on an opted-in tool makes a discovered call unconfirmed.
Exported multimodal tools omit the object-only `:result_schema`.
[MCP tool results](https://modelcontextprotocol.io/specification/2025-06-18/server/tools)

## Publish tools and agents

Supervise one `ExAgent.MCP.Server` per catalogue. The following child
specification exports a function tool and a deterministic agent.

```elixir
alias ExAgent.{Tool, UsageLimits}
alias ExAgent.MCP.Server

schema = %{type: "object", properties: %{text: %{type: "string"}}, required: ["text"]}
echo = Tool.new(
  name: "echo",
  description: "Return the supplied text.",
  parameters_json_schema: schema,
  result_schema: schema,
  call: fn _ctx, args -> Map.take(args, ["text"]) end
)

agent = ExAgent.new(model: %ExAgent.Models.Test{label: "Hello"},
                    usage_limits: %UsageLimits{request_limit: 2})
chat = Server.agent_tool(agent, name: "chat", timeout: 5_000)
children = [{Server, name: MyApp.MCP, tools: [echo, chat]}]
{:ok, supervisor} = Supervisor.start_link(children, strategy: :one_for_one)
```

An exported `:result_schema` must declare `"type": "object"` at its root.
Wrap scalar and array results in an object. A startup error names the tool
and the invalid schema field.

An exported agent can share a provider quota with local runs by setting
`:rate_limiter` on its definition. Function tools use the endpoint's own
admission policy. See [provider quotas](models-and-limits.md#share-a-provider-quota-across-runs).

Mount the optional Plug at a dedicated path before any body parser. In this
example an upstream authentication plug assigns a verified principal ID.
Return the same stable ID for each request from that principal. The tool and
the exported agent receive it in `ctx.deps`.

```elixir
defmodule MyApp.MCPEndpoint do
  def init(_opts) do
    ExAgent.MCP.Server.Plug.init(
      server: MyApp.MCP,
      origins: ["https://app.example"],
      max_body_bytes: 1_048_576,
      authorize: &__MODULE__.authorize/1
    )
  end

  def authorize(conn) do
    case conn.assigns[:verified_principal_id] do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, :unauthenticated}
    end
  end

  defdelegate call(conn, opts), to: ExAgent.MCP.Server.Plug
end

defmodule MyApp.MCPRouter do
  use Plug.Router

  plug :match
  plug :dispatch

  forward "/mcp", to: MyApp.MCPEndpoint
end
```

Plug can embed the public function capture when compiling `forward`. The
host owns the listener, TLS and authentication. Missing credentials return 401.
The default Origin allowlist is empty. An absent Origin is accepted after
authentication, and a present Origin must match an allowed origin exactly.

In Phoenix, move the endpoint's `Plug.Parsers` into the router pipelines
for routes that need it. Keep the MCP route authenticated. The upstream
authentication plug verifies credentials and sets `:verified_principal_id`.

```elixir
pipeline :authenticated do
  plug MyAppWeb.AuthenticatePrincipal
end

pipeline :json_body do
  plug Plug.Parsers, parsers: [:json], json_decoder: Jason
end

scope "/api", MyAppWeb do
  pipe_through [:authenticated, :json_body]
  post "/conversations/:id/turns", ConversationController, :create
end

scope "/" do
  pipe_through :authenticated
  forward "/mcp", MyApp.MCPEndpoint
end
```

The MCP Plug reads the raw body to enforce its byte limit and reject
duplicate JSON keys. An earlier body parser can consume it and cause a
JSON-RPC parse error (`-32700`).

- The default endpoint negotiates revision `2025-06-18` through `initialize`. Clients
  send the returned `Mcp-Session-Id` and negotiated `MCP-Protocol-Version`
  on subsequent requests. Send `notifications/initialized` before listing or
  calling tools. POST accepts one JSON-RPC message. Include both
  `application/json` and `text/event-stream` in Accept. An ordinary
  `tools/call` returns JSON. A progress token or a call requiring a negotiated
  approval form opens a chunked SSE response. Each `message` event carries one
  JSON-RPC envelope, including the final response with the caller's ID.
  Initialization, discovery and pre-admission errors return JSON. Notifications
  and accepted elicitation replies receive an empty 202. GET returns 405 for an active session or a request
  without a session ID. A presented unknown or other-actor ID receives 404.
  DELETE stops the session's calls.
- Sessions expire after `:session_ttl` milliseconds from creation. The default
  is five minutes and `:max_sessions` is 128. Unknown, expired and other-actor
  sessions return 404. A saturated session table returns 503. Pin all requests
  for a session to the same server process.
- The static list paginates in registration order. `:page_size` defaults to
  64. Each successful discovery response, including the ID and cursor, fits
  `:max_payload_bytes` in Erlang external-term bytes. A descriptor that
  cannot fit on its own with a small integer ID raises at startup. A longer
  request ID can leave too little room for one descriptor and receive
  `-32602`. Use a shorter ID for that page. A structured success emits the validated JSON
  object in `structuredContent` and its JSON encoding as text. Schema-free
  tools emit text. `before_tool_call` runs before JSV validates the effective
  arguments and `:permissions` authorizes the call by name and any configured
  text argument rules. With elicitation enabled, a tool that can need
  approval may open an SSE response before its argument checks complete.
  The server runs result hooks after checking retention and validates the
  resulting output again.
  `ExAgent.Guardrail.tool_input/2` and `tool_output/2` capabilities apply too:
  an input tripwire answers `isError` without running the tool, and an output
  tripwire withholds a confirmed result behind a JSON-RPC error (the effect is
  not undone). Input and output guardrails raise at start, since an endpoint has
  no model prompt or final output.
  Use `Tool.OutputLimit` to shorten schema-free results. Structured results
  use the full object within the response budget.
- `{:tool_error, text}`, a model retry, invalid tool arguments, a hook denial
  or a missing human approval return `isError: true`. A result schema mismatch
  returns the same flag with a fixed message and no structured value. An unknown tool or
  malformed `tools/call` uses JSON-RPC `-32602`. A failed result hook,
  withheld confirmed result or response over the budget returns `-32603`.
  The legacy wire code `-32004` marks an unconfirmed outcome, including deferral,
  a tool reporting uncertainty, worker loss, or a deadline after admission.
  A deadline or session expiry while waiting for elicitation ends the call
  before invocation with `-32603`.
  Reconcile possible external effects before issuing another request.
- `:max_calls` (32) bounds in-flight workers. An exclusive tool runs alone.
  Each session also admits up to `:max_calls_per_minute` (default 120) per
  fixed 60-second window. Admitted tool workers and successful resource or
  prompt reads consume this quota. A new
  session has a fresh quota. For limits across sessions or replicas, enforce
  the actor's quota in the host Plug. Saturation of either limit returns
  `-32000` immediately. The shorter of the server
  timeout, tool timeout and remaining session lifetime bounds each call.
  An agent also enforces its usage limits, with a default ceiling of eight
  model requests when its definition has no finite request limit.
  `Server.agent_tool/2` accepts `:permissions` for the agent's inner tools.
  For a structured agent, pass a schema describing its final JSON output,
  such as `result_schema: ExAgent.OutputSchema.json_schema(Report)`.
  A result with its own Jason encoder uses that encoder. A plain Ecto
  schema uses its embedded JSON field dump.
- Send `notifications/cancelled` with the original `requestId` to stop
  the matching worker. Its POST stream ends without a final result, and the
  cancellation POST receives 202. Disconnect alone leaves the call running
  until its deadline. Session state is local and ephemeral. The byte limits
  bound host retention after decoding.

### Progress during a call

Send a string or integer in `params._meta.progressToken` to receive
`notifications/progress` on that call's POST stream. The count advances when
the tool starts execution, an exported agent starts a model step, or a tool
calls `ExAgent.RunContext.emit/4`. Only the token and count cross the wire.
For example, after finishing a unit of work a tool can call
`ExAgent.RunContext.emit(ctx, "item_processed", %{})`. The stream samples a
counter every 250 ms and before returning the result, so one notification may
cover several milestones. A tool blocked on I/O may have no new milestones.

### Ask the client's user to approve a tool

Set `elicitation: true` on the supervised server **only when the authenticated
client is trusted to act as the human approver**. The server accepts the decision
from that client. It cannot independently verify that a human saw the form.
Both `:ask` and `Tool.requires_approval` use this option after argument
validation and tool-input guardrails. A `:deny` rule always denies.

The client must advertise form elicitation at initialization. While the
original POST is open, the server sends `elicitation/create` with a fresh
request ID, the tool name, caller-supplied arguments and a required boolean
field named `approve`. The client posts the JSON-RPC response separately
with the same session and credentials. Only action `accept` with
`content.approve` equal to JSON `true` authorizes one invocation. A decline,
cancellation, error, missing capability or rewritten arguments denies it.
Argument rewrites may contain host-only data, so the server withholds those
values. Approval requires exact equality of the validated arguments, including
nested key and number types. A schema error after a rewrite returns a generic
message. To collect the full diagnostic privately, pass
`on_validation_error: &MyApp.ToolAudit.validation_error/2` at server startup.
This callback runs in the worker and can see host data. The telemetry event
`[:exagent, :mcp, :validation_error]` carries only `count` and `rewritten`.
Each approval occupies a call slot and shares the call deadline.
This applies to the exported tool itself. The agent's inner permissions
remain under its own run policy. For reviews that must survive a restart,
use a host-owned continuation. The stock ExAgent MCP client handles SSE
results and leaves remote human approval disabled.

### Publish static resources and prompts

Configure read-only text resources and ready-to-use prompts on the same server.
The catalogue policy can restrict who reads each entry.

```elixir
{:ok, server} = ExAgent.MCP.Server.start_link(
  tools: [],
  resources: [%{uri: "memo:checklist", name: "Checklist", text: "Confirm scope."}],
  prompts: [%{name: "review", messages: [%{role: "user", text: "Review the checklist."}]}]
)
```

By default, nonempty catalogues advertise `resources` or `prompts` during initialization.
`resources/list` and `prompts/list` paginate like tool discovery.
`resources/templates/list` returns an empty list on a server advertising resources.
The catalogue detaches text fields from larger backing binaries at startup.
`resources/read` matches an exact registered URI and returns text with
`:mime_type` (default `text/plain`). The URI never triggers filesystem or
network access. `prompts/get` takes the registered name and returns ordered
user/assistant text messages. It accepts absent or empty arguments. The
server checks each descriptor and read result against the configured byte
limit at startup and includes the actual request ID in the final size check.

Other transports can pass decoded JSON directly to `Server.handle/4` and
end sessions with `Server.close/3`. JSON framing and HTTP behavior follow
the [MCP Streamable HTTP specification](https://modelcontextprotocol.io/specification/2025-06-18/basic/transports).

### Authorize the catalogue per principal

Pass `:catalog_policy` to the supervised server. The policy receives the
principal from the Plug's authenticator or from the trusted caller of
`Server.handle/4`. Use a stable, non-secret actor ID so that rotated
credentials can use the same legacy session and catalogue cursors.

This server child specification uses `echo` and `chat` from the publishing
example. The host's grants are keyed by verified principal and catalogue kind.

```elixir
grants = %{
  "alice" => %{tools: ["echo"], resources: ["memo:help"], prompts: ["review"]},
  "bob" => %{tools: ["chat"]}
}

catalog_policy = fn %{principal: principal, kind: kind} ->
  {:ok, get_in(grants, [principal, kind]) || []}
end

[
  {ExAgent.MCP.Server,
   name: MyApp.MCP,
   tools: [echo, chat],
   resources: [%{uri: "memo:help", name: "Help", text: "Request an inventory check."}],
   prompts: [%{name: "review", messages: [%{role: "user", text: "Review inventory."}]}],
   catalog_policy: catalog_policy,
   catalog_policy_timeout: 500}
]
```

Each request evaluates the policy for one kind, `:tools`, `:resources` or
`:prompts`. Return `{:ok, selectors}` with a list of nonempty UTF-8 tool
names, resource URIs or prompt names, or `{:error, reason}`. An empty list
hides the entire catalogue for that kind. Duplicate and unregistered selectors
are ignored. The callback also receives an absolute monotonic `:deadline`
in milliseconds. Bound any host lookup by the remaining time. ExAgent runs
the policy off the session owner and stops the worker when its budget
expires. The default is 1,000 ms, shortened by legacy session expiry.
`:max_calls` also caps policy checks in a separate pool on each replica.
Saturation replies with JSON-RPC `-32000`. An error, invalid return or
timeout replies with `-32603` and a fixed message before dispatch.

Both HTTP revisions filter in publication order before paginating or
resolving a target. With a policy installed, discovery advertises the
supported catalogue methods even when a principal's list is empty.
Tool permissions, approvals and input checks also apply to visible tools.
Revocation governs subsequent requests. An admitted call can finish.
[MCP tool catalogue](https://modelcontextprotocol.io/specification/2026-07-28/server/tools#capabilities)

A hidden name and an unknown name produce the same rejection. A hidden
tool or prompt returns `-32602`. A hidden resource returns `-32002` in
June and `-32602` in July. July checks tool-specific routing headers only
after finding the tool in the authorized view. Both Plug revisions return
`Cache-Control: no-store` on RPC responses.
[June resource errors](https://modelcontextprotocol.io/specification/2025-06-18/server/resources#error-handling) ·
[July resource errors](https://modelcontextprotocol.io/specification/2026-07-28/server/resources#error-handling)

`nextCursor` is opaque and scoped to the principal, protocol and ordered
visible descriptors for the list method. A cursor can continue on another
replica with the same view. A changed view or a different principal returns
`-32602`. Restart discovery from the first page. Replicas should use the
same catalogue order and source of host grants. The policy is optional and
defaults to exposing all configured entries. Cursor scoping applies in
either configuration.

A correlated rejection after an approved C7 resume confirms that the
server declined the call. To try again after access is restored, start a
fresh execution and obtain a new approval. If a reply is lost, a later
revocation gives no evidence about the earlier effect. Reconcile that
effect with independent evidence before resuming.

### Serve stateless HTTP across replicas

Set `protocol_version: "2026-07-28"` in `ExAgent.MCP.Server.Plug` options.
Mount the new endpoint on a separate path when you also serve `2025-06-18`.
Use the same catalogue, registration order and page size across replicas.

ExAgent's HTTP client probes July with `server/discover` by default.
Pass `protocol_version: "2026-07-28"` to require July on that client.
Every POST carries its protocol version and client capabilities in `params._meta`.
The Plug derives the actor from `:authorize` on every request and checks the
Origin. The host owns token validation, OAuth discovery and any challenges.
The Plug checks `Mcp-Method`, `Mcp-Name` and `MCP-Protocol-Version` against
the JSON body. The server checks `Mcp-Param-*` against the authorized tool's
schema and arguments before dispatch. Discovery and catalogue reads use
private cache hints with a TTL of zero.
[July Streamable HTTP](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http)

Declare a routing header in the tool's `parameters_json_schema`.

```elixir
%{
  "type" => "object",
  "properties" => %{
    "order" => %{"type" => "string", "x-mcp-header" => "order"}
  },
  "required" => ["order"]
}
```

The value `"order"` declares `Mcp-Param-Order` for the `order` argument.
Use a nonempty HTTP token as the suffix. Each suffix must be unique within the
tool, ignoring case. Place the annotation on a `string`, `integer` or `boolean`
property reached through `properties`, including nested objects. Use only
values meant to be visible at the HTTP layer.

A malformed declaration raises at server startup with the tool name and
cause. This catches typos such as `"x-mcp-header" => true` before a replica
serves its catalogue. The ExAgent client omits tools with invalid routing
declarations from remote July catalogues because it cannot route those calls.

The server provides JSON responses for tools, resources and prompts. The
client can also receive request-scoped SSE from a peer. Closing such an
exchange releases the client transport. A lost tool result remains uncertain.
In July, RPC requests originate with the client. An incoming request on SSE
ends the exchange with `:unexpected_server_request`.
[July transports](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports#messages)
`:max_calls` and exclusive execution apply per replica. Configure distributed
quotas and coordination in the host when they govern shared effects.

### Approve a stateless MCP tool

Configure `:mrtr_approval` on each MCP server that backs your July Plug.
Use one shared scoped Store, endpoint ID and MAC key across replicas.
Keep the key in the host's secret store. The authorizer must return a stable
principal for each caller across requests and replicas.

```elixir
{ExAgent.MCP.Server,
 name: MyApp.MCP,
 tools: [approval_required_tool],
 mrtr_approval: [
   store: approval_store,
   id: "inventory-approvals-v1",
   key: approval_mac_key,
   ttl_ms: 300_000
 ]}
```

Use a dedicated scope and ID. The Store needs the atomic turn-admission
capability. PostgreSQL uses the existing SQL 5 admission tables and keeps
the claim across restarts. The Store limits live receipts to 256 per
principal and 1,024 per endpoint across replicas. Both approvals
and declines use a receipt until the signed state expires. The TTL starts
when the form is issued and defaults to five minutes. Set `:ttl_ms` to a
short window that gives users time to review.

When the tool requires approval, the Plug returns a form in `inputRequests`
and a signed `requestState`. A follow-up must authenticate as the same
principal and carry the original method, tool and arguments. A fresh Store
receipt admits one dispatch. Reusing a consumed state returns `-32602`.

A fresh answer at capacity returns HTTP 400 and JSON-RPC `-32040` with
`error.data` containing `scope` (`"principal"` or `"endpoint"`) and
`retryable: true`. The server rejects the answer before tool dispatch and
leaves the signed state unconsumed.
Wait for a receipt to expire before attempting another answer. Retry with a
fresh JSON-RPC ID while the signed state is valid. If it has expired, request
a new approval form. ExAgent's MCP client exposes the confirmed rejection
as `{:error, {:jsonrpc_error, -32040}}`.
[Multi Round-Trip Requests](https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/mrtr)

### Publish OAuth protected resource metadata

Set `:protected_resource` on the MCP Plug and mount it at the MCP endpoint
and the matching [RFC 9728](https://www.rfc-editor.org/rfc/rfc9728#section-3)
well-known path. The resource URL is the public MCP endpoint. Pass at least
one authorization server issuer URL. `:scopes_supported` advertises the
scopes for basic access and can be omitted. A resource without an endpoint
path uses `/.well-known/oauth-protected-resource` at the origin.

```elixir
defmodule MyApp.ProtectedMCPRouter do
  use Plug.Router

  @mcp [
    server: MyApp.MCP,
    authorize: &MyApp.TokenVerifier.authorize/1,
    protected_resource: [
      resource: "https://mcp.example/mcp",
      authorization_servers: ["https://login.example"],
      scopes_supported: ["notes:read"]
    ]
  ]

  plug :match
  plug :dispatch

  forward "/mcp", to: ExAgent.MCP.Server.Plug, init_opts: @mcp
  forward "/.well-known/oauth-protected-resource/mcp",
    to: ExAgent.MCP.Server.Plug, init_opts: @mcp
end
```

The metadata GET is public. The host's verifier reads the Bearer token from
`Authorization` on every MCP request and checks the issuer, validity, audience
and required scopes. Return `{:ok, actor}` with a stable principal ID.
For missing credentials, `{:error, :unauthenticated}` yields a 401 with a
Bearer challenge. For invalid credentials, `{:error, :invalid_token}` adds
`error="invalid_token"`. If the token is valid and needs more permissions,
return `{:error, {:insufficient_scope, ["notes:read", "notes:write"]}}` for a
403 with the scopes needed together for the operation. Either 401 reason
can also include a list of required scopes.
[MCP authorization](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization)

## Combine servers

```elixir
alias ExAgent.Toolset
{:ok, github} = ExAgent.MCP.Client.tools(github_client)
{:ok, jira} = ExAgent.MCP.Client.tools(jira_client)
tools = Toolset.prefix(github, "gh_") ++ (jira |> Toolset.require_approval() |> Toolset.prefix("jira_"))
agent = ExAgent.new(model: model, tools: tools)
```

The model sees `gh_search` and `jira_search`; each client calls its remote
`search`. Permission globs match the final names. Marking the Jira tools
keeps review mandatory through later renames. Durable runs require bound MCP
clients and the same local-to-remote mapping on resume.

With many MCP tools, offer them on demand with `ExAgent.Tool.Search`
([Tools and output](tools-and-output.md#offer-a-large-catalogue-on-demand)).

The client supports stdio and opt-in Streamable HTTP. This page contains
**external setup recipes**, not offline examples: install/start a trusted server
and supply a qualified tools model before executing them.

## Connect a stdio server

This example uses the filesystem server already shown in the API reference.
The application chooses and owns the executable, arguments and allowed directory;
do not obtain them from the model's prompt.

```elixir
{:ok, client} = ExAgent.MCP.Client.start_link(
  command: System.find_executable("npx") || raise("npx not found on PATH"),
  args: ["-y", "@modelcontextprotocol/server-filesystem", "./data"],
  timeout: 5000,
  max_pending: 16
)

try do
  {:ok, tools} = ExAgent.MCP.Client.tools(client)
  agent = ExAgent.new(model: chat_model, tools: tools)
  ExAgent.run(agent, "List the allowed files.")
after
  ExAgent.MCP.Client.close(client)
end
```

`chat_model` is the application's qualified model from
[Models](models-and-limits.md). The example command may download a package;
production applications should manage and pin their chosen server separately.
Stdio requests MCP `2025-06-18` and accepts a server that answers
`2025-06-18`, `2025-03-26` or `2024-11-05`. Another revision fails with
`:unsupported_protocol_version`; an `initialize` result without a
`capabilities` object or a `serverInfo` with string `name` and `version` fails
with `:invalid_initialize`. The client answers server `ping` requests during
initialization and throughout the session. Other well-formed server requests
over stdio receive JSON-RPC `-32601` with their original ID. Requests with
non-object `params` receive `-32600`. That error preserves a string or integer
ID and returns a null ID for unusable IDs, including fractional numbers.
Notifications remain one-way.
[MCP request grammar](https://modelcontextprotocol.io/specification/2025-06-18/basic/index#requests) ·
[JSON-RPC error responses](https://www.jsonrpc.org/specification#response_object)

Each transport accepts its own options plus the common ones (`:name`,
`:transport`, `:timeout`, `:max_pending`, `:max_frame_bytes` and
`:continuation_binding`). An unknown or repeated key, a key of the other
transport or a missing `:command` (stdio) or `:url`/`:finch` (HTTP) raises
`ArgumentError` before any process starts. So does an invalid option value on
either transport, including `:continuation_binding`; the message names the
key, never the value. Stdio has no `:protocol_version` option.
`start_link/1` returns `{:error, reason}` only for failures found while
starting: `{:stdio_spawn_failed, reason}`, a failed handshake or
`:mcp_protocol_binding_mismatch`.

Set `:timeout` to an integer from 1 to 4,294,967,295 milliseconds for either
transport. An out-of-range value raises `ArgumentError` before the client opens
the transport.

By default, a spawned server inherits a small set of OS runtime variables for
command lookup, user directories, locale and temporary files. Pass each
additional variable the server needs through `:env`, for example
`env: [{"MCP_TOKEN", System.fetch_env!("MCP_TOKEN")}]`. Binary strings and
charlists both work. A value of `false` removes a variable.
`environment_policy: :inherit` preserves full parent inheritance for a
trusted server that depends on it. The subprocess retains the application's
filesystem permissions.

Set the parent environment at application startup. The filter applies to
variable names present when ExAgent prepares the launch. A variable newly
added between that snapshot and the spawn can still be inherited.
If this change alters the environment a persisted stdio endpoint depends on,
advance the version of its endpoint reference. Use `:inherit` to retain the
previous launch behavior when resuming existing records that rely on it.

`tools/1` imports a literal `annotations.readOnlyHint: true` as
`effect: :read`. Missing or malformed hints leave the default `:write`.
`idempotentHint` and `destructiveHint` describe writes and grant no recovery
authority. Treat annotations as untrusted hints. Verify the remote tool
before approving a read retry or set its imported effect to `:write` in
the host inventory. [MCP tool annotations](https://modelcontextprotocol.io/specification/2025-06-18/schema#toolannotations)

`tools/1` follows paginated catalogues (`nextCursor`) on both transports, up to
32 pages. A name repeated across pages, a repeated cursor or a catalogue past
the limits returns an error rather than a partial list. For catalogues too large
to offer at once, combine the tools with [`Tool.Search`](tools-and-output.md).

Each cursor belongs to the client and session that received it. If a registered
name points to a replacement client or HTTP reconnects between pages,
`tools/1` returns `{:error, :session_invalidated}` before requesting the next
page from the peer. Start discovery again on the ready client. If an HTTP
session expired and the client is still `:not_ready`, call `reconnect/1` first.

An advertised `outputSchema` with `"type": "object"` becomes the discovered
tool's `result_schema`. A successful callback returns `{:ok, map}` after
validating the peer's `structuredContent`. The structured value takes
precedence over accompanying text and the `:image_tools` setting. The
callback keeps the schema from its own discovery. A direct `Client.call_tool/3`
projects text or opted-in images before and after discovery. The July HTTP
profile reads the catalogue to resolve parameter headers for a named call.

For MCP `2025-06-18` over stdio, a structured-only reply still includes a
`content` array. Here the tool's `outputSchema` requires an integer
`count`. Send the reply on one line with the ID from `tools/call`.

```json
{
  "jsonrpc": "2.0",
  "id": 7,
  "result": {
    "content": [],
    "structuredContent": {"count": 2}
  }
}
```

The discovered callback returns `{:ok, %{"count" => 2}}`. A call by name
returns `{:ok, ~s({"count":2})}`. Without `content`, the reply is incomplete.
The direct call returns
`{:error, {:result_unconfirmed, :invalid_tool_result}}`. Reconcile the
remote outcome before repeating an effect.
[Reconcile a persisted effect](durability-and-approvals.md#reconcile-an-effect)

For a discovered tool with a declared object schema, a complete success
with missing, non-object or invalid structured data produces a confirmed
`{:tool_error, notice}`. The fixed notice omits the payload and validation
errors. A valid remote `isError: true` response returns the peer's error
text. Discovery returns `{:error, :invalid_tools}` for an invalid advertised
object schema.

Calls by name and discovered tools without an object schema use the text
projection by default. Images, audio, binary
resources and resource links become short notices with their type, size or
URI. Embedded text resources keep their text. The `:image_tools` option
preserves successful text and image blocks for the named tools.
ExAgent applies this conversion even to blocks marked `annotations.audience: ["user"]`,
so keep UI-only data out of the tool result or filter it at the server or bridge.

For that text projection, nonempty `content` takes precedence. With empty
`content`, the client renders a `structuredContent` object as JSON. A list,
scalar or explicit null also renders as JSON over `2026-07-28`, which can
advertise schemas with other root types. The earlier revisions require an
object and return `:invalid_tool_result` for those values with empty content.

## Pin an MCP tool catalogue

Use a pinned catalogue when a deployment or a persisted approval depends on
the remote declaration. `Client.snapshot/1` captures the negotiated revision,
Tasks mode and complete ordered `tools/list`. Each declaration contains its
name, description, schemas and annotations when present. The lock uses
canonical JSON with a SHA-256 digest of the contents excluding `sha256`.
The digest verifies the file's integrity. Review the declarations before
tracking the lock with the deployment.

In the host configuration, register connection options or an MFA that
returns them. The capture task opens the peer, lists its tools and closes
the client.

```elixir
config :my_app, :exagent_mcp_lock, %{
  "inventory" => {MyApp.InventoryMCP, :connection_options, []}
}
```

```bash
mix exagent.mcp.lock inventory
mix exagent.doctor --check-mcp-lock
```

The task writes `priv/exagent/mcp/inventory.lock.json`. Doctor verifies the
local files and the presence of a lock for every configured endpoint. Keep
separate locks for principals with distinct views of an endpoint.

```elixir
alias ExAgent.MCP.Client

lock = File.read!(Application.app_dir(:my_app, "priv/exagent/mcp/inventory.lock.json"))
opts = MyApp.InventoryMCP.connection_options()
{:ok, client} = Client.start_link(Keyword.put(opts, :pinned, lock))
{:ok, tools} = Client.tools(client)

# In the running application, before serving MCP calls.
:ok = Client.reconnect(client)
```

Construction and `tools/1` work offline with the transport options above.
`Client.start_link(pinned: lock)` also works for tooling that only needs the
declarations. Preserve the original transport, endpoint, principal and
result options when computing durable references. The lock supplies the
protocol revision and Tasks mode. An explicit setting must match the lock.
For a supervised `{Client, opts}` child, set candidate
`connect_on_start: true` to verify the peer each time the child starts.
[Use a pinned MCP client in the generated chat](recipes/framework-integrations.md#use-a-pinned-mcp-client-in-the-generated-chat)

On first connection or an explicit refresh, `reconnect/1` compares a fresh
catalogue. It returns `:ok` on a match. When declarations differ, the result
contains `{:mcp_catalogue_drift, %{added: added, removed: removed, changed: changed, revision: revision}}`.
The three lists contain sorted tool names. `:reject` is the default and
returns `{:error, diagnostic}`, rejecting the whole catalogue.
`:serve_pinned` returns `{:ok, diagnostic}` and can serve the original
declarations for matching tools and description-only edits. It blocks added
and removed tools, input or output schema changes and annotation changes.
This also applies to callbacks already handed to an agent.

Attach to `[:exagent, :mcp, :catalogue, :drift]` for counts and the revision
and policy. When the client observes a session, catalogue or credential
invalidation, it requires another check before dispatch. It checks silent
peer updates on explicit refresh. MCP lists and calls are distinct requests.

## Cache tool catalogues

The client can reuse declarations for unbound `tools/1` calls on either
transport and for routing direct calls over July HTTP. Every page must
advertise a positive integer `ttlMs` and the same `cacheScope`, either
`"private"` or `"public"`. The client retains one complete catalogue per
endpoint, negotiated revision and client session, up to 256 declarations
and 1 MiB measured in external term format. It starts again from the first
page after the earliest page deadline. Concurrent cold lookups for the same
identity can share one complete traversal. Catalogues without usable hints
or over the cache budget are read from the server each time.

Put both hints in the `result` object of each `tools/list` response page.
This page has a following cursor and stays fresh for up to 30 seconds.

```json
{
  "jsonrpc": "2.0",
  "id": 7,
  "result": {
    "tools": [
      {
        "name": "lookup",
        "inputSchema": {
          "type": "object",
          "properties": {"id": {"type": "string"}},
          "required": ["id"]
        }
      }
    ],
    "nextCursor": "page-2",
    "ttlMs": 30000,
    "cacheScope": "private"
  }
}
```

Both scopes stay local to the client. The header provider still resolves
the current credentials before reuse. A new principal or a change in its
headers clears the previous catalogue. The server authorizes each
`tools/call` with the headers that accompany that request.

For repeated calls, route the same stable credential and principal to the
same client in the host. Group calls by credential when sharing a client.
With interleaved credentials, a bounded set of dedicated clients preserves
locality at the cost of holding more catalogues. The header provider still
reads the current credential and rotation invalidates that client's cache.

An offline July HTTP probe made 1,000 calls with 50 credentials and three
pages per catalogue. The peer authorized every call.

| Credential pattern | Cache hits | `tools/list` requests | Retained declarations / ETF bytes | Call p95 |
|---|---:|---:|---:|---:|
| Grouped on one client | 950 | 150 | 12 / 2,563 B | 1.20 ms |
| Alternated on one client | 0 | 3,000 | 12 / 2,563 B | 3.35 ms |
| 50 dedicated clients | 950 | 150 | 600 / 128,042 B | 1.78 ms |

A confirmed unknown-tool rejection or a `notifications/tools/list_changed`
notification received over stdio or an active HTTP response stream clears
the catalogue. `MCP.Protocol.decode/1` accepts JSON-RPC 2.0 notifications with
a string method and an object `params`, defaulting to `%{}` when omitted.
Any `id` member makes the message ineligible as a notification. The client
also refreshes after a confirmed invalid-parameter,
method, or routing-header rejection. Subsequent calls discover again. If
credentials or catalogue freshness change before a cached route can be
sent, the client can refresh the route once before upload. A second
invalidation returns `:session_invalidated` before upload.

For live discovery in C7, call `tools/1` with your continuation-bound client
when rebuilding the agent. C7 compares the tool fingerprints before
dispatching approved calls. A [pinned client](#pin-an-mcp-tool-catalogue)
builds them from the lock and verifies the peer before dispatch.
[MCP cache hints](https://modelcontextprotocol.io/specification/2026-07-28/server/utilities/caching)

## Supply an HTTP pool

For Streamable HTTP with static headers, the application starts its own Finch instance with
**HTTP1-only pools**. This child belongs in your supervision tree:

```elixir
{Finch, name: MyApp.MCPFinch,
  pools: %{
    default: [
      protocols: [:http1],
      size: 8,
      count: 1,
      conn_opts: [transport_opts: [nodelay: true]]
    ]
  }}
```

Connect to your trusted endpoint. The URL below is a placeholder:

```elixir
{:ok, client} = ExAgent.MCP.Client.start_link(
  transport: :streamable_http,
  url: "https://mcp.example.invalid/mcp",
  finch: MyApp.MCPFinch,
  headers: [],
  timeout: 5000,
  max_pending: 16
)
```

HTTP starts at `2026-07-28` and uses `initialize` with an earlier supported
Streamable HTTP revision when the probe indicates a legacy peer. The client
keeps the negotiated revision when reconnecting. Pass an explicit
`:protocol_version` to require a particular one. A transport or authorization
failure is reported directly.

When legacy SSE carries a server request, the client
posts a `ping` result or JSON-RPC `-32601` for other methods. Allow two free
connections for this exchange. Discovery and tool calls require separate
header and body writes.
Keep Finch's default `nodelay: true` to avoid waiting for a TCP acknowledgment
between those writes. Pools that negotiate HTTP/2 return `:http_transport_error`
for discovery and tool calls because Finch's request body callback requires
HTTP/1.1.

HTTP also accepts `:control_timeout` in the same range. It defaults to 1,000 ms
and applies to control messages and session deletion. An out-of-range value
raises `ArgumentError` before the first POST.

Use the credential callback below for secrets. Finch request, queue, send
and recv events carry the `Finch.Request` in `metadata.request`.
Its `:headers` include static authorization and custom headers.
`[:finch, :recv, :stop]` carries response headers and trailers, including
authorization challenges. `[:finch, :request, :stop]` may contain
`{:ok, ref}` or `{:error, error, ref}` in `metadata.result`.
The response accumulator stays in the exchange worker. Tool RPC request
bodies are streamed through a callback. Handshake and control POSTs can
carry their body directly in `metadata.request.body`.

Informational responses such as 100 and 103 leave the client waiting for the
final response. Only final headers can select the MCP session and content type.
The response header budget includes the names and values from each
informational block plus three bytes for its status code, even without headers.
Protocol switches (101) are rejected.

## Answer a form in an MCP continuation

An imported July tool advertises form elicitation when it runs in a bound
Frame3 execution, including a delegate.
An `input_required` reply with supported forms
pauses the run. Read the resulting `%Continuation.DeferredCall{kind: :input}`
from `Continuation.pending/2`. Present the requesting server and its forms
from `call.meta["inputRequests"]`. Let the user review, decline or cancel.
Keep the item and any opaque `requestState` server-side.
For a delegated call, use the root inbox and resolve the form's agent from
`call.definition` before calling `Chat.InputForm.present/2`.
[Elicitation](https://modelcontextprotocol.io/specification/2026-07-28/client/elicitation)

The answers use MCP's request IDs and bare response objects. For a form
named `approval` that requests a Boolean `approve` field:

```elixir
responses = %{"approval" => %{"action" => "accept", "content" => %{"approve" => true}}}

{:ok, %{continuation: reference}} =
  ExAgent.Continuation.supply_result(store, call, {:input, responses},
    tool: tool,
    actor: actor,
    authorize: authorize
  )

ExAgent.resume(agent, reference, run_options)
```

Include one answer per request. Use `%{"action" => "decline"}` or
`%{"action" => "cancel"}` for those decisions. Wait for the other items in
the inbox if the receipt still has pending items. The write records the
answers without contacting the peer. Resume sends the next round once, using
the same tool and arguments, a fresh JSON-RPC ID and the exact state string
if present. Up to ten input rounds can pause the same call. Each confirmed
round keeps its effect ID and shares the logical `call_ref`. If the next
acknowledgement is lost, reconcile that intent with independent evidence.
The Store keeps form contents and answers with the run's existing retention.

Use `{:denied, content}` or `{:not_executed, content}` to settle the tool
locally without sending a round. Use `Continuation.decide/4` with `:cancel`
to cancel the run. Supplying `{:succeeded, value}` or `{:failed, content}`
for an open MCP input round returns `{:error, :mcp_input_required}` and
leaves it pending. The final remote result comes from the peer.

## Answer a form without a Store

Use the candidate `:on_input` run option with a negotiated July MCP tool. The
tool worker receives each confirmed request, checks its flat form with
the agent's tool-output guards and calls the host function with
`%{tool: name, call_ref: ref, forms: forms}`. The visible forms carry
request IDs, message text and primitive field descriptions.

```elixir
ExAgent.run(agent, prompt,
  on_input: fn %{forms: forms} ->
    case review_form.(forms) do
      {:ok, responses} -> {:ok, responses}
      :deny -> :deny
    end
  end
)
```

Return the same MCP answer map used for a durable input round. `:deny`
settles the tool locally. The worker retains the opaque peer state and sends
the validated response using the original call arguments and a fresh JSON-RPC
ID. All rounds share the tool deadline. A lost acknowledgement ends the run
with an unconfirmed effect. Use the durable flow for reviews that can
outlive the worker.

## Call long-running MCP tools

Enable `tasks: true` on the `2026-07-28` Streamable HTTP client to use
the candidate [MCP Tasks extension](https://tasks.extensions.modelcontextprotocol.io/specification/2026-07-28/tasks).
The client advertises Tasks on an eligible call if `server/discover` advertised
support. The server chooses how to execute each `tools/call`. A server without
the capability receives a synchronous call. A completed task returns its
original tool result inside the `tasks/get` response.

Direct `Client.call_tool/3` and imported tools in live runs poll within the
original call deadline. Polling follows a suggested interval of at least 10 ms
or defaults to 500 ms when the peer omits it. For work that can outlive that
deadline, use `ExAgent.MCP.Client.Tasks.start_tool/3` and retain the task handle
in trusted host storage. This example assumes `client` is connected and the
server offers the `render` tool.

```elixir
alias ExAgent.MCP.Client.Tasks

case Tasks.start_tool(client, "render", %{"asset" => "intro"}) do
  {:task, %{"taskId" => task_id} = task} ->
    {:pending, task_id, Map.get(task, "pollIntervalMs", 500)}

  result ->
    result
end
```

After the suggested interval, use `Tasks.get_task(client, task_id)`. The
host can use `Tasks.cancel_task(client, task_id)` to signal cancellation.
Its `:ok` acknowledges that request. Observe a terminal status with a
separate read when cancellation is part of recovering an effect.
`{:error, :mcp_task_unknown}` reports the peer's rejection of an invalid,
forgotten or expired task ID. If automatic polling encounters that rejection,
the tool call returns `{:error, {:result_unconfirmed, :mcp_task_unknown}}`.
[MCP Tasks protocol errors](https://tasks.extensions.modelcontextprotocol.io/specification/2026-07-28/tasks#protocol-errors)

### Reconcile an MCP task in C7

Give the client a trusted endpoint and principal
[`continuation_binding`](recipes/mcp-continuation-binding.md). An imported
Tasks tool is a write. A Frame3 agent or delegate stores the task ID in an
external `DeferredCall` and pauses the root after the creation acknowledgement. The host can
rediscover the tool on a replacement client for the same endpoint and
principal. Read the deferral through `Continuation.pending/2` on the trusted
Store. Use the call's identity and the discovered tool to perform one
authorized status lookup. In this example, `actor` and `authorize` are the
host's existing administrative identity and authorization callback.

```elixir
alias ExAgent.Continuation

{:ok, items} = Continuation.pending(store, run_id)
call = Enum.find(items, &match?(%Continuation.DeferredCall{tool_name: "render"}, &1))

Continuation.reconcile_tool(store, call.id, call.deferral_id,
  record_id: call.record_id,
  revision: call.revision,
  operation_id: call.operation_id,
  actor: actor,
  authorize: authorize,
  tool: tool
)
```

Use the returned `:continuation` with `ExAgent.resume/3` when the run is
ready. When the status lookup returns `:execution_uncertain`, the deferral
remains open. Consult the polling hint in `call.meta["poll_interval_ms"]`.
Replay an acknowledged administrative operation with its original options
to recover the CAS receipt. Polling and replay leave the original dispatch
count at one. If the creation acknowledgement never reaches the journal,
the effect stays uncertain. The extension assigns IDs at the remote server
and provides no lookup by a client-selected idempotency key.

Subject erasure retains an open task journal with
`{:retained, :open_external_deferral}`. Use the private inbox reference to
supply a confirmed result or cancel and reconcile the task. The subject
tombstone fences new work while you settle the task and repeat erasure.

Persisted workflow leaves and nested durable agents issue synchronous calls.
Task subscriptions and task input exchange are outside the adapter. A task
waiting for input, gone from the peer, or cut off during polling remains
unconfirmed. Keep task IDs private. They appear in the trusted inbox and the
`Mcp-Name` routing header on `tasks/get` and `tasks/cancel`. ExAgent spans
omit this header. The host owns any HTTP telemetry. The built-in MCP server
serves its existing synchronous tools.

### Reconcile a task the peer no longer knows

When `Continuation.reconcile_tool/4` returns `:execution_uncertain`, inspect
the task through `Tasks.get_task(client, call.meta["task_id"])` using the same
endpoint and principal. If it returns `:mcp_task_unknown`, use independent
evidence of the original write. For example, the service might have a business
receipt keyed to the effect. Cancellation can leave the deferral open for that
evidence. Keep the run uncertain while the outcome is unknown.

Read the latest `DeferredCall` and use the same imported tool definition and
binding. The following read-only reconciler accepts evidence that confirms
failure for that effect and task. Here `lookup_terminal_evidence` is the
host's lookup. Use a fresh administrative operation ID `operation_id`.

```elixir
alias ExAgent.Continuation

evidence_tool = %{
  tool
  | reconcile: fn key, %{"task_id" => task_id} ->
      case lookup_terminal_evidence.(key, task_id) do
        {:ok, :failed} ->
          {:confirmed, %{"status" => "failed", "data" => "External receipt confirms failure."}}

        _ ->
          :unknown
      end
    end
}

Continuation.reconcile_tool(store, call.id, call.deferral_id,
  record_id: call.record_id,
  revision: call.revision,
  operation_id: operation_id,
  actor: actor,
  authorize: authorize,
  tool: evidence_tool
)
```

The CAS records the confirmed failure against that deferral. If cancellation
already closed the run to new work, the settled run becomes `:cancelled`.
This procedure reads evidence of the original write and sends no
`tools/call`.

## Rotate HTTP credentials

Give the client a host-owned `:headers_provider` to read the current credential
before each HTTP exchange. This includes discovery, tool calls and legacy
initialized, cancellation and DELETE requests. The worker's absolute monotonic
deadline covers both the callback and the exchange. The callback can use the
remaining time as its own read timeout. ExAgent keeps returned headers in the
worker and uses a direct Mint HTTP/1.1 connection so the values stay outside
Finch telemetry. The direct connection uses Mint's verified TLS defaults for HTTPS.

This local recipe uses an Agent to stand in for a credential store. Supply
`url` for a loopback MCP Plug publishing an `echo` tool with an object result
schema. Its authorizer accepts the two synthetic tokens as the same
`inventory-reader` principal. Run the recipe with `protocol_version` set to
`"2026-07-28"` or `"2025-06-18"`. The same client and discovered tool work
after the rotation. The legacy endpoint keeps its existing session.

```elixir
alias ExAgent.MCP.Client

principal = %{"id" => "inventory-reader", "version" => "1"}
{:ok, credentials} = Agent.start_link(fn -> {principal, "local-first"} end)

provider = fn %{deadline: deadline, principal: ^principal} ->
  remaining = max(deadline - System.monotonic_time(:millisecond), 1)
  {current_principal, token} = Agent.get(credentials, & &1, remaining)
  {:ok, current_principal, [{"authorization", "Bearer " <> token}]}
end

{:ok, client} =
  Client.start_link(
    transport: :streamable_http,
    url: url,
    protocol_version: protocol_version,
    headers_provider: provider,
    continuation_binding: %{
      endpoint: %{"id" => "inventory", "version" => "1"},
      principal: principal
    }
  )

try do
  {:ok, [echo]} = Client.tools(client)
  before = echo.call.(%{"text" => "before"})
  Agent.update(credentials, fn _ -> {principal, "local-rotated"} end)
  after_rotation = echo.call.(%{"text" => "after"})
  {before, after_rotation}
after
  Client.close(client)
  Agent.stop(credentials)
end
```

The callback returns `{:ok, principal, headers}` or `{:error, reason}`.
Use a non-secret id/version reference for the principal. Without a C7 binding,
the callback receives `principal: nil`. With a binding, a mismatched reference
fails before upload. The host verifies the credential's actual principal.
For a different principal, create a client with its own binding and start a new
approved execution.

Names are case-insensitive. The callback's header list must contain unique
names, valid HTTP tokens and printable ASCII values within `:max_header_bytes`.
Transport, routing and trace headers are reserved. A callback error, exception,
throw or exit maps to `{:mcp_headers, :unavailable}` without its diagnostic.
Malformed data maps to `{:mcp_headers, :invalid}`. A changed principal maps to
`{:mcp_headers, :principal_mismatch}`. Expiry before upload returns
`:http_pre_dispatch_timeout`. June sends a cancellation only after the POST
may have started. Once the tool POST may have sent, loss of the
acknowledgement still requires reconciliation. Rotating the token never retries an effect.

If the provider fails while C7 resumes an approved call, the approval is
spent even when the tool POST was never sent. The failure is recorded and
the old approval cannot be resumed. After restoring credentials, start a
new C7 run with a fresh continuation ID and approval-required permissions.
Review and approve the new request before resuming.

## Handle an HTTP authorization challenge

A 401 or 403 with a valid Bearer challenge returns
`{:error, {:authorization_required, %{resource_metadata: url, scope: scope, error: error}}}`.
The scope is the peer's space-delimited string. The error is a string such as
`"invalid_token"` or `"insufficient_scope"`. A missing or invalid field is
`nil`. Without a valid Bearer challenge, the HTTP denial remains
`:unauthorized` or `:forbidden`.

The client parses each `WWW-Authenticate` field in full. A malformed
trailing element or a duplicate case-insensitive parameter invalidates
that field. Other field lines can still provide a valid challenge. It
ignores empty list elements within the response header budget and accepts
commas inside quoted parameter values.
[RFC 9110 list syntax](https://www.rfc-editor.org/rfc/rfc9110.html#section-5.6.1.2)
[WWW-Authenticate grammar](https://www.rfc-editor.org/rfc/rfc9110.html#section-11.6.1)

Use the challenge as input to the host's OAuth implementation. Follow the MCP
well-known lookup order if the metadata URL is absent. Apply the host's
discovery trust checks and verify the metadata's `resource` against the MCP
URL. Obtain an access token for that resource and add any required challenge
scopes when requesting more permissions. Keep the same principal when updating
the credential source that `:headers_provider` reads.
[MCP discovery](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization/authorization-server-discovery)
· [Metadata validation](https://www.rfc-editor.org/rfc/rfc9728#section-3.3)

Select an issuer from the validated protected resource metadata.
`ExAgent.MCP.OAuth.metadata_urls/1` returns the candidate endpoints in MCP
order. Fetch them under the host's HTTPS and redirect policy, then call
`validate_metadata/2` with the exact issuer you selected. The authorization
server must advertise `"S256"` in a `code_challenge_methods_supported` array
of strings. On `{:error, :pkce_unsupported}`, stop before redirecting to that
server. This applies to both RFC 8414 and OpenID Connect metadata.
[MCP Authorization Code Protection](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization/security-considerations#authorization-code-protection)

Generate 32 random bytes in the host and pass them to `pkce_verifier/1`. Send
the output of `pkce_challenge/1` with `code_challenge_method=S256` on the redirect. Keep
the verifier and issuer in the host's state for that authorization.
Validate `state` and call `validate_issuer/2` for success and error
callbacks before using the response. Exchange the code and retain the
credentials in the host, which supplies the token to `:headers_provider`.
[PKCE](https://www.rfc-editor.org/rfc/rfc7636) · [Issuer response parameter](https://www.rfc-editor.org/rfc/rfc9207)

Give the rejected operation one explicit retry after obtaining credentials.
Here `operation` is a zero-argument function calling `Client.start_link/1`,
`Client.tools/1` or `Client.call_tool/3`. The host function
`authorize_for` updates the credential source and returns `:ok` or an error.
The retry's receipt goes back to the caller, including a second challenge.

```elixir
case operation.() do
  {:error, {:authorization_required, challenge}} ->
    with :ok <- authorize_for.(url, challenge), do: operation.()

  reply ->
    reply
end
```

A challenge during a legacy SSE control POST or a Tasks poll can arrive
after the tool was dispatched. Its cause is nested under
`:result_unconfirmed` for a direct tool call. Reconcile that effect. When
you already hold a task ID, retry only `Tasks.get_task/2` once the token
is available. A failed call that consumed a persisted approval requires a
new run and approval before a new invocation.

## Trace MCP requests

Install and configure OpenTelemetry in the host application. Set `trace: true`
on a client for a peer that should receive your trace context. ExAgent captures
the caller's active span before handing off the request. It writes
`traceparent` and optional `tracestate` into `params._meta` on stdio or HTTP.
The July HTTP profile keeps its required protocol and capability metadata.

Set `trace: :local` on an MCP Plug to create spans using the local context. Set
`trace: :trusted` to accept W3C trace context from all authenticated peers of
that mount. For a mixed audience pass a function of the authenticated actor,
such as `fn actor -> actor == "inventory-reader" end`. Returning true trusts
that peer's trace context. Missing or invalid metadata uses the local context.
The server tool worker runs under the resulting server span.

The client and Plug default to `trace: false`. MCP propagation excludes
baggage. Spans use MCP operation names and attributes. They exclude headers,
session IDs, peer-supplied string IDs, arguments, results and error messages.
For a discovered tool's local result schema rejection, the client span
sets `error.type` to `tool_result_schema_mismatch`. The
`mcp.tool.result_schema.reason` attribute is one of `missing_structured_content`,
`invalid_structured_content` or `schema_mismatch`.
The authenticated MCP trace is independent of any HTTP tracing set up by the
host. [OTel MCP conventions](https://github.com/open-telemetry/semantic-conventions-genai/blob/v0.1.0/docs/gen-ai/mcp.md)

## Own failures and cleanup

A missing client PID or name returns `{:error, :unavailable}` from `tools/1`,
`reconnect/1`, `close/1` and `call_tool/3`. Discovery also returns that error
if its owner dies without replying. A command that loses the client after
dispatch returns `{:error, :result_unconfirmed}`. A caller linked to the client
can also receive its exit signal.

For `call_tool/3`, a known cause of uncertainty is part of the receipt.
The discovered tool translates the same receipt into an unknown outcome.
A host tool forwarding a direct uncertainty receipt also records an unknown
effect in its continuation. Reconcile the remote effect before another
attempt.

| Observation | Direct tool call | Discovered tool callback |
|---|---|---|
| Missing owner before dispatch | `{:error, :unavailable}` | `{:error, :unavailable}` |
| Owner lost after dispatch | `{:error, :result_unconfirmed}` | `{:unknown, :result_unconfirmed}` |
| Rotating credential request rejected before upload | `{:error, {:mcp_headers, cause}}` | `{:error, {:mcp_headers, cause}}` |
| Rotating credential request times out before upload | `{:error, :http_pre_dispatch_timeout}` | `{:error, :http_pre_dispatch_timeout}` |
| Request timed out after dispatch | `{:error, {:result_unconfirmed, :timeout}}` | `{:unknown, :timeout}` |
| Complete, correlated success with a valid object result | Text or opted-in images | `{:ok, map}` with a discovered object schema |
| Complete, correlated success with nonempty valid content and invalid data for the discovered object schema | Text or opted-in images | `{:tool_error, notice}` |
| Malformed tool content | `{:error, {:result_unconfirmed, :invalid_tool_result}}` | `{:unknown, :invalid_tool_result}` |
| Peer reports an uncertain effect (legacy wire code `-32004` or July wire code `10001`) | `{:error, :result_unconfirmed}` | `{:unknown, :result_unconfirmed}` |
| Confirmed JSON-RPC rejection | `{:error, {:jsonrpc_error, code}}` | `{:error, {:jsonrpc_error, code}}` |
| Confirmed wire-valid `isError: true` | `{:tool_error, text}` | `{:tool_error, text}` |

`MCP.Server.handle/4` and `MCP.Server.close/4` also return
`{:error, :unavailable}` before dispatch and
`{:error, :result_unconfirmed}` if they lose a dispatched command's reply.
Close accepts a relative `timeout:` (5,000 ms by default), including owner
lookup. Expiry during lookup gives `:unavailable`. After dispatch, the
session can still close if the caller times out.
The Plug returns HTTP 503 for an unavailable owner. A legacy RPC with an ID
receives `-32004` if its reply is lost. DELETE reports a lost acknowledgement
as HTTP 500.

The same uncertainty tag covers an unreadable matching JSON-RPC response,
duplicate keys, interrupted stdio writes, EOF, oversized frames, client
closure and worker loss. Stdio processes complete matching responses in the
same chunk before failing the remaining calls. A JSON-RPC rejection exposes
only the integer code. Both transports require a JSON-RPC 2.0 response and
validate the content block type and fields before projecting the result. A
malformed reply cannot confirm execution or rejection. Both clients redact
state, messages and logged events in OTP termination reports. Discovery and the initial handshake report protocol
errors directly.

In HTTP, losing a reply after upload starts, a 2xx without a usable result,
and intermediary 5xx responses (including unrecognized codes) can follow
tool execution. HTTP 501 (not implemented) and 522 (connection timeout)
retain their explicit rejection receipts. An explicit
connection refusal before the tool body starts returns `{:error, :http_transport_error}`.
A stale pooled connection can fail after upload starts. A suitable Finch
`conn_max_idle_time` limits stale checkouts.

- `max_pending` limits admission; saturation returns `{:error, :busy}` before send.
- Byte limits bound frames/response retention, not arbitrary upstream traffic or
  the BEAM mailbox under a push transport.
- In legacy Streamable HTTP, a request's own session 404 returns `:session_expired`.
  Pending requests that lose their reply when another POST reports expiry,
  including a reply to a server ping, return `{:error, {:result_unconfirmed,
  :session_invalidated}}` for tool calls. Discovered tools return `{:unknown, :session_invalidated}`. Reconcile the effect before
  retrying. `Client.reconnect/1` starts a new handshake without replaying calls.
- In July Streamable HTTP a correlated method-not-found response is
  `{:error, {:jsonrpc_error, -32601}}`. Direct calls read the catalogue for
  routing declarations. A generated tool keeps the declarations from its
  discovery. Rediscover tools after a schema change. The client does not
  retry a tool call after a header rejection.
- `Client.close/1` closes owned transport resources. The application owns the
  external server, credentials and any external effects.

Calling `Client.call_tool/3` or a discovered callback directly is transport
IO. Use discovered tools through the agent for its approval and permission
checks.

## Resume an approved MCP call

Persisted continuation requires explicit non-secret endpoint/principal references
through `continuation_binding:`. These references bind the identity asserted by
the host. On resume, use a ready trusted client and the current inventory.
The existing client can use a rotated credential for that same principal.
New approvals bind the discovered result schema. Older bindings that captured
the tool's text or image projection still use that projection on resume.

Follow the [MCP continuation recipe](recipes/mcp-continuation-binding.md)
for the complete binding. The client defaults to 128 pending requests and 8 MiB
frames; configure tighter limits when your application needs them. Use the
module reference for exact options. Verify your server's protocol and OAuth
deployment separately from the agent's local tool validation.

See `ExAgent.MCP.Client` for the public transport options.
