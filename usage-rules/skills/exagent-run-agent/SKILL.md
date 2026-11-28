---
name: exagent-run-agent
description: >
  Use this skill when building or debugging an ExAgent 3.0 one-shot agent,
  validating the result or consuming a lazy stream in an Elixir application.
  Covers model state, prompt admission, output, pauses and operational errors.
---

# Run an ExAgent agent

## When to use

| Need | Entry |
|---|---|
| One request lifecycle | `ExAgent.run/3` |
| Progressive response or cancellation on disconnect | `ExAgent.run_stream/3` |
| Restore an approved revision | `ExAgent.resume/3` or `ExAgent.resume_stream/3` |
| Authoritative conversation owner | Load `exagent-server` |
| Provider or credential selection | Load `exagent-models` |

## Exact APIs

- `ExAgent.new/1` takes keyword options. Set `model:` and optionally
  `instructions:`, `tools:`, `output:` or `model_settings:`. Invalid configuration
  raises `ArgumentError` before IO. Merge overlays with `Keyword.merge/2`.
- `ExAgent.run(agent, prompt, opts)` accepts text or a supported list of user
  parts. It returns `{:ok, %ExAgent.Result{}}` or `{:error, %ExAgent.RunError{}}`.
- `ExAgent.run!/3` returns the accepted output or raises `ExAgent.RunError` or
  `ExAgent.RunPaused`.
- `ExAgent.resume(agent_or_catalog, ref, continuation: config)` accepts the
  exact authorized reference from the decision, supply or recovery reply.
- For a one-shot follow-up, thread `%{agent | model: result.model}` and pass
  `message_history: result.messages` after a successful turn.

## Canonical complete snippet

```elixir
alias ExAgent.{Models.Test, Result, RunError}

agent =
  ExAgent.new(
    model: %Test{script: ["Order 94 is packed.", "It ships today."]},
    instructions: "Give the verified order status in one sentence.",
    model_settings: [max_tokens: 128, temperature: 0.0]
  )

{:ok, %Result{status: :succeeded, output: "Order 94 is packed."} = first} =
  ExAgent.run(agent, "What is the status of order 94?", [])

next =
  ExAgent.run_stream(%{agent | model: first.model}, "When will it ship?",
    message_history: first.messages
  )

Enum.reduce(next, nil, fn
  {:result, %Result{status: :succeeded, output: output}}, _ -> {:answer, output}
  {:result, %Result{status: :paused, continuation: ref}}, _ -> {:pending, ref}
  {:error, %RunError{reason: reason, partial: partial}}, _ -> {:failed, reason, partial}
  _event, outcome -> outcome
end)
```

Expected terminal is `{:answer, "It ships today."}`. The error branch is an
in-process value. Project it before external logging or delivery.

## Hard invariants & pitfalls

- Deliver only `:succeeded` output. Preserve `:paused` as work awaiting host
  action. Reconcile unknown effects before submitting a new write.
- Constructing a stream is lazy. Enumerate once. Deltas and `:output_partial`
  are provisional. Cancel or close suspended enumeration on disconnect.
- A fully consumed stream produces one `{:result, result}` or `{:error, error}`.
  Allow a catch-all for progress and new types. Keep incomplete provider
  diagnostics out of future history.
- Carry TestModel state between turns when using a script. Include every
  expected request and preserve verified history only.
- Treat live result/model and errors as potentially sensitive. Use the
  message and event projections when exporting data.

## Verify

Run the snippet in the app's test environment. Assert both accepted outputs and
an error or pause branch. Read `docs/guides/getting-started.md` and
`docs/guides/runtime-and-events.md` from the dependency root.
