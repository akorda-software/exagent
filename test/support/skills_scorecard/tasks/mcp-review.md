# Approve an imported MCP tool

Implement `Example.MCPReview` in `lib/solution.ex`. Expose
`client_options(command, args, endpoint, principal)`, returning options
for an ExAgent MCP stdio client. The endpoint and principal inputs are
stable, non-secret string identifiers supplied by the host. The local
peer in `priv/note_peer.py` lists a `create_note` tool and takes an audit
file path as its only argument. It reports the note as structured content.

Expose `server_options(namespace, id, client)` for an ETS-backed
conversation. Its offline model should call the discovered tool with
the prompt as the `text` argument, then return the confirmed
`"note: <text>"` as its final answer. Require approval before dispatch
and implement `approve(server, request, actor)`; only the host's
`"editor"` may approve. The call must still be resumable after the
Server and client are replaced. Reusing approval with a client bound
to a different remote principal must be rejected before execution.
