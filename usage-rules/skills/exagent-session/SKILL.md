---
name: exagent-session
description: >
  Use this skill to coordinate ExAgent 3.0 participants through
  ExAgent.Session, TurnPolicy, take_turn or a SharedState handle. Covers
  shared-state turns and where to start for delegation or workflow handoffs.
---

# Coordinate participants over shared state

From the ExAgent dependency root, read `docs/guides/coordination.md`.
Use a Session for several participants sharing one state and turn policy.
Use `ExAgent.Coordination.delegation_tool/2` for an agent that calls a
specialist as a tool. Read the guide for model-directed `ExAgent.Handoff`
(candidate) and for durable `Flow` (candidate) and `Composition` (candidate).

## Drive a turn

```elixir
alias ExAgent.Session
alias ExAgent.Session.Participant

{:ok, session} =
  Session.start_link(
    session_id: "review",
    shared_state: %{"notes" => []},
    policy: :round_robin,
    participants: [
      Participant.new(id: "author", kind: :human),
      Participant.new(id: "editor", kind: :human)
    ]
  )

{:ok, "author"} = Session.start(session)

{:ok, %{"notes" => ["ready"]}, "editor"} =
  Session.take_turn(session, "author", fn state ->
    {:ok, Map.update!(state, "notes", &["ready" | &1])}
  end)
```

Call `Session.start/1` before taking the first turn. Keep the change function
pure. A Session is the single state writer. Check the updated state and current
participant after each turn with a deterministic test. For an agent
participant, supply the live Server reference and follow the guide's
`ExAgent.Session.chat/4` flow.

If a tool needs shared state, bind an `ExAgent.Session.SharedState` handle
for the active participant in the host's run dependencies. A successful
`SharedState.propose_change/2` applies a change during that turn. Call
`ExAgent.Session.end_turn/2` to advance. Reject handles outside their
authorized turn. Keep state JSON-portable or use a host state codec if you
checkpoint it. Restore live participant references through the host.
