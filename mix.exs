Code.require_file("docs/markdown_formatter.exs", __DIR__)

defmodule ExAgent.MixProject do
  use Mix.Project

  @source_url "https://github.com/akorda-software/exagent"
  @version "3.0.0"

  def project do
    [
      app: :exagent,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      # This separate consumer application is exercised by its own runner.
      deps: deps(),
      aliases: aliases(),
      package: package(),
      description: description(),
      # ex_doc
      name: "ExAgent",
      source_url: @source_url,
      docs: docs()
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp description do
    "A layered agent framework for Elixir: structured output, tool-calling, " <>
      "streaming, stateful supervised agents, multi-agent sessions, durable " <>
      "persistence, compaction/cost/permissions and MCP — powered by the BEAM."
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files:
        ~w(lib priv examples mix.exs README.md usage-rules.md docs/home.md docs/assets docs/site docs/markdown_formatter.exs docs/README.md docs/status.md docs/changelog.md docs/guides docs/architecture/overview.md docs/architecture/design.md LICENSE .formatter.exs)
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {ExAgent.Application, []}
    ]
  end

  defp deps do
    [
      {:igniter, "~> 0.8", optional: true, runtime: false},
      {:req_llm, "~> 1.31.0"},
      # Sign the offline Bedrock qualification requests with ReqLLM's IAM backend.
      {:ex_aws_auth, "~> 1.6", only: :test, optional: true},
      {:req, "~> 0.7.4"},
      {:finch, "~> 0.24"},
      # Decoder floors protect library consumers too; dependency lockfiles do
      # not constrain the applications that depend on a published Hex package.
      {:mint, "~> 1.11"},
      {:hpax, "~> 1.1"},
      {:jason, "~> 1.4"},
      {:jsv, "~> 0.28.0"},
      # JSV also accepts older IDNA versions. Constrain consumer resolution
      # while IDNA is present in the dependency graph (CVE-2026-117678).
      {:idna, "~> 8.0", optional: true},
      {:ecto, "~> 3.14 and >= 3.14.3", optional: true},
      {:oban, "~> 2.24", optional: true},
      {:telemetry, "~> 1.0"},
      # Optional host integrations: the MCP server Plug and Telemetry.Metrics
      # definitions compile only when the application brings these packages.
      {:plug, "~> 1.18", optional: true},
      {:telemetry_metrics, "~> 1.1", optional: true},
      # Instrumentation is opt-in; the application owns its SDK and exporter.
      {:opentelemetry_api, "~> 1.5", optional: true},
      # Keep the optional compile-order edge when a host supplies the SDK.
      {:opentelemetry, "~> 1.7", optional: true, runtime: false},
      {:opentelemetry_api_experimental, "~> 0.6.0", optional: true, runtime: false},
      {:opentelemetry_experimental, "~> 0.6.0", only: :test, runtime: false},
      # Exercise native OTLP locally without adding an exporter to consumers.
      {:opentelemetry_exporter, "~> 1.11.0", only: :test, runtime: false},
      # Oban uses ecto_sql in every environment where the host includes it.
      # The host provides its PostgreSQL Repo and driver.
      {:ecto_sql, "~> 3.12", optional: true},
      {:postgrex, "~> 0.23.0", only: :test},
      {:ex_doc, "~> 0.40.4", only: :dev, runtime: false}
    ]
  end

  defp aliases do
    [
      check: ["compile --warnings-as-errors", "format", "test"]
    ]
  end

  defp docs do
    [
      main: "welcome",
      formatters: ["html", ExAgent.Docs.Markdown, "epub"],
      assets: %{"docs/assets" => "assets", "docs/site" => ""},
      before_closing_head_tag: &docs_head/1,
      before_closing_footer_tag: &docs_footer/1,
      extras: [
        {"docs/home.md", filename: "welcome", title: "Welcome"},
        "docs/guides/getting-started.md",
        "docs/guides/tools-and-output.md",
        "docs/guides/skills.md",
        "docs/guides/models-and-limits.md",
        "docs/guides/runtime-and-events.md",
        "docs/guides/durability-and-approvals.md",
        "docs/guides/memory.md",
        "docs/guides/coordination.md",
        "docs/guides/testing.md",
        "docs/guides/mcp.md",
        "docs/guides/troubleshooting.md",
        "docs/guides/agents.md",
        "README.md",
        {"docs/guides/index.md", filename: "documentation", title: "Documentation index"},
        {"docs/guides/support.md", filename: "status", title: "Supported features and limits"},
        "docs/guides/known-limits.md",
        "docs/guides/migration.md",
        "docs/guides/observability.md",
        {"docs/architecture/overview.md", filename: "architecture"},
        "docs/guides/recipes/continuation-jobs.md",
        "docs/guides/recipes/framework-integrations.md",
        "docs/guides/recipes/coordination-recipes.md",
        "docs/guides/recipes/external-retrieval.md",
        "docs/guides/recipes/mcp-continuation-binding.md",
        "docs/guides/recipes/otlp-isolated-transport.md",
        "docs/guides/recipes/otlp-collector-transport.md",
        "LICENSE"
      ],
      groups_for_extras: [
        "Start here": ["docs/home.md", "docs/guides/getting-started.md", "docs/guides/index.md"],
        "Build with ExAgent": [
          "docs/guides/tools-and-output.md",
          "docs/guides/skills.md",
          "docs/guides/models-and-limits.md",
          "docs/guides/runtime-and-events.md",
          "docs/guides/durability-and-approvals.md",
          "docs/guides/memory.md",
          "docs/guides/coordination.md",
          "docs/guides/testing.md",
          "docs/guides/observability.md",
          "docs/guides/mcp.md",
          "docs/guides/troubleshooting.md"
        ],
        Integrations: [
          "docs/guides/recipes/continuation-jobs.md",
          "docs/guides/recipes/framework-integrations.md",
          "docs/guides/recipes/coordination-recipes.md",
          "docs/guides/recipes/external-retrieval.md",
          "docs/guides/recipes/mcp-continuation-binding.md",
          "docs/guides/recipes/otlp-isolated-transport.md",
          "docs/guides/recipes/otlp-collector-transport.md"
        ],
        Reference: [
          "docs/guides/agents.md",
          "docs/guides/migration.md",
          "README.md",
          "docs/guides/support.md",
          "docs/guides/known-limits.md",
          "LICENSE"
        ],
        Architecture: ~r"docs/architecture/"
      ],
      source_ref: System.get_env("EXAGENT_DOCS_SOURCE_REF", "main"),
      groups_for_docs: [
        "Demand event delivery":
          &(&1.module == ExAgent.Server and &1.kind == :function and
              &1.name in [:attach, :detach, :events_since, :ack_events]),
        "PostgreSQL migrations":
          &(&1.module == ExAgent.Store.Postgres and &1.name in [:migrate, :migration_sql])
      ],
      groups_for_modules: [
        "Agent & Loop": [ExAgent, ExAgent.Result, ExAgent.RunContext, ExAgent.UsageLimits],
        Robustness: [
          ExAgent.Compaction,
          ExAgent.Compaction.Summary,
          ExAgent.Compaction.Memo,
          ExAgent.Compaction.ClearToolResults,
          ExAgent.Permissions,
          ExAgent.Guardrail,
          ExAgent.Judge,
          ExAgent.CostGuard
        ],
        Evaluation: [
          ExAgent.Eval,
          ExAgent.Eval.Case,
          ExAgent.Eval.Evaluator,
          ExAgent.Eval.Result,
          ExAgent.Eval.Report,
          ExAgent.Eval.Scenario,
          ExAgent.Eval.Suite,
          ExAgent.Eval.Online,
          ExAgent.Eval.Online.Durable
        ],
        "Stateful Runtime": [
          ExAgent.Server,
          ExAgent.AgentSupervisor,
          ExAgent.Conversations,
          ExAgent.Conversations.Registry,
          ExAgent.Server.Snapshot,
          ExAgent.Runtime,
          ExAgent.Steering,
          ExAgent.Jobs,
          ExAgent.Jobs.Job,
          ExAgent.Jobs.Durable
        ],
        "Session & Coordination": [
          ExAgent.Session,
          ExAgent.Session.Snapshot,
          ExAgent.Session.StateCodec,
          ExAgent.Session.Participant,
          ExAgent.Session.SharedState,
          ExAgent.Session.TurnPolicy,
          ExAgent.Session.TurnPolicy.RoundRobin,
          ExAgent.Session.TurnPolicy.Initiative,
          ExAgent.Session.TurnPolicy.SupervisorPolicy,
          ExAgent.Coordination,
          ExAgent.Handoff,
          ExAgent.Coordination.Composition,
          ExAgent.Coordination.Flow
        ],
        "Events & PubSub": [
          ExAgent.Event,
          ExAgent.PubSub,
          ExAgent.PubSub.None,
          ExAgent.PubSub.Local,
          ExAgent.PubSub.Phoenix
        ],
        Persistence: [
          ExAgent.Store,
          ExAgent.Store.ETS,
          ExAgent.Store.Postgres,
          ExAgent.Memory,
          ExAgent.Memory.ETS,
          ExAgent.Memory.Postgres
        ],
        "Continuation & Recovery": [
          ExAgent.Continuation,
          ExAgent.Continuation.ApprovalRequest,
          ExAgent.Continuation.DeferredCall,
          ExAgent.CheckpointError
        ],
        "External Tools (MCP)": [
          ExAgent.MCP.Client,
          ExAgent.MCP.Server,
          ExAgent.MCP.Server.Plug,
          ExAgent.MCP.Protocol
        ],
        Messages: [ExAgent.Message, ExAgent.Message.Usage, ExAgent.Message.Citation],
        "Tools & Output": [
          ExAgent.Tool,
          ExAgent.Tool.Content,
          ExAgent.Toolset,
          ExAgent.Tools,
          ExAgent.Tool.Search,
          ExAgent.Tool.Advisor,
          ExAgent.Tool.OutputLimit,
          ExAgent.Tool.RepeatGuard,
          ExAgent.Schema,
          ExAgent.OutputSchema
        ],
        Sandbox: [
          ExAgent.Sandbox,
          ExAgent.Sandbox.Backend,
          ExAgent.Sandbox.Docker,
          ExAgent.Sandbox.Memory
        ],
        Skills: [ExAgent.Skills, ExAgent.Skill, ExAgent.Skills.Gate, ExAgent.Skills.Restore],
        Models: [
          ExAgent.Model,
          ExAgent.ModelSettings,
          ExAgent.ModelRequestParameters,
          ExAgent.ModelProfile
        ],
        Providers: [
          ExAgent.Models.ReqLLM,
          ExAgent.Models.Fallback,
          ExAgent.Models.Test
        ],
        "Capabilities & Telemetry": [ExAgent.Capability, ExAgent.ModelRequest, ExAgent.Telemetry],
        Observability: [
          ExAgent.Observability.OpenTelemetry,
          ExAgent.Observability.ReqLLM,
          ExAgent.Observability.ReqLLM.Maintenance,
          ExAgent.Observability.ReqLLM.Metrics,
          ExAgent.Observability.BoundedProcessor
        ],
        Exceptions: [
          ExAgent.RunError,
          ExAgent.RunPaused,
          ExAgent.RequestError,
          ExAgent.ModelRetry
        ]
      ]
    ]
  end

  defp docs_head(:html), do: ~s(<link rel="stylesheet" href="assets/exagent.css" />)
  defp docs_head(_format), do: ""

  defp docs_footer(:html),
    do:
      ~s(<p class="exagent-release-note">ExAgent v#{@version} · <a href="status.html">Supported features and limits</a> · <a href="llms.txt">View llms.txt</a></p>)
end
