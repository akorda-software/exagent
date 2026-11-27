defmodule ExAgent.Observability.OpenTelemetry do
  @moduledoc stability: :stable,
             candidate_fields: [:metrics, :service_tier],
             candidate_variants: [:compaction, :embeddings, :plan, :req_llm_bridge, :rerank]
  @moduledoc """
  Optional native OpenTelemetry instrumentation, using the application's tracer.

  **Stability — Stable.**

      tracing = ExAgent.Observability.OpenTelemetry.new()
      agent = ExAgent.new(model: model, observability: tracing)

  Add `:opentelemetry_api`, an SDK and an exporter in the host application and
  configure `ExAgent.Observability.BoundedProcessor` for finite admission and
  observable drops/export failures (see `docs/guides/observability.md`). The native SDK's
  batch processor has a soft queue threshold rather than that hard bound. This
  module never starts or replaces a tracer provider, configures an exporter, or
  performs network IO. `:tracer` may be an application-supplied native tracer;
  otherwise the instrumentation scope is `:exagent`, version `"1"`.

  ## Profile `exagent.gen_ai.v3`

  This profile uses OpenTelemetry GenAI semantic conventions
  [v0.1.0](https://github.com/open-telemetry/semantic-conventions-genai/releases/tag/v0.1.0).
  Spans record the tag's commit as `exagent.gen_ai.revision`.

  | Span | Kind | `gen_ai.*` |
  |---|---|---|
  | `invoke_agent {gen_ai.agent.name}` | internal | `operation.name`, `agent.name`, `conversation.id` (the Server `agent_id` or the Session `session_id`) |
  | `invoke_workflow {gen_ai.agent.name}` | internal | `operation.name`, `agent.name` (the Flow or Composition definition ID) |
  | `chat {gen_ai.request.model}` | client | `operation.name`, `provider.name`, `request.model`, `request.stream`, `response.model`, `response.finish_reasons`, `conversation.compacted`, `usage.input_tokens`, `usage.output_tokens`, `usage.cache_read.input_tokens`, `usage.cache_write.input_tokens`, `usage.reasoning.output_tokens` |
  | `embeddings {gen_ai.request.model}` | client | `operation.name`, `provider.name`, `request.model`, `request.encoding_formats`, `embeddings.dimension.count`, `usage.input_tokens` |
  | `exagent.rerank {gen_ai.request.model}` | client | `provider.name`, `request.model` |
  | `exagent.media.{operation} {gen_ai.request.model}` | client | `provider.name`, `request.model` |
  | `execute_tool {gen_ai.tool.name}` | internal | `operation.name`, `tool.name`, `tool.type` (`function`), `agent.name` |
  | `plan {gen_ai.agent.name}` | internal | `operation.name`, `agent.name` |
  | `search_memory`, `create_memory`, `upsert_memory`, `update_memory`, `delete_memory` | client | `operation.name`, `memory.record.count` when known |

  The span and attribute variants for candidate integrations follow their
  tier, including embeddings, rerank, Plan, compacted context and the ReqLLM
  bridge.

  A failed span carries `error.type`. A name without a known agent, model or
  tool is the bare operation (`invoke_agent`). `exagent.delegation`,
  `exagent.compaction` and `exagent.checkpoint` are internal diagnostics. The
  compacted-context indicator is true only on inference with evidence of
  compaction. Fallback and cassette replay use `exagent.model_request` for the
  logical total. Every dispatch has `exagent.attempt.dispatched=true` and an
  `exagent.attempt.id` equal to the corresponding Telemetry span context.
  A redactor can exhaust the deadline before dispatch.
  `exagent.*` keeps the IDs, `exagent.operation`,
  `exagent.status` (including `paused`), the inclusive run accounting and
  `exagent.continuation.*`. ExAgent responses carry no provider response
  identity, so this module never sets `gen_ai.response.id`; the attached
  `ExAgent.Observability.ReqLLM` bridge copies ReqLLM's bounded
  `gen_ai.response.id` onto the same model span.

  `exagent.call_ref` carries the opaque invocation reference used in events.
  Function and output tool span names use the declared name. Memory spans
  describe built-in tool commands and preload. Plan spans cover the checklist
  update within `write_todos`. These spans report bounded metadata.

  `gen_ai.usage.*` appears on model requests only, and only for dimensions the
  request reported (unknown is absent, never zero). Run totals use
  `exagent.usage.*` and are inclusive of descendants; do not sum them with
  generation usage. Costs are estimates in cents from the existing execution
  ledger, not a second pricing callback or an authoritative bill. A cost with
  `exagent.cost.availability=partial` carries `exagent.cost.known_subtotal_cents`
  when a known subtotal exists. The candidate option `service_tier: true` enables the draft
  `gen_ai.response.service_tier` attribute on model spans with a known
  returned tier. It defaults to `false` while the profile is pinned to v0.1.0.
  `gen_ai.usage.input_tokens` is the inclusive input total, set only when the
  input semantics are known. `ExAgent.Models.ReqLLM` states them per profile:
  Chat, OpenRouter and Responses input is inclusive, and Anthropic input is
  cache-exclusive, normalized here by adding the reported cache read and write
  counts (absent when either is unreported). `:text_v1` and custom models have
  unknown semantics: their input remains in `exagent.usage.reported_input_tokens`
  instead of claiming a GenAI total. Run aggregates retain the existing ledger's
  provider-native token semantics.
  A durable pause ends its run span with `exagent.status=paused`, without an OTel
  error. Resume creates a new attempt/span under the same run identity.
  With `link_continuations: true` on both attempts, the pause stores the
  recording run span's trace ID and span ID. The resumed span uses its current
  parent context and links to the saved span. The option defaults to `false`.
  Run usage and host request/tool counts are cumulative lifetime snapshots.
  Use the latest snapshot for the run's totals and the effect journal for
  confirmed effects.
  `exagent.continuation.*` contains only the validated public reference identity
  and numeric version/revision, never approval actors, tokens or stored records.
  A Server terminal synthesized after abort/worker loss has only its last
  progress snapshot: `exagent.usage.source=last_progress`, partial usage and an
  unknown total cost. Observed token/count subtotals are retained, and any known
  monetary subtotal uses `exagent.cost.known_subtotal_cents` instead of claiming
  a complete `exagent.cost.cents`. Normal core results keep their reported status.

  The candidate `:metrics` option enables native
  histograms when the host supplies the experimental OTel meter SDK. Each
  allowlist under `metrics: [models: [...], agents: [...], tools: [...]]`
  accepts up to 32 labels and defaults to empty. Other model labels
  become `"other"`. Unlisted agent and tool names are omitted. Attempt duration
  uses the Telemetry dispatch interval. Token histograms use qualified totals
  when available. Run, workflow and tool duration use their span endpoints.

  ## Content

  Content is off by default. Opting in requires both `content: true` and
  `redact: fn field, data -> {:ok, data} | :drop end`. The fields are

  | field | attribute | spans |
  |---|---|---|
  | `:system_instructions` | `exagent.content.system_instructions` | `chat` |
  | `:input_messages` | `exagent.content.input_messages` | `chat` (the projection sent), `invoke_agent` (the prompt) |
  | `:output_messages` | `exagent.content.output_messages` | `chat` (the response), `invoke_agent` (the final output) |
  | `:tool_arguments` | `exagent.content.tool_arguments` | `execute_tool` |
  | `:tool_result` | `exagent.content.tool_result` | `execute_tool`, successful calls with visible content |

  A withheld result carries `exagent.tool.content_withheld=true` on a completed
  tool span. Its status describes the effect. For Frame3 tool-output guards,
  tool spans end before final settlement and record receipt metadata only.

  The callback receives plain data in the pinned semconv message schema:
  messages are `%{"role" => role, "parts" => parts}` with roles `"system"`,
  `"user"`, `"assistant"` and `"tool"`, and parts `%{"type" => "text",
  "content" => text}`, `%{"type" => "tool_call", "id" => id, "name" => name,
  "arguments" => args}` or `%{"type" => "tool_call_response", "id" => id,
  "response" => value}`; system instructions are a list of parts; tool
  arguments and results are their JSON values. Hidden reasoning, signatures,
  binary attachments, model structs, dependencies, configuration, exceptions
  and stacktraces never reach it. The returned data must keep that shape.
  The Erlang span API accepts scalar and homogeneous array attributes, so
  the redacted JSON uses ExAgent's namespace. GenAI v0.1.0 requires
  structured values for its message fields. Values over `max_content_input_bytes` (65536) are not
  sent to the redactor; a field whose JSON exceeds `max_content_bytes` (4096,
  up to three fields per span), an invalid or raising callback and a result
  outside the schema drop the entire field and emit `content_dropped`. No
  prefix of unredacted content is exported. Redactors are trusted local
  callbacks and should be fast; they are not sandboxed. Labels/IDs are bounded
  to 256 bytes. Use non-secret identifiers for agent, tool, model and
  correlation names. Arbitrary metadata, baggage, provider bodies, exception
  messages and stacktraces are never attributes.

  `capture_context/0` and `with_context/2` propagate only span context and this
  configuration across application-owned tasks. These handles are ephemeral,
  not snapshot/JSON data. Server queues capture context at admission; a public
  lazy stream captures it at enumeration, unless `trace_context:` is supplied.
  Every attachment restores both prior OTel context and Logger metadata.

  Native SDK span storage provides idempotent completion. A monitor per recording
  operation also closes its span when the executing process dies (including
  `:kill`), without another tracing registry or export queue. Hard termination
  cannot recover unreported usage and is marked partial. SDK shutdown or VM death
  can lose spans. Arbitrary synchronous processors/samplers installed by the host
  can block instrumentation; use the bounded batch setup in the example.

  Instrumentation failures emit `[:exagent, :observability, :failure]` with a
  numeric count and a fixed stage. Redaction drops emit
  `[:exagent, :observability, :content_dropped]`, without content or raw errors.
  """

  alias ExAgent.Message.{Part, Request, Response, Usage}
  alias ExAgent.Observability.Metrics
  alias ExAgent.UsageCoverage
  alias ExAgent.Retention
  require ExAgent.Model

  @config_options [
    content: false,
    redact: nil,
    max_content_bytes: 4096,
    max_content_input_bytes: 65_536,
    tracer: nil,
    metrics: false,
    link_continuations: false,
    service_tier: false
  ]
  defstruct @config_options

  @type t :: %__MODULE__{}
  @key {__MODULE__, :configuration}
  @model_key {__MODULE__, :model_span}
  @model_kinds [:model, :embeddings, :rerank, :media]
  @logger_keys [:otel_trace_id, :otel_span_id, :otel_trace_flags]
  @profile "exagent.gen_ai.v3"
  # open-telemetry/semantic-conventions-genai v0.1.0
  @gen_ai_revision "d0e74ba6c48bcc4ded473b1828a8212f06b23753"
  @content_attributes %{
    system_instructions: "exagent.content.system_instructions",
    input_messages: "exagent.content.input_messages",
    output_messages: "exagent.content.output_messages",
    tool_arguments: "exagent.content.tool_arguments",
    tool_result: "exagent.content.tool_result"
  }
  @compile {:no_warn_undefined,
            [
              :otel_ctx,
              :otel_tracer,
              :otel_span,
              :opentelemetry,
              :otel_tracer_provider,
              :otel_tracestate
            ]}

  defmodule Context do
    @moduledoc false
    defstruct [:native, :config, :model_span, capture_pause_trace?: false]
  end

  defmodule Operation do
    @moduledoc false
    defstruct [:span, :context, :watcher, :kind, :duration_metric, :started_at]
  end

  @opaque context :: %Context{}

  @doc validated_options: {@config_options, []},
       candidate_options: [:metrics, :service_tier]
  @doc """
  Build an opt-in instrumentation configuration without changing the SDK.
  Unknown or duplicate options and invalid values raise `ArgumentError`, which
  names the option without its value.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    label = "Observability.OpenTelemetry"
    config = ExAgent.Options.struct!(__MODULE__, opts, label)
    check = &ExAgent.Options.check!(&1, label, &2, &3)
    check.(is_boolean(config.content), :content, "a boolean")
    redact? = is_nil(config.redact) or is_function(config.redact, 2)
    check.(redact? and (not config.content or not is_nil(config.redact)), :redact, redact())
    bytes? = is_integer(config.max_content_bytes) and config.max_content_bytes in 1..65_536
    check.(bytes?, :max_content_bytes, "an integer from 1 to 65536")
    input = config.max_content_input_bytes
    input? = is_integer(input) and input in 1..1_048_576
    check.(input?, :max_content_input_bytes, "an integer from 1 to 1048576")
    check.(is_nil(config.tracer) or is_tuple(config.tracer), :tracer, "nil or a native tracer")
    check.(is_boolean(config.link_continuations), :link_continuations, "a boolean")
    check.(is_boolean(config.service_tier), :service_tier, "a boolean")
    %{config | metrics: metrics_options!(config.metrics)}
  end

  defp redact, do: "a function of arity 2 (required with content: true)"

  defp metrics_options!(false), do: false

  defp metrics_options!(opts) do
    opts =
      ExAgent.Options.validate!(opts, "OpenTelemetry metrics", models: [], agents: [], tools: [])

    for {_, labels} <- opts, do: Metrics.validate_labels!(labels)
    Map.new(opts)
  end

  @doc "Capture a runtime-only span context; baggage and arbitrary context values are excluded."
  @spec capture_context() :: context() | nil
  def capture_context do
    if Code.ensure_loaded?(:otel_ctx) do
      safely(:context, nil, fn ->
        %Context{
          native: :otel_tracer.set_current_span(%{}, :otel_tracer.current_span_ctx()),
          config: Process.get(@key),
          model_span: Process.get(@model_key)
        }
      end)
    end
  end

  @doc false
  # A terminal can be evaluated after its span closed or in another VM.
  # Only the portable IDs cross that boundary, without a tracer or baggage.
  def trace_identifiers(%Context{native: native}) do
    safely(:context, nil, fn ->
      span = :otel_tracer.current_span_ctx(native)

      if :otel_span.is_valid(span) do
        hex = :otel_span.hex_span_ctx(span)

        %{
          "trace_id" => hex.otel_trace_id,
          "span_id" => hex.otel_span_id,
          "flags" => if(hex.otel_trace_flags == "01", do: 1, else: 0)
        }
      end
    end)
  end

  def trace_identifiers(_), do: nil

  @doc false
  def valid_trace_identifiers?(nil), do: true

  def valid_trace_identifiers?(%{"trace_id" => trace, "span_id" => span, "flags" => flags} = ids) do
    map_size(ids) == 3 and flags in [0, 1] and valid_hex_id?(trace, 16) and valid_hex_id?(span, 8)
  end

  def valid_trace_identifiers?(_), do: false

  @doc false
  def pause_trace(%Operation{kind: :run, context: context}), do: pause_trace(context)

  def pause_trace(%Context{capture_pause_trace?: true, native: native}) do
    safely(:context, nil, fn ->
      span = :otel_tracer.current_span_ctx(native)

      if :otel_span.is_recording(span) do
        ids = %{
          "trace_id" => :otel_span.hex_trace_id(span),
          "span_id" => :otel_span.hex_span_id(span)
        }

        if valid_span_ids?(ids), do: ids
      end
    end)
  end

  def pause_trace(_), do: nil

  @doc false
  def valid_span_ids?(%{"trace_id" => trace, "span_id" => span} = ids),
    do: map_size(ids) == 2 and valid_hex_id?(trace, 16) and valid_hex_id?(span, 8)

  def valid_span_ids?(_), do: false

  defp valid_hex_id?(hex, size) when is_binary(hex) and byte_size(hex) == 2 * size do
    case Base.decode16(hex, case: :lower) do
      {:ok, bytes} -> :binary.decode_unsigned(bytes) > 0
      :error -> false
    end
  end

  defp valid_hex_id?(_, _), do: false

  @doc false
  @spec remote_parent(context(), :otel_ctx.t()) :: {context(), list()}
  def remote_parent(%Context{} = ambient, native) do
    {%{ambient | native: native}, remote_links(ambient.native)}
  end

  defp remote_links(native) do
    :opentelemetry.links([:otel_tracer.current_span_ctx(native)])
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc "Run a function under a captured context, restoring the caller even on exceptions."
  @spec with_context(context() | nil, (-> result)) :: result when result: var
  def with_context(nil, fun), do: fun.()

  def with_context(%Context{native: native, config: config, model_span: model_span}, fun) do
    previous = Process.get(@key)
    previous_model = Process.get(@model_key)
    logger = :logger.get_process_metadata()
    # Native attach updates metadata but does not remove old IDs when the new
    # context has no span. Clear only our keys before attaching, not just on exit.
    restore_logger(:undefined)
    attachment = safely(:context, :unavailable, fn -> {:attached, :otel_ctx.attach(native)} end)
    if attachment == :unavailable, do: restore_logger(logger)
    Process.put(@key, config)
    Process.put(@model_key, model_span)

    try do
      fun.()
    after
      case attachment do
        {:attached, token} -> safely(:context, nil, fn -> :otel_ctx.detach(token) end)
        :unavailable -> :ok
      end

      if previous == nil, do: Process.delete(@key), else: Process.put(@key, previous)

      if previous_model == nil,
        do: Process.delete(@model_key),
        else: Process.put(@model_key, previous_model)

      restore_logger(logger)
    end
  end

  @doc false
  def current_model_span, do: Process.get(@model_key)

  @doc false
  def native_attempt_metrics? do
    match?(%__MODULE__{metrics: %{}}, Process.get(@key)) and not is_nil(current_model_span())
  end

  defp restore_logger(previous) do
    current =
      case :logger.get_process_metadata() do
        :undefined -> %{}
        metadata -> metadata
      end

    previous_ids = if is_map(previous), do: Map.take(previous, @logger_keys), else: %{}
    restored = current |> Map.drop(@logger_keys) |> Map.merge(previous_ids)

    if restored == %{} and previous == :undefined,
      do: :logger.unset_process_metadata(),
      else: :logger.set_process_metadata(restored)
  end

  @doc false
  def options(opts), do: Keyword.put_new_lazy(opts, :trace_context, &capture_context/0)

  @doc false
  def configuration(default, opts) do
    fallback = if default == false, do: false, else: default || inherited(opts)

    case Keyword.get(opts, :observability, fallback) do
      %__MODULE__{} = config -> config
      _ -> nil
    end
  end

  defp inherited(opts) do
    case Keyword.get(opts, :trace_context) do
      %Context{config: config} -> config
      _ -> Process.get(@key)
    end
  end

  @doc false
  def start(config, kind, attributes, context \\ nil, pause_trace \\ nil)
  def start(nil, _kind, _attributes, _context, _pause_trace), do: nil

  def start(%__MODULE__{} = config, kind, attributes, context, pause_trace) do
    safely(:start, nil, fn ->
      if Code.ensure_loaded?(:otel_tracer) do
        parent = context || capture_context()
        native = if parent, do: parent.native, else: %{}
        attributes = compact(Map.merge(base_attributes(kind, attributes), attributes))

        start_operation(config, kind, native, span_name(kind, attributes), %{
          kind: if(kind in [:memory | @model_kinds], do: :client, else: :internal),
          attributes: attributes,
          links: continuation_links(config, kind, pause_trace)
        })
      else
        diagnostic(:failure, :api_unavailable)
        nil
      end
    end)
  end

  defp continuation_links(%__MODULE__{link_continuations: true}, :run, ids) do
    if valid_span_ids?(ids) do
      trace = String.to_integer(ids["trace_id"], 16)
      span = String.to_integer(ids["span_id"], 16)
      [:opentelemetry.link(trace, span, %{}, :otel_tracestate.new())]
    else
      []
    end
  end

  defp continuation_links(_, _, _), do: []

  @doc false
  def start_mcp(name, opts, parent) do
    if Code.ensure_loaded?(:otel_tracer) do
      safely(:start, nil, fn ->
        parent = parent || %Context{native: %{}}
        start_operation(parent.config, :mcp, parent.native, name, opts)
      end)
    end
  end

  defp start_operation(config, kind, native, name, opts) do
    # Consult the live public provider after an SDK application restart.
    tracer =
      (config && config.tracer) || :otel_tracer_provider.get_tracer(:exagent, "1", :undefined)

    duration_metric = duration_metric(config, kind, opts.attributes)
    started_at = if duration_metric, do: System.monotonic_time()
    opts = if started_at, do: Map.put(opts, :start_time, started_at), else: opts
    span = :otel_tracer.start_span(native, tracer, name, opts)

    context = %Context{
      native: :otel_tracer.set_current_span(%{}, span),
      config: config,
      model_span: if(kind in @model_kinds, do: span),
      # The API-only tracer may return its parent instead of starting a span.
      capture_pause_trace?:
        kind == :run and match?(%__MODULE__{link_continuations: true}, config) and
          span != :otel_tracer.current_span_ctx(native)
    }

    owner = self()

    watcher =
      if :otel_span.is_recording(span) do
        spawn(fn ->
          ref = Process.monitor(owner)

          receive do
            :finished -> Process.demonitor(ref, [:flush])
            {:DOWN, ^ref, :process, ^owner, _} -> abandoned(span, kind)
          end
        end)
      end

    %Operation{
      span: span,
      context: context,
      watcher: watcher,
      kind: kind,
      duration_metric: duration_metric,
      started_at: started_at
    }
  end

  defp duration_metric(%__MODULE__{metrics: %{agents: names}}, :run, attrs) do
    {:"gen_ai.invoke_agent.duration",
     %{
       "gen_ai.operation.name" => attrs["gen_ai.operation.name"],
       "gen_ai.agent.name" => allowed_name(attrs["gen_ai.agent.name"], names)
     }}
  end

  defp duration_metric(%__MODULE__{metrics: %{agents: agents, tools: tools}}, :tool, attrs) do
    {:"gen_ai.execute_tool.duration",
     %{
       "gen_ai.operation.name" => "execute_tool",
       "gen_ai.agent.name" => allowed_name(attrs["gen_ai.agent.name"], agents),
       "gen_ai.tool.name" => allowed_name(attrs["gen_ai.tool.name"], tools),
       "gen_ai.tool.type" => attrs["gen_ai.tool.type"]
     }}
  end

  defp duration_metric(%__MODULE__{metrics: %{models: models}}, :embeddings, attrs) do
    dimensions =
      Metrics.model_dimensions(
        "embeddings",
        attrs["gen_ai.provider.name"],
        attrs["gen_ai.request.model"],
        models
      )

    {:"gen_ai.client.embeddings.duration", dimensions}
  end

  defp duration_metric(_, _, _), do: nil

  defp allowed_name(name, names), do: if(name in names, do: name)

  @doc false
  def context(nil), do: nil
  def context(%Operation{context: context}), do: context

  @doc false
  def within(operation, fun), do: with_context(context(operation), fun)

  @doc false
  def finish(nil, _result), do: :ok

  def finish(%Operation{} = operation, result) do
    error =
      safely(:finish, nil, fn ->
        {status, reason} = outcome(result)
        attributes(operation, %{"exagent.status" => status})
        if reason, do: record_error(operation, reason)
      end)

    finished_at = if operation.duration_metric, do: System.monotonic_time()
    close_operation(operation, finished_at)

    if operation.duration_metric do
      {instrument, attrs} = operation.duration_metric
      duration = Metrics.seconds(finished_at - operation.started_at)
      Metrics.record(:exagent, instrument, duration, Map.put(attrs, "error.type", error))
    end

    :ok
  end

  @doc false
  def finish_mcp(nil), do: :ok
  def finish_mcp(operation), do: close_operation(operation)

  defp close_operation(operation, finished_at \\ nil) do
    safely(:finish, :ok, fn ->
      if finished_at,
        do: :otel_span.end_span(operation.span, finished_at),
        else: end_native(operation.span)
    end)

    if operation.watcher, do: send(operation.watcher, :finished)
    :ok
  end

  @doc false
  def around(config, kind, attrs, context, fun),
    do: around(config, kind, attrs, context, nil, fun)

  @doc false
  def around(config, kind, attrs, context, pause_trace, fun) do
    operation = start(config, kind, attrs, context, pause_trace)

    within(operation, fn ->
      try do
        result = fun.(operation)
        finish(operation, result)
        result
      catch
        class, reason ->
          finish(
            operation,
            {:error, if(reason == :exagent_stream_cancelled, do: :cancelled, else: reason)}
          )

          :erlang.raise(class, reason, __STACKTRACE__)
      end
    end)
  end

  @doc false
  def attributes(nil, _attrs), do: :ok

  def attributes(operation, attrs) do
    safely(:attributes, :ok, fn ->
      attrs = compact(attrs)
      :otel_span.set_attributes(operation.span, attrs)

      # The semconv span name carries the agent or tool name known only later.
      case {operation.kind, attrs} do
        {:run, %{"gen_ai.agent.name" => _}} ->
          :otel_span.update_name(operation.span, span_name(:run, attrs))

        {:tool, %{"gen_ai.tool.name" => _}} ->
          :otel_span.update_name(operation.span, span_name(:tool, attrs))

        _ ->
          :ok
      end
    end)
  end

  @doc false
  def agent_attributes(name), do: %{"gen_ai.agent.name" => label(name)}

  @doc false
  def workflow_attributes(state, name) do
    state
    |> ids()
    |> Map.merge(agent_attributes(name))
    |> Map.put("gen_ai.operation.name", "invoke_workflow")
  end

  defp span_name(:run, attrs) do
    semconv_name(attrs["gen_ai.operation.name"] || "invoke_agent", attrs["gen_ai.agent.name"])
  end

  defp span_name(:model, attrs), do: semconv_name("chat", attrs["gen_ai.request.model"])

  defp span_name(:embeddings, attrs),
    do: semconv_name("embeddings", attrs["gen_ai.request.model"])

  defp span_name(:rerank, attrs),
    do: semconv_name("exagent.rerank", attrs["gen_ai.request.model"])

  defp span_name(:media, attrs),
    do:
      semconv_name(
        "exagent.media." <> attrs["exagent.media.operation"],
        attrs["gen_ai.request.model"]
      )

  defp span_name(:tool, attrs), do: semconv_name("execute_tool", attrs["gen_ai.tool.name"])
  defp span_name(:plan, attrs), do: semconv_name("plan", attrs["gen_ai.agent.name"])
  defp span_name(:memory, attrs), do: attrs["gen_ai.operation.name"]
  defp span_name(kind, _attrs), do: "exagent." <> Atom.to_string(kind)

  defp semconv_name(operation, nil), do: operation
  defp semconv_name(operation, name), do: operation <> " " <> name

  @doc false
  def ids(state) do
    Map.new(
      [
        :run_id,
        :attempt_id,
        :root_run_id,
        :parent_run_id,
        :model_request_id,
        :agent_id,
        :session_id,
        :request_id
      ],
      fn key ->
        {"exagent." <> Atom.to_string(key), label(Map.get(state, key))}
      end
    )
    |> Map.put(
      "exagent.call_ref",
      ExAgent.Tool.Identity.call_ref(
        Map.get(state, :run_id),
        Map.get(state, :model_request_id),
        Map.get(state, :tool_call_id)
      )
    )
    |> compact()
  end

  @doc false
  def tool_attributes(call_ref, declaration, agent_name) do
    %{
      "exagent.call_ref" => call_ref,
      "gen_ai.agent.name" => label(agent_name),
      "gen_ai.tool.name" => label(declaration && declaration.name)
    }
  end

  @doc false
  def label(value) when is_binary(value) and byte_size(value) <= 256 do
    if String.valid?(value) and Regex.match?(~r/\A[A-Za-z0-9_.:\/ -]+\z/, value), do: value
  end

  def label(value) when is_atom(value) and not is_nil(value), do: label(Atom.to_string(value))
  def label(_), do: nil

  @doc false
  def run_result(operation, result), do: run_result(operation, result, :confirmed)

  @doc false
  def run_result(nil, _result, _source), do: :ok

  def run_result(operation, {:error, %ExAgent.RunError{partial: result}}, source),
    do: run_result(operation, {:ok, result}, source)

  def run_result(operation, {:error, %ExAgent.CheckpointError{result: result}}, source),
    do: run_result(operation, result, source)

  def run_result(operation, {:ok, result}, source) when is_map(result) do
    attributes(
      operation,
      Map.merge(ids(result), %{
        "exagent.usage.input_tokens" =>
          token(get_in(result, [:usage, Access.key(:input_tokens)])),
        "exagent.usage.output_tokens" =>
          token(get_in(result, [:usage, Access.key(:output_tokens)])),
        "exagent.usage.request_count" => token(result[:request_count]),
        "exagent.usage.tool_calls" => token(result[:tool_calls])
      })
      |> Map.merge(continuation_attributes(result[:continuation]))
      |> Map.merge(accounting_attributes(result, source))
      |> Map.merge(
        quality_attributes(
          if(source == :last_progress,
            do: UsageCoverage.incomplete(result[:usage]).usage,
            else: result[:usage]
          )
        )
      )
    )

    case result[:output] do
      nil -> :ok
      output -> content(operation, :output_messages, output_messages(output))
    end
  end

  def run_result(_, _, _), do: :ok

  # Access in the shared public-reference validator requires a plain map.
  # Reject even forged struct markers; the literal version pattern is strict.
  defp continuation_attributes(%{__struct__: _}), do: %{}

  defp continuation_attributes(%{version: 1} = reference) do
    case ExAgent.Event.continuation_reference(reference) do
      nil ->
        %{}

      reference ->
        identity = Map.take(reference, [:id, :record_id, :run_id, :attempt_id])

        if Enum.all?(identity, fn {_, value} -> is_nil(value) or label(value) != nil end) do
          Map.new(reference, fn {key, value} ->
            {"exagent.continuation." <> Atom.to_string(key), value}
          end)
          |> compact()
        else
          %{}
        end
    end
  end

  defp continuation_attributes(_), do: %{}

  defp accounting_attributes(result, :last_progress) do
    result[:usage]
    |> UsageCoverage.incomplete()
    |> accounting_attributes(:confirmed)
    |> Map.put("exagent.usage.source", "last_progress")
  end

  defp accounting_attributes(result, :confirmed) do
    %{
      "exagent.usage.status" => label(result[:usage_status]),
      "exagent.cost.cents" => number(result[:cost_cents]),
      "exagent.cost.status" => label(result[:cost_status])
    }
  end

  @doc false
  def model_result(nil, _snapshot, _model), do: :ok

  def model_result(%Operation{kind: :model_request} = operation, {:ok, snapshot}, _model) do
    usage = Usage.qualify(snapshot.usage)

    attributes(
      operation,
      %{
        "exagent.usage.input_tokens" => token(usage.input_tokens),
        "exagent.usage.output_tokens" => token(usage.output_tokens)
      }
      |> Map.merge(accounting_attributes(snapshot, :confirmed))
      |> Map.merge(quality_attributes(usage))
    )
  end

  def model_result(operation, {:ok, snapshot}, model) do
    attributes(
      operation,
      model_usage_attributes(snapshot.usage, model)
      |> put_service_tier(operation, snapshot.usage)
      |> Map.merge(accounting_attributes(snapshot, :confirmed))
      |> Map.merge(quality_attributes(snapshot.usage))
    )
  end

  def model_result(_, _, _), do: :ok

  @doc false
  def attempt_result(nil, _model, _response, _usage, _content?), do: :ok

  def attempt_result(operation, model, response, usage, content?) do
    safely(:attempt_result, :ok, fn ->
      accounting = UsageCoverage.project(usage)

      attributes(
        operation,
        usage
        |> model_usage_attributes(model)
        |> put_service_tier(operation, accounting.usage)
        |> Map.merge(quality_attributes(accounting.usage))
        |> Map.merge(accounting_attributes(accounting, :confirmed))
      )

      if response, do: attempt_response(operation, response, content?)
    end)
  end

  defp put_service_tier(
         attrs,
         %Operation{context: %Context{config: %__MODULE__{service_tier: true}}},
         usage
       ),
       do: Map.put(attrs, "gen_ai.response.service_tier", Usage.service_tier(usage))

  defp put_service_tier(attrs, _operation, _usage), do: attrs

  @doc false
  def attempt_metrics(
        %Operation{context: %Context{config: %__MODULE__{metrics: %{models: models}}}},
        metadata,
        duration,
        model,
        usage,
        result
      ) do
    {_, reason} = outcome(result)
    error = reason && Metrics.error_type(ExAgent.ErrorProjection.diagnostic(reason).type)

    attrs =
      Metrics.model_dimensions(metadata.operation, metadata.provider, metadata.model, models)
      |> Map.put("error.type", error)

    Metrics.record(
      :exagent,
      :"gen_ai.client.inference.duration",
      Metrics.seconds(duration),
      attrs
    )

    available = Usage.available_measurements(usage)
    attrs = Map.put(attrs, "exagent.accounting.quality", metadata.usage_quality)

    input =
      if Map.has_key?(available, :input_tokens) and
           (usage_input_semantics(usage, model) != "exclusive_cache" or
              match?(%{cache_read_tokens: _, cache_write_tokens: _}, available)),
         do: input_tokens(usage, model)

    Metrics.record(:exagent, :"gen_ai.client.inference.operation.input_tokens", input, attrs)

    Metrics.record(
      :exagent,
      :"gen_ai.client.inference.operation.output_tokens",
      available[:output_tokens],
      attrs
    )
  end

  def attempt_metrics(_, _, _, _, _, _), do: :ok

  @doc false
  def buffered_result(nil, _coverage), do: :ok

  def buffered_result(%Operation{} = operation, %{usage: usage} = coverage) do
    counts = Usage.available_measurements(usage)

    attrs =
      usage
      |> quality_attributes()
      |> Map.merge(accounting_attributes(coverage, :confirmed))

    case operation.kind do
      :embeddings ->
        input = if is_map_key(counts, :input_tokens), do: input_tokens(usage, nil)

        attributes(operation, Map.put(attrs, "gen_ai.usage.input_tokens", input))

        if operation.duration_metric do
          {_, dimensions} = operation.duration_metric

          dimensions =
            Map.put(dimensions, "exagent.accounting.quality", usage.accounting["quality"])

          Metrics.record(
            :exagent,
            :"gen_ai.client.embeddings.operation.input_tokens",
            input,
            dimensions
          )
        end

      :rerank ->
        attributes(
          operation,
          Map.merge(attrs, %{
            "exagent.usage.input_tokens" => counts[:input_tokens],
            "exagent.usage.output_tokens" => counts[:output_tokens],
            "exagent.usage.rerank_search_units" =>
              get_in(usage.units, ["rerank_search_units", "value"])
          })
        )

      :media ->
        attrs =
          Enum.reduce(usage.units, attrs, fn {unit, evidence}, acc ->
            key = "exagent.usage." <> unit

            Map.merge(acc, %{
              key => evidence["value"],
              (key <> ".availability") => evidence["availability"],
              (key <> ".quality") => evidence["quality"]
            })
          end)

        attributes(
          operation,
          Map.merge(attrs, %{
            "exagent.usage.input_tokens" => counts[:input_tokens],
            "exagent.usage.output_tokens" => counts[:output_tokens]
          })
        )
    end
  end

  defp model_usage_attributes(usage, model) do
    details = if match?(%Usage{}, usage), do: usage.details, else: %{}

    %{
      "gen_ai.usage.input_tokens" => input_tokens(usage, model),
      "exagent.usage.reported_input_tokens" =>
        if(usage && Usage.qualify(usage).accounting["quality"] == "reported",
          do: token(usage.input_tokens)
        ),
      "exagent.usage.normalized_input_tokens" =>
        if(usage && Usage.qualify(usage).accounting["quality"] == "normalized",
          do: token(usage.input_tokens)
        ),
      "exagent.usage.input_tokens_semantics" => usage_input_semantics(usage, model),
      "gen_ai.usage.output_tokens" => if(usage, do: token(usage.output_tokens)),
      "gen_ai.usage.cache_read.input_tokens" =>
        detail(details, [:cached_tokens, :cache_read_input_tokens]),
      "gen_ai.usage.cache_write.input_tokens" => detail(details, [:cache_creation_input_tokens]),
      "gen_ai.usage.reasoning.output_tokens" => detail(details, [:reasoning_tokens])
    }
  end

  defp quality_attributes(usage) do
    a = Usage.qualify(usage).accounting

    %{
      "exagent.usage.accounting_source" => if(usage, do: a["source"]),
      "exagent.usage.quality" => if(usage, do: a["quality"], else: "unknown"),
      "exagent.usage.provider_presence" => a["provider_presence"],
      "exagent.usage.input_availability" => a["availability"]["input"],
      "exagent.usage.output_availability" => a["availability"]["output"],
      "exagent.usage.cache_read_availability" => a["availability"]["cache_read"],
      "exagent.usage.cache_write_availability" => a["availability"]["cache_write"],
      "exagent.usage.reasoning_availability" => a["availability"]["reasoning"],
      "exagent.cost.quality" => a["cost"]["quality"],
      "exagent.cost.source" => a["cost"]["source"],
      "exagent.cost.availability" => a["cost"]["availability"],
      "exagent.cost.known_subtotal_cents" =>
        if(a["cost"]["availability"] == "partial", do: number(a["cost"]["subtotal_cents"]))
    }
  end

  defp usage_input_semantics(
         %Usage{accounting: %{"source" => source, "input_semantics" => semantics}},
         _
       )
       when source != "model", do: semantics

  defp usage_input_semantics(_, model), do: input_semantics(model)

  defp input_semantics(%ExAgent.Models.Test{}), do: "inclusive"

  defp input_semantics(_), do: "provider_reported"

  defp input_tokens(%Usage{input_tokens: input, details: details} = usage, model)
       when is_integer(input) do
    case usage_input_semantics(usage, model) do
      "exclusive_cache" ->
        read = detail(details, [:cache_read_input_tokens, :cached_tokens])
        write = detail(details, [:cache_creation_input_tokens])

        if usage.accounting && usage.accounting["source"] != "model" do
          if is_integer(read) and is_integer(write), do: input + read + write
        else
          input + (read || 0) + (write || 0)
        end

      "inclusive" ->
        input

      _ ->
        nil
    end
  end

  defp input_tokens(_, _), do: nil

  @doc false
  def model_attributes(nil, _model), do: %{}
  def model_attributes(_config, model), do: model_attributes(model)

  @doc false
  def model_attributes(model) do
    safely(:attributes, %{}, fn ->
      compact(%{
        "gen_ai.request.model" => label(ExAgent.Model.model_name(model)),
        "gen_ai.provider.name" => provider_name(ExAgent.Model.system(model))
      })
    end)
  end

  @doc false
  def provider_name(provider) do
    case label(provider) do
      "mistral_ai" -> "mistral"
      "amazon_bedrock" -> "aws.bedrock"
      "azure" -> "azure.ai.openai"
      "google" -> "gcp.gemini"
      "google_vertex" -> "gcp.vertex_ai"
      "openai_codex" -> "openai"
      "xai" -> "x_ai"
      name -> name
    end
  end

  @doc false
  # Opt-in content: `data` is the semconv-shaped plain value of `field`. It
  # reaches the redactor only within `max_content_input_bytes`; the redacted
  # value must keep the field's schema and fit `max_content_bytes` as JSON.
  def content(nil, _field, _data), do: :ok
  def content(%Operation{context: %Context{config: %{content: false}}}, _, _), do: :ok
  def content(%Operation{}, field, :invalid), do: diagnostic(:content_dropped, field)

  def content(%Operation{context: %Context{config: config}} = operation, field, data)
      when is_map_key(@content_attributes, field) do
    try do
      with true <- content_size(data, config.max_content_input_bytes, 0) >= 0,
           {:ok, safe} <- config.redact.(field, data),
           true <- content_shape?(field, safe),
           {:ok, json} <- Jason.encode(safe),
           true <- byte_size(json) <= config.max_content_bytes and String.valid?(json) do
        attributes(operation, %{Map.fetch!(@content_attributes, field) => json})
      else
        _ -> diagnostic(:content_dropped, field)
      end
    rescue
      _ -> diagnostic(:content_dropped, field)
    catch
      _, _ -> diagnostic(:content_dropped, field)
    end
  end

  @doc false
  # The model request's projection: system parts become the system
  # instructions, the rest the input messages.
  def messages(nil, _messages), do: :ok
  def messages(%Operation{context: %Context{config: %{content: false}}}, _), do: :ok

  def messages(operation, messages) do
    safely(:content_projection, :ok, fn ->
      {system, input} =
        Enum.reduce(messages, {[], []}, fn
          %Request{parts: parts}, {system, input} ->
            instructions = for %Part.System{content: text} <- parts, is_binary(text), do: text

            {system ++ Enum.map(instructions, &text_part/1),
             input ++ request_messages(Enum.reject(parts, &match?(%Part.System{}, &1)))}

          %Response{} = response, {system, input} ->
            {system, input ++ response_messages(response)}

          _, acc ->
            acc
        end)

      if system != [], do: content(operation, :system_instructions, system)
      content(operation, :input_messages, input)
    end)
  end

  @doc false
  # The model response: finish reason and model (not content), then the
  # opt-in output messages.
  def response(nil, _response), do: :ok

  def response(operation, %Response{} = response) do
    attributes(operation, response_attributes(response))
    content(operation, :output_messages, response_messages(response))
  end

  defp attempt_response(%Operation{context: %{config: config}} = operation, response, content?) do
    attributes(operation, response_attributes(response))

    if content? and config.content do
      # Provider replies enter this span before the run's retention boundary.
      case Retention.check(response.parts, config.max_content_input_bytes, :response) do
        :ok -> content(operation, :output_messages, response_messages(response))
        {:error, _} -> diagnostic(:content_dropped, :output_messages)
      end
    end
  end

  defp response_attributes(response) do
    %{
      "gen_ai.response.model" => label(response.model_name),
      "gen_ai.response.finish_reasons" => finish_reasons(response.finish_reason)
    }
  end

  @doc false
  # The run prompt as input messages.
  def prompt_messages(%Part.JobNotice{} = notice), do: request_messages([notice])
  def prompt_messages(prompt), do: [%{"role" => "user", "parts" => user_parts(prompt)}]

  defp output_messages(output) when is_binary(output),
    do: [%{"role" => "assistant", "parts" => [text_part(output)]}]

  defp output_messages(output) do
    case Jason.encode(output) do
      {:ok, json} -> output_messages(json)
      _ -> :invalid
    end
  end

  defp finish_reasons(nil), do: nil
  defp finish_reasons(reason) when reason in [:tool_call, :tool_calls], do: ["tool_call"]
  defp finish_reasons(reason) when is_atom(reason), do: [Atom.to_string(reason)]
  defp finish_reasons(_), do: nil

  # Consecutive parts of one role form one message; tool returns and retries
  # tied to a call are tool responses.
  defp request_messages(parts) do
    parts
    |> Enum.flat_map(fn
      %Part.JobNotice{} = notice ->
        [{"host", [text_part(Part.JobNotice.text(notice))]}]

      %Part.User{content: content} ->
        [{"user", user_parts(content)}]

      %Part.ToolReturn{tool_call_id: id, content: value, content_withheld: false} ->
        [{"tool", [tool_response_part(id, ExAgent.Tool.Content.preview(value))]}]

      %Part.Retry{tool_call_id: id, content: value} when is_binary(id) ->
        [{"tool", [tool_response_part(id, value)]}]

      %Part.Retry{content: value} when is_binary(value) ->
        [{"user", [text_part(value)]}]

      _ ->
        []
    end)
    |> Enum.chunk_by(&elem(&1, 0))
    |> Enum.map(fn [{role, _} | _] = group ->
      %{"role" => role, "parts" => Enum.flat_map(group, &elem(&1, 1))}
    end)
    |> Enum.reject(&(&1["parts"] == []))
  end

  defp response_messages(%Response{parts: parts}) do
    parts =
      Enum.flat_map(parts, fn
        %Part.Text{content: text, phase: phase} when is_binary(text) and phase != :commentary ->
          [text_part(text)]

        %Part.ToolCall{tool_call_id: id, tool_name: name, args: args} ->
          [%{"type" => "tool_call", "id" => id, "name" => name, "arguments" => args}]

        _ ->
          []
      end)

    if parts == [], do: [], else: [%{"role" => "assistant", "parts" => parts}]
  end

  # Only text reaches the projection; binary attachments are not content parts here.
  defp user_parts(text) when is_binary(text), do: [text_part(text)]

  defp user_parts(parts) when is_list(parts) do
    for %{"type" => "text", "text" => text} <- parts, is_binary(text), do: text_part(text)
  end

  defp user_parts(_), do: []

  defp text_part(text), do: %{"type" => "text", "content" => text}

  defp tool_response_part(id, value),
    do: %{"type" => "tool_call_response", "id" => id, "response" => value}

  defp content_shape?(field, parts) when field == :system_instructions,
    do: is_list(parts) and Enum.all?(parts, &part?/1)

  defp content_shape?(field, messages) when field in [:input_messages, :output_messages],
    do: is_list(messages) and Enum.all?(messages, &message?/1)

  defp content_shape?(_field, value), do: json_value?(value)

  defp message?(%{"role" => role, "parts" => parts} = message)
       when is_binary(role) and is_list(parts),
       do:
         Enum.all?(parts, &part?/1) and
           Enum.all?(Map.keys(message), &(&1 in ["role", "parts", "name"])) and
           (is_nil(message["name"]) or is_binary(message["name"]))

  defp message?(_), do: false

  defp part?(%{"type" => "text", "content" => text} = part) when is_binary(text),
    do: map_size(part) == 2

  defp part?(%{"type" => "tool_call", "name" => name} = part) when is_binary(name) do
    Enum.all?(Map.keys(part), &(&1 in ["type", "id", "name", "arguments"])) and
      (is_nil(part["id"]) or is_binary(part["id"])) and json_value?(part["arguments"])
  end

  defp part?(%{"type" => "tool_call_response", "response" => response} = part) do
    Enum.all?(Map.keys(part), &(&1 in ["type", "id", "response"])) and
      (is_nil(part["id"]) or is_binary(part["id"])) and json_value?(response)
  end

  defp part?(_), do: false

  defp json_value?(value) when is_binary(value) or is_number(value) or is_boolean(value),
    do: true

  defp json_value?(nil), do: true
  defp json_value?(%_{}), do: false

  defp json_value?(value) when is_map(value),
    do:
      Enum.all?(value, fn {key, val} -> (is_binary(key) or is_atom(key)) and json_value?(val) end)

  defp json_value?(value) when is_list(value), do: Enum.all?(value, &json_value?/1)
  defp json_value?(value) when is_atom(value), do: true
  defp json_value?(_), do: false

  defp content_size(_, left, depth) when left < 0 or depth > 16, do: -1
  defp content_size(value, left, _) when is_binary(value), do: left - byte_size(value)
  defp content_size(%_{}, _, _), do: -1

  defp content_size(value, left, depth) when is_map(value) do
    Enum.reduce_while(value, left, fn {key, val}, remaining ->
      remaining = content_size(key, remaining - 1, depth + 1)
      remaining = content_size(val, remaining, depth + 1)
      if remaining < 0, do: {:halt, -1}, else: {:cont, remaining}
    end)
  end

  defp content_size(value, left, depth) when is_list(value) do
    Enum.reduce_while(value, left, fn val, remaining ->
      remaining = content_size(val, remaining - 1, depth + 1)
      if remaining < 0, do: {:halt, -1}, else: {:cont, remaining}
    end)
  end

  defp content_size(value, left, _) when is_atom(value) or is_number(value) do
    # external_size counts without constructing a binary or decimal string.
    # Three bytes per external byte conservatively cover decimal integer digits
    # (log10(256) < 3), sign, float representation and UTF-8 atoms. Unlike a fixed
    # scalar charge, this rejects arbitrarily large integers before redaction.
    left - 3 * :erlang.external_size(value)
  end

  defp content_size(_, _, _), do: -1

  defp outcome({:error, %ExAgent.RunError{reason: reason, partial: %{status: :cancelled}}}),
    do: {"cancelled", reason}

  defp outcome({:error, reason}) when reason in [:cancelled, :exagent_stream_cancelled],
    do: {"cancelled", :cancelled}

  defp outcome({:error, reason}), do: {"failed", reason}

  defp outcome({:tool_error, _}), do: {"failed", :tool_error}
  defp outcome({:unknown, reason}), do: {"unknown", reason}

  defp outcome({:ok, %{status: :paused}}), do: {"paused", nil}

  defp outcome({:ok, %Response{finish_reason: reason}, _})
       when not ExAgent.Model.complete_finish?(reason),
       do: {"failed", {:incomplete_response, ExAgent.Model.normalize_finish(reason)}}

  defp outcome({:stream_response, %Response{} = response, _, _, _}),
    do: outcome({:ok, response, nil})

  defp outcome({%Part.ToolReturn{status: status}, _, reason}),
    do:
      {Atom.to_string(status),
       reason ||
         if(status in [:failed, :unknown, :denied, :validation_error, :tool_error], do: status)}

  defp outcome(_), do: {"succeeded", nil}

  defp record_error(operation, reason) do
    diagnostic = ExAgent.ErrorProjection.diagnostic(reason)

    attributes(
      operation,
      Map.new(diagnostic, fn {key, value} -> {"error." <> Atom.to_string(key), value} end)
    )

    :otel_span.set_status(operation.span, :error, diagnostic.type)
    Metrics.error_type(diagnostic.type)
  end

  defp abandoned(span, kind) do
    safely(:finish, :ok, fn ->
      if kind == :mcp do
        :otel_span.set_attribute(span, "error.type", "owner_down")
      else
        :otel_span.set_attributes(span, %{
          "exagent.status" => "cancelled",
          "exagent.usage.status" => "partial",
          "error.type" => "owner_down",
          "exagent.operation" => Atom.to_string(kind)
        })
      end

      :otel_span.set_status(span, :error, "owner_down")
      end_native(span)
    end)
  end

  defp end_native(span) do
    # The API returns a span context, not the processor admission outcome.
    # Admission/export counters belong to BoundedProcessor, not this return value.
    :otel_span.end_span(span)
  end

  defp base_attributes(kind, attributes) do
    operation =
      case kind do
        :run -> "invoke_agent"
        :model -> "chat"
        :embeddings -> "embeddings"
        :tool -> "execute_tool"
        :plan -> "plan"
        _ -> nil
      end

    compact(%{
      "exagent.profile" => @profile,
      "exagent.gen_ai.revision" => @gen_ai_revision,
      "exagent.operation" => Atom.to_string(kind),
      "gen_ai.operation.name" => operation,
      "gen_ai.tool.type" => if(kind == :tool, do: "function"),
      "gen_ai.conversation.id" =>
        if(kind in [:run, :tool, :model],
          do: attributes["exagent.session_id"] || attributes["exagent.agent_id"]
        )
    })
  end

  defp detail(details, keys) when is_map(details) do
    Enum.find_value(keys, fn key ->
      token(Map.get(details, key, Map.get(details, Atom.to_string(key))))
    end)
  end

  defp detail(_, _), do: nil
  defp token(value) when is_integer(value) and value >= 0, do: value
  defp token(_), do: nil
  defp number(value) when is_number(value) and value >= 0, do: value
  defp number(_), do: nil
  defp compact(attrs), do: Map.reject(attrs, fn {_, value} -> is_nil(value) end)

  defp safely(stage, fallback, fun) do
    fun.()
  rescue
    _ ->
      diagnostic(:failure, stage)
      fallback
  catch
    _, _ ->
      diagnostic(:failure, stage)
      fallback
  end

  @doc false
  def diagnostic(event, stage) do
    :telemetry.execute([:exagent, :observability, event], %{count: 1}, %{stage: stage})
  end
end
