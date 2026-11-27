import Config

# This package ships no configuration: config/ is not in the Hex package and
# only sets up the endpoint that its own tests render the page through.
config :phoenix, :json_library, Jason

if config_env() == :test do
  config :exagent_dashboard, ExAgent.DashboardTest.Endpoint,
    url: [host: "localhost"],
    secret_key_base: String.duplicate("exagent-dashboard-test-secret-", 3),
    live_view: [signing_salt: "exagent-dashboard"],
    render_errors: [formats: [html: ExAgent.DashboardTest.ErrorHTML], layout: false],
    server: false

  inspector_store = [
    scope: {ExAgent.DashboardTest.InspectorFixture, :scope, []},
    namespaces: {ExAgent.DashboardTest.InspectorFixture, :namespaces, []}
  ]

  inspector = [inspector: true, conversations: inspector_store, continuations: inspector_store]
  redactor = {:redact, {ExAgent.DashboardTest.InspectorFixture, :redact, []}}

  actions = [
    authorize: {ExAgent.DashboardTest.InspectorFixture, :authorize, []},
    fork: true,
    export: [
      target: {ExAgent.DashboardTest.InspectorFixture, :capture_target, []},
      redact: {ExAgent.DashboardTest.InspectorFixture, :capture_redact, []}
    ]
  ]

  config :exagent_dashboard, :pages,
    runs: [
      spend_budget: {ExAgent.DashboardTest, :budget, []},
      continuations: [
        scope: {ExAgent.DashboardTest.Continuations, :scope, []},
        namespaces: {ExAgent.DashboardTest.Continuations, :namespaces, []},
        limit: 2
      ]
    ],
    saved: [
      content:
        {:redact, {ExAgent.DashboardTest.Redactor, :redact, ["synthetic-redactor-option"]}},
      conversations: [
        scope: {ExAgent.DashboardTest.HeaderStore, :scope, []},
        namespaces: {ExAgent.DashboardTest.HeaderStore, :namespaces, []},
        limit: 2
      ]
    ],
    scoped: [
      conversations: [
        scope: {ExAgent.DashboardTest.Inventory, :scope, []},
        namespaces: {ExAgent.DashboardTest.Inventory, :namespaces, []},
        limit: 1
      ],
      continuations: [
        scope: {ExAgent.DashboardTest.Inventory, :scope, []},
        namespaces: {ExAgent.DashboardTest.Inventory, :namespaces, []},
        limit: 1
      ]
    ],
    raising_redactor: [
      content: {:redact, {ExAgent.DashboardTest.Redactor, :raise_on_args, []}}
    ],
    inspector: inspector,
    inspector_redacted: [content: redactor] ++ inspector,
    inspector_actions: [inspector_actions: actions] ++ inspector,
    inspector_disabled: [content: redactor, conversations: inspector_store]

  # LiveDashboard's own table forms have no id.
  config :phoenix_live_view, :test_warnings, missing_form_id: :ignore
  config :logger, level: :warning
  config :req_llm, load_dotenv: false
end
