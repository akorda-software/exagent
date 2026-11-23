# Using ExAgent in an application

Start with `deps/exagent/docs/guides/agents.md` for the task guide and public API
that match the installed version.

- Match `ExAgent.run/3` on status. Deliver output from `{:ok, %{status: :succeeded}}`.
  For `{:ok, %{status: :paused, continuation: ref}}`, keep the reference and follow
  the approval workflow in `deps/exagent/docs/guides/durability-and-approvals.md`.
- Test with `%ExAgent.Models.Test{script: [...]}`. Script one response per expected
  model request, including the turn after a tool. Keep ordinary tests offline.
- On `{:error, %ExAgent.RunError{partial: partial}}`, inspect the recorded tool
  outcomes and reconcile any uncertain external effect before retrying. Enforce tool
  permissions in the host with `ExAgent.Permissions`.
