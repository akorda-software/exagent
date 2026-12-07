# Explicit documentation acceptance, using already compiled checkout BEAMs only:
#   EXAGENT_OFFLINE=1 elixir -pa '_build/test/lib/*/ebin' test/support/documentation_probe.exs
# Run in a disposable VM. No Mix/install, host config writes, external
# models, Repo, MCP process or network exporter. Source blocks are selected by
# exact heading and ordinal; missing/ambiguous selections fail, never skip.
# Provider strings alone become deterministic fixture variables. Application
# callbacks are imported in a trusted prolog. External setup recipes have
# syntax-only gates. Migration SQL and MCP launch examples execute in the
# adapter tests. Diagnostics fail acceptance.

unless System.get_env("EXAGENT_OFFLINE") == "1", do: raise("set EXAGENT_OFFLINE=1")
# Plain elixir does not load config/test.exs. Keep the disposable VM off .env.
Application.put_env(:req_llm, :load_dotenv, false)
{:ok, _} = Application.ensure_all_started(:exagent)

IO.inspect(%{elixir: System.version(), otp: to_string(:erlang.system_info(:otp_release))},
  label: "RUNTIME"
)

for module <- [
      ExAgent,
      ExAgent.Tools,
      ExAgent.OutputSchema,
      ExAgent.Session,
      ExAgent.Observability.OpenTelemetry
    ] do
  Code.ensure_loaded!(module)

  IO.puts(
    "BEAM #{inspect(module)} #{:code.which(module)} md5=#{Base.encode16(module.module_info(:md5), case: :lower)}"
  )
end

ExUnit.start(seed: 0, timeout: 15_000)

defmodule DocumentationProbe do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  import ExAgent.Test.DocumentationSnippet, only: [block: 2, block: 3]
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Test.DocumentationSnippet
  require Record
  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

  @root Path.expand("../..", __DIR__)
  @migration_guide "docs/guides/migration.md"
  Code.require_file(Path.join(@root, "docs/markdown_formatter.exs"))

  defmodule Callbacks do
    def deliver_validated_output(output), do: {:delivered, output}
    def record_failure(reason, partial), do: {:recorded, reason, partial}
  end

  # A native processor with an in-memory mailbox sink. This is an SDK fixture,
  # not BoundedProcessor/OTLP acceptance and not a replacement tracing API.
  defmodule SpanSink do
    def on_start(_context, span, _owner), do: span

    def on_end(span, owner) do
      send(owner, {:documentation_span, span})
      true
    end

    def force_flush(_owner), do: :ok
  end

  test "Markdown formatter rebases navigation while preserving literal code and external URLs" do
    source = Path.join(@root, "docs/guides/agents.md")

    sources = %{
      Path.join(@root, "docs/status.md") => "status.md",
      Path.join(@root, "docs/README.md") => "documentation.md"
    }

    input = """
    [Status](../status.md#support) and [`map`](../README.md).
    [`map`]: ../README.md
    <a href="ExAgent.html#run/3">API</a>
    Literal `[Status](../status.md)` stays intact.
    [External](https://example.invalid/../status.md) and [here](#support).
    ```elixir
    "[Status](../status.md)"
    ```
    ~~~~text
    [Status](../status.md)
    ~~~~
    """

    output = ExAgent.Docs.Markdown.rebase(input, source, sources, MapSet.new(["ExAgent.html"]))
    assert output =~ "[Status](status.md#support) and [`map`](documentation.md)."
    assert output =~ "[`map`]: documentation.md"
    assert output =~ ~s(<a href="ExAgent.md#run/3">API</a>)
    assert output =~ "Literal `[Status](../status.md)` stays intact."
    assert output =~ "[External](https://example.invalid/../status.md) and [here](#support)."
    assert output =~ "```elixir\n\"[Status](../status.md)\"\n```"
    assert output =~ "~~~~text\n[Status](../status.md)\n~~~~"
  end

  test "installation examples use the dependency constraint for this release" do
    expected = "~> #{Application.spec(:exagent, :vsn)}"

    for {file, heading} <- [
          {"README.md", "## Installation"},
          {"docs/guides/getting-started.md", "## Install ExAgent"}
        ] do
      code = block(file, heading).code

      assert Regex.scan(~r/\{\s*:exagent,\s*"([^"]+)"\s*\}/, code, capture: :all_but_first) == [
               [expected]
             ],
             "#{file} #{heading} must install exagent with #{expected}"
    end
  end

  test "runtime and tool references in the guides and skills resolve to exports" do
    guides =
      ~w(usage-rules.md docs/guides/runtime-and-events.md docs/guides/durability-and-approvals.md
         docs/guides/tools-and-output.md docs/guides/memory.md)
      |> Enum.map(&Path.join(@root, &1))

    skills = Path.wildcard(Path.join(@root, "usage-rules/skills/*/SKILL.md"))
    assert skills != []

    qualified =
      ~r/`(ExAgent(?:\.[A-Z]\w*)*|AgentSupervisor|Server|Conversations|Jobs(?:\.Durable)?|Memory|Tool)\.([a-z_]\w*[!?]?)\/(\d+)`/

    for file <- guides ++ skills do
      source = File.read!(file)

      for [reference, name, function, arity] <- Regex.scan(qualified, source) do
        module =
          if String.starts_with?(name, "ExAgent"),
            do: Module.concat([name]),
            else: Module.concat(ExAgent, name)

        assert_exported!(module, function, arity, file, reference)
      end

      if Path.basename(Path.dirname(file)) == "exagent-server" do
        for [reference, function, arity] <- Regex.scan(~r/`([a-z_]\w*[!?]?)\/(\d+)`/, source) do
          assert_exported!(ExAgent.Server, function, arity, file, reference)
        end
      end
    end
  end

  test "run-agent skill names actual model settings" do
    file = "usage-rules/skills/exagent-run-agent/SKILL.md"
    source = File.read!(Path.join(@root, file))
    assert [_, settings] = Regex.run(~r/model_settings: \[([^\]]+)\]/, source)

    keys = Regex.scan(~r/\b([a-z_]\w*):/, settings, capture: :all_but_first)
    fields = %ExAgent.ModelSettings{} |> Map.from_struct() |> Map.keys() |> Enum.map(&to_string/1)
    assert keys != [], "#{file} needs a model settings example"

    for [key] <- keys do
      assert key in fields, "#{file} cites unknown model setting #{key}"
    end
  end

  test "custom Stores see snapshot codecs and C7 operators see the diagnostic read" do
    for {module, internal, public} <- [
          {ExAgent.Store,
           [
             {:function, :load_record, 3},
             {:function, :transition, 5},
             {:callback, :load_record, 2},
             {:callback, :transition, 4}
           ], [{:callback, :save_agent_snapshot, 2}, {:callback, :load_session_snapshot, 2}]},
          {ExAgent.Session.Snapshot, [{:function, :new, 1}, {:function, :restore, 3}],
           for(name <- [:serialize, :deserialize], do: {:function, name, 1})},
          {ExAgent.Server.Snapshot, [{:function, :from_map, 1}],
           for(name <- [:serialize, :deserialize], do: {:function, name, 1})},
          {ExAgent.Continuation, [], [{:function, :get, 3}]},
          {ExAgent.Server, [], [{:function, :ack_events, 4}]}
        ] do
      assert {:docs_v1, _, :elixir, _, %{"en" => moduledoc}, _, entries} = Code.fetch_docs(module)
      docs = Map.new(entries, fn {key, _, _, doc, _} -> {key, doc} end)

      for key <- internal, do: assert(docs[key] == :hidden, "#{inspect(module)} #{inspect(key)}")
      for key <- public, do: assert(is_map(docs[key]), "#{inspect(module)} #{inspect(key)}")
      if module == ExAgent.Store, do: assert(moduledoc =~ "ExAgent.Continuation.get/3")
    end

    rules = File.read!(Path.join(@root, "usage-rules.md"))
    assert rules =~ "Server.ack_events/4"
    assert rules =~ "mix exagent.upgrade"
    assert rules =~ "ExAgent.Migration"
    assert rules =~ "Unified version 1"
    assert rules =~ "includes C7 run headers, keyed turn receipts, segmented snapshots"
    assert rules =~ "pending timer index, Budget attribution and thresholds"
    refute rules =~ "Store migration"
  end

  test "welcome and getting-started preserve results and stateful model progress" do
    {"a test response", _, diagnostics} =
      evaluate(block("docs/home.md", "## A small, working beginning"))

    clean!(diagnostics)

    readme = block("README.md", "## Quick start")
    assert length(String.split(String.trim(readme.code), "\n")) <= 10
    assert readme.code == block("docs/guides/getting-started.md", "## Run your first agent").code

    {%{output: "a test response", status: :succeeded, requests: 1}, _, diagnostics} =
      evaluate(readme)

    clean!(diagnostics)

    {%{output: "a test response", status: :succeeded, requests: 1}, bindings, diagnostics} =
      evaluate(block("docs/guides/getting-started.md", "## Run your first agent"))

    clean!(diagnostics)
    agent = Keyword.fetch!(bindings, :agent)

    {"second", bindings, diagnostics} =
      evaluate(block("docs/guides/getting-started.md", "## Keep a conversation"),
        agent: %{agent | model: %TestModel{script: ["first", "second"]}}
      )

    assert Keyword.fetch!(bindings, :second).model.index == 2
    clean!(diagnostics)

    {{:answer, "a test response"}, _, diagnostics} =
      evaluate(block("docs/guides/getting-started.md", "## Handle success and failure"),
        agent: agent
      )

    clean!(diagnostics)
  end

  test "inbox guide removes self-grants even for reviewers from the permitted domain" do
    snippet =
      block("docs/guides/getting-started.md", "### Require an independent reviewer")
      |> replace!(":my_app", ":exagent_doc_review")

    prolog = """
    defmodule DocumentationReviewGrants do
      def for_scope(scope), do: grants(scope)

      defp principal(%{user: %{id: id}}) when is_binary(id) or is_integer(id),
        do: "user/" <> to_string(id)

      defp principal(_), do: nil

    """

    {{:module, policy, _, _}, _, diagnostics} =
      evaluate(%{snippet | code: snippet.code <> "end\n"}, [], prolog)

    clean!(diagnostics)

    own = ["user/17", {RefundWorker, "user/17"}, {RefundWorker, "user/17", JobsOban}]

    Application.put_env(:exagent_doc_review, :exagent_review_namespaces, %{
      "user/17" => own ++ ["user/80"],
      "user/42" => own
    })

    on_exit(fn -> Application.delete_env(:exagent_doc_review, :exagent_review_namespaces) end)

    assert policy.for_scope(%{
             user: %{id: 17, email: "requester@audit.example"}
           }) == ["user/80"]

    assert policy.for_scope(%{
             user: %{id: 42, email: "lead@audit.example"}
           }) == own

    assert policy.for_scope(%{
             user: %{id: 42, email: "lead@audit.example.com"}
           }) == []
  end

  test "tools skill registers a unary callback with a required argument" do
    snippet =
      block("usage-rules/skills/exagent-tools/SKILL.md", "# Define tools and return typed output")

    {%ExAgent.Tool{takes_ctx: false} = tool, _, diagnostics} =
      evaluate(snippet)

    clean!(diagnostics)

    args = %{"sku" => "a-17"}
    assert {:ok, ^args} = ExAgent.Tool.validate_args(tool, args)
    assert {:error, [_ | _]} = ExAgent.Tool.validate_args(tool, %{})
    assert tool.call.(args) == "A-17"
  end

  test "all 12 coding-agent skills execute their canonical complete snippets offline" do
    skills =
      @root
      |> Path.join("usage-rules/skills/*/SKILL.md")
      |> Path.wildcard()
      |> Enum.sort()

    assert length(skills) == 12

    for file <- skills do
      rel = Path.relative_to(file, @root)
      snippet = block(rel, "## Canonical complete snippet")
      {_value, _bindings, diagnostics} = evaluate(snippet)
      clean!(diagnostics)
    end
  end

  test "mental model guide Stage 1 and Stage 3 approval resume execute cleanly" do
    defs = block("docs/guides/mental-model.md", "### Define your tools and typed output once")
    {_, _, diagnostics} = evaluate(defs)
    clean!(diagnostics)

    alias ExAgent.Store

    {:ok, _} = Store.ETS.start_link(name: MentalModelProbeStore)

    on_exit(fn ->
      if pid = Process.whereis(MentalModelProbeStore), do: GenServer.stop(pid)
    end)

    store = Store.scoped({Store.ETS, MentalModelProbeStore}, "mental-model-probe")

    codec = %{
      dump: fn %TestModel{index: idx} -> {:ok, %{"index" => idx}} end,
      load: fn %TestModel{} = model, %{"index" => idx} -> {:ok, %{model | index: idx}} end
    }

    continuation_config = %{
      store: store,
      id: "order-1042",
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 30_000,
      definition: %{"id" => "refund", "version" => "1"},
      policy: %{"id" => "refund", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: codec
    }

    stage1_model = %TestModel{
      script: [
        {:tool_calls, [call("lookup_order", %{"order_id" => "1042"})]},
        {:tool_calls,
         [
           call("final_result", %{
             "order_id" => "1042",
             "action" => "escalated",
             "summary" => "Checked"
           })
         ]}
      ]
    }

    billing_tools = Module.concat(MyApp, BillingTools)
    refund_summary = Module.concat(MyApp, RefundSummary)

    refund_agent =
      ExAgent.new(
        name: "refund_assistant",
        model: stage1_model,
        instructions: "Verify before refunding.",
        tools: apply(billing_tools, :tools, []),
        output: refund_summary,
        usage_limits: %ExAgent.UsageLimits{request_limit: 5, tool_calls_limit: 4}
      )

    stage1 =
      block(
        "docs/guides/mental-model.md",
        "### Stage 1: Stateless one-shot run (scripts & Oban workers)"
      )

    {_, stage1_bindings, diagnostics} = evaluate(stage1, refund_agent: refund_agent)
    assert Keyword.fetch!(stage1_bindings, :action) == "escalated"
    clean!(diagnostics)

    stage3_model = %TestModel{
      script: [
        {:tool_calls, [call("issue_refund", %{"order_id" => "1042", "amount_cents" => 4_500})]},
        {:tool_calls,
         [
           call("final_result", %{
             "order_id" => "1042",
             "action" => "refunded",
             "summary" => "Refunded"
           })
         ]}
      ]
    }

    stage3 =
      block(
        "docs/guides/mental-model.md",
        "### Stage 3: Crash-safe human approval (PostgreSQL durability)"
      )
      |> replace!("&MyApp.Approvals.authorize/3", "fn actor, _op, _target -> {:ok, actor} end")

    {{:ok, %{status: :succeeded, output: output}}, _, diagnostics} =
      evaluate(stage3,
        refund_agent: %{refund_agent | model: stage3_model},
        continuation_config: continuation_config,
        store: store,
        current_manager: "manager-1"
      )

    assert output.action == "refunded"
    clean!(diagnostics)
  end

  test "coordination Flow manifest example and testing streaming-failure example run cleanly" do
    {["doc-17", "doc-03"], _, diagnostics} =
      evaluate(block("docs/guides/coordination.md", "### Run a Flow over a manifest"))

    if pid = Process.whereis(DocumentReviewStore), do: GenServer.stop(pid)
    clean!(diagnostics)

    {%{output: nil, usage_status: :unknown}, _, diagnostics} =
      evaluate(block("docs/guides/testing.md", "## Script a streaming failure"))

    clean!(diagnostics)
  end

  test "task-guide tool and output examples execute the actual derived schemas" do
    {[_tool], _, diagnostics} =
      evaluate(block("docs/guides/tools-and-output.md", "## Define a tool"))

    clean!(diagnostics)

    {%{output: "3 kilometres is 3000 metres.", requests: 2, tools: 1}, bindings, diagnostics} =
      evaluate(block("docs/guides/tools-and-output.md", "## Exercise the whole tool loop"))

    assert [%Part.ToolReturn{status: :succeeded, content: 3000}] =
             returns(Keyword.fetch!(bindings, :result))

    clean!(diagnostics)

    {3000, bindings, diagnostics} =
      evaluate(block("docs/guides/tools-and-output.md", "## Return an Ecto struct"))

    assert Keyword.fetch!(bindings, :result).output.__struct__ == DocumentationDistance
    clean!(diagnostics)
  end

  test "output guide previews the compact schema and repairs the test model's reply" do
    {%{schema: schema, repairs: repairs}, bindings, diagnostics} =
      evaluate(
        block(
          "docs/guides/tools-and-output.md",
          "## Compact prompted schemas and lenient output repair"
        )
      )

    assert schema =~ "amount: number, // Net amount before tax, >= 0"
    assert schema =~ "supplier: string, // Issuer name, not the recipient"

    assert %ExAgent.Result{
             output: %{
               __struct__: DraftSummary,
               amount: 120.5,
               status: :approved,
               supplier: "Acme Fictional SL"
             },
             request_count: 1,
             output_repair: %{kinds: ^repairs, repair_version: 1}
           } = Keyword.fetch!(bindings, :result)

    assert repairs == [
             :markdown_fence,
             :surrounding_text,
             :comments,
             :trailing_comma,
             :string_to_number,
             :enum_normalization
           ]

    clean!(diagnostics)
  end

  test "output guide selects the named branch of a prompted union" do
    {{:ok,
      %ExAgent.Result{
        output: %{"supplier" => "Acme", "amount" => 42.0},
        output_name: "draft_summary"
      }}, _, diagnostics} =
      evaluate(
        block("docs/guides/tools-and-output.md", "### Select a typed union in prompted mode")
      )

    clean!(diagnostics)
  end

  test "model guide resolves configuration without requests and bounds the local run" do
    tool =
      ExAgent.Tool.new(
        name: "noop",
        parameters_json_schema: %{"type" => "object"},
        call: fn _ctx, _args -> "ok" end
      )

    {agent, _, diagnostics} =
      evaluate(
        block("docs/guides/models-and-limits.md", "## Connect a catalogue model in one line"),
        tools: [tool]
      )

    assert %ExAgent.Models.ReqLLM{
             profile: :anthropic_messages_v1,
             credentials: :environment,
             api_key: nil
           } = agent.model

    clean!(diagnostics)

    # The catalogue declares Responses for gpt-4o-mini; the explicit map, Chat.
    for {heading, profile} <- [
          {"## Resolve a model with instance credentials", :openai_responses_v1},
          {"## Configure an explicit endpoint", :chat_tools_v1}
        ] do
      snippet = block("docs/guides/models-and-limits.md", heading)

      snippet =
        replace!(snippet, ~s|System.fetch_env!("OPENAI_API_KEY")|, ~s("synthetic-doc-key"))

      {_, bindings, diagnostics} = evaluate(snippet)
      model = Keyword.fetch!(bindings, :model)
      assert ExAgent.Model.model_name(model) == "gpt-4o-mini"
      assert model.profile == profile
      clean!(diagnostics)
    end

    snippet =
      block("docs/guides/models-and-limits.md", "### Copy a tested gateway configuration")
      |> replace!(~s|System.fetch_env!("OPENROUTER_API_KEY")|, ~s("synthetic-doc-key"))

    {model, _, diagnostics} = evaluate(snippet)
    profile = ExAgent.Model.profile(model)
    assert profile.supports_tools and profile.supports_json_schema_output
    assert %{profile: :chat_tools_v1, reasoning_mode: :disabled} = model
    clean!(diagnostics)

    {1, bindings, diagnostics} =
      evaluate(block("docs/guides/models-and-limits.md", "## Bound requests and tool calls"))

    assert Keyword.fetch!(bindings, :agent).usage_limits.request_limit == 3
    clean!(diagnostics)
  end

  test "model guide reads a verified citation range from the accepted answer" do
    {"The report", _, diagnostics} =
      evaluate(block("docs/guides/models-and-limits.md", "## Read citations from a response"))

    clean!(diagnostics)
  end

  test "model guide attaches Base64 under the history limit" do
    snippet = block("docs/guides/models-and-limits.md", "## Send images and documents")
    png = String.duplicate("synthetic attachment", 500)
    pdf = "%PDF-1.4 sample"
    agent = ExAgent.new(model: %TestModel{}, max_payload_bytes: 8_192, max_history_bytes: 65_536)

    {{:ok, %{request_count: 1}}, _, diagnostics} =
      evaluate(snippet, agent: agent, png: png, pdf: pdf)

    clean!(diagnostics)

    agent = %{agent | max_history_bytes: 8_192}
    {outcome, _, diagnostics} = evaluate(snippet, agent: agent, png: png, pdf: pdf)

    assert {:error,
            %ExAgent.RunError{
              reason: {:retention_limit_exceeded, %{boundary: :input, bytes: size, limit: 8_192}},
              partial: %{request_count: 0}
            }} = outcome

    assert size > byte_size(png)
    clean!(diagnostics)
  end

  test "model guide reports qualified usage and keeps a shared name unresolved" do
    {usage, _, diagnostics} =
      evaluate(block("docs/guides/models-and-limits.md", "### Qualify usage in an adapter"))

    assert %{
             requests: 1,
             tokens: %{
               quality: "normalized",
               input: {120, "available"},
               output: {nil, "unavailable"}
             },
             cost_cents: nil,
             known_subtotal_cents: 0.25
           } = usage

    clean!(diagnostics)

    model = fn provider, id -> ExAgent.Models.ReqLLM.new(model: %{provider: provider, id: id}) end
    primary = model.(:openai, "shared-model")

    reply =
      ExAgent.Message.new_response([%Part.Text{content: "Answer."}],
        model_name: "shared-model",
        finish_reason: :stop
      )

    {:ok, result} = ExAgent.run(ExAgent.new(model: %TestModel{script: [reply]}), "Read")
    snippet = block("docs/guides/models-and-limits.md", "### Report the answering route")

    for {id, expected} <- [
          {"shared-model", %{route: :unknown, model: "shared-model"}},
          {"backup-model", %{route: "primary", provider: "openai", model: "shared-model"}}
        ] do
      {report, _, diagnostics} =
        evaluate(snippet, primary: primary, backup: model.(:anthropic, id), result: result)

      assert %{answers: [^expected], total_cents: nil, known_subtotal_cents: nil} = report
      clean!(diagnostics)
    end
  end

  test "model guide retains the last ordinary step's tool return on exhaustion" do
    {partial, _, diagnostics} =
      evaluate(block("docs/guides/models-and-limits.md", "## Finish at the step limit"))

    assert %{tool_calls: 1, request_count: 1} = partial
    assert [%Part.ToolReturn{status: :succeeded, content: "Found."}] = returns(partial)
    clean!(diagnostics)
  end

  test "output guide retries a wrong UTF-8 citation range against the original" do
    {result, _, diagnostics} =
      evaluate(block("docs/guides/tools-and-output.md", "### Verify a document citation"))

    assert %{
             request_count: 2,
             output: %{"citation" => %{"start_byte" => first, "quote" => quote}}
           } = result

    assert first == byte_size("Página 2. ")
    assert quote == "The permit expires in June."
    assert [] = ExAgent.Result.citations(result)
    assert Enum.any?(ExAgent.Message.parts(result.messages), &match?(%Part.Retry{}, &1))
    clean!(diagnostics)
  end

  test "output guide overrides one run and keeps the base agent's text output" do
    profile = %{
      ExAgent.Model.profile(%TestModel{})
      | supports_json_schema_output: true,
        strict_output_modes: [:native, :tool]
    }

    model = %TestModel{
      profile: profile,
      script: [
        fn _, params ->
          case params do
            %{output_mode: :native, output_strict: true} ->
              ~s({"category":"billing","priority":2,"summary":"An invoice"})

            %{output_mode: :text, output_strict: false} ->
              "An invoice."
          end
        end
      ]
    }

    snippet =
      block("docs/guides/tools-and-output.md", "### Override output per run or Server turn")
      |> replace!(~s("openai:gpt-6-luna"), "model")
      |> replace!("MyApp.Invoice", "ExAgent.Test.Ticket")

    {_, bindings, diagnostics} = evaluate(snippet, model: model, ticket: "Read the invoice.")

    assert %{output: %ExAgent.Test.Ticket{category: "billing", priority: 2}} =
             bindings[:structured]

    assert %{output: "An invoice."} = bindings[:summary]
    clean!(diagnostics)
  end

  test "output guide admits a strict function tool definition on the Responses profile" do
    snippet =
      block("docs/guides/tools-and-output.md", "### Require strict function tools")
      |> replace!("MyApp.Tools.tools()", "ExAgent.Test.StrictFunctionTools.pair()")

    {agent, _, diagnostics} = evaluate(snippet)
    assert %ExAgent{strict_tools: true, model: %{profile: :openai_responses_v1}} = agent
    assert {:ok, %{strict_tools: true, tools: [_, _]}} = ExAgent.preview_request(agent, "Read")
    clean!(diagnostics)
  end

  test "coordination and runtime guides complete a multimodal delegation and Plan" do
    {plan, bindings, diagnostics} =
      evaluate(
        block("docs/guides/coordination.md", "### Delegate an attachment and track it in Plan")
      )

    assert [%{"id" => "chart", "status" => "completed"}] = plan
    events = Keyword.fetch!(bindings, :events)
    assert {:result, %{run_id: root, request_count: 5}} = List.last(events)

    assert [%{parent_run_id: ^root, root_run_id: ^root}] =
             for({:child, lineage, {:run_started, _}} <- events, do: lineage)

    refute Enum.any?(events, &match?({:child, _, {type, _}} when type in [:result, :error], &1))
    clean!(diagnostics)

    assert [ref] =
             for(
               {:tool_call_finished, %{call_ref: ref, return: %{tool_name: "inspect_chart"}}} <-
                 events,
               do: ref
             )

    {%{^ref => :succeeded}, _, diagnostics} =
      evaluate(block("docs/guides/runtime-and-events.md", "### Track a delegation in the stream"),
        events: events
      )

    clean!(diagnostics)
  end

  test "the delegation reducer retains two invocations with the same provider ID" do
    tool = ExAgent.Tool.new(name: "inspect_chart", takes_ctx: false, call: fn _ -> "checked" end)
    call = %Part.ToolCall{tool_name: tool.name, tool_call_id: "provider-id", args: %{}}
    model = %TestModel{script: [{:tool_calls, [call]}, {:tool_calls, [call]}, "done"]}
    agent = ExAgent.new(model: model, tools: [tool])
    events = Enum.to_list(ExAgent.run_stream(agent, "Inspect twice."))

    assert ["call_v2_" <> _ = first, "call_v2_" <> _ = second] =
             for(
               {:tool_call_finished, %{call_ref: ref, return: %{tool_call_id: "provider-id"}}} <-
                 events,
               do: ref
             )

    refute first == second

    {calls, _, diagnostics} =
      evaluate(block("docs/guides/runtime-and-events.md", "### Track a delegation in the stream"),
        events: events
      )

    assert calls == %{first => :succeeded, second => :succeeded}
    clean!(diagnostics)
  end

  test "runtime guide subscribes before admission and consumes a terminal stream once" do
    {%{first: "a test response", second: "a test response"}, bindings, diagnostics} =
      evaluate(block("docs/guides/runtime-and-events.md", "## Start a conversation"))

    clean!(diagnostics)
    server = Keyword.fetch!(bindings, :server)

    try do
      {{:run_finished, %{output: "a test response"}}, _, diagnostics} =
        evaluate(
          block(
            "docs/guides/runtime-and-events.md",
            "## Subscribe before asynchronous admission"
          ),
          server: server
        )

      clean!(diagnostics)
      assert_received {:exagent_event, %ExAgent.Event{type: :text_delta}}
    after
      ExAgent.AgentSupervisor.stop_agent(server)
    end

    snippet = block("docs/guides/runtime-and-events.md", "## Stream a one-shot run")

    printed =
      capture_io(fn ->
        {{:result, %{output: "Hello from Elixir", request_count: 1}}, _, diagnostics} =
          evaluate(snippet)

        clean!(diagnostics)
      end)

    assert printed == "Hello from Elixir"
  end

  test "runtime guide reads a bounded conversation batch on demand" do
    {{:ok, %{items: [%ExAgent.Event{type: :run_started} | _] = items}}, bindings, diagnostics} =
      evaluate(
        block("docs/guides/runtime-and-events.md", "### Read conversation events on demand")
      )

    GenServer.stop(Keyword.fetch!(bindings, :server))
    clean!(diagnostics)
    assert length(items) <= 64
    assert :erlang.external_size(items) <= 262_144
  end

  test "runtime guide builds background and query tools for one Jobs process" do
    {agent, bindings, diagnostics} =
      evaluate(block("docs/guides/runtime-and-events.md", "## Run work in the background"),
        namespace: "support",
        conversation_id: "ticket-42",
        research_agent: ExAgent.new(model: "test"),
        model: "test"
      )

    assert %{id: MyApp.SupportJobs, start: {ExAgent.Jobs, :start_link, [options]}} =
             Keyword.fetch!(bindings, :jobs_child)

    assert options == [name: MyApp.SupportJobs, namespace: "support"]
    assert Enum.map(agent.tools, & &1.name) == ~w(research crawl job_status wait_job cancel_job)
    clean!(diagnostics)
  end

  test "checkpoint guide confirms data under the documented namespace" do
    {"a test response", bindings, diagnostics} =
      evaluate(
        block("docs/guides/durability-and-approvals.md", "## Add a conversation checkpoint")
      )

    server = Keyword.fetch!(bindings, :server)
    store = ExAgent.Store.scoped(:ets, "docs-workspace")

    try do
      assert {:ok, _} = ExAgent.Store.load_agent_snapshot(store, "docs-checkpoint")
      clean!(diagnostics)
    after
      ExAgent.AgentSupervisor.stop_agent(server)
      ExAgent.Store.delete_agent_snapshot(store, "docs-checkpoint")
    end
  end

  test "coordination guide delegates in scope and passes the shared-state turn" do
    {"Summary received.", bindings, diagnostics} =
      evaluate(block("docs/guides/coordination.md", "## Delegate inside the parent's scope"))

    result = Keyword.fetch!(bindings, :result)
    assert [%Part.ToolReturn{status: :succeeded, content: "A concise summary."}] = returns(result)
    assert result.usage.input_tokens == 3
    clean!(diagnostics)

    {["Draft ready"], bindings, diagnostics} =
      evaluate(block("docs/guides/coordination.md", "## Give shared state one writer"))

    session = Keyword.fetch!(bindings, :session)

    try do
      assert {:ok, %{notes: ["Draft ready"]}} = ExAgent.Session.read_state(session)
      clean!(diagnostics)
    after
      GenServer.stop(session)
    end
  end

  test "coordination guide builds one closed router and calls a selected specialist" do
    snippet =
      block(
        "docs/guides/coordination.md",
        "### Subagent catalogs, bounded transcripts, and depth limits"
      )

    cases = [
      billing_agent: ExAgent.new(model: %TestModel{script: ["Invoice paid."]}),
      support_agent: ExAgent.new(model: %TestModel{script: ["Issue resolved."]}),
      model: %TestModel{
        script: [
          {:tool_calls,
           [call("delegate_specialist", %{"agent" => "support", "prompt" => "Debug"})]},
          "Specialist finished."
        ]
      }
    ]

    {coordinator, _, diagnostics} = evaluate(snippet, cases)
    assert [%{name: "delegate_specialist", parameters_json_schema: schema}] = coordinator.tools

    assert %{
             "additionalProperties" => false,
             "required" => ["agent", "prompt"],
             "properties" => %{"agent" => %{"enum" => ["billing", "support"]}}
           } = schema

    assert {:ok, %{output: "Specialist finished."} = result} = ExAgent.run(coordinator, "Debug")
    assert [%Part.ToolReturn{status: :succeeded, content: "Issue resolved."}] = returns(result)
    clean!(diagnostics)
  end

  test "testing guide executes its actual ExUnit example assertions" do
    {_, _, diagnostics} =
      evaluate(block("docs/guides/testing.md", "## Assert on the public result"))

    clean!(diagnostics)
    assert Code.ensure_loaded?(DocumentationAgentTest)
    apply(DocumentationAgentTest, :"test returns the validated final output", [%{}])
  end

  test "testing guide checks stable prompt prefixes across runs and tool steps" do
    {_, _, diagnostics} =
      evaluate(block("docs/guides/testing.md", "## Verify prompt-cache prefix stability"))

    clean!(diagnostics)

    assert :ok =
             apply(
               PrefixStabilityTest,
               :"test instructions and multi-step history preserve the prompt prefix",
               [%{}]
             )
  end

  test "testing guide reflects on a training case and accepts an edit on the holdout" do
    snippet =
      block("docs/guides/testing.md", "## Optimize prompts and tool descriptions")
      |> replace!(~s("openai:gpt-6-luna"), "reflection_model")

    improved = "Confirm the order status."
    usage = Usage.with_cost(%Usage{input_tokens: 1, output_tokens: 1}, 0.1, "req_llm")
    lookup = ExAgent.Tool.new(name: "lookup_order", call: fn _, _ -> "shipped" end)

    target = fn messages, params ->
      prompt_updated? = %Part.System{content: improved} in ExAgent.Message.parts(messages)
      tool_updated? = Enum.any?(params.function_tools, &(&1.description == improved))
      if prompt_updated? or tool_updated?, do: "shipped", else: "unknown"
    end

    agent =
      ExAgent.new(
        model: %TestModel{script: [target], usage: usage},
        instructions: "Handle the order request.",
        tools: [lookup],
        output_checks: [
          confirmed:
            {:pure, fn output -> if output == "shipped", do: :ok, else: {:fail, "Unknown"} end}
        ]
      )

    reflection = Jason.encode!(%{proposed_text: improved, rationale: "Be explicit."})

    {_, bindings, diagnostics} =
      evaluate(snippet,
        agent: agent,
        train_cases: [ExAgent.Eval.Case.new("train", "Order 12", expected: "shipped")],
        validation_cases: [ExAgent.Eval.Case.new("holdout", "Order 43", expected: "shipped")],
        reflection_model: %TestModel{script: [reflection], usage: usage}
      )

    assert %ExAgent.Optimize.Result{
             stop_reason: :perfect_score,
             diff: [%{after: ^improved}],
             baseline_report: %{summary: %{pass_rate: +0.0}},
             best_report: %{summary: %{pass_rate: 1.0}}
           } = bindings[:opt]

    clean!(diagnostics)
  end

  @tag :tmp_dir
  test "testing guide redacts an incident and replays the regression on cassette v1", %{
    tmp_dir: dir
  } do
    {_, _, diagnostics} =
      evaluate(block("docs/guides/testing.md", "## Turn a production failure into a CI case"))

    clean!(diagnostics)
    apply(DocumentationRegressionTest, :"test routes the order for review", [%{tmp_dir: dir}])

    [path] = Path.wildcard(Path.join(dir, "*.json"))
    json = File.read!(path)
    assert %{"version" => 1} = Jason.decode!(json)
    refute json =~ "incident-order-842"
    assert json =~ "example-order"
  end

  test "testing guide preserves one effect and failed progress when a script is exhausted" do
    {%{status: :failed, requests: 2, effects: 1}, bindings, diagnostics} =
      evaluate(block("docs/guides/testing.md", "## Script every expected request"))

    assert [%Part.ToolReturn{status: :succeeded, content: "recorded"}] =
             returns(Keyword.fetch!(bindings, :partial))

    clean!(diagnostics)
  end

  test "testing guide dispatches by response parts in buffered and streaming runs" do
    {{buffered, streamed}, _, diagnostics} =
      evaluate(block("docs/guides/testing.md", "## Script explicit model finishes"))

    for result <- [buffered, streamed] do
      assert %{status: :succeeded, output: "Chart checked.", request_count: 2} = result
      assert [%Part.ToolReturn{status: :succeeded, content: "observed"}] = returns(result)
    end

    clean!(diagnostics)
  end

  test "testing guide samples a ready terminal and observes its score" do
    {{"pass", 1.0}, _, diagnostics} =
      evaluate(block("docs/guides/testing.md", "## Sample confirmed terminals"))

    clean!(diagnostics)
  end

  test "MCP guide compiles the Plug forward and validates the routing schema" do
    guide = "docs/guides/mcp.md"
    {_, _, diagnostics} = evaluate(block(guide, "## Publish tools and agents", 2))
    clean!(diagnostics)

    router = Module.concat(MyApp, MCPRouter)
    endpoint = Module.concat(MyApp, MCPEndpoint)
    conn = Plug.Test.conn(:post, "/mcp")
    assert router.call(conn, router.init([])).status == 401

    assert endpoint.authorize(Plug.Conn.assign(conn, :verified_principal_id, "support")) ==
             {:ok, "support"}

    {schema, _, diagnostics} = evaluate(block(guide, "### Serve stateless HTTP across replicas"))
    clean!(diagnostics)

    assert {:ok, %{"mcp-param-order" => {"string", ["order"]}}} =
             ExAgent.MCP.Routing.declarations(schema)
  end

  test "MCP guide installs a catalogue policy for the verified principal" do
    alias ExAgent.MCP.Server

    guide = "docs/guides/mcp.md"

    {{:ok, supervisor}, bindings, diagnostics} =
      evaluate(block(guide, "## Publish tools and agents"))

    assert :ok = Supervisor.stop(supervisor)
    clean!(diagnostics)

    example = block(guide, "### Authorize the catalogue per principal")
    {[{Server, opts}], _, diagnostics} = evaluate(example, Keyword.take(bindings, [:echo, :chat]))
    clean!(diagnostics)
    server = start_supervised!({Server, Keyword.delete(opts, :name)})

    for {principal, tool} <- [{"alice", "echo"}, {"bob", "chat"}] do
      init = %{
        "jsonrpc" => "2.0",
        "method" => "initialize",
        "id" => 1,
        "params" => %{
          "protocolVersion" => "2025-06-18",
          "capabilities" => %{},
          "clientInfo" => %{"name" => "probe", "version" => "1"}
        }
      }

      assert {:ok, sid, _} = Server.handle(server, nil, init, principal)
      ready = %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}
      assert {:ok, ^sid, nil} = Server.handle(server, sid, ready, principal)
      list = %{"jsonrpc" => "2.0", "method" => "tools/list", "id" => 2}

      assert {:ok, ^sid, %{"result" => %{"tools" => [%{"name" => ^tool}]}}} =
               Server.handle(server, sid, list, principal)
    end
  end

  test "testing guide requires a successful return for the selected order" do
    {completed, _, diagnostics} =
      evaluate(block("docs/guides/testing.md", "### Check that a tool completed"))

    clean!(diagnostics)
    owner = self()

    calls =
      for {call_id, id} <- [{"a", 7}, {"b", 9}] do
        %Part.ToolCall{tool_name: "lookup_order", tool_call_id: call_id, args: %{"id" => id}}
      end

    for allowed <- [7, 9] do
      lookup =
        ExAgent.Tool.new(
          name: "lookup_order",
          parameters_json_schema: %{
            type: "object",
            properties: %{id: %{type: "integer", enum: [allowed]}},
            required: ["id"]
          },
          call: fn _, %{"id" => id} ->
            send(owner, {:looked_up, id})
            "found"
          end
        )

      agent =
        ExAgent.new(model: %TestModel{script: [{:tool_calls, calls}, "done"]}, tools: [lookup])

      rejected =
        ExAgent.Eval.tool_called("lookup_order",
          args: &(&1["id"] == 9),
          status: :validation_error,
          times: 1
        )

      report =
        ExAgent.Eval.run(agent, [ExAgent.Eval.Case.new("two orders", "Look up orders 7 and 9.")],
          evaluators: [completed, rejected]
        )

      assert [%{tool_calls: 2, scores: [%{passed: success}, %{passed: invalid}]}] = report.results
      assert success == (allowed == 9)
      assert invalid == (allowed == 7)
      assert_received {:looked_up, ^allowed}
      refute_received {:looked_up, _}
    end
  end

  test "memory guide scripts a view and checks its tool return" do
    {:ok, bindings, diagnostics} =
      evaluate(block("docs/guides/memory.md", "## Give an agent memory", 2))

    assert Keyword.fetch!(bindings, :note) =~ "Delivery moved to Friday."
    clean!(diagnostics)
  end

  test "a reviewed memory edit detects changed files when the form is saved" do
    guide = "docs/guides/memory.md"
    heading = "## Save a reviewed edit"
    open_form = block(guide, heading)
    save = block(guide, heading, 2)
    memory = :ets
    scope = "documentation-review"
    on_exit(fn -> ExAgent.Memory.clear(memory, scope) end)

    {_, bindings, diagnostics} = evaluate(open_form, memory: memory, scope: scope)
    clean!(diagnostics)
    first = %{"/memories/note" => "first"}
    draft = %{"/memories/note" => "reviewed edit"}

    save_form = fn bindings, files ->
      {result, _, diagnostics} = evaluate(save, Keyword.put(bindings, :edited_files, files))
      clean!(diagnostics)
      result
    end

    assert {:ok, ^first} = save_form.(bindings, first)
    {_, reviewed, diagnostics} = evaluate(open_form, memory: memory, scope: scope)
    clean!(diagnostics)
    concurrent = Map.put(first, "/memories/other", "new")

    assert {:ok, ^concurrent} =
             ExAgent.Memory.update(memory, scope, fn _ -> {:ok, concurrent} end)

    assert {:error, :stale} = save_form.(reviewed, draft)
    assert {:ok, ^concurrent} = ExAgent.Memory.files(memory, scope)

    :ok = ExAgent.Memory.clear(memory, scope)
    assert {:ok, ^first} = save_form.(bindings, first)
    assert {:ok, ^draft} = save_form.(reviewed, draft)
  end

  test "README tools and typed output derive both schemas and run the documented loop" do
    snippet = block("README.md", "## Tools and typed output")
    {forecast, bindings, warnings} = evaluate(snippet)
    clean!(warnings)
    assert forecast == struct(MyApp.Forecast, city: "Madrid", temp_c: 21.5)

    agent = Keyword.fetch!(bindings, :agent)
    [tool] = agent.tools
    schema = tool.parameters_json_schema |> Jason.encode!() |> Jason.decode!()
    assert schema["required"] == ["city", "days"]
    assert schema["properties"]["city"]["type"] == "string"
    assert schema["properties"]["days"]["type"] == "integer"
    assert tool.takes_ctx

    owner = self()

    model = %TestModel{
      script: [
        {:tool_calls, [call("get_weather", %{"city" => "Madrid", "days" => 2})]},
        fn _, params ->
          send(owner, {:output_tools, params.output_tools})
          {:tool_calls, [call("final_result", %{"city" => "Madrid", "temp_c" => 100})]}
        end,
        {:tool_calls, [call("final_result", %{"city" => "Madrid", "temp_c" => 22})]}
      ]
    }

    retry_agent = ExAgent.new(model: model, tools: agent.tools, output: MyApp.Forecast)
    assert {:ok, result} = ExAgent.run(retry_agent, "What is the weather in Madrid?")
    assert result.output == struct(MyApp.Forecast, city: "Madrid", temp_c: 22.0)
    assert result.model.index == 3
    assert_receive {:output_tools, [_]}

    assert [
             %Part.ToolReturn{status: :succeeded, content: "Madrid: sunny for 2 day(s)"} | _
           ] = returns(result)

    output = ExAgent.OutputSchema.json_schema(MyApp.Forecast)
    assert Enum.sort(output.required) == ["city", "temp_c"]

    assert output.properties["temp_c"] == %{
             type: "number",
             exclusiveMinimum: -100,
             exclusiveMaximum: 100
           }
  end

  test "runtime recipe scopes public events and rejects cancellation after completion" do
    recipe = block(@migration_guide, "#### Minimal runtime integration recipe")
    agent = ExAgent.new(model: %TestModel{label: "hello"})
    {handles, _, warnings} = evaluate(recipe, agent: agent)
    clean!(warnings)
    %{server: server, namespace: namespace, request_id: request_id, cancel: cancel} = handles

    assert_receive {:exagent_event,
                    %ExAgent.Event{
                      namespace: ^namespace,
                      request_id: ^request_id,
                      type: :run_started,
                      run_id: run_id
                    }},
                   1000

    assert_receive {:exagent_event,
                    %ExAgent.Event{
                      namespace: ^namespace,
                      request_id: ^request_id,
                      type: :run_finished,
                      payload: %{output: "hello"}
                    }},
                   1000

    assert {:error, :run_not_active} = cancel.(run_id)

    assert {:ok, %{pending: 0, pending_bytes: 0, namespace: ^namespace}} =
             ExAgent.Server.health(server)

    GenServer.stop(server)

    :ok =
      ExAgent.Store.delete_agent_snapshot(ExAgent.Store.scoped(:ets, namespace), "conversation-1")
  end

  test "migration uses one key to recover both IDs from a keyed submission" do
    alias ExAgent.Server
    agent = ExAgent.new(model: %TestModel{label: "hello"})
    server = start_supervised!({Server, agent: agent})
    prompt = "Keep one admission"

    {receipt, bindings, diagnostics} =
      evaluate(block(@migration_guide, "### Recover a turn admission"),
        server: server,
        prompt: prompt
      )

    clean!(diagnostics)
    assert {:ok, %{status: :admitted, request_id: request_id, run_id: run_id}} = receipt
    assert is_binary(request_id)
    assert is_binary(run_id)
    key = Keyword.fetch!(bindings, :key)
    assert Server.receipt(server, key) == receipt
    assert Server.send_message(server, prompt, idempotency_key: key, queue: false) == receipt
  end

  test "MIGRATION handles success, approval pause and failure with trusted callback placeholders" do
    snippet = block(@migration_guide, "### 1. Run failures retain progress")

    snippet = %{
      snippet
      | code: "import DocumentationProbe.Callbacks\n" <> snippet.code,
        line: snippet.line - 1
    }

    agent = ExAgent.new(model: %TestModel{label: "validated"})

    {{:delivered, "validated"}, _, warnings} =
      evaluate(snippet, agent: agent, prompt: "go", run_opts: [])

    clean!(warnings)
    effects = :atomics.new(1, [])

    tool =
      ExAgent.Tool.new(
        name: "effect",
        parameters_json_schema: %{type: "object"},
        call: fn _ctx, _args ->
          :atomics.add(effects, 1, 1)
          "saved"
        end
      )

    model = %TestModel{
      usage: %Usage{input_tokens: 1, output_tokens: 1},
      script: [{:tool_calls, [call("effect")]}, fn _, _ -> raise "fixture model failure" end]
    }

    agent = ExAgent.new(model: model, tools: [tool])

    start_supervised!({ExAgent.Store.ETS, name: __MODULE__.MigrationStore})

    store = ExAgent.Store.scoped({ExAgent.Store.ETS, __MODULE__.MigrationStore}, "docs")

    continuation = migration_continuation(store, "migration")

    run_opts = [continuation: continuation, permissions: ExAgent.Permissions.new!(default: :ask)]

    {{:paused, %{id: "migration"}}, _, diagnostics} =
      evaluate(snippet, agent: agent, prompt: "go", run_opts: run_opts)

    assert {:ok, [_request]} = ExAgent.Continuation.pending(store, "migration")
    assert :atomics.get(effects, 1) == 0
    clean!(diagnostics)

    {{:recorded,
      {:model_request_failed,
       %ExAgent.RequestError{
         provider: :test,
         reason: %RuntimeError{message: "fixture model failure"}
       }}, partial}, _, diagnostics} =
      evaluate(snippet, agent: agent, prompt: "go", run_opts: [])

    assert partial.status == :failed
    assert partial.output == nil
    assert partial.model.index == 1
    assert partial.usage.input_tokens == 1
    assert [%Part.ToolReturn{status: :succeeded, content: "saved"}] = returns(partial)
    assert :atomics.get(effects, 1) == 1
    clean!(diagnostics)
  end

  test "migration example authorizes a stored approval for the granted workspace and order" do
    snippet = block(@migration_guide, "#### Update the persisted approval authorizer")
    owner = self()
    order_args = %{"order_id" => "7"}

    tool =
      ExAgent.Tool.new(
        name: "mark_reviewed",
        parameters_json_schema: %{
          "type" => "object",
          "properties" => %{"order_id" => %{"type" => "string"}},
          "required" => ["order_id"],
          "additionalProperties" => false
        },
        requires_approval: true,
        call: fn _ctx, args ->
          send(owner, {:order_reviewed, args})
          "saved"
        end
      )

    model = %TestModel{script: [{:tool_calls, [call(tool.name, order_args)]}, "reviewed"]}
    agent = ExAgent.new(model: model, tools: [tool])

    start_supervised!({ExAgent.Store.ETS, name: __MODULE__.MigrationReview})
    base_store = {ExAgent.Store.ETS, __MODULE__.MigrationReview}
    workspace = "workspace-a"
    review_id = "review-7"
    store = ExAgent.Store.scoped(base_store, workspace)

    opts = [
      continuation: migration_continuation(store, review_id),
      permissions: ExAgent.Permissions.new!(default: :ask)
    ]

    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "Review order 7", opts)

    bindings = [base_store: base_store, workspace: workspace, review_id: review_id]
    actor = %{id: "reviewer-1", workspace: workspace, reviewable_order_ids: ["7", "8"]}

    [rejected, _] =
      for denied_actor <- [
            %{actor | workspace: "other-workspace"},
            %{actor | reviewable_order_ids: ["8"]}
          ] do
        {{:error, :unauthorized}, denied_bindings, diagnostics} =
          evaluate(snippet, Keyword.put(bindings, :actor, denied_actor))

        clean!(diagnostics)
        assert {:ok, %{status: :pending}} = ExAgent.Continuation.get(store, review_id)
        denied_bindings
      end

    assert {:error, :unauthorized} =
             ExAgent.Continuation.decide(
               store,
               Keyword.fetch!(rejected, :request),
               {:approve, args: %{"order_id" => "8"}},
               tool: tool,
               actor: actor,
               authorize: Keyword.fetch!(rejected, :authorize)
             )

    {{:ok, %{status: :approved}}, _, diagnostics} =
      evaluate(snippet, Keyword.put(bindings, :actor, actor))

    clean!(diagnostics)
    refute_received {:order_reviewed, _}
    assert {:ok, %{run_id: run_id}} = ExAgent.Continuation.get(store, review_id)

    {{:ok, %{output: "reviewed", run_id: ^run_id}}, _, diagnostics} =
      evaluate(block(@migration_guide, "### Resume jobs queued by 2.3"),
        agent: agent,
        config: opts[:continuation],
        run_opts: Keyword.delete(opts, :continuation),
        dispatch_other: fn unexpected ->
          flunk("unexpected dispatch state: #{inspect(unexpected)}")
        end
      )

    clean!(diagnostics)
    assert_received {:order_reviewed, ^order_args}
    refute_received {:order_reviewed, _}
  end

  test "migration run-stop handler samples reported cache counts including zero" do
    handler_id = make_ref()
    on_exit(fn -> :telemetry.detach(handler_id) end)

    {:ok, _, diagnostics} =
      evaluate(block(@migration_guide, "### Telemetry and traces without content"),
        handler_id: handler_id,
        metrics_receiver: self()
      )

    clean!(diagnostics)

    for {details, expected} <- [
          {%{cached_tokens: 1}, 1},
          {%{reasoning_tokens: 2}, nil},
          {%{"cached_tokens" => 0}, 0}
        ] do
      usage = %Usage{input_tokens: 3, output_tokens: 2, details: details}

      reply =
        ExAgent.Message.new_response([%Part.Text{content: "ready"}],
          usage: usage,
          finish_reason: :stop
        )

      agent = ExAgent.new(model: %TestModel{script: [reply]})
      assert {:ok, %{run_id: run_id}} = ExAgent.run(agent, "Check")

      case expected do
        nil ->
          refute_received {:run_cache_tokens, ^run_id, _, _}

        count ->
          assert_received {:run_cache_tokens, ^run_id, duration, ^count}
          assert is_integer(duration) and duration >= 0
      end
    end
  end

  test "migration examples read histories and consume typed streams" do
    history = [ExAgent.Message.new_request([%Part.User{content: "hello"}])]
    snippet = block(@migration_guide, "### Validate public values and export events")

    for {bytes, expected} <- [
          {ExAgent.Message.to_json(history), {:ok, history}},
          {"[", {:error, "Unreadable JSON"}},
          {"[42]", {:error, "Invalid conversation history"}}
        ] do
      {^expected, _, diagnostics} = evaluate(snippet, bytes: bytes)
      clean!(diagnostics)
    end

    reply = ExAgent.Message.new_response([%Part.Text{content: "ready"}], finish_reason: :stop)
    scripted = TestModel.stream([text_delta: "ready"], {:finish, reply})
    agent = ExAgent.new(model: %TestModel{script: [scripted]})

    printed =
      capture_io(fn ->
        {:ok, _, diagnostics} =
          evaluate(block(@migration_guide, "### Typed streams and Event v2"),
            agent: agent,
            prompt: "Check"
          )

        clean!(diagnostics)
      end)

    assert printed =~ "ready:succeeded"
  end

  test "migration configuration examples evaluate without changing application configuration" do
    heading = "### Update the dependency and environment"
    {{:exagent, "~> 2.0"}, _, diagnostics} = evaluate(block(@migration_guide, heading))
    clean!(diagnostics)

    dotenv = block(@migration_guide, heading, 2)

    assert [req_llm: [load_dotenv: false]] =
             Config.Reader.eval!(dotenv.file, "import Config\n" <> dotenv.code)

    finch = block(@migration_guide, "### Move Finch pools to their owners", 3)

    assert [req_llm: [finch: [pools: %{default: [protocols: [:http1], size: 32]}]]] =
             Config.Reader.eval!(finch.file, "import Config\n" <> finch.code)
  end

  test "Opik guide projection preserves native identity, scalars, privacy and finite expansion" do
    {_, _, diagnostics} =
      evaluate(block("docs/guides/observability.md", "### Opik attribute presentation"))

    clean!(diagnostics)

    fixture =
      @root
      |> Path.join("test/support/langfuse_acceptance/opik_profile_control.exs")
      |> File.read!()
      |> String.replace(
        ~s|Code.require_file(Path.expand("opik_profile.exs", __DIR__))|,
        ""
      )
      |> String.replace("alias OpikAcceptance.Profile", "alias MyApp.OpikProjection, as: Profile")

    capture_io(fn ->
      Code.eval_string(fixture)
    end)
  end

  test "opt-in tracing snippets run with TestModel and content redaction reaches native spans" do
    # Literal construction/run first: API-only no-op, no SDK startup/configuration.
    model = %TestModel{label: "fixture output"}
    snippet = block("docs/guides/observability.md", "## 2. Enable instrumentation")
    {{:ok, result}, bindings, diagnostics} = evaluate(snippet, model: model)
    assert result.output == "fixture output"
    agent = Keyword.fetch!(bindings, :agent)
    assert agent.observability.content == false
    clean!(diagnostics)

    # A named SDK provider in this disposable VM, without replacing the global
    # provider or changing application env. Private SDK bootstrap is fixture-only
    # for SDK 1.7; package/config acceptance lives in package_acceptance fixtures.
    global = :opentelemetry.get_tracer()

    :ok =
      :otel_span_limits.set(%{
        attribute_count_limit: 128,
        attribute_value_length_limit: :infinity,
        event_count_limit: 128,
        link_count_limit: 128,
        attribute_per_event_limit: 128,
        attribute_per_link_limit: 128
      })

    {:ok, storage} = :otel_span_ets.start_link([])
    {:ok, supervisor} = :otel_tracer_provider_sup.start_link()
    resource = :otel_resource.create(%{"service.name" => "documentation-probe"})

    config = %{
      sampler: :always_on,
      id_generator: :otel_id_generator,
      deny_list: [],
      processors: [{SpanSink, self()}]
    }

    {:ok, _} = :otel_tracer_provider_sup.start(:documentation_probe, resource, config)

    try do
      tracer = :otel_tracer_provider.get_tracer(:documentation_probe, :exagent, "1", :undefined)
      # Positive native control distinguishes an incomplete SDK fixture from a
      # documentation/instrumentation failure (the adapter is fail-open).
      native = :otel_tracer.start_span(%{}, tracer, "fixture control", %{})
      assert :otel_span.is_recording(native)
      :otel_span.end_span(native)
      assert length(collect_spans(1)) == 1

      assert {:ok, %{output: "fixture output"}} =
               ExAgent.run(
                 %{agent | observability: %{agent.observability | tracer: tracer}},
                 "fixture prompt"
               )

      off = collect_spans(2)

      refute inspect(Enum.map(off, &:otel_attributes.map(span(&1, :attributes)))) =~
               "fixture prompt"

      refute inspect(Enum.map(off, &:otel_attributes.map(span(&1, :attributes)))) =~
               "fixture output"

      redaction = block("docs/guides/observability.md", "## 3. Privacy before export")

      {tracing, _, diagnostics} =
        evaluate(redaction, [], "alias ExAgent.Observability.OpenTelemetry\n")

      assert tracing.content
      agent = ExAgent.new(model: model, observability: %{tracing | tracer: tracer})
      assert {:ok, %{output: "fixture output"}} = ExAgent.run(agent, "fixture prompt")
      spans = collect_spans(2)
      assert Enum.all?(spans, &(span(&1, :span_id) > 0))
      attrs = Enum.map(spans, &:otel_attributes.map(span(&1, :attributes)))
      # Content attributes are JSON strings in the semconv message schema: the
      # prompt on the run span and the projection on the request span.
      inputs = for %{"exagent.content.input_messages" => json} <- attrs, do: Jason.decode!(json)
      assert length(inputs) == 2

      assert Enum.all?(
               inputs,
               &match?(
                 [%{"role" => "user", "parts" => [%{"content" => "[content withheld]"}]}],
                 &1
               )
             )

      outputs = for %{"exagent.content.output_messages" => json} <- attrs, do: json
      assert outputs != [] and Enum.all?(outputs, &(&1 =~ "[content withheld]"))
      refute inspect(attrs) =~ "fixture prompt"
      refute inspect(attrs) =~ "fixture output"
      clean!(diagnostics)

      integration =
        block("docs/guides/observability.md", "### ReqLLM and one owner for request spans")

      {:ok, _, diagnostics} = evaluate(integration)
      clean!(diagnostics)

      context = block("docs/guides/observability.md", "### Application-owned process boundaries")
      parent = :otel_tracer.start_span(%{}, tracer, "fixture parent", %{})
      token = :otel_ctx.attach(:otel_tracer.set_current_span(%{}, parent))

      {task, _, diagnostics} =
        evaluate(context, [agent: agent], "alias ExAgent.Observability.OpenTelemetry\n")

      assert {:ok, %{output: "fixture output"}} = Task.await(task)
      assert :otel_tracer.current_span_ctx() == parent
      :otel_ctx.detach(token)
      :otel_span.end_span(parent)
      propagated = collect_spans(3)
      assert Enum.all?(propagated, &(span(&1, :trace_id) == :otel_span.trace_id(parent)))
      [run] = Enum.filter(propagated, &match?("invoke_agent" <> _, span(&1, :name)))
      assert span(run, :parent_span_id) == :otel_span.span_id(parent)
      assert :otel_tracer.current_span_ctx() == :undefined
      assert :opentelemetry.get_tracer() == global
      clean!(diagnostics)

      assert_server_evaluation_trace(tracer)
    after
      ExAgent.Observability.ReqLLM.detach()
      Supervisor.stop(supervisor)
      GenServer.stop(storage)
    end
  end

  test "external setup recipes have explicit syntax-only gates, never execute their side effects" do
    recipes = [
      {"docs/guides/mcp.md", "## Connect a stdio server", 1, "external stdio: MCP SDK gate"},
      {"docs/guides/mcp.md", "## Supply an HTTP pool", 1, "Finch child: host supervision gate"},
      {"docs/guides/mcp.md", "## Supply an HTTP pool", 2, "external HTTP: MCP SDK gate"},
      {"README.md", "## Installation", 1, "deps: package consumer gate"},
      {"docs/guides/getting-started.md", "## Install ExAgent", 1, "deps: package consumer gate"},
      {"docs/guides/getting-started.md", "## Install ExAgent", 2, "Config: host startup gate"},
      {"docs/guides/observability.md", "## 1. Application setup", 2,
       "runtime Config/native OTLP: N01-N04 plus external endpoint gate"}
    ]

    for {file, heading, ordinal, gate} <- recipes do
      snippet = block(file, heading, ordinal)

      assert {:ok, _} =
               Code.string_to_quoted(snippet.code, file: snippet.file, line: snippet.line)

      IO.puts("SYNTAX ONLY #{snippet.file}:#{snippet.line}: #{gate}")
    end

    # A dependency-list fragment is intentionally not a standalone Elixir form.
    deps = block("docs/guides/observability.md", "## 1. Application setup")

    assert {:ok, _} =
             Code.string_to_quoted("[\n" <> deps.code <> "]",
               file: deps.file,
               line: deps.line - 1
             )

    IO.puts("SYNTAX ONLY #{deps.file}:#{deps.line}: list-fragment prolog; package graph gate")
  end

  defp assert_server_evaluation_trace(tracer) do
    alias ExAgent.{Eval, Eval.Online, PubSub, Server}
    alias ExAgent.Observability.OpenTelemetry

    scope = "docs-evaluation"
    conversation_id = "confirmed-server"
    agent_name = "documentation-grading"
    span_name = "invoke_agent " <> agent_name
    prompt = "Private evaluation prompt"
    owner = self()

    agent =
      ExAgent.new(
        name: agent_name,
        model: %TestModel{label: "Private evaluation output"},
        observability: OpenTelemetry.new(tracer: tracer)
      )

    server =
      start_supervised!(
        {Server,
         agent: agent, namespace: scope, agent_id: conversation_id, pubsub: :local, store: :ets}
      )

    evaluator = Eval.evaluator("finished", &(&1.result.status == :succeeded))

    queue =
      start_supervised!(
        {Online,
         scope: scope,
         evaluator: evaluator,
         version: "1",
         sample_rate: 1.0,
         otel: fn log ->
           send(owner, {:trace_evaluation_log, log})
           :ok
         end}
      )
      |> Online.handle()

    {{:ok, :enqueued}, _, diagnostics} =
      evaluate(block("docs/guides/testing.md", "### Export evaluation logs", 2),
        scope: scope,
        conversation_id: conversation_id,
        agent_name: agent_name,
        pubsub: PubSub.normalize(:local),
        queue: queue,
        server: server,
        prompt: prompt
      )

    assert_receive {:documentation_span,
                    span(name: ^span_name, trace_id: trace_id, span_id: span_id)},
                   2_000

    assert_receive {:trace_evaluation_log,
                    %{"resourceLogs" => [%{"scopeLogs" => [%{"logRecords" => [record]}]}]}},
                   2_000

    assert record["traceId"] == Base.encode16(<<trace_id::128>>, case: :lower)
    assert record["spanId"] == Base.encode16(<<span_id::64>>, case: :lower)
    refute Jason.encode!(record) =~ "Private evaluation"
    clean!(diagnostics)
  end

  defp assert_exported!(module, name, arity, file, reference) do
    Code.ensure_loaded!(module)

    assert Enum.any?(module.__info__(:functions), fn {function, count} ->
             Atom.to_string(function) == name and Integer.to_string(count) == arity
           end),
           "#{Path.relative_to(file, @root)} cites an undefined function #{reference}"
  end

  defp replace!(snippet, literal, fixture) do
    [_before, _after] = String.split(snippet.code, literal)
    IO.puts("FIXTURE #{snippet.file}:#{snippet.line}: #{literal} => #{fixture}")
    %{snippet | code: String.replace(snippet.code, literal, fixture)}
  end

  defp evaluate(snippet, bindings \\ [], prolog \\ "") do
    {outcome, diagnostics} =
      Code.with_diagnostics(fn ->
        try do
          {:ok, DocumentationSnippet.eval(snippet, bindings, prolog)}
        rescue
          error -> {:error, error, __STACKTRACE__}
        end
      end)

    if diagnostics != [], do: IO.inspect(diagnostics, label: "DOC DIAGNOSTICS", limit: :infinity)

    case outcome do
      {:ok, {value, bindings}} -> {value, bindings, diagnostics}
      {:error, error, stack} -> reraise error, stack
    end
  end

  defp clean!(diagnostics),
    do: assert(diagnostics == [], "documentation diagnostics: #{inspect(diagnostics)}")

  defp migration_continuation(store, id) do
    %{
      store: store,
      id: id,
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 30_000,
      active_time_limit_ms: 20_000,
      definition: %{"id" => "docs-template", "version" => "1"},
      policy: %{"id" => "docs-policy", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end

  defp call(name, args \\ %{}),
    do: %Part.ToolCall{tool_name: name, args: args, tool_call_id: name}

  defp returns(result),
    do:
      for(
        message <- result.messages,
        part <- message.parts,
        match?(%Part.ToolReturn{}, part),
        do: part
      )

  defp collect_spans(0), do: []

  defp collect_spans(left) do
    receive do
      {:documentation_span, record} -> [record | collect_spans(left - 1)]
    after
      1000 -> flunk("missing #{left} native spans")
    end
  end
end
