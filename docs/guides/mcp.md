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
      authorize: fn conn ->
        case conn.assigns[:verified_principal_id] do
          id when is_binary(id) and id != "" -> {:ok, id}
          _ -> {:error, :unauthenticated}
        end
      end
    )
  end

  defdelegate call(conn, opts), to: ExAgent.MCP.Server.Plug
end
```

In a Plug router, use `forward "/mcp", to: MyApp.MCPEndpoint`. The host owns
the listener, TLS and authentication. Missing credentials return 401. The
default Origin allowlist is empty. An absent Origin is accepted after
authentication, and a present Origin must match an allowed origin exactly.

- The server negotiates revision `2025-06-18` through `initialize`. Clients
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
  `-32602`. Use a shorter ID for that page. A successful tool with `:result_schema` emits a validated JSON
  object in `structuredContent` and its JSON encoding as text. Schema-free
  tools emit text. `before_tool_call` runs before JSV validates the effective
  arguments and `:permissions` authorizes the call. The server runs result
  hooks after checking retention and validates the resulting output again.
  `ExAgent.Guardrail.tool_input/2` and `tool_output/2` capabilities apply too:
  an input tripwire answers `isError` without running the tool, and an output
  tripwire withholds a confirmed result behind a JSON-RPC error (the effect is
  not undone). Input and output guardrails raise at start, since an endpoint has
  no model prompt or final output.
  Configure `capabilities: [ExAgent.Tool.OutputLimit.new(max_bytes: 16_000)]`
  for soft truncation. A preview that no longer satisfies the output schema
  produces an error.
- `{:tool_error, text}`, a model retry, invalid tool arguments, a hook denial
  or a missing human approval return `isError: true`. An unknown tool or
  malformed `tools/call` uses JSON-RPC `-32602`. A failed result hook,
  withheld confirmed result or result schema mismatch returns `-32603`.
  ExAgent reserves `-32004` for an unconfirmed outcome, including deferral,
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
Every authorized session on this catalogue can read their complete contents.

```elixir
{:ok, server} = ExAgent.MCP.Server.start_link(
  tools: [],
  resources: [%{uri: "memo:checklist", name: "Checklist", text: "Confirm scope."}],
  prompts: [%{name: "review", messages: [%{role: "user", text: "Review the checklist."}]}]
)
```

Nonempty catalogues advertise `resources` or `prompts` during initialization.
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
Stdio requests MCP `2025-06-18`, like HTTP, and accepts a server that answers
`2025-06-18`, `2025-03-26` or `2024-11-05`. Another revision fails with
`:unsupported_protocol_version`; an `initialize` result without a
`capabilities` object or a `serverInfo` with string `name` and `version` fails
with `:invalid_initialize`. The client answers server `ping` requests during
initialization and throughout the session. Other server-initiated request
methods are unsupported over stdio.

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

`tools/1` follows paginated catalogues (`nextCursor`) on both transports, up to
32 pages. A name repeated across pages, a repeated cursor or a catalogue past
the limits returns an error rather than a partial list. For catalogues too large
to offer at once, combine the tools with [`Tool.Search`](tools-and-output.md).

Each cursor belongs to the client and session that received it. If a registered
name points to a replacement client or HTTP reconnects between pages,
`tools/1` returns `{:error, :session_invalidated}` before requesting the next
page from the peer. Start discovery again on the ready client. If an HTTP
session expired and the client is still `:not_ready`, call `reconnect/1` first.

By default, tool results reach the model as text. Images, audio, binary
resources and resource links become short notices with their type, size or
URI. Embedded text resources keep their text. The `:image_tools` option
preserves successful text and image blocks for the named tools.
ExAgent applies this conversion even to blocks marked `annotations.audience: ["user"]`,
so keep UI-only data out of the tool result or filter it at the server or bridge.

Nonempty `content` takes precedence over `structuredContent`. With empty
`content`, the client renders a `structuredContent` object as JSON. A list,
scalar or explicit null in its place yields `:invalid_tool_result`.
The server may already have performed the action when it sends a malformed reply.

## Supply an HTTP pool

For Streamable HTTP, the application starts its own Finch instance with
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

HTTP uses the 2025-06-18 profile. Size the pool for requests and control traffic;
at least two free connections are needed for a server request during an SSE
response. Discovery and tool calls require separate header and body writes.
Keep Finch's default `nodelay: true` to avoid waiting for a TCP acknowledgment
between those writes. Pools that negotiate HTTP/2 return `:http_transport_error`
for discovery and tool calls because Finch's request body callback requires
HTTP/1.1.

HTTP also accepts `:control_timeout` in the same range. It defaults to 1,000 ms
and applies to control messages and session deletion. An out-of-range value
raises `ArgumentError` before the first POST.

Informational responses such as 100 and 103 leave the client waiting for the
final response. Only final headers can select the MCP session and content type.
The response header budget includes the names and values from each
informational block plus three bytes for its status code, even without headers.
Protocol switches (101) are rejected.

## Own failures and cleanup

- A request timeout or caller loss drops local pending state. It does not prove
  the remote tool stopped or rolled back.
- If the MCP client process exits before replying, `Client.call_tool/3`
  returns `{:error, :result_unconfirmed}` and a discovered tool records
  `:unknown`. A local client PID already dead before sending returns
  `{:error, :client_not_running}`. Use a supervised client and call it from
  an unlinked process or trap exits to receive these results after client loss.
- A generated tool records `:unknown` if the call times out or the client
  closes or shuts down while waiting for the reply. A stdio server exit, port
  exit, EOF, oversized frame or failed ping reply that closes the transport
  while a sent call is still unanswered also leaves its outcome unknown.
  The client delivers complete matching replies from the same stdio chunk
  before closing.
  Reconcile the remote effect before retrying. [Recover uncertainty explicitly](durability-and-approvals.md#recover-uncertainty-explicitly)
- A generated Streamable HTTP tool also records `:unknown` if the local
  request worker exits before returning its result, or if a 2xx HTTP status
  arrives without a usable matching JSON-RPC response.
- HTTP 500, 502, 503, 504, 520 and 524 leave generated tool outcomes `:unknown`.
  These responses can follow tool execution, including when an intermediary
  loses the origin's reply. A gateway outage can therefore require more
  reconciliation. Base any retry on independent evidence or server-side
  idempotency. Direct calls return `{:error, {:http_status, status}}`.
- If writing the body has begun and fails or the final HTTP status is lost,
  a generated tool records `:unknown`. A reused connection that closes at
  checkout can produce the same outcome. Set the pool's `conn_max_idle_time`
  below the server or load balancer's idle timeout to reduce stale checkouts.
  An explicit connection refusal before body upload remains a failure.
- On either transport, a matching reply with an unreadable tool result
  returns `{:unknown, reason}` from the generated tool. A direct
  `Client.call_tool/3` call returns `{:error, reason}` for the same format error.
- Stdio replies containing both `result` and `error` or an error without an
  integer `code` and string `message` yield `{:unknown, :invalid_jsonrpc}`
  from a generated tool. Direct calls and initialization receive
  `{:error, :invalid_jsonrpc}`. Stdio ignores messages that combine `method`
  with a response member, including malformed notifications without an ID.
- On both transports, a valid, matching JSON-RPC error is
  `{:jsonrpc_error, code}` from direct calls, discovery and initialization, and
  generated tools record it as failed except for `-32004`. A generated tool
  maps that code to `{:unknown, :result_unconfirmed}` and the run records an
  unknown effect. The server's message and data are not
  returned on either transport, also from a direct `Client.call_tool/3`,
  because they can contain credentials. The history keeps a fixed notice.
- A result with `isError: true` is a confirmed execution error: the generated
  tool returns `{:tool_error, text}`, the model sees the text marked as an
  error and the run continues without spending the tool's retries.
  `Client.call_tool/3` returns the same `{:tool_error, text}`.

Both transports report the same protocol failure with the same reason:

| Failure | Direct call, discovery or handshake | Generated tool |
|---|---|---|
| Unconfirmed tool effect (`-32004`) | `{:error, {:jsonrpc_error, -32004}}` | `{:unknown, :result_unconfirmed}` |
| Other valid JSON-RPC errors | `{:error, {:jsonrpc_error, code}}` | failed, `{:jsonrpc_error, code}` |
| Unreadable JSON-RPC reply | `{:error, :invalid_jsonrpc}` | `{:unknown, :invalid_jsonrpc}` |
| Unreadable `tools/call` content | `{:error, :invalid_tool_result}` | `{:unknown, :invalid_tool_result}` |
| Unreadable catalogue | `{:error, :invalid_tools}` | not applicable |
| Duplicate JSON keys | `{:error, :duplicate_json_key}` | `{:unknown, :duplicate_json_key}` |

Transport-specific failures keep their own reasons: stdio `{:server_exited,
status}`, `:eof` and `{:send_failed, reason}`; HTTP `{:http_status, status}`,
`:session_expired`, `:session_invalidated` and `:http_worker_down`. The handshake
can also return `:invalid_initialize` or `:unsupported_protocol_version`.
- Stdio rejects duplicate JSON keys, including equivalent escaped names.
  A response with one valid ID fails that request with
  `{:error, :duplicate_json_key}`, or `{:unknown, :duplicate_json_key}` from a
  generated tool. The client ignores malformed messages with duplicate
  keys when they lack a single response ID. This includes server requests
  and notifications.
- `max_pending` limits admission; saturation returns `{:error, :busy}` before send.
- Byte limits bound frames/response retention, not arbitrary upstream traffic or
  the BEAM mailbox under a push transport.
- In Streamable HTTP, a request's own session 404 returns `:session_expired`.
  Pending requests that lose their reply when another POST reports expiry,
  including a reply to a server ping, return `:session_invalidated`. Generated
  tools record that outcome as `:unknown`. Reconcile the effect before
  retrying. `Client.reconnect/1` starts a new handshake without replaying calls.
- `Client.close/1` closes owned transport resources. The application owns the
  external server, credentials and any external effects.

Calling `Client.call_tool/3` directly is transport IO and bypasses the agent's
approval boundary. Use generated tools in the agent for ordinary guarded calls.

## Resume an approved MCP call

Persisted continuation requires explicit non-secret endpoint/principal references
through `continuation_binding:`. These references bind identity; they neither
authenticate the peer nor persist the credentials. On resume, reconnect the
trusted client and rediscover the current inventory before validating the call.

Follow the [MCP continuation recipe](recipes/mcp-continuation-binding.md)
for the complete binding. The client defaults to 128 pending requests and 8 MiB
frames; configure tighter limits when your application needs them. Use the
module reference for exact options. Verify your server's protocol and OAuth
deployment separately from the agent's local tool validation.

API: `ExAgent.MCP.Client`,
`ExAgent.MCP.StreamableHTTP`.
