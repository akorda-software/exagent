---
name: exagent-jobs
description: >
  Use this skill when running a long tool or background agent in ExAgent 3.0,
  retrieving a job result, routing completion notices, or choosing a durable
  job with Oban and continuation recovery.
---

# Run a background agent

## When to use

| Need | Boundary |
|---|---|
| Bounded work that may disappear with the owner | Supervised `ExAgent.Jobs` per authorized scope |
| Queue delivery and persisted approvals across VM restarts | `ExAgent.Jobs.Durable` with a trusted Store and host queue |
| Inline child whose work counts in the parent's scope | Load `exagent-coordination` |

## Exact APIs

- `Jobs.start_link/1` starts a volatile owner. `Jobs.start/4` returns
  `{:ok, job}` on admission or `{:error, reason}`. A lost reply can carry
  `{:delivery_unconfirmed, id}`.
- `Jobs.background/2` wraps an eligible local function tool. `Jobs.agent_tool/1`
  takes `jobs:`, `name:`, `description:` and `agent:`. Provide `run_opts:` as
  a keyword list or a function from context to keyword options.
- `Jobs.tools/2` returns the same owner's `job_status`, `wait_job` and
  `cancel_job` tools. Model tool wait uses seconds (`max_wait_seconds:`).
- `Jobs.status/2` and `Jobs.wait/3` return `{:ok, job}` or `{:error, reason}`.
  Host waits use milliseconds and may return while the job is still running.
- `Jobs.notify_server/2` routes a finished volatile job to an authorized
  `Conversations.via/2` address. For Oban Lifeline recovery, implement the
  optional `c:ExAgent.Jobs.Durable.recovery/2` callback on the host worker.

## Canonical complete snippet

```elixir
alias ExAgent.{Jobs, Message, Models.Test, Result}
alias ExAgent.Message.Part.{ToolCall, ToolReturn}

{:ok, jobs} = Jobs.start_link([])
worker = ExAgent.new(model: %Test{script: ["The delivery was rescheduled."]})

summarize = Jobs.agent_tool(
  name: "summarize",
  description: "Summarize a delivery note in the background.",
  jobs: jobs,
  agent: worker
)

call = %ToolCall{
  tool_name: "summarize",
  tool_call_id: "summary-1",
  args: %{"prompt" => "Summarize the updated delivery note."}
}

agent = ExAgent.new(
  model: %Test{script: [{:tool_calls, [call]}, "Summary requested."]},
  tools: [summarize | Jobs.tools(jobs, max_wait_seconds: 5)]
)

{:ok, %Result{status: :succeeded} = result} = ExAgent.run(agent, "Summarize this note.")

%ToolReturn{content: %{"job_id" => id}} =
  Enum.find(Message.parts(result.new_messages), &match?(%ToolReturn{status: :succeeded}, &1))

{:ok, %{status: :succeeded, result: "The delivery was rescheduled."}} = Jobs.wait(jobs, id, 5_000)
:ok = GenServer.stop(jobs)
```

## Hard invariants & pitfalls

- Admission, completion and notice delivery are separate. Fetch the result
  from the original scope. A notice identifies a job and status.
- After an unconfirmed start, read the original job ID and reconcile before
  resubmitting. A wait timeout says nothing about completion or cancellation.
- A volatile agent tool's pause becomes a failed job. Review and resume its
  stored continuation through the host. Its model usage is separate from the
  parent. Use durable Jobs for restart-safe ownership.
- Bind recovery to the saved version and exact ready reference. Host retries
  can repeat queue delivery. Reconcile uncertain external effects before
  retrying work.

## Verify

Assert the worker's output from the owner and scope isolation. Exercise duplicate
delivery and recovery in the durable path. Read `docs/guides/runtime-and-events.md`
and `docs/guides/recipes/continuation-jobs.md`.
