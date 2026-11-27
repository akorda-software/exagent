---
name: exagent-server
description: >
  Use this skill to build an ExAgent 3.0 chat, LiveView, or supervised
  conversation. Covers mix igniter.install exagent --chat, Server.chat,
  event delivery and a tool that needs a persisted human decision.
---

# Build a conversation with approval

In Phoenix with PostgreSQL, install the candidate starter using
`mix igniter.install exagent --chat --yes`, apply the generated migrations,
then run the generated tests. The default model is `test`. Follow
`deps/exagent/docs/guides/getting-started.md#generate-a-phoenix-chat` from the
application root for the Phoenix and Igniter prerequisites and host auth.

For an existing chat, let `ExAgent.Conversations` own routing by trusted
namespace and conversation ID. Use `ExAgent.Chat` and `ExAgent.Chat.Reader`
for the authorized view. Attach on connected mount with `delivery: :demand`,
apply batches read with `ExAgent.Server.events_since/3`, and acknowledge the
applied cursor and notice with `ExAgent.Server.ack_events/4`. Keep the receipt
from `ExAgent.Server.send_message/3` and correlate events with its run and
request IDs. Use the original admission key when recovering a lost reply.
See `deps/exagent/docs/guides/runtime-and-events.md`.

## Exercise the approval boundary offline

This fixture uses an ETS Store that survives a Server restart in the same VM.
The Server supplies the Store scope and execution ID. The bound model codec
carries the script index across the pause. Production actors come from the
host's authenticated state.

```elixir
defmodule Example.ReviewChat do
  alias ExAgent.{Models.Test, Permissions, Server, Tool}
  alias ExAgent.Message.Part.ToolCall

  def server_options(namespace, id, publish) do
    tool =
      Tool.new(
        name: "publish",
        description: "Publish the prepared note after review.",
        parameters_json_schema: %{type: "object", additionalProperties: false},
        requires_approval: true,
        takes_ctx: false,
        call: fn _args -> publish.() end
      )

    call = %ToolCall{tool_name: "publish", tool_call_id: "publish-1", args: %{}}
    model = %Test{script: [{:tool_calls, [call]}, "Published."]}

    [
      agent: ExAgent.new(model: model, tools: [tool]),
      namespace: namespace,
      agent_id: id,
      store: :ets,
      continuation: %{
        durability: :ephemeral,
        expires_at: nil,
        lease_ms: 30_000,
        definition: %{"id" => "review-chat", "version" => "1"},
        policy: %{"id" => "editor-only", "version" => "1"},
        model_ref: %{"id" => "test", "version" => "1"},
        model_codec: %{
          dump: fn %Test{index: index} -> {:ok, %{"index" => index}} end,
          load: fn %Test{} = model, %{"index" => index} -> {:ok, %{model | index: index}} end
        }
      }
    ]
  end

  def turn(server) do
    permissions = Permissions.new!(default: :deny, rules: [{"publish", :allow}])
    Server.chat(server, "Publish the prepared note.", permissions: permissions)
  end

  def approve(server, request, actor) do
    authorize = fn
      "editor", :approve, %{tool_name: "publish"} -> {:ok, "editor"}
      _, _, _ -> {:error, :unauthorized}
    end

    Server.decide(server, request, :approve, actor: actor, authorize: authorize)
  end
end
```

In ExUnit, start the Server with
`start_supervised!({ExAgent.Server, options}, id: :chat)`. Call
`Example.ReviewChat.turn/1` and assert `:paused` with no publication. Call
`stop_supervised!(:chat)`, reopen the owner with the same options and fetch
the request with `ExAgent.Server.pending/1`. Pass it to the decision handler. Resume
via `ExAgent.Server.resume/3` with the exact full reference in the **decision
reply**. Check that a duplicate delivery causes one publication in total.
Retain the approved reference if the host enqueues the resume.

Use the PostgreSQL Store, pinned migration and trusted catalogue for work
that must survive a VM restart. See `exagent-store` and
`deps/exagent/docs/guides/durability-and-approvals.md`.
