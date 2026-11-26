# Generated Phoenix chat qualification

Run `python3 test/support/framework_integrations/run.py --list` to list the
profile. To exercise a physical candidate checkout, supply isolated absolute
`MIX_ARCHIVES` and `MIX_REBAR3` paths, Node.js and a native PostgreSQL installation.

```sh
python3 test/support/framework_integrations/run.py --profile gen-live \
  --base-project "$candidate" --pg-bin "$pg_bin" --artifacts-parent "$artifacts"
```

The runner prepares locked consumer dependencies, generates twice, checks
idempotence, compiles and runs the generated tests on private PostgreSQL with
Models.Test. It exercises the compiled admission hook and remounts the chat
after cutting its first LiveView before acknowledgement. It also checks the
production guard on the local-only variant.
Inspect command logs, generated file hashes and cleanup in `report.json`.
Dependency preparation needs package access. No model endpoint is involved.
