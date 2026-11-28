# ExAgent

[![Hex Version](https://img.shields.io/hexpm/v/exagent.svg)](https://hex.pm/packages/exagent)
[![Hex Docs](https://img.shields.io/badge/hex-docs-lightgreen.svg)](https://hexdocs.pm/exagent)
[![License](https://img.shields.io/hexpm/l/exagent.svg)](https://github.com/akorda-software/exagent/blob/main/LICENSE)
[![Release](https://github.com/akorda-software/exagent/actions/workflows/release.yml/badge.svg)](https://github.com/akorda-software/exagent/actions/workflows/release.yml)

<!-- MDOC -->

**An agent framework for Elixir.** Define tools as functions, get validated Ecto
structs back, stream runs, keep supervised conversations and pause for human
approval across restarts. Start with one function call; every other layer is optional.

- Tools with JSON Schema derived from type annotations, validated before they run.
- Typed output from any Ecto `embedded_schema`, checked by its changeset.
- One loop for buffered and streamed runs, with usage limits and per-tool permissions.
- Supervised conversations with versioned events for LiveView.
- Persisted approvals that never repeat an unconfirmed effect.
- Delegation, shared-state sessions and durable workflows (candidate).
- Agent Skills, MCP tools, `:telemetry` and optional OpenTelemetry.
- Recorded model fixtures and `mix exagent.eval` gates for evaluations in CI.
- Stock ReqLLM with live-tested profiles for OpenAI, Anthropic, OpenRouter and
  Google Gemini, plus loopback-tested Chat Completions routes including Ollama
  and vLLM.
  [Supported provider profiles](docs/guides/support.md) · [ReqLLM](https://hex.pm/packages/req_llm)

## Installation

```elixir
def deps do
  [{:exagent, "~> 3.0.0"}]
end
```

Verified runtimes are Elixir 1.18.4 / OTP 28 and Elixir 1.20.0 / OTP 29.
A run needs no database.
[Credentials and `.env` loading](docs/guides/getting-started.md)

### Sync coding-agent guidance

Add `{:usage_rules, "~> 1.3.1", only: :dev, runtime: false}` to the consuming
app's `deps/0`. Include the following configuration in `project/0`.

```elixir
usage_rules: [
  file: "AGENTS.md",
  usage_rules: [:exagent],
  skills: [location: ".agents/skills", package_skills: [:exagent]]
]
```

Run `mix deps.get` and `mix usage_rules.sync` in the app. Pass `--yes` for
noninteractive sync. Codex and Cursor read this project layout. For Claude
Code, use `file: "CLAUDE.md"` and `location: ".claude/skills"`. Sync again
after updating ExAgent. The installed dependency also includes `usage-rules.md` and
`usage-rules/skills/<name>/SKILL.md` for direct reading.
[UsageRules package skills](https://github.com/ash-project/usage_rules/blob/v1.3.1/README.md#pre-built-skills)

## Quick start

```elixir
agent = ExAgent.new(model: "test", instructions: "Be concise.")
{:ok, result} = ExAgent.run(agent, "Hello!")

%{output: result.output, status: result.status, requests: result.request_count}
# => %{output: "a test response", status: :succeeded, requests: 1}
```

`"test"` runs offline. With `ANTHROPIC_API_KEY` set, use `model: "anthropic:claude-sonnet-5-5"`;
[Models and limits](docs/guides/models-and-limits.md) covers other providers and explicit
credentials. In Phoenix, `mix exagent.install` and `mix exagent.gen.live Chat`
[generate a chat](docs/guides/getting-started.md#generate-a-phoenix-chat) with durable approvals.

## Tools and typed output

For the `MyApp.Forecast` output schema below, add
`{:ecto, "~> 3.14 and >= 3.14.3"}` to your application's dependencies.

```elixir
defmodule MyApp.Weather do
  use ExAgent.Tools

  @doc "Get the weather for a city."
  deftool get_weather(_ctx, city :: String.t(), days :: integer()) do
    {:ok, "#{city}: sunny for #{days} day(s)"}
  end
end

defmodule MyApp.Forecast do
  use Ecto.Schema

  @primary_key false
  embedded_schema do
    field :city, :string
    field :temp_c, :float
  end

  def changeset(forecast, attrs) do
    forecast
    |> Ecto.Changeset.cast(attrs, [:city, :temp_c])
    |> Ecto.Changeset.validate_required([:city, :temp_c])
    |> Ecto.Changeset.validate_number(:temp_c, greater_than: -100, less_than: 100)
  end
end

alias ExAgent.Message.Part.ToolCall

# Offline; with a key use model = "anthropic:claude-sonnet-5-5"
model = %ExAgent.Models.Test{
  script: [
    {:tool_calls, [%ToolCall{tool_name: "get_weather", args: %{"city" => "Madrid", "days" => 1}}]},
    {:tool_calls,
     [%ToolCall{tool_name: "final_result", args: %{"city" => "Madrid", "temp_c" => 21.5}}]}
  ]
}

agent = ExAgent.new(model: model, tools: MyApp.Weather.tools(), output: MyApp.Forecast)
{:ok, result} = ExAgent.run(agent, "What is the weather in Madrid?")
result.output
# => %MyApp.Forecast{city: "Madrid", temp_c: 21.5}
```

The model sees `temp_c` as a number between -100 and 100; an invalid answer goes
back for correction and the final value is a `MyApp.Forecast` struct.
[Tools and output](docs/guides/tools-and-output.md) covers tool results, failures and approval.

## Layers

| Layer | Entry point | Guide |
|---|---|---|
| Run | `ExAgent.run/3`, `ExAgent.run_stream/3` | [Tools and output](docs/guides/tools-and-output.md) |
| Conversation | `ExAgent.Server`, `ExAgent.Conversations` | [Runtime and events](docs/guides/runtime-and-events.md) |
| Persistence and approval | `store:`, `ExAgent.Continuation`, `ExAgent.resume/3` | [Durability and approvals](docs/guides/durability-and-approvals.md) |
| Coordination | `ExAgent.Session`, `ExAgent.Coordination` | [Coordination](docs/guides/coordination.md) |

<!-- MDOC -->

## Documentation and examples

Start at the [documentation home](docs/home.md) or the [guide index](docs/guides/index.md);
[Migration](docs/guides/migration.md) covers 2.x to 3.0, and the
[changelog](https://github.com/akorda-software/exagent/blob/main/docs/changelog.md)
lists every change. The module reference is on
[HexDocs](https://hexdocs.pm/exagent). From a checkout, `mix run examples/demo.exs`
runs offline; the [`examples/`](https://github.com/akorda-software/exagent/tree/main/examples)
directory also covers Server, Sessions, Flow, approvals and evaluations.

## Contributing

Bug reports and pull requests are welcome on
[GitHub](https://github.com/akorda-software/exagent). Include a minimal
public-API example, the package and Elixir/OTP versions and a sanitized error;
keep credentials and application data out of reports. Source changes follow
`AGENTS.md` and pass the offline checks:

```bash
EXAGENT_OFFLINE=1 MIX_ENV=test mix compile --warnings-as-errors
EXAGENT_OFFLINE=1 MIX_ENV=test mix test --warnings-as-errors
```

## License

Copyright (c) 2025 kukapu. Licensed under the MIT License; see [LICENSE](./LICENSE).
