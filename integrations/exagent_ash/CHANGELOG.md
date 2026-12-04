# Changelog

## 0.1.0

- Build candidate tools from public Ash 3 actions with `ExAgentAsh.tools/2`
  or `ExAgentAsh.from_action/3`. Batch construction requires approval for
  writes by default. Tool schemas derive from public arguments and accepted
  attributes.
- Authorize actions and record lookups with the host's actor and tenant.
  Invalid write inputs detected before execution and policy refusals before
  dispatch return a confirmed tool error. Errors after write dispatch
  preserve uncertainty and can use the optional reconciler with the C7
  idempotency key. Resolve the approved continuation's tenant and supply
  an authorized Ash actor when building fresh resume dependencies.
- Install with `mix igniter.install exagent_ash`. In an AshPostgres host, the
  installer generates the ExAgent Store migration through `exagent.upgrade`.
  The TAR consumer check covers C7 across a VM restart and Ash policy denial.
- Require Ash 3.39.1 or later in the 3.x series for the upstream authorization
  fixes. Hosts that pin Ash need to update that dependency before installation.
