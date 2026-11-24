# Phoenix, LiveView and Oban integrations

## Generate a Phoenix chat

In a Phoenix 1.8 application with PostgreSQL, install Igniter in development
and add ExAgent from the candidate checkout. Configure Oban on the same Repo. Generate authentication with
`mix phx.gen.auth Accounts User users --live` if the app needs it. Then run
`mix exagent.install`, `mix exagent.gen.live Chat` and `mix ecto.migrate`.
The authenticated routes live under `/chat`. Run the generated tests with
`mix test` and configure the selected provider before starting a real chat.

The installer accepts `--repo`, `--pubsub` and `--table`. Without `--pubsub`,
the generated `Agents.pubsub/0` reads the Endpoint's `:pubsub_server` from the
application environment at runtime. The installer starts `ExAgent.Conversations`
right after the Repo, so it is running before Oban executes resume jobs and
stops only after Oban drains. It refuses an existing `Agents` module that lacks
`server_options/1`. A project without a Repo receives an ephemeral ETS store. Generating the chat requires a Repo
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

## LiveView events and reconnect

`ChatLive.Show` calls `Chat.get!(scope, id)` to check ownership before
activating the conversation. On connected mount it attaches to the Server,
monitors it and subscribes to the scoped topic of the canonical row ID. It rebuilds the draft from
`Server.events_since/2` and refreshes confirmed history and pending requests.
An expired cursor drops the draft. A Server restart remounts the view.

The LiveView filters events by namespace, conversation, emitter and cursor.
If admission returns `{:error, {:delivery_unconfirmed, id}}`, it displays
the ID, disables Send and guards the submit handler until a matching event
arrives. A missing acknowledgement is insufficient evidence to resend.
On completion or remount, project only user text and assistant Text parts
into the message list. Tool results, reasoning, metadata and raw messages
stay out of the transcript DOM. The authorized review card separately shows
the proposed tool arguments.

## Queue delivery

The browser submits an operation ID. The server finds the corresponding held
request from `Server.pending/1`. The generated `Agents.Chat.decide/4` checks
scope, owner, request identity and Repo. In one Repo transaction it calls
`Continuation.decide/4` with the host authorizer and enqueues a resume job
only when the reply contains a continuation. Approve, deny with a message,
or submit edited arguments if the request offers editing. A denial with an
empty reason records the default denial message.

`Agents.ResumeWorker` loads the conversation row from the job's ID and uses
its owner and ID to call `Server.resume/1` through `Conversations.call/4`
with `create: false`. A busy Server snoozes for five seconds. Completed and
cancelled records acknowledge duplicate delivery. When the registry is
unavailable or the conversation cannot start or restore, the job returns the
error and Oban retries it with backoff, up to 20 attempts. Redelivery is safe
because a resume never replays an unconfirmed effect. Other errors cancel the job.
An uncertain external effect requires reconciliation before another attempt.

For standalone runs without a Server, the source checkout includes
`examples/continuation_integrations/job_dispatch.ex`. Follow the
[continuation job recipe](continuation-jobs.md) for dispatch and recovery.
