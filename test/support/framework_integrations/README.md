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
check idempotence. It compiles and exercises the generated
`--model test` chat and its restored C7 state on private PostgreSQL.
It also tests the compiled admission hook, remount after losing the first
LiveView before acknowledgement and the production guard on the local-only
variant.
Inspect command logs, generated file hashes and cleanup in `report.json`.
Dependency preparation needs package access. No model endpoint is involved.
