# Phoenix, LiveView and Oban integrations

## Generate a Phoenix chat

In a Phoenix 1.8 application with PostgreSQL, install Igniter in development
and add the ExAgent dependency. Configure Oban on the same Repo. Generate
authentication with `mix phx.gen.auth Accounts User users --live` if the app needs it. Then run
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
continuation bindings when changing the model or its policy. A lost admission
reply carries the request ID. Keep the original admission key and suppress
further submissions until its receipt is confirmed.

For the chat list, `MyApp.Chat.list(scope)` reads the host's conversation rows
for the authenticated owner. These include chats with continuations and
newly created chats. `MyApp.Chat.get!(scope, id)` checks ownership again on open.
[Snapshot headers](../durability-and-approvals.md#browse-conversation-headers)
cover chats persisted in snapshot mode.

## LiveView events and reconnect

`ChatLive.Show` calls `Chat.get!(scope, id)` to check ownership before
activating the conversation. On connected mount it attaches to the Server,
using `delivery: :demand`, and loads the newest 40 positions with a 64 KiB
items budget. An attached reader gets one pending `:exagent_events_ready`
notice. The view reads a bounded batch with `Server.events_since/3` and then
acknowledges the applied cursor with `Server.ack_events/4`. It retries a
timed-out read or acknowledgement without waiting for new activity. The page
carries an event cursor and history revision from the same owner. On a
root terminal, including `:server_request_cancelled`, the view refreshes from
history and shows the current draft and progress. The **Load earlier
messages** button prepends older rows. A replacement reloads the latest window
even if the message count stays the same. A Server restart remounts the view.

On a local 2,002-message idle conversation, eight concurrent readers made
160 reads per path. The content replies per remount fell from 1,897,222 to
20,511 uncompressed ETF bytes. Median and p95 read times fell from 1,618/3,302 µs
to 55/79 µs. These are process reads on one host, excluding browser rendering
and transport. Reproduce with `mix run test/support/history_remount_probe.exs`.

When `page.output_guarded?` is false, the chat displays provisional text from
the root run. It requires a matching run and root ID and an absent parent ID.
`include_draft: true` provides the current draft at the history page's cursor.
This recovers deltas that fell out of the event buffer before the reader
resumed. The 1 MiB draft limit applies during live delivery and recovery.
Structured output, an output guardrail or any output validator sets the flag
for the whole root run. Both readers see progress during validation
and retries, then see the accepted value on success. A remount restores
retained accepted rows from the conversation snapshot. Protected assistant
rows without acceptance evidence stay hidden. The
generated durable configuration supports root input guards. For output guards
configure a live Server with `continuation: nil` in the host's bindings.

The LiveView reads only from the PID of the authorized conversation.
The browser hook saves the nonce and expiry in tab storage before dispatch.
A reported `{:error, {:delivery_unconfirmed, id}}` also exposes the ID
and puts the pair in the URL. On remount, the view checks the stored pair
before enabling Send. It checks the receipt or a matching root terminal
on a related event or when recovering an expired event cursor. A missing
acknowledgement leaves Send disabled.
On completion, a replay gap or remount, read `Server.history_page/2` with
`projection: :chat` and refresh pending approvals.
Render `{:job_notice, notice}` as host activity with the job ID, status and name.
Tool results, reasoning, provider metadata and raw messages
stay out of the transcript DOM. The authorized review card separately shows
the proposed tool arguments.

With a stopped local reader, 4,096 synthetic deltas and an eight-event buffer,
the topic bus left 4,101 messages in its mailbox and demand delivery left one.
The offline `server_demand_test.exs` regression checks the complete root draft
before completion and the retained terminal and transcript afterwards.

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
If you copied the dispatcher in 2.3, port its
[resume branch](../migration.md#resume-jobs-queued-by-2-3) before draining the queue.
