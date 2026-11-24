# Jobs with persisted approvals

[continuation_job.exs](https://github.com/akorda-software/exagent/blob/main/examples/continuation_job.exs) is a runnable,
deterministic recipe using public continuation APIs. A queue attempt loads the
record first: a pending approval waits, an approved/ready record resumes its exact
cursor, and a terminal record returns data without starting another run. A live
claim is busy. When the worker's clock shows the lease has expired, or the
record is uncertain, the delivery returns `:host_recovery_required`.
The demo uses ephemeral ETS and synthetic effects; PostgreSQL durability and an
actual Oban worker require application configuration.

## Run the example

From the root of your Mix application with ExAgent installed, run the packaged
script.

```bash
EXAGENT_OFFLINE=1 MIX_ENV=test mix run deps/exagent/examples/continuation_job.exs
```

From an ExAgent source checkout, run the repository copy.

```bash
EXAGENT_OFFLINE=1 MIX_ENV=test mix run examples/continuation_job.exs
```

A passing run prints `PASS continuation job: approval authority, cursor and duplicate dispatch`.
It checks that the run pauses before the effect, an authorized decision enables
resumption, and redelivery keeps the effect count at one.

The trusted app supplies the template, scoped Store, stable run ID, versioned
definition/policy/model references, codecs and credentials. Job arguments carry
only the application's identifier. Tenant/actor authorization is resolved from
authenticated app state; a prompt, job payload or notification cannot approve a
tool. Pass the server-held request from `ExAgent.Continuation.pending_approvals/2`
to `ExAgent.Continuation.decide/4` with an authenticated actor and authorizer.
The request carries the exact record lifetime, revision, approval ID and payload hash.
If the reply has a continuation, enqueue a wake-up. See [Queue delivery](framework-integrations.md#queue-delivery)
for the shared-Repo transaction and recovery with separate backends.
A duplicate wake-up inspects the same record while it is retained. After
`Continuation.prune_page/4` deletes it, the recipe's `:not_found` branch
starts a fresh run. Retain the record while the queue or an operator can
redeliver the reference. To prune earlier, have `job_target/1` reject the
retired reference durably and wait for already admitted deliveries to finish.

For Oban, the app's `perform/1` calls the recipe's `dispatch/4`. A terminal result
or `:await_approval` completes that queue attempt. The app can schedule a later
wake-up for `:attempt_in_progress`; `:host_recovery_required` enters its recovery
flow. A checkpoint error retries only its captured data transition through
`Continuation.retry_checkpoint/2`; its receipt cannot authorize another effect.
After a `RunError`, inspect the stored outcomes. Recovering an expired claim
can leave it ready to resume and make a new model request using the confirmed
tool result. To end a claimed run with a confirmed failure, use an authorized
`Continuation.decide/4` with `:cancel` and the freshly read record revision.
Do not convert every RunError into a fresh `ExAgent.run/3`. Oban uniqueness is
useful queue admission and does not replace the continuation's CAS boundary.

The library owns neither Oban nor the app's tables, authentication, jobs or
database lifecycle. Replace the demo ETS store with the app-owned PostgreSQL Repo
and `durability: :durable` after configuring and verifying durable storage. A changed template
must change its version/reference, and resumes still validate current tool,
authority, Model and output bindings. The recipe does not provide transactional
external effects or exactly-once delivery.
