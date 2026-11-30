defmodule ExAgent do
  @external_resource "README.md"

  @moduledoc stability: :stable
  @moduledoc candidate_fields: [
               :context_overflow,
               :handoffs,
               :observability,
               :output_checks,
               :output_repair,
               :output_schema_format,
               :output_stream,
               :output_strict,
               :strict_tools,
               :spend_budget
             ]
  @moduledoc "README.md"
             |> File.read!()
             |> String.split("<!-- MDOC -->")
             |> Enum.at(1)
             |> Kernel.<>("\n**Stability — Stable.**\n")

  alias ExAgent.{Model, ModelSettings, RunContext, Tool}
  alias ExAgent.Message.Part
  alias ExAgent.ExecutionScope
  alias ExAgent.Observability.OpenTelemetry, as: Observability
  alias ExAgent.Run.{Composition, Config, Lifecycle, RequestPreview, Restore}

  defstruct model: nil,
            instructions: [],
            output: :text,
            output_mode: :tool,
            output_repair: :none,
            output_schema_format: :json_schema,
            output_stream: nil,
            output_strict: false,
            strict_tools: false,
            tools: [],
            handoffs: [],
            model_settings: %ModelSettings{},
            output_retries: 1,
            tool_timeout: 30_000,
            max_concurrent_tools: nil,
            max_steps: 50,
            on_max_steps: :error,
            max_payload_bytes: 1_048_576,
            max_history_bytes: 8_388_608,
            usage_limits: nil,
            rate_limiter: nil,
            spend_budget: nil,
            context_overflow: nil,
            capabilities: [],
            output_validators: [],
            output_checks: [],
            name: nil,
            observability: nil

  @type output_validation :: :ok | {:ok, term()} | {:retry, String.t()} | {:error, term()}
  @type output_validator ::
          (term(), RunContext.t() -> output_validation())
          | {:pure, (term() -> output_validation())}
  @type output_type ::
          ExAgent.Output.schema()
          | ExAgent.Output.spec()
          | [ExAgent.Output.schema() | ExAgent.Output.spec() | :text]
          | :text
  @type instruction :: (RunContext.t() -> String.t() | [String.t()] | nil)
  @type prompt :: String.t() | [ExAgent.Message.Part.User.content_part()]
  @type t :: %__MODULE__{
          model: Model.model(),
          instructions: [Part.System.t() | instruction()],
          output: output_type(),
          output_mode: :tool | :native | :prompted,
          output_repair: :none | :lenient,
          output_schema_format: :json_schema | :compact,
          output_stream: keyword() | nil,
          output_strict: boolean(),
          strict_tools: boolean(),
          tools: [Tool.t()],
          handoffs: [ExAgent.Handoff.t()],
          model_settings: ModelSettings.t(),
          output_retries: non_neg_integer(),
          tool_timeout: pos_integer(),
          max_concurrent_tools: pos_integer() | nil,
          max_steps: pos_integer(),
          on_max_steps: :error | :final,
          max_payload_bytes: pos_integer(),
          max_history_bytes: pos_integer(),
          usage_limits: ExAgent.UsageLimits.t() | nil,
          rate_limiter: ExAgent.RateLimiter.server() | nil,
          spend_budget: ExAgent.UsageLimits.Budget.t() | nil,
          context_overflow: {module(), keyword()} | nil,
          capabilities: [module() | struct()],
          output_validators: [output_validator()],
          output_checks: [
            {atom(),
             (term(), RunContext.t() -> :ok | {:fail, String.t()})
             | {:pure, (term() -> :ok | {:fail, String.t()})}}
          ],
          name: String.t() | nil,
          observability: Observability.t() | nil
        }

  @type result :: ExAgent.Result.t()

  @agent_options ~w(model instructions output output_mode output_repair output_schema_format output_stream output_strict strict_tools tools model_settings
                    output_retries tool_timeout max_concurrent_tools max_steps on_max_steps max_payload_bytes
                    max_history_bytes usage_limits capabilities output_validators output_checks name
                    observability skills rate_limiter spend_budget context_overflow handoffs)a
  @agent_required [:model]
  @resume_required [:continuation]
  @agent_candidate_options [
    :context_overflow,
    :handoffs,
    :observability,
    :output_checks,
    :output_repair,
    :output_schema_format,
    :output_stream,
    :output_strict,
    :spend_budget,
    :strict_tools
  ]
  @shared_run_candidate_options [:observability, :on_input, :on_steering, :usage_limits]
  @child_only_options Config.child_only_options()
  @output_override_options Config.output_override_options()
  @run_candidate_options @shared_run_candidate_options ++ @output_override_options
  @preview_options [:deps, :message_history, :model_settings] ++ @output_override_options
  # -------------------------------------------------------------------------
  # Construction
  # -------------------------------------------------------------------------
  @doc validated_options: {@agent_options, @agent_required},
       candidate_options: @agent_candidate_options
  @doc """
  Build an agent from options. Use `:output` for the output spec.
  Options must be a keyword list with known, unique keys. Pass `:permissions`
  in the options for each run. The `:context_overflow`, `:handoffs`,
  `:observability` and `:spend_budget` options use candidate integrations.

  `:output` is `:text`, an object JSON Schema map, an Ecto schema module, an `ExAgent.Output` spec
  (`ExAgent.Output.tool/2` or the output function `ExAgent.Output.function/4`)
  or a list of them with at most one `:text`.
  Use `output: :text` or omit `:output` for plain text with the default output mode.

  JSON Schema output returns a string-keyed map after local JSV validation.
  Ecto modules require the optional Ecto dependency when compiling ExAgent.
  Structured output defaults to `output_mode: :tool`. Explicit `:native` sends a
  separate JSON Schema to a model declaring native support. Explicit `:prompted`
  includes the schema in a request instruction. By default the answer must
  contain just the JSON object. Prompted output also accepts one enclosing
  Markdown fence. The candidate `output_repair: :lenient` option can repair a
  completed native or prompted answer, including skipping an initial `<think>`
  block. For structured output tools it can align decoded arguments after the
  tool envelope has passed validation. Repaired data must pass JSV and any
  Ecto changeset before it can be accepted.
  Prompted output also accepts the candidate `output_schema_format: :compact`
  option to render a compact schema in the instruction, which is sent with
  the request only. Prompted output can also offer a list of two or more
  structured branches. The model selects one with a single outer key named
  after the branch. These options are available in volatile and Frame 3 runs.
  Native output takes a single object JSON Schema or Ecto schema module.

  The candidate `output_strict: true` option asks a supported backend to
  constrain structured `:native` or `:tool` output. The backend gets a
  projection of the schema. JSV and any Ecto changeset still validate its
  answer against the local definition. The default is `false`.

  The candidate `strict_tools: true` option requires a strict schema for every
  function tool. The model profile must support it, including every Fallback
  leaf. An optional argument must already accept null in the declared schema.
  The adapter projects the wire schema and local validation uses the declared
  schema. The default `false` keeps the adapter's opportunistic policy.

  The candidate `:output_stream` option configures structured output previews.
  `:stream_text_fields` lists top-level string or nullable string fields to
  publish while their values arrive. These fields must lack `enum`, `const`,
  `pattern`, `format` and `minLength`. `:not_null` holds previews until its
  fields have complete, non-null values. Each name must be offered in at least
  one branch, and the options apply to the fields offered by the selected
  branch. With `:lenient` prompted output, previews also recognize JSON after
  leading prose or a Markdown fence and skip comments inside the object.

  Valid tool schemas are prepared once on the reusable definition. Invalid
  schemas still fail as operational `RunError`s when running the agent; each
  run also checks that a prepared validator matches the tool's current schema.

  `:instructions` is a string, a function `(ExAgent.RunContext.t() -> String.t() |
  [String.t()] | nil)` or a list mixing both. Strings are the System parts of
  the conversation's first request and stay in its history. Functions are
  evaluated in list order once per run attempt, before the first model request,
  with the run's context (`deps`, `run_id`...). Like a capability's
  `instructions/2`, their text enters only the request, after the history's
  leading System parts and before capability instructions, never the history.
  A function that raises or returns another value fails the run with
  `{:capability_failed, ExAgent, :instructions, reason}`. Durable composition
  steps refuse them, as they refuse capability instructions.

  `:tool_timeout` sets the default timeout for tool calls in milliseconds,
  counted from each call's dispatch; the admission before it (hooks,
  validation, permissions, `:approve`) has a separate budget of the same
  length (see `ExAgent.Tool`). It must be a positive integer and defaults to
  30_000.
  `:max_concurrent_tools` limits the number of active calls in each parallel
  function-tool group. Use a positive integer. Without a limit, groups use
  `System.schedulers_online()`. A run can override the agent's limit.
  `:max_steps` must be a positive integer (default 50). `:output_retries`
  must be a non-negative integer (default 1). Use zero to disable output retries.

  `:rate_limiter` addresses a host-supervised local `ExAgent.RateLimiter`
  by registered atom, via name or PID. Delegated agents inherit it. A limiter
  configured with a shared adapter coordinates with other replicas.

  `:spend_budget` takes an `ExAgent.UsageLimits.Budget` for a trusted tenant or
  account. It reserves shared funds before dispatching model attempts.
  Descendants inherit the budget from their execution scope.

  `:handoffs` is a list of `ExAgent.Handoff` destinations for volatile turns.
  A generated transfer tool lets the current model ask a specialist to
  finish the turn under the same execution scope.

  `:context_overflow` accepts `{compactor, options}` for one recovery projection
  per live run after a provider rejects its input size. The default is `nil`.
  For example, use `{ExAgent.Compaction.ClearToolResults, [threshold_tokens: 0,
  keep_recent: 0]}`. See `ExAgent.Compaction` for the projection contract.

  Retention defaults are `max_payload_bytes: 1_048_576` and
  `max_history_bytes: 8_388_608`, configurable from 1 byte through 64 MiB. They measure
  uncompressed Erlang external term size after decode. Before a tool starts,
  its payload limit must accommodate the reserved return, including 4 KiB for
  usage and space for the call identity and an omission marker. A tool may
  already have performed its effect when its returned payload exceeds a limit:
  its outcome/identity are preserved with an explicit `payload_omitted` marker
  and a terminal RunError. Such history cannot be executed again automatically.

  `:skills` takes a list of `ExAgent.Skill`s that the model loads on demand. It
  adds a `load_skill` tool (plus `read_skill_file` and the skills' gated tools),
  an `ExAgent.Skills.Gate` before `:capabilities` when a skill has tools, and
  `ExAgent.Skills.Restore` after them; see `ExAgent.Skills`. Invalid skills or
  clashing tool names raise `ArgumentError`.

  `:output_validators` is a list of `fn output, ctx -> ... end` checks that run,
  in order, on a final output that already passed schema validation, before
  the run accepts it. Return `:ok`, `{:ok, output}` to replace the output for
  later validators and the result, `{:retry, message}` (or `raise
  ExAgent.ModelRetry`) to send `message` back to the model and continue the
  run, or `{:error, reason}` to fail it with `{:output_validation_failed,
  reason}`. Any other return, including a returned `%ExAgent.ModelRetry{}`,
  fails it with `{:output_validation_failed, {:invalid_validator_result, _}}`.
  Retries share the `:output_retries` budget. A validator may call
  another model through `ExAgent.run_child/4` with its `ctx`, as
  `ExAgent.Judge.output_validator/1` does, so that usage counts toward the
  run's limits. A resumed run does not check an output it already accepted.
  The run's deadline, usage limits and cancellation are checked again after the
  validators. A retry on the last step allowed by `:max_steps` ends the run with
  `{:max_steps_exceeded, max_steps}`. In durable compositions validators require typed
  output (the output tool); with text or native output the run fails with
  `{:unsupported, :output_validators_without_output_tool}`.

  A validator declared as `{:pure, fn output -> ... end}` receives only the
  validated output and must be deterministic and free of side effects. When
  every validator on a direct durable Flow branch is pure, a returned
  `{:error, reason}` certifies a veto of the confirmed output-tool response.
  Version the validator chain with the branch's `:output_ref`.

  The candidate `:output_checks` option takes a list of named checks, each
  `{name, fn output, ctx -> ... end}` or `{name, {:pure, fn output -> ... end}}`,
  with distinct atom names. Checks see the final output after guardrails and
  any output function. Return `:ok` or `{:fail, message}`. Other returns and
  exceptions are recorded as errors. These verdicts are available on the live
  result and do not change output acceptance. A deadline or cancellation
  during a check still stops the run. Frame 3 can run checks again when
  resuming an unfinished output.

  `:on_max_steps` chooses what the last allowed step does. `:error` (default)
  allows ordinary tool calls on the last step. `:final` asks for an answer in
  step `max_steps`: function tools stay declared but cannot be called, and a
  request-only instruction says the step limit was reached. Function calls in
  that step are not executed and the run fails with `{:max_steps_exceeded, max_steps}`.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    opts = ExAgent.Options.validate!(opts, "ExAgent.new", @agent_options, @agent_required)
    opts = ExAgent.Skills.expand(opts)
    capabilities = Keyword.get(opts, :capabilities, [])
    Config.capabilities!(capabilities)
    ExAgent.Run.Capabilities.guardrails!(capabilities)

    model =
      case Keyword.fetch!(opts, :model) do
        %_{} = m -> m
        spec -> resolve_model!(spec)
      end

    defaults = %__MODULE__{}

    agent = %__MODULE__{
      model: model,
      instructions: Config.instructions(Keyword.get(opts, :instructions)),
      output: Keyword.get(opts, :output, defaults.output),
      output_mode: Keyword.get(opts, :output_mode, defaults.output_mode),
      output_repair: Keyword.get(opts, :output_repair, defaults.output_repair),
      output_schema_format:
        Keyword.get(opts, :output_schema_format, defaults.output_schema_format),
      output_stream: Keyword.get(opts, :output_stream, defaults.output_stream),
      output_strict: Keyword.get(opts, :output_strict, defaults.output_strict),
      strict_tools: Keyword.get(opts, :strict_tools, defaults.strict_tools),
      tools: ExAgent.Run.Capabilities.inventory!(Keyword.get(opts, :tools, []), capabilities),
      handoffs: Keyword.get(opts, :handoffs, []),
      model_settings:
        ModelSettings.merge(
          ExAgent.Run.Capabilities.settings!(capabilities),
          Config.settings!(Keyword.get(opts, :model_settings, []))
        ),
      output_retries: Keyword.get(opts, :output_retries, defaults.output_retries),
      tool_timeout: Keyword.get(opts, :tool_timeout, defaults.tool_timeout),
      max_concurrent_tools: opts[:max_concurrent_tools],
      max_steps: Keyword.get(opts, :max_steps, defaults.max_steps),
      on_max_steps: Keyword.get(opts, :on_max_steps, defaults.on_max_steps),
      max_payload_bytes: Keyword.get(opts, :max_payload_bytes, defaults.max_payload_bytes),
      max_history_bytes: Keyword.get(opts, :max_history_bytes, defaults.max_history_bytes),
      usage_limits: Keyword.get(opts, :usage_limits),
      rate_limiter: opts[:rate_limiter],
      spend_budget: opts[:spend_budget],
      context_overflow: opts[:context_overflow],
      capabilities: capabilities,
      output_validators: Keyword.get(opts, :output_validators, []),
      output_checks: Keyword.get(opts, :output_checks, defaults.output_checks),
      name: Keyword.get(opts, :name),
      observability: Keyword.get(opts, :observability)
    }

    agent = Config.definition!(agent)
    check_model_profile!(agent)
    %{agent | tools: Enum.map(agent.tools, &prepare_tool/1)}
  end

  # What a ReqLLM profile can never do fails here, before any run.
  @doc false
  def check_model_profile!(%{model: %ExAgent.Models.ReqLLM{} = model} = agent) do
    native = if agent.output, do: agent.output_mode

    ExAgent.Models.ReqLLM.check_definition!(
      model,
      agent.tools != [] or agent.handoffs != [],
      native,
      if(agent.output_strict, do: nil, else: agent.output)
    )
  end

  def check_model_profile!(
        %{model: %ExAgent.Models.Fallback{models: models}, output_mode: :native, output: schema} =
          agent
      )
      when is_non_struct_map(schema) do
    Enum.each(models, &check_model_profile!(%{agent | model: &1}))
  end

  def check_model_profile!(_agent), do: :ok

  # Valid schemas are prepared once; an invalid one stays a run error.
  defp prepare_tool(tool) do
    case Tool.prepare(tool) do
      {:ok, prepared} -> prepared
      {:error, _} -> tool
    end
  end

  # The one-line form alone reads the provider key, on each request.
  defp resolve_model!(spec) do
    case Model.resolve(spec) do
      {:ok, %ExAgent.Models.ReqLLM{} = model} ->
        ExAgent.Models.ReqLLM.environment_credentials(model)

      {:ok, model} ->
        model

      {:error, _reason} ->
        ExAgent.Options.invalid!(
          "ExAgent.new",
          :model,
          "a model struct or a resolvable model spec"
        )
    end
  end

  # -------------------------------------------------------------------------
  # Running
  # -------------------------------------------------------------------------
  @doc validated_options: {{@output_override_options, Config}, []},
       candidate_options: @run_candidate_options
  @doc """
  Run the agent against `prompt`, returning `{:ok, result}` or `{:error, _}`.

  `prompt` is a string or a non-empty list of content parts (text, images and
  documents; see `ExAgent.Message.Part.User`). An invalid part fails with
  `{:invalid_prompt_part, index}` and an empty list or other value with
  `:invalid_prompt`, before any model request.

  Operational errors contain an `ExAgent.RunError`: its `reason` is the cause
  and `partial` preserves history, usage and the last confirmed model. Retrying
  the prompt is a new execution and can repeat effects.

  Pass options as a keyword list with known, unique keys and valid
  values. Invalid keys or values, and an agent definition changed into an
  invalid one after `new/1`, raise `ArgumentError` before any IO, including at
  stream construction. `ExAgent.RunError` is reserved for operational failures.

  Options:
    * `:deps`              — dependency value threaded into `RunContext`.
    * `:message_history`   — prior `Message.t()` list to continue from.
      Malformed history raises `ArgumentError`. Restore JSON saved with
      `ExAgent.Message.to_json/1` using `ExAgent.Message.from_json/1`.
    * `:max_payload_bytes`, `:max_history_bytes` — finite overrides of the
      definition's postdecode retention bounds. Results expose `:retention`
      measurements of history and public data, excluding live model/configuration.
    * `:model_settings`    — per-run settings overrides.
    * `:output`, `:output_mode`, `:output_repair`, `:output_schema_format`,
      `:output_strict`, `:output_stream`, `:output_checks` — candidate output
      overrides for this run. Passing `:output` resets the other six settings
      to agent defaults before applying the supplied overrides. Otherwise
      omitted settings come from the agent. Output overrides require a run
      without `:continuation`.
    * `:fixture`           — an open `ExAgent.Fixture` shared with descendants.
      Configure `:tool_stubs` on the fixture to require test substitutes.
      Without this option, a run started synchronously from an `:approve`
      callback or a compaction summarizer of a run with a fixture uses that
      fixture; pass `fixture: nil` to opt out.
    * `:stream_text`       — stream model text through the same agent loop.
    * `:on_steering`       — optional one-argument callback receiving an
      `ExAgent.Steering` handle for this volatile run. Forward it to the
      process that takes user corrections. Children opt in separately.
    * `:tool_call_deltas`  — opt in to `{:tool_call_delta, _}` previews of tool
      arguments in `run_stream/3` and Server events. Previews never enter
      history; the terminal response carries the authoritative calls.
    * `:child_events`      — `:none` (default) or `:all`. With `:all`, children
      started with `run_child/4` hand their stream elements to this run's
      stream as `{:child, lineage, element}` and inherit `:stream_text`,
      `:tool_call_deltas` and `:child_events` unless given. The stream
      terminal belongs to the root. `run_child/4` returns its outcome locally.
    * `:permissions`       — an `ExAgent.Permissions` policy or `nil` to add no policy.
    * `:approve`           — `(tool_call -> :approve | :deny)` callback for `:ask`
      rules. It cannot be combined with `:continuation`, which persists the
      request for `ExAgent.Continuation.decide/4` instead.
    * `:on_input`          — candidate one-argument callback for MCP form rounds
      on a run without `:continuation`. It receives the tool name, call reference
      and reviewed forms in `%{tool: name, call_ref: ref, forms: forms}`.
      Return `{:ok, input_responses}` (keyed by peer request ID) to send another
      round or `:deny` to settle locally. The tool worker calls it synchronously
      within the tool deadline. Children opt in separately.
    * `:usage_limits`      — candidate per-call `%ExAgent.UsageLimits{}` or `nil`. The
      run uses the lowest configured threshold for each dimension. Strict
      accounting applies if either the agent or this option requires it.
    * `:estimate_cost`     — a one-argument function of usage for a homogeneous
      model tree, or a two-argument function of model and usage for model-aware
      pricing. Return nonnegative cents for the usage supplied, or
      `{:partial, cents}` when only some of it can be priced. The callback can
      receive partial usage with both token subtotals. In either case of partial
      coverage, only the subtotal counts toward estimated limits. Returning nil
      or `:unknown` leaves the cost unknown.
      Strict monetary limits require an estimator before model admission.
    * `:deadline`          — optional absolute monotonic milliseconds; inherited
      descendants may only shorten it. Admission and native IO timeouts honor it,
      but arbitrary application callbacks are not preempted.
    * `:max_concurrent_requests` — optional positive cap, shared with descendants;
      saturated admission fails explicitly without adding a waiting queue.
    * `:max_concurrent_tools` — optional positive cap per parallel function-tool
      group. This value overrides the agent's setting. Waiting for a slot uses
      the run deadline. A continuation retains the override across attempts.
    * `:on_progress`       — optional runtime callback receiving full result-shaped
      snapshots; these contain a live model and must not be exported as JSON.
      In-flight batches include `:unknown` for unresolved calls and can show
      the effect receipt before after-tool hooks finish. A tool-output guardrail
      withholds the result until approval. In runs without a continuation,
      progress incorporates each observed task completion, including content
      transformed by its hooks and calls denied before execution. Continuation
      progress uses the writer's confirmed evidence until the batch is collected.
      Final history records outcomes in the original call order.
    * `:observability`     — optional `ExAgent.Observability.OpenTelemetry` config;
      overrides the agent default. `false` disables instrumentation for this run.
    * `:trace_context`     — ephemeral context captured with the OTel adapter;
      use for application-owned process boundaries, never persisted snapshots.
  """
  @spec run(t(), prompt(), keyword()) :: {:ok, result()} | {:error, ExAgent.RunError.t()}
  def run(agent, prompt, opts \\ []) do
    {agent, opts} = run_request!(agent, opts, "ExAgent.run")
    Lifecycle.run(agent, prompt, opts)
  end

  @doc stability: :candidate,
       validated_options: {@preview_options, []},
       candidate_options: @output_override_options
  @doc """
  Build the first model request's ExAgent projection without dispatching a run.

  The preview includes the effective System parts, messages and structured
  output declaration. The `tools` field lists the visible function tool
  definitions from `ExAgent.Tool.definition/1`. Structured output tools appear
  in `output.tools`. `output.strict` reports the requested policy and
  `output.wire_schema` shows the strict projection for supported built-ins.
  The preview includes `strict_tools: true` when the agent requires strict
  function tools.
  `projection_bytes` counts the JSON projection of messages,
  advertised tools and any native schema. `estimated_tokens` uses ExAgent's
  byte-based estimator. Both describe the ExAgent projection before provider
  encoding.

  Pass `:deps` for dynamic instructions, `:message_history` for prior
  messages, and `:model_settings` for per-request settings overrides. The output
  settings in `run/3` use the same override rules here.
  Agent instruction functions and capability `instructions/2` callbacks are
  host code and are assumed pure. `skipped_hooks` lists capability modules
  whose memory preload or `before_model_request/3` is skipped. The preview
  has no run IDs or timestamps on the new request. Request previews describe
  the input to the model. The stream's `:output_partial` describes drafts
  derived from the model's answer.

  Invalid configuration raises `ArgumentError`. Instruction failures return
  the same `{:capability_failed, module, :instructions, reason}` as a run.
  """
  @spec preview_request(t(), prompt(), keyword()) :: {:ok, map()} | {:error, term()}
  def preview_request(agent, prompt, opts \\ []) do
    label = "ExAgent.preview_request"
    opts = ExAgent.Options.validate!(opts, label, @preview_options)
    {agent, opts} = Config.output_override!(agent, opts, label)
    RequestPreview.build(agent, prompt, opts)
  end

  @doc false
  defdelegate run_options!(opts), to: Config

  # Internal entry points of Server, run_child/4 and RunStream. Besides the
  # documented options they accept the run plumbing (`:on_event`, `:run_id`,
  # `:prepend_instructions`, `:parent_context`, `:observability_operation`),
  # which the public functions reject.
  @doc false
  def run_internal(agent, prompt, opts) do
    opts = Config.internal_run_options!(opts)
    Lifecycle.run(Config.definition!(agent), prompt, opts)
  end

  @doc false
  def resume_internal(agent, reference, opts) do
    opts = Config.internal_run_options!(opts, "run", [:continuation])
    Lifecycle.resume(Config.definition!(agent), reference, opts)
  end

  @doc false
  def run_stream_internal(agent, prompt, opts) do
    opts = Config.internal_run_options!(opts)
    ExAgent.RunStream.new(Config.definition!(agent), prompt, opts)
  end

  @doc false
  def resume_stream_internal(agent, reference, opts) do
    opts = Config.internal_run_options!(opts, "run", [:continuation])
    ExAgent.RunStream.resume(Config.definition!(agent), reference, opts)
  end

  @doc validated_options: {Config, @resume_required},
       candidate_options: @shared_run_candidate_options
  @doc """
  Resume a persisted approval from an explicitly supplied trusted agent and configuration.
  The catalogue variant takes an `ExAgent.Catalog` and a runtime `:continuation`
  configuration with the Store, ID and lease settings. The exact saved
  definition, policy and model references select the agent and model codec.
  An absent version gives `{:definition_unavailable, ref}`.
  A mismatch gives `{:definition_incompatible, field}`.
  Uses the durable options of `run/3` and requires `:continuation`. The saved limits,
  the agent's limits and the candidate `:usage_limits` override all constrain the
  resumed run. Invalid options raise `ArgumentError` before accessing the
  record, including at stream construction for `resume_stream/3`.

  Pass the full v1 `:continuation` from the decision or authorized recovery
  for the run. An invalid or stale reference returns a run error with reason
  `:continuation_conflict`. A matching record that cannot resume gives
  `{:continuation_not_ready, status}` as the reason.
  """
  @spec resume(
          t() | ExAgent.Catalog.t(),
          ExAgent.Continuation.continuation_reference(),
          keyword()
        ) ::
          {:ok, result()} | {:error, ExAgent.RunError.t()}
  def resume(agent, reference, opts \\ []) do
    opts = Config.run_options!(opts, "run", @resume_required)
    Lifecycle.resume(resume_source!(agent, opts), reference, opts)
  end

  @doc false
  defdelegate validate_model_reconciliation(agent, record, config), to: Restore

  @doc validated_options: {{@child_only_options, Config}, []},
       candidate_options: @shared_run_candidate_options ++ @child_only_options
  @doc """
  Run an auxiliary/delegated agent under an existing run's execution scope.

  Accepts a `RunContext` or the state passed to a model capability and the
  shared run options. The child's agent definition supplies its output policy.
  The helper inherits dependencies and fixes ancestry, tracing and observability
  after caller options; a builder cannot replace the inherited scope. Child
  limits/policies add restrictions to all ancestors. Child progress is not
  forwarded as parent conversation history.

  Set the candidate option `:max_depth` to a positive integer to limit the
  levels in this child's subtree, counting this child. With `max_depth: 1`
  the child can run and all of its descendant calls are refused. A tighter
  ancestor limit still applies. This option is available on volatile runs.

  In a tool, get the inherited cassette with `ExAgent.RunContext.fixture/1`.
  Pass `fixture: Fixture.with_label(fixture, label)` to append a stable
  label to the child's cassette path.

  Inside a run with a persisted continuation, a child without a durable
  descriptor cannot reserve its requests in the journal: the call returns
  `{:error, %ExAgent.RunError{reason: :continuation_child_descriptor_required}}`
  without running. The execution scope decides, so a context whose
  `:continuation` was cleared is refused too. Use
  `ExAgent.Coordination.delegation_tool/2` with `:continuation` for durable
  delegation.
  """
  @spec run_child(map(), t(), prompt(), keyword()) ::
          {:ok, result()} | {:error, ExAgent.RunError.t()}
  def run_child(%{execution_scope: %ExecutionScope{} = scope} = parent, agent, prompt, opts \\ []) do
    opts = Config.child_run_options!(opts)

    # The scope, not the caller's context, knows whether a Writer journals the tree.
    durable? = Map.get(parent, :continuation) || ExecutionScope.durable?(scope)

    with :ok <- check_child_continuation(durable?, opts) do
      opts =
        opts
        |> Keyword.put_new(:deps, Map.get(parent, :deps))
        |> Keyword.put(:parent_context, parent)
        |> Keyword.put(:trace_context, Map.get(parent, :trace_context))
        |> Keyword.put(:observability, Map.get(parent, :observability))
        |> child_events(Map.get(parent, :events))

      config = Map.get(parent, :observability)

      Observability.around(
        config,
        :delegation,
        Observability.ids(parent),
        opts[:trace_context],
        fn operation ->
          run_internal(
            agent,
            prompt,
            Keyword.put(opts, :trace_context, Observability.context(operation))
          )
        end
      )
    else
      {:error, reason} -> Lifecycle.reject(Config.definition!(agent), prompt, opts, reason)
    end
  end

  defp check_child_continuation(durable?, opts) do
    cond do
      (durable? || opts[:continuation]) && Keyword.has_key?(opts, :max_depth) ->
        ExAgent.Continuation.Capabilities.reject(:max_depth)

      durable? ->
        {:error, :continuation_child_descriptor_required}

      true ->
        :ok
    end
  end

  # With child_events: :all the child hands its events to the parent's sink as
  # {:child, lineage, element} and streams like its parent; its own option
  # (inherited unless given) decides for its children.
  defp child_events(opts, %{sink: sink, child_events: :all} = events) when is_function(sink, 1) do
    child_sink = fn event -> sink.(ExAgent.RunEvent.as_child(event)) end

    opts
    |> Keyword.put_new(:child_events, :all)
    |> Keyword.put_new(:stream_text, events.stream_text)
    |> Keyword.put_new(:tool_call_deltas, events.tool_call_deltas)
    |> Keyword.put(:on_event, child_sink)
  end

  defp child_events(opts, _events), do: opts

  # Entry points of Coordination.Composition and Coordination.Flow.
  @doc false
  defdelegate restore_composition_step(
                writer,
                root,
                record,
                config,
                step,
                status,
                boundary,
                opts
              ),
              to: Composition

  @doc false
  defdelegate prepare_flow_restore(writer, root, record, config, definition, opts),
    to: Composition

  @doc false
  defdelegate run_flow_restored(node, opts), to: Composition

  @doc false
  defdelegate run_composition_step(writer, definition, step_id, opts \\ []), to: Composition

  @doc validated_options: {{@output_override_options, Config}, []},
       candidate_options: @run_candidate_options
  @doc """
  Run synchronously and return the output value directly.

  A failure raises the `ExAgent.RunError` that `run/3` would return, with its
  `reason` and `partial` progress. A run paused for a persisted approval is not
  a failure, but it has no output: `run!/3` raises `ExAgent.RunPaused`, whose
  `result` carries the `:continuation` reference for `resume/3`.
  """
  @spec run!(t(), prompt(), keyword()) :: term()
  def run!(agent, prompt, opts \\ []) do
    {agent, opts} = run_request!(agent, opts, "ExAgent.run!")

    case Lifecycle.run(agent, prompt, opts) do
      {:ok, %{status: :paused} = result} -> raise ExAgent.RunPaused, result: result
      {:ok, %{output: out}} -> out
      {:error, %ExAgent.RunError{} = error} -> raise error
    end
  end

  @doc validated_options: {{@output_override_options, Config}, []},
       candidate_options: @run_candidate_options
  @doc ~S"""
  Run the agent, returning a **lazy stream** of typed `{type, data}` elements.

  The stream runs the same tools/output/hooks/limits loop as `run/3` and ends
  with exactly one terminal: `{:result, result}` (also for a durable pause,
  with `status: :paused`) or `{:error, %ExAgent.RunError{}}`. Before it:

  | Element | Data |
  |---|---|
  | `:run_started` | `run_id`, `root_run_id`, `parent_run_id`, `attempt_id` |
  | `:run_step_started` | `step` |
  | `:steering_applied` | `step`, `correction_id` (the caller's receipt) |
  | `:run_handoff` | `step`, `from`, `to`, `call_ref` (destination identity and opaque call reference) |
  | `:text_delta`, `:commentary_delta`, `:thinking_delta` | `step`, `text` (provisional, every request) |
  | `:tool_call_delta` | `step`, `index`, `tool`, `fragment` (only with `tool_call_deltas: true`) |
  | `:output_partial` | `step`, `output` (provisional string-keyed map or Ecto struct with completed fields) |
  | `:model_response` | `step`, `response` (the accepted `%ExAgent.Message.Response{}`) |
  | `:tool_call_started` | `step`, `tool`, `call_ref`, `call` (the validated, authorized `%Part.ToolCall{}`), `args_source` (`:model` or `:reviewer`) |
  | `:tool_call_finished` | `step`, `tool`, `call_ref`, `return` (`%Part.ToolReturn{}`), `duration_ms`, `duration_measured` |
  | `:tool_data` | `step`, `call_ref`, `tool`, `part_id`, `name`, `data`, `transient` (from `ExAgent.RunContext.emit/4`) |
  | `:guardrail_tripped` | `step`, `name`, `stage` (the terminal is `{:error, %ExAgent.RunError{}}`) |
  | `:context_compacted` | `step`, `reason: :context_overflow`, `estimated_tokens_saved` |
  | `:approval_requested` | `continuation`, `pending` (identifiers of approvals and deferred calls) |
  | `:run_step_finished` | `step`, `outcome` (`:continued`, `:retry`, `:succeeded`, `:paused` or `:failed`) |
  | `{:child, lineage, element}` | a child's element with its `run_id`, `parent_run_id` and `root_run_id` (only with `child_events: :all`) |

  Every started step finishes once, before the terminal, also on pause and
  failure; a worker killed abruptly ends with the terminal alone. A call
  awaiting approval finishes in the attempt that executes it. Deltas are
  provisional: validate the terminal, not the text. Match the elements you
  need and keep a catch-all clause; new element types can be added.

  Delivery is synchronous backpressure: the run and each of its tool tasks
  hand over one element and wait until the consumer demands the next, so an
  element the consumer has not asked for is not produced. A slow consumer
  slows the run; it does not bound an adapter's own HTTP buffers.

  Accepts the options of `run/3`, including the candidate `:usage_limits`. Malformed options
  raise `ArgumentError` when constructing the stream.

  The stream closes its worker and guardian before delivering the terminal
  event, including when the consumer suspends on that event.

  Each enumeration starts a new run. Halting enumeration or killing its owner
  cancels the owned worker; effects already performed are not rolled back.
  Resume or halt a suspended Enumerable continuation in the process that
  started enumeration. Calling it with either instruction from another process
  raises `ArgumentError`.
  """
  @spec run_stream(t(), prompt(), keyword()) :: Enumerable.t()
  def run_stream(agent, prompt, opts \\ []) do
    {agent, opts} = run_request!(agent, opts, "ExAgent.run_stream")
    ExAgent.RunStream.new(agent, prompt, opts)
  end

  defp run_request!(agent, opts, label) do
    if Keyword.keyword?(opts) and Config.output_override?(opts) do
      {agent, opts} = Config.output_override!(agent, opts, label)
      {agent, opts |> Config.run_options!(label) |> ExAgent.Fixture.inherit()}
    else
      opts = opts |> run_options!() |> ExAgent.Fixture.inherit()
      {Config.definition!(agent), opts}
    end
  end

  @doc validated_options: {Config, @resume_required},
       candidate_options: @shared_run_candidate_options
  @doc """
  Open a new lazy stream for a persisted continuation. The earlier paused
  stream stays terminal. Accepts the options of `resume/3`, including
  the catalogue variant and the candidate `:usage_limits` option. Options are checked
  at construction as in `run_stream/3`.
  Use the same v1 reference as `resume/3`. Reference and readiness failures
  are emitted as `{:error, %ExAgent.RunError{}}`.
  """
  @spec resume_stream(
          t() | ExAgent.Catalog.t(),
          ExAgent.Continuation.continuation_reference(),
          keyword()
        ) ::
          Enumerable.t()
  def resume_stream(agent, reference, opts \\ []) do
    opts = Config.run_options!(opts, "run", @resume_required)
    ExAgent.RunStream.resume(resume_source!(agent, opts), reference, opts)
  end

  defp resume_source!(%ExAgent.Catalog{} = catalog, opts) do
    ExAgent.Catalog.runtime_binding!(opts[:continuation])
    catalog
  end

  defp resume_source!(agent, _opts), do: Config.definition!(agent)
end
