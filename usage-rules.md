# Using ExAgent in an application

Resolve paths in these rules and the ExAgent skills from the root of the
installed `:exagent` dependency. From your application, run `mix deps` to see
the dependency's source, or print its absolute path with
`mix run --no-start -e 'IO.puts(Map.fetch!(Mix.Project.deps_paths(), :exagent))'`.
This works for Hex and `path:` dependencies. Start with
`docs/guides/agents.md` for the guides and public API of that version.

Use the relevant coding skill from `usage-rules/skills/` or the
project location configured by UsageRules.

| Task | Skill |
| --- | --- |
| One-shot agent or model selection | `exagent-run-agent` |
| Define a tool and return a typed answer | `exagent-tools` |
| Chat or a tool that pauses for approval | `exagent-server` |
| Agent or tool running in the background | `exagent-jobs` |
| Write an offline test or Eval case | `exagent-test` |
| Consume or publish a tool over MCP | `exagent-mcp` |
| Store or recover a conversation, or upgrade persisted approvals from 2.x | `exagent-store` |
| Coordinate participants over shared state | `exagent-session` |

- Match `ExAgent.run/3` on status. Deliver output from `{:ok, %{status: :succeeded}}`.
  For `{:ok, %{status: :paused, continuation: ref}}`, keep the reference and follow
  the approval workflow in `docs/guides/durability-and-approvals.md`.
- Test with `%ExAgent.Models.Test{script: [...]}`. Script one response per expected
  model request, including the turn after a tool. See the memory read in
  `docs/guides/memory.md` for a tool-call script. Keep tests offline.
- For bounded conversation updates, attach with `Server.attach/3` and
  `delivery: :demand` before reading the history page. Read batches using
  `Server.events_since/3` and acknowledge the applied cursor and notice with
  `Server.ack_events/4`. Follow the notice and cursor contract in
  `docs/guides/runtime-and-events.md`. Pass `stream_text: true`
  to receive provisional text. Keep the admission receipt before following its
  run.
- Use the stable `Chat` and `Chat.Reader` view contract with the authorized
  Server. Correlate lost admissions with the original key and request ID.
  For candidate MCP input pauses, re-project authorized flat forms with
  `Chat.InputForm.present/2` before
  submitting an answer. See `docs/guides/support.md#api-stability`.
- Use the exact v1 `:continuation` from the decision or supplied result to
  resume an agent, Server, `Flow` (candidate) or `Composition` (candidate).
  The decision replaces the pause reference. Keep the new reference with any
  queued delivery. To migrate
  a reference that contains only `:id`, `:record_id` and `:revision`, recover
  the full reference for that authorized revision. Verify the original
  decision before resuming a queued delivery.
  See `docs/guides/migration.md#migrate-continuation-recovery-calls`.
- Give each scope its own Jobs process. Bind `Jobs.tools/2` to it and send
  notices to the active `Conversations.via/2` address. The model uses the
  notice's job ID with `job_status` to fetch the result.
- On `{:error, %ExAgent.RunError{partial: partial}}`, inspect the recorded tool
  outcomes and reconcile any uncertain external effect before retrying. Enforce tool
  permissions in the host with `ExAgent.Permissions`.
- Use `Permissions.new!/1` with `default: :deny` and candidate `args:` predicates such
  as `{:command, ["git", "status"]}`, `{:url, "https://api.example.test/v1"}`
  or `{:path, "/srv/reports"}`. Validate flags and execute argv directly in
  the tool. Enforce URL redirects and filesystem symlink containment in
  the callable. See `docs/guides/tools-and-output.md`.
- Discover remote tools with `MCP.Client.tools/1`. A declared object result
  schema yields a validated map. A complete reply with invalid structured
  data yields a confirmed `:tool_error`. Reconcile a lost acknowledgement.
  Use `docs/guides/mcp.md` for transports and persisted bindings.
- Declare transfers with `Handoff.new/1` (candidate) in the agent's `:handoffs` option.
  Resume a persisted transfer with the saved catalogue. See
  `docs/guides/coordination.md`.
- Use `Sandbox.tools/2` (candidate) with a host-selected backend and scope. Review
  execution tools through the ordinary approval flow. See
  `docs/guides/tools-and-output.md`.
- Offer confirmed terminals to `Eval.Online`. Set `:grading_backend`
  for durable Jobs and bind the effective version in `Eval.Online.Durable` (candidate).
  For C7 receipt offers, configure the authorized source Store. See
  `docs/guides/testing.md`.
- Match `:server_request_cancelled` to the original run and request IDs.
  Read `payload.status` and `payload.persistence`. A confirmed `:cancelled`
  event is ready for Eval Online. C7 `:uncertain` requires effect
  reconciliation. After an unconfirmed `Conversations.stop/3`, use
  `Server.receipt/3` with the original key after reopening.
- For PostgreSQL, pin both versions in the stable `ExAgent.Migration`
  calls in the host's Ecto migration. Published versions keep their DDL.
  On an existing host, run `mix exagent.upgrade --yes` (candidate) and then
  `mix ecto.migrate`. The task pins rollback to the previous unified version
  in the selected Repo's migration files (0 for 2.x). Unified version 1
  includes C7 run headers, keyed turn receipts, segmented snapshots, the
  pending timer index, Budget attribution and thresholds, and scheduled
  follow-ups.
  See `docs/guides/migration.md#enable-scheduled-follow-ups`.
  After migration, use `ExAgent.Store.Postgres.rebuild_run_headers/1` and
  `verify_run_headers/1` on each enrolled table with 2.x C7 journals before
  starting writers and Recovery. Use a descriptor with `segments: true`
  to opt in to writing fragmented snapshots. Keep historical adapter
  helpers callable while replaying older migrations on 3.x.
  See `docs/guides/migration.md#upgrade-postgresql-and-roll-out-a-store-format-level`.
- Read an authorized run with `ExAgent.Continuation.get/2` or
  `ExAgent.Server.continuation/2`. Pass the returned `:continuation` to resume
  a `:ready` or `:approved` run with its saved configuration. Use
  `diagnostics: true` when you need the stored body.
- Use stable `Catalog` bindings, `Continuation.census/2` and
  `Continuation.adopt/4` when replacing a durable definition. Resolve an
  uncertain write with `Continuation.reconcile_tool/4` and its declared
  read-only lookup. Read erasure receipt fields by key.
