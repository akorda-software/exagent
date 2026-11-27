# Using ExAgent in an application

Start with `deps/exagent/docs/guides/agents.md` for the task guide and public API
that match the installed version.

- Match `ExAgent.run/3` on status. Deliver output from `{:ok, %{status: :succeeded}}`.
  For `{:ok, %{status: :paused, continuation: ref}}`, keep the reference and follow
  the approval workflow in `deps/exagent/docs/guides/durability-and-approvals.md`.
- Test with `%ExAgent.Models.Test{script: [...]}`. Script one response per expected
  model request, including the turn after a tool. See the memory read in
  `deps/exagent/docs/guides/memory.md` for a tool-call script. Keep tests offline.
- For bounded conversation updates, attach with `Server.attach/3` and
  `delivery: :demand` before reading the history page. Read batches using
  `Server.events_since/3` and acknowledge the applied cursor and notice with
  `Server.ack_events/4`. Follow the notice and cursor contract in
  `deps/exagent/docs/guides/runtime-and-events.md`. Pass `stream_text: true`
  to receive provisional text. Keep the admission receipt before following its
  run.
- Use the exact v1 `:continuation` from the decision or supplied result to
  resume an agent, Server, Flow or Composition. The decision replaces the
  pause reference. Keep the new reference with any queued delivery. To migrate
  a reference that contains only `:id`, `:record_id` and `:revision`, recover
  the full reference for that authorized revision. Verify the original
  decision before resuming a queued delivery.
  See `deps/exagent/docs/guides/migration.md#migrate-continuation-recovery-calls`.
- Give each scope its own Jobs process. Bind `Jobs.tools/2` to it and send
  notices to the active `Conversations.via/2` address. The model uses the
  notice's job ID with `job_status` to fetch the result.
- On `{:error, %ExAgent.RunError{partial: partial}}`, inspect the recorded tool
  outcomes and reconcile any uncertain external effect before retrying. Enforce tool
  permissions in the host with `ExAgent.Permissions`.
- Use `Permissions.new!/1` with `default: :deny` and argument predicates such
  as `{:command, ["git", "status"]}`, `{:url, "https://api.example.test/v1"}`
  or `{:path, "/srv/reports"}`. Validate flags and execute argv directly in
  the tool. Enforce URL redirects and filesystem symlink containment in
  the callable. See `deps/exagent/docs/guides/tools-and-output.md`.
- Discover remote tools with `MCP.Client.tools/1`. A declared object result
  schema yields a validated map. A complete reply with invalid structured
  data yields a confirmed `:tool_error`. Reconcile a lost acknowledgement.
  Use `deps/exagent/docs/guides/mcp.md` for transports and persisted bindings.
- Declare transfers with `Handoff.new/1` in the agent's `:handoffs` option.
  Resume a persisted transfer with the saved catalogue. See
  `deps/exagent/docs/guides/coordination.md`.
- Use `Sandbox.tools/2` with a host-selected backend and scope. Review
  execution tools through the ordinary approval flow. See
  `deps/exagent/docs/guides/tools-and-output.md`.
- Offer confirmed terminals to `Eval.Online`. Set `:grading_backend`
  for durable Jobs and bind the effective version in `Eval.Online.Durable`.
  For C7 receipt offers, configure the authorized source Store. See
  `deps/exagent/docs/guides/testing.md`.
- Match `:server_request_cancelled` to the original run and request IDs.
  Read `payload.status` and `payload.persistence`. A confirmed `:cancelled`
  event is ready for Eval Online. C7 `:uncertain` requires effect
  reconciliation. After an unconfirmed `Conversations.stop/3`, use
  `Server.receipt/3` with the original key after reopening.
- Apply PostgreSQL Store migration 5 before using keyed operations on C7
  Servers, including Jobs notices. A missing schema can return
  `{:error, {:store_migration_required, 5}}`.
  [Turn admission migration](docs/guides/migration.md#postgresql-turn-admission-receipts)
- Apply the PostgreSQL v3 migration before enabling `segments: true` on the
  Store descriptor. Use that descriptor on every reader of segmented records.
  See `deps/exagent/docs/guides/migration.md`.
- Apply PostgreSQL Store migration 4 before C7 writes or run listings. Use
  `ExAgent.Store.Postgres.rebuild_run_headers/1` for existing journals.
  Read an authorized run with `ExAgent.Continuation.get/2` or
  `ExAgent.Server.continuation/2`. Pass the returned `:continuation` to resume
  a `:ready` or `:approved` run with its saved configuration. Use
  `diagnostics: true` when you need the stored body.
