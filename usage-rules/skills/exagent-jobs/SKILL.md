---
name: exagent-jobs
description: >
  Use this skill to run a background agent or long tool in an ExAgent 3.0
  application. Covers Jobs.agent_tool, job_status, wait_job, conversation
  notices, and choosing durable Oban Jobs for work that survives a restart.
---

# Run a background agent

Read **Run work in the background** in
`deps/exagent/docs/guides/runtime-and-events.md` from the app root. Supervise
one `ExAgent.Jobs` process per authorized scope. Pass that same owner to the
submission and status tools. Use `ExAgent.Jobs.Durable` and the guide
`deps/exagent/docs/guides/recipes/continuation-jobs.md` when work must survive
a VM restart. If an agent pauses for approval inside a volatile job, the job
finishes as failed. Read and resume the stored continuation through the host.

## Submit work and read its result

```elixir
defmodule Example.Background do
  alias ExAgent.Jobs

  def agent(model, jobs, worker_agent) do
    summarize =
      Jobs.agent_tool(
        name: "summarize",
        description: "Summarize a note in the background.",
        jobs: jobs,
        agent: worker_agent,
        notify: nil
      )

    ExAgent.new(model: model, tools: [summarize | Jobs.tools(jobs, max_wait_seconds: 5)])
  end
end
```

In an offline test, start Jobs under the test supervisor. Use a TestModel
in both agents. Script the parent to call `summarize` with
`%{"prompt" => "Summarize this note."}`, then return a status message.
Extract `"job_id"` from the successful tool return and assert the actual
worker output with `ExAgent.Jobs.wait/3` on that owner. Check that a separate
Jobs scope cannot read the same ID.

`ExAgent.Jobs.wait/3` takes milliseconds in host code. The model-facing
`wait_job` tool takes seconds. A submission receipt identifies a job after
the start is acknowledged. Check the retained job status for completion.
If delivery to a chat is needed, bind the notify callback to
`ExAgent.Conversations.via/2` for that scope. A notice carries the job ID
and status. Read the result via the status tool. Reconcile an unconfirmed
submission before a fresh one.
