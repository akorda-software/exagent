# Official MCP SDK interoperability

## HTTP authorization challenges

Use the verified Python SDK `mcp==2.2.0` venv from the June 2025 harness.
The probe starts the SDK's authenticated Streamable HTTP resource server on
an ephemeral loopback listener. It reads the SDK's 401 and 403 challenges
and metadata, then rotates synthetic credentials on the same client before a
single explicit retry. The SDK emits `resource_metadata` and `error`. This
version leaves `scope` absent in the challenge.

```bash
EXAGENT_OFFLINE=1 MIX_ENV=test MCP_SDK_PYTHON=/absolute/path/to/venv/bin/python \
  mix test --warnings-as-errors test/support/mcp_sdk_interop/authorization_probe.exs
```

## July 2026 Streamable HTTP

The loopback probe uses the official TypeScript SDK 2.4.0 with Node.js.
Its client discovers and uses a round-robin pair of ExAgent replicas. It
reads paginated tools, calls a routed tool and reads a resource and a prompt
with authentication on every POST. ExAgent calls the official server with
its JSON and SSE response modes and rotates the credentials on the same client.
The SDK checks nested parameter headers and their encoding. Both peers verify
W3C Trace Context in `params._meta` with the JavaScript W3C propagator and the
SDK's metadata API. The harness wires the propagator explicitly for this release.
[TypeScript SDK release](https://github.com/modelcontextprotocol/typescript-sdk/releases/tag/v2.4.0)

From the repository root with the project tooling set up, install the SDK
in a disposable directory. Only package preparation uses a registry.

```bash
sdk_dir=$(mktemp -d)
npm install --prefix "$sdk_dir" --cache "$sdk_dir/npm-cache" \
  --no-save --ignore-scripts --no-audit --no-fund \
  @modelcontextprotocol/client@2.4.0 @modelcontextprotocol/server@2.4.0 \
  @modelcontextprotocol/node@2.1.2 zod@4.6.7 \
  @opentelemetry/api@1.9.0 @opentelemetry/core@2.2.0
cp test/support/mcp_sdk_interop/july_peer.mjs "$sdk_dir/"
EXAGENT_OFFLINE=1 MIX_ENV=test MCP_TS_NODE="$(command -v node)" \
  MCP_TS_PEER="$sdk_dir/july_peer.mjs" \
  mix test --warnings-as-errors test/support/mcp_sdk_interop/july_probe.exs
```

## Pinned catalogue drift

The official TypeScript server starts three times on the same loopback port.
ExAgent captures the first declaration, checks the description-only edit, and
then blocks direct and retained callbacks when the input schema changes. The
peer's request log confirms that the incompatible calls never reach it.
Reuse the TypeScript SDK installation above.

```bash
cp test/support/mcp_sdk_interop/pinned_peer.mjs "$sdk_dir/"
EXAGENT_OFFLINE=1 MIX_ENV=test MCP_TS_NODE="$(command -v node)" \
  MCP_PINNED_PEER="$sdk_dir/pinned_peer.mjs" \
  mix test --warnings-as-errors test/support/mcp_sdk_interop/pinned_probe.exs
```

## Input rounds on July 2026

The input probe uses the same official TypeScript SDK 2.4.0 installation as
the July transport probe. The SDK client answers a form across two ExAgent
replicas, and an ExAgent C7 run answers the SDK server's form. Both directions
check a new JSON-RPC ID, opaque state and one final tool execution in
loopback. The C7 probe also checks the stored pending form.

```bash
cp test/support/mcp_sdk_interop/input_peer.mjs "$sdk_dir/"
EXAGENT_OFFLINE=1 MIX_ENV=test MCP_TS_NODE="$(command -v node)" \
  MCP_INPUT_PEER="$sdk_dir/input_peer.mjs" \
  mix test --warnings-as-errors test/support/mcp_sdk_interop/input_probe.exs
```

For a second server peer, prepare Anubis 2.2.0 and Bandit 1.15.0 in a private
Mix installation with the same Elixir runtime. Set the test's
`MCP_ANUBIS_INSTALL_DIR` to that installation and rerun the command above.
The child runs offline and listens on a dynamic loopback port. Anubis signs
the state in the first round, then verifies the exact state and form answer
before its tool can execute once.

```bash
export MIX_INSTALL_DIR="$(mktemp -d)"
env -u MIX_ENV elixir -e 'Mix.install([{:anubis_mcp, "== 2.2.0"}, {:bandit, "== 1.15.0"}])'
export MCP_ANUBIS_INSTALL_DIR="$MIX_INSTALL_DIR"
```

## Tasks on July 2026

The opt-in Tasks probe exchanges real HTTP/SSE requests with a local Node
process. The server uses the official SDK's stateless HTTP entry and the
official Tasks extension schemas. It assigns task IDs and validates the
client's declared extension. ExAgent polls one task to its tool result,
then signals cancellation and reads the terminal state of a second task.
No inference credentials are passed to the peer.

```bash
sdk_dir=$(mktemp -d)
npm install --prefix "$sdk_dir" --cache "$sdk_dir/npm-cache" \
  --no-save --ignore-scripts --no-audit --no-fund \
  @modelcontextprotocol/server@2.4.0 @modelcontextprotocol/node@2.1.2 \
  @modelcontextprotocol/ext-tasks@0.2.3 zod@4.6.7
cp test/support/mcp_sdk_interop/tasks_peer.mjs "$sdk_dir/"
EXAGENT_OFFLINE=1 MIX_ENV=test MCP_TS_NODE="$(command -v node)" \
  MCP_TASKS_PEER="$sdk_dir/tasks_peer.mjs" \
  mix test --warnings-as-errors test/support/mcp_sdk_interop/tasks_probe.exs
```

## June 2025 stdio and Streamable HTTP

This opt-in harness starts synthetic localhost peers with the **official Python
`mcp==2.2.0` SDK** and exercises ExAgent's real `MCP.Client`, generated `Tool`s,
schema validation, deterministic model and permission boundary. It replaces the
dependency on missing historical `/tmp` runners, without adding a library dependency.

From the repository root, with project dependencies and isolated Hex tooling
already available:

```bash
python3 test/support/mcp_sdk_interop/run.py --profile all
```

On this workspace, first use the runtime PATH and isolated `MIX_ARCHIVES`/
`MIX_REBAR3` described in [environment.md](../../../docs/development/environment.md).
The runner gives Mix private homes and Rebar cache, uses `EXAGENT_OFFLINE=1` and
`MIX_ENV=test`, and runs the explicitly selected ExUnit probe with
`mix test --warnings-as-errors`, compiling the current sources. The `.exs` probe
does not match normal `*_test.exs` discovery. It does **not** bootstrap Hex,
fetch Elixir dependencies, repair global tooling or run paid providers. Its Mix
invocation owns the configured build; do not run it alongside another owner of
the same sources/build/dependency cache. `MIX_BUILD_PATH` and `MIX_DEPS_PATH` can
be supplied explicitly when an independently isolated checkout requires them.

No arguments exits 2 with usage. `--list` exits 0. Neither starts Mix, installs
the SDK, creates artifacts or accesses the network. A selected profile is an
explicit opt-in to SDK preparation and local transport execution. Missing SDK,
tooling, failed assertions and cleanup failures return nonzero: there are no
skips, profile substitutions or fallback peers.

## Profiles

To exercise the reverse direction, use a previously verified SDK venv from
this harness and the repository's compiled test dependencies. Both commands
run offline. The first uses the real Python client, an ephemeral loopback
listener and the server Plug. It verifies version negotiation, ping, schemas,
live progress, approval over a second POST, a Unicode structured SSE result,
resource and prompt reads, the protocol header and DELETE. The second
compiles the server sources in a fresh VM with Plug removed from its code path.

```bash
EXAGENT_OFFLINE=1 MIX_ENV=test MCP_SDK_PYTHON=/absolute/path/to/venv/bin/python \
  mix test --warnings-as-errors test/support/mcp_sdk_interop/server_probe.exs
elixir test/support/mcp_sdk_interop/no_plug.exs
```

| Selector | MCP revision | Transport | Session |
| --- | --- | --- | --- |
| `stdio` | `2025-06-18` | SDK stdio | No HTTP session |
| `http-json-session` | `2025-06-18` | SDK Streamable HTTP, JSON | Negotiated |
| `http-json-stateless` | `2025-06-18` | SDK Streamable HTTP, JSON | Stateless |
| `http-sse-session` | `2025-06-18` | SDK Streamable HTTP, SSE | Negotiated |
| `http-sse-stateless` | `2025-06-18` | SDK Streamable HTTP, SSE | Stateless |

Select one, repeat `--profile` for a subset, or use `--profile all` for these five.
This explicitly preserves the bounded SDK receipt recorded in the roadmap; it
does not select the SDK's newer MCP protocol by default. SSE here is the response
form of Streamable HTTP, not the retired standalone SSE transport.

The HTTP client has request/response/line/event caps of **65 KiB**, pending and
discovery caps of **4**, 5 s request deadlines and 2 s control deadlines. Its
application-owned Finch pool has four HTTP1-only connections. Stdio retains its
8 MiB frame/128 pending defaults. These are host post-delivery bounds, not an
upstream RAM guarantee, aggregate stress test or HTTP2 qualification.

## Preparation and evidence

Each invocation creates a fresh `exagent-mcp-sdk-*` directory under the OS temp
directory; `--artifacts-parent PATH` selects an existing parent. It installs a
private venv from PyPI using wheels only and checks the SDK and `mcp-types` wheels'
published SHA256 and every installed `mcp/`/`mcp_types/` file against them. SDK files are never patched or
vendored. Resolver output for dependencies is captured in `dependencies.txt`;
those dependency versions are recorded per run, rather than claimed as a pinned
cross-platform lock. `pip check` is mandatory.

To prepare offline from an already downloaded complete wheelhouse:

```bash
python3 test/support/mcp_sdk_interop/run.py --profile all --wheelhouse /absolute/path/to/wheels
```

`--wheelhouse` uses `--no-index`, so an incomplete wheelhouse fails instead of
fetching a fallback. `--prepare-only` validates package provenance, APIs and
schemas without starting transports or Mix. Its report says
`interop_executed: false`, `passed: false`; successful preparation never certifies
ExAgent interoperability. Python 3.10+ and POSIX process groups are required.

The full run verifies discovery/schema preservation, exact integer request and
reply IDs, Unicode/newline argument round trips, allow/deny/ask (with and without
approval), rejection of invalid arguments before network IO, SDK tool errors and
one remote effect per accepted token. Peers do not deduplicate effects. HTTP also
checks negotiated revision, JSON/SSE content type, stable session headers, empty
202 initialized acknowledgement, DELETE on sessionful close and absence of GET.
An oversized SDK response must return the specific host limit error, followed by
a successful fresh call. It checks empty Client pending/workers, Client/Port death,
peer process exit and closed loopback listeners. Any HTTP SIGKILL fallback
or surviving stdio process fails the run.

`report.json` is the receipt, supported by `mix.log`/`.exit`, per-profile
`result.json`, unmodified SDK observation journals, peer logs, source manifests,
wheel provenance and dependency versions. The ASGI observer passes every byte
and message through; its JSON/SSE audit decoder never serves a peer or replaces
the SDK or ExAgent transport. Source changes during execution invalidate the run.
All data is synthetic. The child environment is an explicit tooling allowlist;
the runner never reads `.env` or copies provider credentials, auth or proxy settings.

## Limits and official references

This is bounded offline interoperability evidence, not closure of R7.4/A9/R7/G4.
It does not qualify OAuth, TLS, C7 endpoint/principal binding, cancellation/late
reply/reconnect/chaos, other SDKs or protocol revisions, production services, SQL
or multileaf composition. Existing local negative tests remain separate evidence.

APIs were checked against the official 2.2.0 wheel and these primary sources:

- [Official SDK and PyPI 2.2.0 files/provenance](https://pypi.org/project/mcp/2.2.0/#files)
- [Official companion wire types and PyPI 2.2.0 files/provenance](https://pypi.org/project/mcp-types/2.2.0/#files)
- [SDK repository](https://github.com/modelcontextprotocol/python-sdk)
- [Legacy-client serving and session configuration](https://py.sdk.modelcontextprotocol.io/run/legacy-clients/)
- [MCPServer Context and exact request metadata](https://py.sdk.modelcontextprotocol.io/handlers/context/)
- [Observation middleware](https://py.sdk.modelcontextprotocol.io/advanced/middleware/)
- [ASGI app lifespan](https://py.sdk.modelcontextprotocol.io/run/asgi/)

The SDK's observation middleware is documented as provisional, so the harness
pins 2.2.0. Changing that pin or adding profiles requires explicit verification;
the runner never silently upgrades it.
