# Generated Phoenix chat qualification

Run `python3 test/support/framework_integrations/run.py --list` to list the
profile. To exercise a physical candidate checkout, supply isolated absolute
`MIX_ARCHIVES` and `MIX_REBAR3` paths, Node.js and a native PostgreSQL installation.

```sh
python3 test/support/framework_integrations/run.py --profile gen-live \
  --base-project "$candidate" --pg-bin "$pg_bin" --artifacts-parent "$artifacts"
```

The runner prepares locked consumer dependencies in the `:support_saas` app
with modules under `SupportSaaS`. It checks the generated paths against
the host layout, exercises failed CLI commands and reruns generation to
check idempotence. It regenerates a removed Show module in the existing host.
It compiles and tests each generated host with `--model test` against private
PostgreSQL. Then it copies in the repository's chat regressions for that
variant, including admission and demand read timeouts, lost-ack remounts,
reviewed drafts, durable approval and accepted transcript replay. Both
variants run the compiled admission hook. The local variant also checks the
production guard.

The profile also generates a durable background agent in the authenticated
Phoenix host and in a new Mix application with Ecto and Oban. It checks that
regeneration preserves sources, the Phoenix lock protects both definitions,
and both hosts compile strictly, recover a committed write after a killed
delivery, and replay the generated Eval without reaching a provider.

The authenticated consumer then generates the approvals inbox, repeats the
command and compiles strictly. It runs the generated two-account scenario
with the existing chat worker. Separate probes resolve a child approval,
deferred result and MCP input in one Frame3 run, and approve a job with the
generated background worker. The app sources come from the generators.
The same host runs Phoenix's `mix precommit`, `mix dialyzer` and `mix credo`
with the default quality settings. The fixture supplies the two dependencies
and module descriptions for Phoenix's authentication code.

An authenticated fixture starts without ExAgent or an Igniter dependency and
runs the archive's `mix igniter.install exagent --chat --auth`. It follows with
all three generators and strict compilation. The runner checks that the
temporary Igniter declaration is cleaned up and the ExAgent source is kept.

The profile finishes with `bin/ttfa` on a fresh `mix phx.new` app and the same
candidate sources. It applies the single-command installer, runs the
generated tests and Doctor, approves a scripted tool through `/chat` and
checks its result in a second BEAM VM. The run uses the populated public Hex
cache and fails after five minutes. For a standalone cold-cache run, pass
`bin/ttfa --pg-bin "$pg_bin" --cold` for a ten-minute limit.

Inspect command logs, generated file hashes and cleanup in `report.json`.
Dependency preparation needs package access. No model endpoint is involved.
