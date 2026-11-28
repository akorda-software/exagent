---
name: exagent-session
description: >
  Use this skill when several ExAgent 3.0 participants need one shared-state
  owner, a turn policy, or an authorized SharedState handle. Covers pure
  changes, supervised Session turns and snapshot restoration.
---

# Coordinate participants over shared state

## When to use

| Requirement | Entry |
|---|---|
| One writer and several participants | `Session` with a roster and `TurnPolicy` |
| Chat through the active volatile agent participant | `Session.chat/4` with its trusted definition as `:ref` |
| Child output fed back to one parent | Load `exagent-coordination` |
| Queue or workflow ownership | Load `exagent-jobs` or `exagent-coordination` |

## Exact APIs

- `Session.start_link/1` accepts `session_id:`, `participants:`,
  `shared_state:` and `policy:`. Build participants with `Participant.new/1`.
- `Session.start/1` returns `{:ok, current_id_or_done}` or `{:error, reason}`.
  Call it before offering turns. `Session.current/2` reads the current ID.
- `Session.take_turn/4` applies a pure change and advances under one owner
  command. It returns `{:ok, new_state, next_id_or_done}` or `{:error, reason}`.
- `SharedState.new/2` binds an owner and participant; `SharedState.propose_change/2`
  returns `{:ok, new_state}` or `{:error, reason}`. Advance separately with
  `Session.end_turn/3`.
- `Session.checkpoint/1` retries an unconfirmed save. Configure
  `shared_state_codec:` with a host `Session.StateCodec` for typed state.

## Canonical complete snippet

```elixir
alias ExAgent.Session
alias ExAgent.Session.{Participant, SharedState}

{:ok, session} = Session.start_link(
  session_id: "review-note",
  shared_state: %{"notes" => []},
  policy: :round_robin,
  participants: [
    Participant.new(id: "author", kind: :human),
    Participant.new(id: "editor", kind: :human)
  ]
)

{:ok, "author"} = Session.start(session)

{:ok, %{"notes" => ["submitted"]}, "editor"} =
  Session.take_turn(session, "author", fn state ->
    {:ok, Map.update!(state, "notes", &["submitted" | &1])}
  end)

editor = SharedState.new(session, "editor")

{:ok, %{"notes" => ["reviewed", "submitted"]}} =
  SharedState.propose_change(editor, fn state ->
    {:ok, Map.update!(state, "notes", &["reviewed" | &1])}
  end)

{:ok, "author"} = Session.end_turn(session, "editor")
:ok = GenServer.stop(session)
```

## Hard invariants & pitfalls

- Only the active participant mutates state. Bind handles from trusted host
  state, for example in a tool's dependencies. Reject stale participation.
- Keep change functions and state codecs pure. A dirty checkpoint blocks
  mutations. Retry the save without rerunning the change.
- Use JSON-portable state or supply the same trusted codec on every start.
  Rebind live participant references through the host after restore.
- `Session.chat/4` needs a volatile Session without a Store or continuation
  binding. Advance the policy explicitly after chat. A lost reply is
  unconfirmed, so inspect the owner's status before taking further action.

## Verify

Assert the updated state and next participant after each turn. Exercise a
wrong-participant update and a save retry in the app. Read
`docs/guides/coordination.md` and `docs/guides/durability-and-approvals.md`.
