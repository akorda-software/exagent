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

To develop against a source checkout, use
`{:exagent, path: "../exagent"}` with the clone beside your application.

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

To install companion packages from TARs, see [Try local release candidates together](#try-local-release-candidates-together).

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

Install the Phoenix 1.8 and Igniter archives once. With PostgreSQL running
for the development and test Repos, generate an application with ExAgent 3.0.

```sh
mix archive.install hex phx_new
mix archive.install hex igniter_new
mix phx.new my_app --no-install
cd my_app
mix igniter.install exagent --chat --yes
mix setup
mix test
mix exagent.doctor --model test --check-store --check-recovery --check-catalog-lock
```

`--check-recovery` is a candidate Doctor switch.

In an existing Phoenix app, apply the generated migrations with
`mix ecto.migrate`. For a source checkout, use
`exagent@path:/absolute/path/to/exagent` in the install command.
The installer adds Oban, supervises Recovery and creates the catalogue lock.
Track `priv/exagent/catalog.lock` with the chat modules.

Keep the `igniter_new` archive to run the chat, background agent and
approval generators later. They use the host's Igniter dependency when
available. The archive can load and clean up a temporary dependency for
each invocation.

Start `mix phx.server` and open `/chat`. With an existing Accounts scope, sign
in first. A fresh host gets local routes with a production guard. Pass
`--auth` to require the host's authentication, or `--no-auth` for local chat.
The default model is `test`. The generated tests script a tool approval and
resume it after the conversation owner restarts. To use a provider, pass
`--model` and configure its credentials.
[Resume recovered conversations](recipes/framework-integrations.md#resume-recovered-conversations)
describes how to configure Recovery for a host's namespaces and timers.

## Generate an approvals inbox

In a Phoenix host with an authenticated [generated chat](#generate-a-phoenix-chat),
run the generator and open `/approvals` as a signed-in reviewer.

```sh
mix exagent.gen.approvals --yes
```

Grant access to explicit requester namespaces in the host configuration.
For example, grant user 42 access to reviews requested by user 17.

```elixir
config :my_app, :exagent_review_namespaces, %{"user/42" => ["user/17"]}
```

For a background worker from `mix exagent.gen.agent`, grant access with
`{MyApp.Agents.Billing.Refunds.Worker, "user/17"}`. Submit that worker's jobs
using the requester's namespace as the tenant for this starter policy.
If those jobs use a named Oban instance, add its name as the third element
of the grant, as in `{MyApp.Agents.Billing.Refunds.Worker, "user/17", MyApp.JobsOban}`.
The generated chat keeps the turn paused while a different reviewer decides.

In `MyApp.Agents.Approvals`, `grants/1` supplies the listed namespaces.
Loading a page or opening a signed link checks `authorized_source/2`,
which reads those grants. At decision time, the continuation calls
`authorize/3` against the stored request after the source check.

Each card shows the decision's revision, the rule that asked for review when
available, any candidate child delegation path and the held balance of the applicable
budget account in cents. Account holds may cover several runs.
The signed path opens that exact request for a permitted reviewer for up to
24 hours. Refresh the inbox after a conflict. Connect notifications to the
empty `notify_reviewers/2` hook in the generated context. It receives the
requester namespace and a notice with the run ID, pause kind and signed path.

### Require an independent reviewer

Replace `grants/1` in `MyApp.Agents.Approvals` with this example to require an
assigned reviewer from `audit.example`. Use your host's application name and
review domain.

```elixir
defp grants(%{user: %{email: email}} = scope) when is_binary(email) do
  with reviewer when is_binary(reviewer) <- principal(scope),
       true <- String.ends_with?(email, "@audit.example") do
    grants = Application.get_env(:my_app, :exagent_review_namespaces, %{})

    Enum.reject(grants[reviewer] || [], fn
      ^reviewer -> true
      {_worker, ^reviewer} -> true
      {_worker, ^reviewer, _oban} -> true
      _ -> false
    end)
  else
    _ -> []
  end
end

defp grants(_scope), do: []
```

The filter removes the reviewer's own requester namespace from chat grants
and both forms of worker grants. The inbox and signed links use the filtered
grants. Keep the generated `authorize/3` callback to check the stored request
when a reviewer submits a decision.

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

### Try local release candidates together

Install ExAgent 3.0 from Hex and try the candidate dashboard, Ash and Kino
packages locally while their separate releases are pending. From a test app,
set `CANDIDATES` to the directory containing the three 0.1.0 Hex TARs and
extract each package into its own directory.

```sh
mkdir -p vendor/exagent_dashboard vendor/exagent_ash vendor/kino_exagent
tar -xOf "$CANDIDATES/exagent_dashboard-0.1.0.tar" contents.tar.gz | tar -xzf - -C vendor/exagent_dashboard
tar -xOf "$CANDIDATES/exagent_ash-0.1.0.tar" contents.tar.gz | tar -xzf - -C vendor/exagent_ash
tar -xOf "$CANDIDATES/kino_exagent-0.1.0.tar" contents.tar.gz | tar -xzf - -C vendor/kino_exagent
```

Add the core and the companion entries you want to the host's `deps/0`.

```elixir
[
  {:exagent, "~> 3.0.0"},
  {:exagent_dashboard, path: "vendor/exagent_dashboard"},
  {:exagent_ash, path: "vendor/exagent_ash"},
  {:kino_exagent, path: "vendor/kino_exagent"}
]
```

Dashboard requires `phoenix_live_dashboard` `~> 0.8.7 or ~> 0.9`.
Run `mix deps.get` and check the core's Hex version and the companion paths
with `mix deps`. In an Ash app, use
`mix igniter.install exagent_ash@path:vendor/exagent_ash --yes` to apply the
local installer. In Livebook, pass the core and Kino entries to `Mix.install/2`
using the absolute path to the unpacked Kino package on the notebook runtime.

To use a companion directory from a source checkout, set its corresponding
`EXAGENT_DASHBOARD_HEX=1`, `EXAGENT_ASH_HEX=1` or `EXAGENT_KINO_HEX=1`
environment variable for Mix so the companion also resolves the core from Hex.
