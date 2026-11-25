# Using ExAgent in an application

Start with `deps/exagent/docs/guides/agents.md` for the task guide and public API
that match the installed version.

- Match `ExAgent.run/3` on status. Deliver output from `{:ok, %{status: :succeeded}}`.
  For `{:ok, %{status: :paused, continuation: ref}}`, keep the reference and follow
  the approval workflow in `deps/exagent/docs/guides/durability-and-approvals.md`.
- Test with `%ExAgent.Models.Test{script: [...]}`. Script one response per expected
  model request, including the turn after a tool. See the memory read in
  `deps/exagent/docs/guides/memory.md` for a tool-call script. Keep tests offline.
- Subscribe before `Server.send_message/3` and pass `stream_text: true` for
  provisional text events. With `idempotency_key:`, keep the admission receipt
  before following its run. C7 claims the receipt in the scoped Store.
  `Server.resume/2` uses the stored input and run identity. See
  `deps/exagent/docs/guides/runtime-and-events.md` and the offline approval example
  at `deps/exagent/examples/supervised_approval.exs`.
- Give each scope its own Jobs process. Bind `Jobs.tools/2` to it and send
  notices to the active `Conversations.via/2` address. The model uses the
  notice's job ID with `job_status` to fetch the result.
- On `{:error, %ExAgent.RunError{partial: partial}}`, inspect the recorded tool
  outcomes and reconcile any uncertain external effect before retrying. Enforce tool
  permissions in the host with `ExAgent.Permissions`.
