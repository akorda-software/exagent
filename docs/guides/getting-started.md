# Getting started

Run an agent without credentials first. This gives you a working application and
the result contract before introducing a provider, streaming or persistence.

## Install ExAgent

Add ExAgent 3.0 to your dependencies:

```elixir
def deps do
  [{:exagent, "~> 3.0.0"}]
end
```

Until 3.0.0 is on Hex, or to develop against a source checkout, use
`{:exagent, path: "../exAgent"}` with the clone beside your application.

Run `mix deps.get`, then `iex -S mix` in your application. The supported runtime
targets are Elixir 1.18 / OTP 28 and Elixir 1.20 / OTP 29; see
[Supported features and limits](support.md). ExAgent starts its own
supervised runtime; a one-shot run needs no database, Phoenix or tracing service.

If your application manages its own environment and credentials, set this in
`config/config.exs` **before application startup**:

```elixir
import Config
config :req_llm, load_dotenv: false
```

Stock ReqLLM otherwise loads `.env` from the host's working directory.

From the consumer project, inspect the installed profile before supplying credentials:

```sh
mix exagent.doctor --model openai:gpt-4o
mix exagent.doctor --model test --json
```

The command reads the local catalogue and reports optional integrations. A fresh
Mix VM reports live owners as unverified. To check your own Store, Repo and
supervisors, see [Inspect an installation](troubleshooting.md#inspect-an-installation).

## Run your first agent

```elixir
agent = ExAgent.new(model: "test", instructions: "Be concise.")
{:ok, result} = ExAgent.run(agent, "Hello!")

%{output: result.output, status: result.status, requests: result.request_count}
# => %{output: "a test response", status: :succeeded, requests: 1}
```

`"test"` is a deterministic in-process model. It does not interpret the prompt
or call a provider. It exercises the same public loop, so you can build your
application's handling of results before making real requests.

An agent definition is reusable configuration. A run produces history and a
possibly updated model; the definition itself does not hold a conversation.
Pass per-run options such as `:permissions` to `ExAgent.run/3`.

Every ExAgent constructor and entry point takes a keyword list with known,
unique keys. A malformed list, an unknown or repeated key, or a value that can
be checked without running raises `ArgumentError` naming the key, never its
value, before any IO. To override defaults, combine the lists with
`Keyword.merge(defaults, overrides)` rather than appending a second entry.

## Keep a conversation

For an occasional follow-up, pass the previous history explicitly:

```elixir
{:ok, first} = ExAgent.run(agent, "Hello!")
{:ok, second} =
  ExAgent.run(%{agent | model: first.model}, "And next?",
    message_history: first.messages
  )
second.output
```

Retain `result.model` for stateful model adapters as well as `result.messages`.
If you saved the history with `ExAgent.Message.to_json/1`, restore it with
`{:ok, history} = ExAgent.Message.from_json(json)` before passing `message_history: history`.
When importing tool returns, preserve the `content` field. An explicit JSON
`null` restores as `nil`. If an export lost the field, recover the value
from the original history before importing it.

For a supervised conversation with multiple requests, use
[Server](runtime-and-events.md).

## Handle success and failure

Match the run status before delivering its output. An operational failure
includes the progress known before it failed.

```elixir
case ExAgent.run(agent, "Hello!") do
  {:ok, %{status: :succeeded, output: output}} ->
    {:answer, output}

  {:ok, %{status: :paused, continuation: reference}} ->
    {:paused, reference}

  {:error, %ExAgent.RunError{reason: reason, partial: partial}} ->
    {:failed, reason, partial.status}
end
```

When a run pauses for approval, keep its continuation reference and follow the
[approval workflow](durability-and-approvals.md#use-persisted-approval).
Keep the partial history and outcomes for reconciliation when an effect may
already have happened. Invalid construction options can raise before execution.
Live results may contain model credentials; log a deliberate projection rather
than the whole result or error.

## Connect a real model

Set the provider's key in its environment variable, such as
`ANTHROPIC_API_KEY` or `OPENAI_API_KEY`, and name the model:
`ExAgent.new(model: "anthropic:claude-sonnet-5-5", tools: tools)`. ExAgent
selects the profile from the catalogue and reads the key on each request
without storing it. To own the credentials explicitly, for example per tenant,
build the model with `ExAgent.Models.ReqLLM.new/1` and `api_key:`;
[Models and limits](models-and-limits.md) shows both forms. Keep keys outside
prompts, source code and serialized results.

A catalogue entry does not prove that your endpoint complies. Verify a tool
call, a streamed completion and a typed result against the model you deploy.
See [Supported features and limits](support.md) for the available combinations.

## Generate a Phoenix chat

Start in a Phoenix 1.8 application with an Ecto PostgreSQL Repo, such as
`mix phx.new my_app --no-install`. Configure the development and test Repos
to use PostgreSQL. Add the ExAgent dependency above and add
`{:igniter, "~> 0.8", only: :dev}` and `{:oban, "~> 2.24"}` to the host.
Skip the Oban or authentication generator if that integration is already set up.

```sh
mix deps.get
mix oban.install
mix phx.gen.auth Accounts User users --live
mix deps.get
mix exagent.install
mix compile --warnings-as-errors
mix exagent.gen.live Chat --model test
mix exagent.catalog.lock
mix ecto.setup
mix compile --warnings-as-errors
mix test
mix exagent.doctor --check-store --check-recovery
```

Pass `--yes` to the Oban and ExAgent generators in a shell without a TTY.
Use `mix ecto.migrate` for an existing database. Track the generated
`priv/exagent/catalog.lock` with the chat modules. Keep the Phoenix 1.8
colocated hooks import in the host's JavaScript. Start `mix phx.server`
and open `/chat` as a signed-in user. The example uses a scripted model.
To use a provider, select its model with `--model` and configure its credentials.
For local development without accounts, skip auth generation and pass
`--no-auth` to the chat generator.
[Resume recovered conversations](recipes/framework-integrations.md#resume-recovered-conversations)
shows how to supervise Recovery, including timer wakeups.

## Next steps

Try a real pause and restart in your browser with
`bash examples/approval_demo/run.sh` from the source checkout.
See [Durability and approvals](durability-and-approvals.md) for the walkthrough
and [models by task](models-and-limits.md#choose-by-task) for provider configurations.

- [Tools and output](tools-and-output.md): invoke application functions and return an Ecto struct.
- [Runtime and events](runtime-and-events.md): keep history and update a UI.
- [Testing](testing.md): script model responses and verify effects without network access.

API: `ExAgent.new/1`,
`ExAgent.run/3`,
`ExAgent.RunError`.
