# Phoenix, LiveView and Oban integrations

## Generate a Phoenix chat

In a Phoenix 1.8 application with PostgreSQL, install Igniter in development
and run `mix igniter.install exagent,oban`. Generate authentication with
`mix phx.gen.auth Accounts User users --live` if the app needs it. Then run
`mix exagent.install`, `mix exagent.gen.live Chat` and `mix ecto.migrate`.
The authenticated routes live under `/chat`. Run the generated tests with
`mix test` and configure the selected provider before starting a real chat.

The installer accepts `--repo`, `--pubsub` and `--table`. A project without
a Repo receives an ephemeral ETS store. Generating the chat requires a Repo
and Oban configured for that same database. Select the chat model with
`--model` and the authenticated scope module with `--scope`.
For a single-user local app, `--no-auth` generates a fixed actor. Enabling
this variant in production requires the host setting
`config :my_app, :allow_unauthenticated_chat, true`.

The generated code belongs to the application. Review its tool and versioned
continuation bindings when changing the model or its policy. Render only user
text and assistant Text parts from history. A lost admission reply carries the
request ID. Keep it while waiting for a matching conversation event and
suppress further submissions during that wait.

## Existing integration recipes

Use the packaged recipes in `examples/continuation_integrations/` to present
conversation events, persist authenticated approval and wake a resumable run from
a queue. Phoenix and Oban are application dependencies; ExAgent does not start
their endpoint, Repo, tables or queues.

## Wire the application

Copy `live_view.ex`, `oban_worker.ex` and `job_dispatch.ex` into your application's
compilation paths. They define example macros and dispatch code, not modules
installed in ExAgent's runtime. The recipes use Phoenix 1.8, LiveView 1.2,
Phoenix.PubSub 2.3 and Oban 2.24 APIs.

```elixir
defmodule MyAppWeb.ContinuationLive do
  use ExAgent.Examples.ContinuationLive, host: MyApp.ContinuationHost
end

defmodule MyApp.Workers.Continuation do
  use ExAgent.Examples.ContinuationWorker, host: MyApp.ContinuationHost
end
```

Add these children alongside your application's Repo and endpoint:

```elixir
children = [
  {Phoenix.PubSub, name: MyApp.PubSub},
  {Oban, repo: MyApp.Repo, queues: [continuations: 4]}
]
```

Configure your Server with `pubsub: {ExAgent.PubSub.Phoenix, MyApp.PubSub}`, an
authenticated namespace, trusted agent and scoped Store/continuation settings.
Run your Repo, ExAgent Store and Oban migrations before admitting durable work.
Resolve executable configuration in trusted host code, never from browser/job JSON.

## Implement the host module

`MyApp.ContinuationHost` supplies the following functions:

| Function | Responsibility and return |
|---|---|
| `open(session)` | Authenticate and authorize the conversation. Return `{:ok, %{actor: authenticated_context, reference: opaque_host_reference}}` or an error. |
| `live_target(context, action)` | Reauthorize `:view`, `:stream`, `:decision` or `:resume`. Resolve server, namespace, agent ID and PubSub; execution also supplies trusted prompt and options. Return `{:ok, target}` or an error. |
| `authorize(context, actor, decision, requested)` | Enforce current authority over the exact persisted request. Return `{:ok, bounded_actor_id}` or an error; passed to `Server.decide/4`. |
| `present_history(history)` | Produce authorized, redacted text from `Server.history/1`. |
| `present_approval(request)` | Present the tool and arguments of an `%ExAgent.Continuation.ApprovalRequest{}`. |
| `job_target(reference)` | Authorize the service principal and resolve trusted agent, prompt, continuation and options for the opaque reference. Return `{:ok, target}` or an error. |

Bind references to the authenticated tenant/owner. A queue reference selects work;
it is not an authorization credential. The queue service principal and human
decision actor can have different permissions.

## LiveView events and reconnect

The recipe compares the namespace and agent ID from `Server.health/1` with
the target authorized by the host. Both must match before reading history or
acting on the conversation. Return a PID or keep a registered name bound to
the same Server for the duration of the event.

The recipe subscribes after an authorized connected mount. Private socket state
holds the actor and trusted target. Render assigns hold presented history,
status, bounded correlation/approval identifiers and provisional text.
The browser cannot choose a module, template or executable run option.

`Server.send_message/3` with `stream_text: true` acknowledges admission with
`{:ok, request_id}` and publishes `:text_delta` events. Match event version (2),
namespace, agent ID, emitter, request ID and increasing sequence before updating
the screen. Ignore duplicate and foreign attempts. Restrict access to the PubSub
bus; sequence numbers are not a durable cursor or peer authentication. After a
reconnect, `Server.events_since/2` with the last `ExAgent.Event.cursor/1`
replays the events still in the Server's bounded buffer; on
`{:error, {:cursor_expired, _}}`, query the state below.

Mount/refresh query `Server.history/1`, `health/1`, `continuation/1` and, while pending, `pending/1`.
When the tracked request finishes, fails, pauses or is cancelled, the view
reads those values again to replace provisional text and update the available approvals.
Reconnect can recover current state even when notifications were lost. A restarted
Server has a new emitter; the host resolves it under the same trusted identity.
Mount and refresh do not resume work automatically.

## Approval and resume

The view keeps the requests from `Server.pending/1` in its server-side assigns.
An approval event carries the record ID, revision, approval ID, payload hash and
operation ID of one of them; the view submits that held request unchanged with
`Server.decide/4`, and the host authorizer and the Store validate it against the
current record. A request stays held, with its operation ID, while its approval
is open, so repeating a lost reply replays it. A stale reply requires refresh.

When another reviewer decides through the same Server, a view following that
request reloads the persisted state and removes the completed approval. Refresh
explicitly after a decision written directly through `Continuation.decide/4`.

Approve only persists a decision. Resume is a separate authorized action using
`Server.resume/2` through LiveView `start_async/3`. A resumed turn can pause
again for another approval. Refresh when the call returns to show the current state.
Closing a view ends its caller task; Server still owns admitted work.
Use `Server.abort/1` for explicit cancellation and reconcile uncertain effects.

## Queue delivery

The worker accepts exactly `%{"reference" => binary_reference}` and calls the
shared `ContinuationJob.dispatch/4`. New work runs; pending work waits; approved
work resumes its cursor; a duplicate delivery returns terminal data while the
record is retained. After pruning, the same reference can start a fresh run.

Pending/terminal/success returns `:ok`. A pending job waits for a new delivery
after approval. Errors, an active attempt or
uncertainty return `{:cancel, reason}`. The example uses `max_attempts: 1` so an
operator resolves the condition before inserting/retrying another delivery.

When the PostgreSQL Store and Oban share an Ecto Repo, commit the decision and
its wake-up in one transaction. Call `Continuation.decide/4` with the displayed
approval request in the process that opened the transaction. Enqueue only if
`reply.continuation` is present. Roll back on any error and keep the authorizer
fast because it runs inside the transaction. See the [demo approval handler](https://github.com/akorda-software/exagent/blob/main/examples/approval_demo/demo.exs).

`Server.decide/4` runs in the Server process. If you use it or use separate
backends, enqueue after the decision commits. To recover a missed wake-up,
page through `Continuation.list_runs(store, %{status: :approved})` and enqueue
the runs that still need delivery. Retrying a decision with a current continuation
can enqueue another wake-up. The worker checks the persisted cursor on delivery.

Job uniqueness can help queue admission; the persisted continuation controls the
execution cursor. A queue/Store transaction cannot make an arbitrary external
effect transactional or exactly once. Follow [Continuation jobs](continuation-jobs.md)
and [Durability](../durability-and-approvals.md) for recovery.

API: `ExAgent.Server`, `ExAgent.Event`, `ExAgent.Continuation`.
