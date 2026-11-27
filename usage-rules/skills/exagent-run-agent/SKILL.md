---
name: exagent-run-agent
description: >
  Use this skill to build or debug an ExAgent 3.0 one-shot agent in an Elixir
  app. Covers ExAgent.new, run, run_stream, provider selection, structured
  output, and choosing the right result branch for success, pause or error.
---

# Run an ExAgent agent

Read `deps/exagent/docs/guides/getting-started.md` from the application root.
Use the installed package's `docs/guides/support.md` to check API tiers and
provider capabilities.

## Start offline

```elixir
agent = ExAgent.new(model: "test", instructions: "Be concise.")
{:ok, %ExAgent.Result{status: :succeeded, output: answer}} = ExAgent.run(agent, "Hello!")
answer
```

Use a `%ExAgent.Models.Test{script: [...]}` struct to control every request in
a test. For a tool followed by a validated output, see `exagent-tools`.

- Deliver `output` only from `{:ok, %{status: :succeeded}}`. A paused result
  carries `:continuation`. Use the persisted approval flow in `exagent-server`
  or the package's durability guide.
- Inspect `partial` in `{:error, %ExAgent.RunError{}}`. If a tool effect is
  uncertain, reconcile it before submitting new work. Keep live structs that
  carry model configuration out of logs.
- Invalid keyword options can raise `ArgumentError` before IO. Use
  `Keyword.merge(defaults, overrides)` to override a setting.
- For a one-shot follow-up, pass `message_history: result.messages` and use
  `%{agent | model: result.model}` to carry the model's updated state. Use a
  supervised Server when the application owns an ongoing conversation.

## Stream a turn

`ExAgent.run_stream/3` returns a lazy stream. Enumerate it once with a
catch-all clause for typed events. Show `{:text_delta, %{text: text}}` as
provisional text. Handle the single `{:result, result}` or
`{:error, error}` terminal explicitly, including a paused result.
See `deps/exagent/docs/guides/runtime-and-events.md` for cleanup when the
consumer disconnects.

## Connect a provider

Use the catalogue string for a known provider surface. To inject credentials
or describe a custom endpoint, follow the explicit model configuration in
`deps/exagent/docs/guides/models-and-limits.md`. Stock ReqLLM can load
`.env`. Set `config :req_llm, load_dotenv: false` before application startup
when the host owns environment loading.

Choose settings supported by the selected model and profile, for example
`model_settings: [max_tokens: 512, temperature: 0.0]`.

Check the profile before use with `mix exagent.doctor --model PROVIDER:MODEL`.
Verify tools, streaming and the chosen output mode with the deployed model
when authorized. Keep unknown usage dimensions distinct from measured zero.
