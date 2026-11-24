# Official third-party MCP servers over stdio

This opt-in harness runs ExAgent's real `MCP.Client` over stdio against two
official servers published by the Model Context Protocol organization:

| Server | Package | Version | Runtime |
| --- | --- | --- | --- |
| `everything` | `@modelcontextprotocol/server-everything` (npm) | `2.2.1` | Node |
| `time` | `mcp-server-time` (PyPI) | `2026.11.4` | Python |

```bash
python3 -I test/support/mcp_real_servers/run.py --run --python /path/to/python3
```

No arguments prints usage and `--list` prints the pins; neither downloads nor
starts anything. `--run` prepares the servers in a new evidence directory
(`.exagent-local/checks/mcp-real-servers/<UTC>/` or `--artifacts DIR`), then runs
`mix test test/support/mcp_real_servers/probe.exs` with `EXAGENT_OFFLINE=1`.
`--servers DIR` reuses an earlier run's `servers/` directory without network.
Use the Mix tooling variables from
[environment.md](../../../docs/development/environment.md); the runner passes
only absolute `MIX_*`, `HEX_HOME` and `REBAR_CACHE_DIR` values through. `node`
and `npm` must be on `PATH`, and `--python` must provide `venv`.

## Preparation

Downloaded packages are untrusted. npm installs with `--ignore-scripts` and then
runs `npm audit signatures` (registry signatures and provenance attestations).
pip installs wheels only (`--only-binary :all:`), then runs `pip check`. Package
tooling gets a private `HOME`, npm cache and config, and no provider credentials,
user config or proxies. `manifest.json` records the pins, the `package-lock.json`
digest and `pip freeze`; `logs/` keeps every tool's output and exit code.

## Sandbox

Each server runs under bubblewrap (`/usr/bin/bwrap`, required):

- new user, PID, network, IPC and UTS namespaces; no network;
- read-only `/usr`, `/etc` and the merged-`/usr` links; a private empty `/tmp`;
- no home directory, `/run` (agent, D-Bus or container sockets) or project
  checkout, except read-only binds of the prepared servers and the Node and
  Python installs that run them;
- a cleared environment (`PATH`, `HOME=/tmp`, `LANG`), `--die-with-parent`.

Before Mix starts, a self-check inside the same sandbox asserts that `~/.ssh`,
`~/.config`, the project's `.env` and `lib/`, `/run` and the Docker socket are
absent, `/tmp` is empty, `/usr` is read-only and a TCP connection fails.

## What the probe checks

For each server, unbound (`2025-06-18` requested and negotiated):

- discovery, and `Tool.prepare/1` of every real schema;
- direct calls: Unicode echo, sum, `structuredContent`, an image block becoming
  a notice, and the server's `isError` (`{:tool_error, text}`);
- generated tools through `ExAgent.run/3` with `ExAgent.Models.Test`: deny and
  unanswered ask send nothing, local schema validation sends nothing, allow and
  approved ask send one request each, and an `isError` result is a
  `:tool_error` after which the run reaches its answer;
- bound clients pinned to `2025-06-18` and `2024-11-05`: the server answers the
  pinned revision and the tool's binding fingerprints;
- cleanup: `Client.close/1` ends the sandboxed process.

`report.json` is the receipt, with per-server `everything.json` and `time.json`.
This is interoperability evidence for these servers and versions, not a
qualification of every MCP server, of server-initiated requests or of any
network transport.
