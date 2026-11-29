---
name: exagent-server
description: >
  Use this skill when building an ExAgent 3.0 conversation or Phoenix LiveView,
  recovering asynchronous admission, driving demand events, or exposing a
  persisted human review and exact-reference resume.
---

# Build a conversation with approval

## When to use

- Use `Conversations` for routing and activation by authorized namespace and
  conversation ID. Use `Chat` and `Chat.Reader` for authorized views.
- For a Phoenix PostgreSQL starter, run `mix igniter.install exagent --chat --yes`
  in the host, apply its migrations and exercise its generated tests.

## Exact APIs

| Call | Return |
|---|---|
| `Server.chat/3` | `{:ok, result}` or `{:error, reason}`. Handle paused status and checkpoint failure. |
| `Server.send_message/3` | `{:ok, receipt}` with `run_id` and `request_id`, or `{:error, reason}`. |
| `Server.receipt/3` | Read the admission receipt by the original key within its retention window. |
| `Server.pending/1` | `{:ok, items}` from one revision or `{:error, reason}`. |
| `Server.decide/4` | `{:ok, reply}` with the new actionable `:continuation` or nil, or `{:error, reason}`. |
| `Server.resume/3` | `{:ok, result}` or `{:error, reason}`. Use the decision's exact reference. |
| `ExAgent.Chat.Reader.notice/3` + `Server.ack_events/4` | `Reader.notice/3` reads and reduces into `{:ok, chat, rows_or_nil, events_or_replay}` while leaving the notice pending; always call `Server.ack_events(server, notice, chat.cursor)` after applying. |

## Canonical complete snippet

```elixir
alias ExAgent.{Models.Test, Permissions, Result, Server, Tool}
alias ExAgent.Continuation.ApprovalRequest
alias ExAgent.Message.Part.ToolCall

owner = self()

tool = Tool.new(
  name: "publish",
  description: "Publish a prepared note after review.",
  parameters_json_schema: %{type: "object", additionalProperties: false},
  requires_approval: true,
  takes_ctx: false,
  call: fn _args ->
    send(owner, :note_published)
    "published"
  end
)

call = %ToolCall{tool_name: "publish", tool_call_id: "publish-1", args: %{}}
model = %Test{script: [{:tool_calls, [call]}, "Published."]}
ref = fn id -> %{"id" => id, "version" => "1"} end

options = [
  agent: ExAgent.new(model: model, tools: [tool]),
  namespace: "editorial",
  agent_id: "note-17",
  store: :ets,
  continuation: %{
    durability: :ephemeral,
    expires_at: nil,
    lease_ms: 30_000,
    definition: ref.("review-chat"),
    policy: ref.("editor-only"),
    model_ref: ref.("test"),
    model_codec: %{
      dump: fn %Test{index: index} -> {:ok, %{"index" => index}} end,
      load: fn %Test{} = model, %{"index" => index} -> {:ok, %{model | index: index}} end
    }
  }
]

{:ok, server} = Server.start_link(options)
permissions = Permissions.new!(default: :deny, rules: [{"publish", :allow}])
{:ok, %Result{status: :paused}} = Server.chat(server, "Publish the note.", permissions: permissions)
:ok = GenServer.stop(server)

{:ok, server} = Server.start_link(options)
{:ok, [%ApprovalRequest{} = request]} = Server.pending(server)

authorize = fn
  "editor", :approve, %{tool_name: "publish"} -> {:ok, "editor"}
  _, _, _ -> {:error, :unauthorized}
end

{:ok, %{continuation: approved}} =
  Server.decide(server, request, :approve, actor: "editor", authorize: authorize)

{:ok, %Result{status: :succeeded, output: "Published."}} = Server.resume(server, approved)
:ok = GenServer.stop(server)
```

## Hard invariants & pitfalls

- Authorize and attach with `Server.attach/3` and `delivery: :demand` before the
  initial `Server.history_page/2`. On `{:exagent_events_ready, pid, notice}`
  read with `Server.events_since/3` and `notice: notice`. Apply before calling
  `Server.ack_events/4`. Retry a lost ACK with the same notice and cursor.
- Keep and reuse the original admission key. Correlate namespace, owner, run
  and request. Rebuild the page on cursor expiry. Enable `stream_text: true`
  for provisional UI text.
- Treat `:result_unconfirmed` as unresolved. When the owner is dirty, retry
  `Server.checkpoint/1`. Keep the new reference from an approved decision.

## Verify

In ExUnit, assert one `:note_published` only after the resume. Repeat the
decision to test its receipt. Test a lost admission and cursor expiry.
Use `docs/guides/runtime-and-events.md` and `docs/guides/durability-and-approvals.md`.
