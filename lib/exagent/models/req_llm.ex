defmodule ExAgent.Models.ReqLLM do
  @moduledoc stability: :stable, candidate_fields: [:service_tier]
  @moduledoc """
  Model adapter over ReqLLM's public one-interaction APIs (`generate_text/3`,
  `stream_text/3` and `StreamResponse.process_stream/2`), used as published.

  **Stability — Stable.**

  ## Construction

  `new/1` takes `:model` (a catalogue string such as `"anthropic:claude-sonnet-5-5"`,
  an `LLMDB.Model` or an explicit model spec) and validates every option offline,
  raising `ArgumentError` that names the key. It resolves the catalogue locally,
  without IO, and stores a concrete `:profile` and `:reasoning_mode`. Ollama,
  LM Studio and vLLM deployment IDs without a catalogue entry resolve through
  stock's inline model spec. The instance stores a resolved `LLMDB.Model` for
  these providers.

      ExAgent.Models.ReqLLM.new(model: "openai:gpt-5.5", api_key: key,
        reasoning_mode: :enabled, reasoning_effort: "medium", total_timeout: 120_000)

  `ExAgent.new(model: "provider:id")` builds the same instance and, without
  explicit credentials, reads the provider's key on each request through
  `ReqLLM.Keys` (the `:api_key` option, then `config :req_llm`, then the
  provider's environment variable such as `ANTHROPIC_API_KEY`). The key is never
  stored in the struct, the continuation binding or a snapshot. An instance built
  with `new/1` takes an explicit `:api_key` or Anthropic `:auth_token`
  (an OAuth bearer that takes precedence over `:api_key`). A
  missing required key fails with `:missing_credentials` before IO. Stock
  Ollama Chat Completions is credential-free. Azure OpenAI also reads
  `AZURE_OPENAI_API_KEY` and `AZURE_OPENAI_BASE_URL`. Vertex uses stock ADC or
  the host's provider configuration and accepts an explicit `:auth_token`.
  The one-line form for Bedrock InvokeModel reads `AWS_BEARER_TOKEN_BEDROCK`.

  ## Profiles

  `profile: :auto` (the default) picks the profile from the provider and the
  wire surface declared by the catalogue or fixed by the stock provider.
  An explicit profile must equal it, or be `:text_v1`.

  | Profile | `:auto` when | Tools and stream | `output_mode: :native` | Reasoning |
  |---|---|---|---|---|
  | `:chat_tools_v1` | `:openai` with `openai_chat` | yes | yes | `:disabled` |
  | `:chat_tools_v1` | Ollama, LM Studio, vLLM, Groq, DeepSeek, Mistral and xAI Chat Completions | yes | no | `:disabled` |
  | `:chat_tools_v1` | `:azure` with OpenAI Chat Completions | yes | no | `:disabled` |
  | `:openrouter_chat_tools_v1` | `:openrouter` | yes | no | both |
  | `:openai_responses_v1` | `:openai` or Azure OpenAI, wire `openai_responses` | yes | yes | both |
  | `:anthropic_messages_v1` | `:anthropic` | yes | with catalogue `json.schema` | both |
  | `:anthropic_messages_v1` | `:google_vertex` Claude | yes | no | both |
  | `:anthropic_messages_v1` | `:amazon_bedrock` Claude on InvokeModel with catalogue tools | yes | no | both |
  | `:gemini_v1` | `:google` or `:google_vertex` Gemini | yes | no | both |
  | `:text_v1` | any other provider, or `:openai` without wire | buffered text only | no | catalogue default |

  A Bedrock instance with its own `:api_key` requires
  `provider_options: [region: ...]`. The one-line form takes the region from
  `AWS_REGION` and defaults to `us-east-1`. Claude with catalogue tools uses
  InvokeModel. Bedrock Converse stays on `:text_v1` because stock ReqLLM can
  merge distinct tool calls and discard execution ownership.

  Cerebras resolves to `:text_v1` because stock rewrites constraints
  inside the wrapped argument schema.

  The wire is the one `ReqLLM.model/1` declares: stock itself declares
  `openai_responses` for the OpenAI ids it routes to Responses (o-series,
  `gpt-4o`, `gpt-4.1`, `gpt-5`), so the profile follows the endpoint stock will
  call. Google models resolve to `:gemini_v1`; `profile: :text_v1` keeps the 2.x
  buffered text path. An agent's `output_mode: :prompted` reaches every profile,
  `:text_v1` included, as a text request whose instructions carry the schema.
  Tools need `tools.enabled` in the catalogue. Stock Ollama, LM Studio and
  vLLM also admit tool requests for local model IDs without catalogue
  capabilities. The host qualifies the deployed model's behavior. Chat
  Completions rejects a catalogue `tools.strict`. Function tools default to
  `strict: false`. Responses enables strict function tools when the existing
  envelope schema qualifies. It must require every object property, close
  every object and use only `type`, `properties`, `required`, `additionalProperties`, `items`,
  `anyOf`, `enum`, `minItems`/`maxItems`, numeric bounds, `pattern`,
  `description` and `title`. With `output_strict: true` (candidate), Responses
  projects output tools to a strict schema within the same envelope. Tool
  arguments must be a complete JSON object containing only the
  `"arguments"` object before a call can run.
  Duplicate keys can be rejected when stock passes through the original
  argument string, currently on buffered Responses. Stock normalizes
  arguments on other tool routes before ExAgent can check for duplicates.

  ## Reasoning

  `reasoning_mode` is `:disabled` or `:enabled`. When omitted it resolves to
  `:disabled` if the model can turn reasoning off (`reasoning.enabled` is not
  true, or the catalogue declares how to disable it) and to `:enabled` otherwise,
  for example gpt-5.5 or Claude Opus 5.5. An explicit `:disabled` the model
  cannot honour, or `:enabled` on a profile that cannot replay reasoning, raises.
  `:disabled` sends the catalogue's off control (`reasoning_effort: none`,
  Anthropic's off thinking type) when supported. A provider may still return
  reasoning. `reasoning_effort` is a string
  from the catalogue's `effort.values` (one of `minimal`, `low`, `medium`,
  `high`, `xhigh`, `max`) and requires `:enabled`.

  - **Anthropic.** Signed `thinking` and `redacted_thinking` blocks are stored in
    the response continuation and replayed byte for byte with the same
    `tool_use.input`. With `:enabled`, or when the model rejects forced tool
    choice, required tool output uses `auto`. The loop's output retries enforce
    required output. An inline catalogue model can declare
    `capabilities.tools.forced_choice` for a host-qualified endpoint.
    A fixed thinking budget that does not fit `max_tokens`
    rejects with `{:unsupported, :thinking_budget}` instead of stock's silent
    enlargement. Native output, when the catalogue declares `json.schema`,
    sends `output_config.format` with a copy of the schema reduced to what
    constrained decoding accepts (closed objects, no numeric or length bounds,
    `pattern`, `maxItems` or `minItems` above 1); the full schema is still
    checked locally. Dynamic or free-form object keys, tuples and untyped
    values cannot be expressed and raise in `ExAgent.new/1`.
  - **OpenAI Responses.** Always `store: false` with
    `include: ["reasoning.encrypted_content"]`; `previous_response_id` is never
    sent. Encrypted reasoning items are replayed from the continuation. Native
    output uses `text.format` with `strict: false` by default. The candidate
    `output_strict: true` sets `strict: true` with the projected schema.
    `max_tokens` is sent as
    `max_completion_tokens` and must be at least 16. Stock reads every status
    but `incomplete` as a stop; here only `completed` can authorize tools or
    output. `failed` is `:error`, `cancelled` is `:cancelled` and other
    non-completed statuses with a success finish become `:incomplete`. Responses
    has no sampling controls in stock, so `temperature`, `top_p` and penalties
    reject.
  - **OpenRouter.** `:enabled` replays stock `reasoning_details` unchanged and
    never forces a tool choice. Bounded `openrouter_provider` routing and
    `app_title`/`app_referer` attribution are bound to the continuation.
  - **Chat Completions.** `:chat_tools_v1` keeps plain, unsigned thinking in
    `Part.Thinking` and emits `:thinking_delta` when stock emits thinking chunks.
    It omits these parts when sending history. Provider `reasoning_details`
    and opaque or signed thinking reject. OpenAI Chat native output supports
    `output_strict: true` (candidate) via `response_format`.
    OpenAI Chat on a reasoning model sends
    `reasoning_effort: none` and `max_completion_tokens`; it requires a nil
    temperature and `max_tokens` in 1..4096 (default 4096).
  - **Gemini.** Thought signatures on thought, text and function-call parts are
    stored in the continuation by part and replayed byte for byte on their own
    part; a part whose signature differs from the continuation, or a lost one,
    fails `:invalid_history` before IO. With `:enabled`, a response whose first
    function call is unsigned rejects before any effect, because Gemini
    requires that signature back. Gemini signs only the first of parallel
    calls: stock sends its documented placeholder signature on the others and
    on portable foreign calls. Call ids are not replayed. `reasoning_effort`
    becomes `thinkingLevel` on Gemini 3 and a thinking budget on 2.5. Only
    `finishReason: STOP` can authorize tools or output: stock reads a missing
    reason, or a blocked prompt without candidates, as a stop; here they are
    `:incomplete`. A named tool choice is sent as `ANY` with
    `allowedFunctionNames` (stock would silently send `AUTO` for any other
    form), and `presence_penalty`/`frequency_penalty` reject (stock drops
    them). Stock removes `additionalProperties` from declared schemas, so the
    local envelope check is the only guard against extra keys. There is no
    native output: stock sends a response schema only from its `:object`
    operation, whose decoding joins thought text into the JSON and reads a
    blocked prompt as a stop.

  ## Tools, envelope and history

  Each tool is declared under a mandatory `{"arguments": {...}}` envelope with
  `additionalProperties: false`, and one backend-only system message explains
  it. A complete, unique-key object with the wrong envelope shape blocks the
  entire batch. The run can return a correction using its existing tool or
  output retry budget. Unparseable JSON, non-object JSON, observable duplicate
  keys and explicit stock argument errors fail immediately. The core validates
  the logical schema and tool name after envelope admission.

  History replays an enveloped call as `exagent.arguments/1`. A call rejected
  for its envelope shape uses `exagent.raw_arguments/1` in its metadata and
  replays the original object as received. Both call codecs work with the v5
  continuation. Persisted Composition and Flow leaves fail immediately on
  an invalid envelope.

  Each response stores a closed, versioned continuation (v5: profile, target,
  mode, effort, routing, codec, metadata and provider reasoning). A response is
  *native* when its continuation is valid and matches this instance. The
  profile controls which parts are sent back. Otherwise it is *foreign*, including a response
  without continuation (from `ExAgent.Models.Test` or a custom model), except a
  text-only response without continuation, which loses nothing. With
  `foreign_history: :reject` (the default) a foreign response fails with
  `{:continuation_mismatch, :target | :routing | :mode}` before IO; with
  `:portable` it is sent as text and tool calls without reasoning or signatures.
  Continuations written by 2.x (v1-v4) are still read.

  On models with `reasoning_binding: :prefix`, the adapter replays native
  reasoning only after checking the earlier input and consecutive reasoning
  blocks. If a projected request changes that input, it retires the invalid
  blocks and their predecessors. The canonical history retains the provider
  response. A reset emits `[:exagent, :model, :reasoning_prefix, :reset]`.

  ## Time, streaming and limits

  `total_timeout` bounds one operation, buffered or streamed: 120,000 ms by
  default, 1..300,000. A host guardian applies the earlier of the run and
  operation deadlines and owns one linked worker; ReqLLM's own total timeout is
  disabled to avoid orphaned work. The receive timeout (inactivity) is
  `ModelSettings.timeout`, then `http_options[:receive_timeout]`, then 60 s,
  capped by the run deadline.

  Streaming needs a tool profile and no `http_options[:adapter]`. It defaults to
  `max_tokens: 4096` and rejects values outside 1..4096. Deltas, including
  `{:thinking_delta, text}` and `{:commentary_delta, text}`, are provisional: only the validated terminal
  authorizes tools or output. The stream admits at most 4096 public chunks,
  65,536 bytes per chunk and 1,048,576 bytes in total, measured after decode with
  `:erlang.external_size/1`; this is not a predecode RAM limit or end-to-end
  backpressure. Halt, exception, deadline and owner death close the backend
  response and terminate owned work.

  ## Accounting

  Usage is `Usage.accounting` quality `"normalized"`; metrics stock does not
  report stay nil, and a report of zero input and zero output alongside output is
  unknown, not zero. Stock fills omitted counters with zero, so a dimension is
  `"available"` only with evidence: stock's `usage_reported` flag where it
  exists (input and output on every built-in wire, cache read and write on
  Anthropic), else a positive cache count. Reasoning needs the provider's own
  detail (Responses `output_tokens_details.reasoning_tokens`, a Chat
  `completion_tokens_details` count other than the whole completion); Anthropic
  reports no thinking count, so it is never available there. A zero without
  evidence is `"unavailable"` and nil.

  The tool profiles state their semantics: Chat, OpenRouter, Responses and
  Gemini input includes cached tokens (`"inclusive"`), Anthropic input excludes them
  (`"exclusive_cache"`), and output includes reasoning. `:text_v1` keeps
  stock's, unknown when absent. USD totals are estimates converted once to
  cents. A total computed while a billed dimension is unavailable is a
  `"partial"` cost (`cents` nil, `subtotal_cents` kept), and with no billed
  dimension available the cost is `"unavailable"`; cache counts are
  billed unless input is inclusive and the catalogue has no cache rate. A
  provider-reported charge (OpenRouter `cost`) stays available. Strict metric
  limits reject this contract before IO.

  ## Other options

  `:base_url` selects an instance or gateway. `:http_options` accepts `:adapter`
  (trusted transport injection, buffered only) and `:receive_timeout`.
  `:provider_options` accepts Anthropic `:anthropic_version` (`"2023-06-01"`)
  and `:stop_sequences`, and OpenRouter routing and attribution. The Responses
  profile accepts candidate `:reasoning_summary` (`:auto`, `:concise`,
  `:detailed` or the corresponding strings) with `reasoning_mode: :enabled`.
  It requests provider summaries without changing the continuation binding.
  Non-empty provider-option defaults from application configuration or model
  `extra` reject before IO.
  `:service_tier` is an OpenAI request preference. It accepts `"auto"`,
  `"default"`, `"flex"`, `"priority"`, `"fast"`, `"ultrafast"` and `"scale"`
  or the corresponding atoms. Flex requires a matching OpenAI request mapping in
  the resolved LLMDB model. A model or API without that eligibility raises
  `ArgumentError` in `new/1`. Request preflight returns a
  `%ExAgent.RequestError{reason: {:invalid_option, :service_tier}}` before IO
  if the adapter reaches it with an ineligible tier.
  Only the provider's returned tier is used for pricing.

  `:service_tier` and `:prompt_cache` are outside the continuation binding.
  OpenRouter and Anthropic take `true` or `[ttl: "5m" | "1h"]`. OpenAI takes
  `true` or `[key: key]`. Models supporting `prompt_cache_options` may add
  `ttl: "30m"` for implicit caching, or `ttl: "12h"` on Responses. Cache
  writes with a `"12h"` policy leave a partial cost when the catalogue lacks
  that rate. OpenRouter marks the last system
  message and the newest message. Anthropic uses stock ReqLLM's breakpoints on
  the last tool, the last system block and the newest message, so each request
  reads the prefix the previous one wrote; cache reads and writes are reported
  as exact usage. Gemini caches implicitly: cached prompt tokens are reported
  as `cache_read` without configuration, and `:prompt_cache` rejects.
  """
  @behaviour ExAgent.Model
  alias Elixir.ReqLLM, as: Backend
  alias ExAgent.{Message, Model, ModelProfile, ModelSettings, RequestError}
  alias ExAgent.Run.StrictTools
  alias Message.{Part, Continuation, Usage}
  require Model
  alias Backend.Message, as: BackendMessage
  alias Backend.Message.ContentPart, as: Content
  alias Backend.Message.ReasoningDetails

  alias ExAgent.Models.ReqLLM.{
    Citations,
    CloudRoute,
    HistoryCodec,
    ModelSpec,
    ReasoningPrefix,
    ResponsesPhase,
    StrictSchema
  }

  alias ExAgent.Models.ReqLLMEnvelope, as: Envelope
  alias ExAgent.Models.ReqLLMPromptCache, as: PromptCache

  @label "Models.ReqLLM"
  @profiles [
    :chat_tools_v1,
    :openrouter_chat_tools_v1,
    :openai_responses_v1,
    :anthropic_messages_v1,
    :gemini_v1,
    :text_v1
  ]
  @tool_profiles [
    :chat_tools_v1,
    :openrouter_chat_tools_v1,
    :openai_responses_v1,
    :anthropic_messages_v1,
    :gemini_v1
  ]
  @chat_profiles [:chat_tools_v1, :openrouter_chat_tools_v1]
  @openai_chat_wires %{nil => :chat_tools_v1, "openai_chat" => :chat_tools_v1}
  @catalogue_profiles %{
    openai: %{"openai_chat" => :chat_tools_v1, "openai_responses" => :openai_responses_v1},
    openrouter: %{nil => :openrouter_chat_tools_v1, "openai_chat" => :openrouter_chat_tools_v1},
    anthropic: %{nil => :anthropic_messages_v1, "anthropic_messages" => :anthropic_messages_v1},
    google: %{nil => :gemini_v1},
    azure:
      Map.merge(@openai_chat_wires, %{
        "openai_completion" => :chat_tools_v1,
        "openai_responses" => :openai_responses_v1
      }),
    google_vertex: %{"gemini" => :gemini_v1, "anthropic_messages" => :anthropic_messages_v1},
    amazon_bedrock: %{"anthropic_messages" => :anthropic_messages_v1},
    ollama: @openai_chat_wires,
    lmstudio: @openai_chat_wires,
    vllm: @openai_chat_wires,
    groq: @openai_chat_wires,
    deepseek: @openai_chat_wires,
    mistral: @openai_chat_wires,
    xai: @openai_chat_wires,
    # Stock Cerebras strips constraints in the wrapped argument schema.
    cerebras: %{nil => :text_v1, "openai_chat" => :text_v1}
  }
  @gemini_levels ["minimal", "low", "medium", "high"]
  @gemini_efforts ["low", "medium", "high"]
  @openai_nondefault_tiers ~w(flex priority fast ultrafast scale)
  @openai_tiers ~w(auto default) ++ @openai_nondefault_tiers
  @anthropic_version "2023-06-01"

  @efforts %{
    "minimal" => :minimal,
    "low" => :low,
    "medium" => :medium,
    "high" => :high,
    "xhigh" => :xhigh,
    "max" => :max
  }
  @max_total_timeout 300_000
  @options ~w(model profile api_key auth_token base_url reasoning_mode reasoning_effort total_timeout foreign_history prompt_cache service_tier provider_options http_options)a
  @required_options [:model]

  @derive {Inspect, except: [:api_key, :auth_token, :http_options]}
  defstruct [
    :model,
    :api_key,
    :auth_token,
    :base_url,
    :reasoning_mode,
    :reasoning_effort,
    :prompt_cache,
    :service_tier,
    profile: :auto,
    total_timeout: 120_000,
    foreign_history: :reject,
    provider_options: [],
    http_options: [],
    credentials: :instance
  ]

  @type profile ::
          :chat_tools_v1
          | :openrouter_chat_tools_v1
          | :openai_responses_v1
          | :anthropic_messages_v1
          | :gemini_v1
          | :text_v1

  @type t :: %__MODULE__{
          model: String.t() | map() | tuple(),
          api_key: String.t() | nil,
          auth_token: String.t() | nil,
          base_url: String.t() | nil,
          profile: :auto | profile(),
          reasoning_mode: :disabled | :enabled | nil,
          reasoning_effort: String.t() | nil,
          total_timeout: 1..300_000,
          prompt_cache: boolean() | keyword() | nil,
          service_tier: String.t() | atom() | nil,
          foreign_history: :reject | :portable,
          provider_options: keyword(),
          http_options: keyword(),
          credentials: :instance | :environment
        }

  @doc validated_options: {@options, @required_options},
       candidate_options: [:service_tier],
       candidate_variants: [:reasoning_summary]
  @doc """
  Build an adapter instance; `:model` is required.

  Options: `:model`, `:profile` (`:auto` or a profile atom), `:api_key`,
  `:auth_token`, `:base_url`, `:reasoning_mode` (`:disabled` or `:enabled`),
  `:reasoning_effort` (a string), `:total_timeout` (1..300,000 ms, default
  120,000), `:foreign_history` (`:reject` or `:portable`), `:prompt_cache`, `:service_tier`,
  `:provider_options` and `:http_options`. Unknown, duplicate or missing options,
  values of the wrong type, a model the catalogue cannot resolve, a profile that
  contradicts the catalogue, an unsupported reasoning mode or effort and a
  `:prompt_cache` or `:service_tier` the provider cannot honour raise
  `ArgumentError`, offline and without reading credentials. The result stores
  the resolved profile and reasoning mode.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    opts = ExAgent.Options.validate!(opts, @label, @options, @required_options)
    build!(struct(__MODULE__, opts))
  end

  @doc """
  Stateless continuation codec. Credentials and client configuration come from
  the host's freshly constructed adapter on restore.
  """
  def codec do
    %{
      dump: fn %__MODULE__{} -> {:ok, %{}} end,
      load: fn %__MODULE__{} = model, state when state == %{} -> {:ok, model} end
    }
  end

  @doc false
  # The one-line form of `ExAgent.new/1` reads the provider key per request.
  def environment_credentials(%__MODULE__{api_key: nil, auth_token: nil} = model),
    do: %{model | credentials: :environment}

  def environment_credentials(%__MODULE__{} = model), do: model

  defp build!(model) do
    spec? = is_binary(model.model) or is_map(model.model) or is_tuple(model.model)
    check!(spec?, :model, "a catalogue string or a model spec")
    check!(nil_or_binary?(model.api_key), :api_key, "nil or a string")
    check!(nil_or_binary?(model.auth_token), :auth_token, "nil or a string")
    check!(valid_endpoint?(model.base_url), :base_url, "nil or an http(s) URL without userinfo")

    check!(
      is_integer(model.total_timeout) and model.total_timeout in 1..@max_total_timeout,
      :total_timeout,
      "an integer in 1..300000 (milliseconds)"
    )

    check!(model.profile in [:auto | @profiles], :profile, enumeration([:auto | @profiles]))

    check!(
      model.reasoning_mode in [nil, :disabled, :enabled],
      :reasoning_mode,
      ":disabled or :enabled"
    )

    check!(
      is_nil(model.reasoning_effort) or is_binary(model.reasoning_effort),
      :reasoning_effort,
      "nil or a string"
    )

    cache? =
      is_boolean(model.prompt_cache) or is_nil(model.prompt_cache) or
        Keyword.keyword?(model.prompt_cache)

    check!(cache?, :prompt_cache, "nil, a boolean or a keyword list")

    check!(
      model.foreign_history in [:reject, :portable],
      :foreign_history,
      ":reject or :portable"
    )

    check!(Keyword.keyword?(model.provider_options), :provider_options, "a keyword list")
    check!(Keyword.keyword?(model.http_options), :http_options, "a keyword list")
    check!(model.credentials in [:instance, :environment], :credentials, ":instance")

    resolved =
      case ModelSpec.resolve(model.model) do
        {:ok, resolved} -> resolved
        _ -> ExAgent.Options.invalid!(@label, :model, "a model the ReqLLM catalogue resolves")
      end

    profile = resolve_profile!(model.profile, resolved)
    mode = resolve_mode!(model.reasoning_mode, profile, resolved)
    model = %{model | profile: profile, reasoning_mode: mode}
    validate_effort!(model, resolved)

    check!(
      valid_reasoning_summary?(model),
      :reasoning_summary,
      ":auto, :concise or :detailed with enabled OpenAI Responses reasoning"
    )

    case invalid_pricing_option(model, resolved) do
      nil -> :ok
      {key, expectation} -> ExAgent.Options.invalid!(@label, key, expectation)
    end

    validate_prompt_cache!(model.prompt_cache, resolved)
    CloudRoute.validate_bedrock_region!(model, resolved, @label)
    if ModelSpec.local_provider?(resolved.provider), do: %{model | model: resolved}, else: model
  end

  defp invalid_pricing_option(model, resolved) do
    tier = tier_name(model.service_tier)

    cond do
      tier != nil and resolved.provider != :openai ->
        {:service_tier, "nil for models outside OpenAI"}

      tier != nil and tier not in @openai_tiers ->
        {:service_tier, "one of " <> enumeration(@openai_tiers) <> " or the corresponding atom"}

      tier == "flex" and not flex_eligible?(resolved) ->
        {:service_tier, "an eligible OpenAI model and API in the LLMDB catalogue for Flex"}

      Keyword.keyword?(model.provider_options) and
        Keyword.has_key?(model.provider_options, :anthropic_version) and
          (resolved.provider != :anthropic or
             model.provider_options[:anthropic_version] != @anthropic_version) ->
        {:anthropic_version, inspect(@anthropic_version) <> " for Anthropic models"}

      true ->
        nil
    end
  end

  defp flex_eligible?(resolved) do
    extra = resolved.extra || %{}
    experimental = extra[:experimental] || extra["experimental"] || %{}

    case experimental do
      %{"modes" => %{"flex" => %{"provider" => %{"body" => %{"service_tier" => "flex"}}} = flex}} ->
        api =
          if catalogue_profile(resolved) == :openai_responses_v1,
            do: "responses",
            else: "chat_completions"

        apis = Map.get(flex, "apis", [api])
        Map.get(flex, "supported", true) == true and is_list(apis) and api in apis

      _ ->
        false
    end
  end

  defp pricing_options!(model, resolved) do
    case invalid_pricing_option(model, resolved) do
      nil -> :ok
      {key, _} -> fail!({:invalid_option, key})
    end
  end

  defp tier_name(tier) when is_atom(tier) and not is_nil(tier), do: Atom.to_string(tier)
  defp tier_name(tier), do: tier

  # The request repeats this check as a guard for structs built without `new/1`.
  defp validate_prompt_cache!(cache, resolved) do
    PromptCache.resolve!(cache, resolved.provider, catalogue_profile(resolved))
    :ok
  catch
    {:req_llm_adapter, _reason} ->
      expectation =
        case resolved.provider do
          provider when provider in [:openrouter, :anthropic] ->
            ~s(nil, a boolean or [ttl: "5m" | "1h"] for #{inspect(provider)})

          :openai ->
            ~s(nil, a boolean or keyword options for :openai with an optional 1..256-byte key ) <>
              ~s(and "30m" TTL, with "12h" also supported on Responses)

          other ->
            "nil or false for #{inspect(other)} " <>
              "(prompt caching supports :openrouter, :openai and :anthropic)"
        end

      ExAgent.Options.invalid!(@label, :prompt_cache, expectation)
  end

  defp resolve_profile!(:auto, resolved), do: catalogue_profile(resolved)
  defp resolve_profile!(:text_v1, _resolved), do: :text_v1

  defp resolve_profile!(profile, resolved) do
    case catalogue_profile(resolved) do
      ^profile ->
        profile

      declared ->
        raise ArgumentError,
              "#{label(resolved)} declares profile #{inspect(declared)}, not #{inspect(profile)}; " <>
                "use profile: :auto or :text_v1"
    end
  end

  # Match the declared wire and the stock formatter's family dispatch where
  # the provider does not declare a protocol for every model.
  defp catalogue_profile(resolved) do
    wires = Map.get(@catalogue_profiles, resolved.provider, %{})
    Map.get(wires, CloudRoute.wire(resolved, wire(resolved)), :text_v1)
  end

  defp wire(resolved) do
    extra = if is_map(resolved.extra), do: resolved.extra, else: %{}
    wire = Map.get(extra, :wire, Map.get(extra, "wire"))
    protocol = if is_map(wire), do: Map.get(wire, :protocol, Map.get(wire, "protocol"))

    cond do
      is_binary(protocol) ->
        protocol

      is_atom(protocol) and not is_nil(protocol) and not is_boolean(protocol) ->
        Atom.to_string(protocol)

      true ->
        nil
    end
  end

  defp resolve_mode!(requested, profile, resolved) do
    disable? = can_disable?(profile, resolved)
    enable? = can_enable?(profile, resolved)

    case requested do
      nil when disable? ->
        :disabled

      nil when enable? ->
        :enabled

      nil ->
        raise ArgumentError,
              "#{label(resolved)} (profile #{inspect(profile)}) cannot turn reasoning off and " <>
                "cannot replay it; use a model or profile that supports one of them"

      :disabled when disable? ->
        :disabled

      :disabled ->
        raise ArgumentError,
              "#{label(resolved)} (profile #{inspect(profile)}) cannot turn reasoning off; " <>
                "use reasoning_mode: :enabled"

      :enabled when enable? ->
        :enabled

      :enabled ->
        raise ArgumentError,
              "#{label(resolved)} (profile #{inspect(profile)}) does not support " <>
                "reasoning_mode :enabled; use :disabled"
    end
  end

  defp reasoning?(resolved), do: caps(resolved, [:reasoning, :enabled]) == true

  defp can_disable?(profile, resolved) do
    cond do
      not reasoning?(resolved) ->
        true

      profile == :text_v1 ->
        false

      profile == :chat_tools_v1 ->
        resolved.provider == :deepseek or
          (resolved.provider == :openai and none_capable?(resolved))

      profile in [:openrouter_chat_tools_v1, :openai_responses_v1] ->
        none_capable?(resolved)

      profile in [:anthropic_messages_v1, :gemini_v1] ->
        caps(resolved, [:reasoning, :thinking, :disable_supported]) == true

      true ->
        false
    end
  end

  # `:text_v1` sends no reasoning control: its mode is the catalogue default.
  defp can_enable?(profile, resolved),
    do:
      reasoning?(resolved) and
        profile in [
          :text_v1,
          :openrouter_chat_tools_v1,
          :openai_responses_v1,
          :anthropic_messages_v1,
          :gemini_v1
        ]

  defp none_capable?(resolved) do
    caps(resolved, [:reasoning, :effort, :supported]) == true and
      "none" in effort_values(resolved) and
      caps(resolved, [:reasoning, :thinking, :disable_supported]) == true
  end

  defp effort_values(resolved),
    do: Enum.map(caps(resolved, [:reasoning, :effort, :values]) || [], &to_string/1)

  defp validate_effort!(%{reasoning_effort: nil}, _resolved), do: :ok

  defp validate_effort!(%{reasoning_effort: effort} = model, resolved) do
    values = caps(resolved, [:reasoning, :effort, :values])

    cond do
      model.reasoning_mode != :enabled ->
        raise ArgumentError,
              "#{label(resolved)}: reasoning_effort requires reasoning_mode: :enabled"

      model.profile == :text_v1 ->
        raise ArgumentError,
              "#{label(resolved)} (profile :text_v1) sends no reasoning control; " <>
                "omit reasoning_effort or use a reasoning profile"

      model.profile == :gemini_v1 and effort not in gemini_efforts(resolved) ->
        raise ArgumentError,
              "#{label(resolved)}: invalid reasoning_effort #{inspect(effort)}; " <>
                "expected one of #{inspect(gemini_efforts(resolved))}"

      not Map.has_key?(@efforts, effort) or
          (is_list(values) and effort not in effort_values(resolved)) ->
        allowed = if is_list(values), do: effort_values(resolved), else: Map.keys(@efforts)

        raise ArgumentError,
              "#{label(resolved)}: invalid reasoning_effort #{inspect(effort)}; " <>
                "expected one of #{inspect(Enum.filter(allowed, &Map.has_key?(@efforts, &1)))}"

      true ->
        :ok
    end
  end

  # Stock moves other efforts to another thinking level or budget (none ->
  # minimal, xhigh and max -> high) and a level the model lacks to the closest
  # one it lists. Only these reach the wire as requested: the catalog's levels
  # when it lists them, as stock reads them, else the three every model has.
  defp gemini_efforts(resolved) do
    extra = resolved.extra || %{}

    listed =
      (extra["reasoning_options"] || extra[:reasoning_options] || [])
      |> List.wrap()
      |> Enum.find_value(fn
        %{"type" => "effort", "values" => values} when is_list(values) -> values
        %{type: :effort, values: values} when is_list(values) -> values
        _ -> nil
      end)

    if listed,
      do:
        Enum.filter(@gemini_levels, &(&1 in Enum.map(listed, fn value -> to_string(value) end))),
      else: @gemini_efforts
  end

  defp label(resolved), do: inspect("#{resolved.provider}:#{resolved.id}")
  defp check!(valid?, key, expected), do: ExAgent.Options.check!(valid?, @label, key, expected)
  defp nil_or_binary?(value), do: is_nil(value) or is_binary(value)
  defp enumeration(values), do: Enum.map_join(values, ", ", &inspect/1)
  defp caps(resolved, path), do: get_in(resolved.capabilities || %{}, path)

  # A struct literal or a struct update can bypass `new/1`; settle it the same way.
  defp settle!(%__MODULE__{profile: profile, reasoning_mode: mode} = model)
       when profile in @profiles and mode in [:disabled, :enabled],
       do: model

  defp settle!(%__MODULE__{} = model), do: build!(model)

  @doc false
  # Static agent checks for `ExAgent.new/1`: what this profile can never do.
  def check_definition!(%__MODULE__{} = model, tools?, output_mode, output \\ nil) do
    model = settle!(model)
    {:ok, resolved} = ModelSpec.resolve(model.model)
    name = "#{label(resolved)} (profile #{inspect(model.profile)})"

    if tools? and resolved.provider == :amazon_bedrock and model.profile == :text_v1 do
      raise ArgumentError,
            "#{name} does not support tools: stock Bedrock Converse can merge parallel calls " <>
              "and lose execution ownership. Tools require Claude on InvokeModel. " <>
              "See https://hexdocs.pm/exagent/models-and-limits.html#amazon-bedrock-converse"
    end

    if tools? and not tools_supported?(model, resolved),
      do:
        raise(
          ArgumentError,
          "#{name} does not support tools; use a model whose catalogue declares tools and a tool profile"
        )

    if output_mode == :native and not native_supported?(model, resolved),
      do:
        raise(
          ArgumentError,
          "#{name} does not support output_mode :native; use :tool or :prompted"
        )

    if output_mode == :native and output != nil,
      do: native_schema!(model, ExAgent.OutputSchema.json_schema(output), name)

    :ok
  end

  # A schema the profile's native format can never express fails at definition.
  defp native_schema!(model, schema, name) do
    native_format(model.profile, Envelope.schema!(schema))
  catch
    {:req_llm_adapter, {:unsupported, {:native_schema, keyword}}} ->
      raise ArgumentError,
            "#{name} cannot express the output schema in native output (#{keyword}); use :tool or :prompted"

    {:req_llm_adapter, reason} ->
      raise ArgumentError,
            "#{name} cannot express the output schema in native output (#{inspect(reason)}); use :prompted"
  end

  @impl true
  def model_name(model) do
    case ModelSpec.resolve(model.model) do
      {:ok, resolved} -> resolved.id
      _ -> "unresolved"
    end
  end

  @impl true
  def system(model) do
    case ModelSpec.resolve(model.model) do
      {:ok, resolved} -> to_string(resolved.provider)
      _ -> "req_llm"
    end
  end

  @impl true
  def profile(model) do
    default = %ModelProfile{accounting_quality: :normalized}

    with {:ok, resolved} <- ModelSpec.resolve(model.model) do
      model = settle!(model)
      input = (resolved.modalities || %{})[:input] || []
      tools? = tools_supported?(model, resolved)
      native? = native_supported?(model, resolved)

      %{
        default
        | supports_tools: tools?,
          forced_tool_choice: tools? and forced_tool_choice?(model, resolved),
          supports_image_input: :image in input,
          supports_audio_input:
            HistoryCodec.supports_audio_input?(resolved.provider, model.profile, input),
          file_references: HistoryCodec.file_references(resolved.provider, model.profile, input),
          supports_image_tool_results: image_results?(model, resolved),
          supports_json_schema_output: native?,
          strict_output_modes: strict_output_modes(model, resolved, native?, tools?),
          strict_tools: strict_function_tools?(model, resolved, tools?),
          reasoning_binding: reasoning_binding(model, resolved)
      }
    else
      _ -> default
    end
  rescue
    _ -> %ModelProfile{accounting_quality: :normalized}
  end

  @doc false
  def strict_output_projection(model, params) do
    case ModelSpec.resolve(model.model) do
      {:ok, resolved} -> strict_output_projection(settle!(model), resolved, params)
      _ -> {:error, {:unsupported, :strict_output}}
    end
  end

  defp strict_output_projection(model, resolved, params) do
    with :ok <- check_strict_output(model, resolved, params) do
      case model.profile do
        :anthropic_messages_v1 -> strict_anthropic_projection(params.output_object.json_schema)
        _ -> StrictSchema.openai(params)
      end
    end
  end

  defp check_strict_output(model, resolved, %{output_strict: true} = params) do
    tools? = tools_supported?(model, resolved)
    native? = native_supported?(model, resolved)

    ModelProfile.check_strict_output(
      %ModelProfile{
        supports_tools: tools?,
        supports_json_schema_output: native?,
        strict_output_modes: strict_output_modes(model, resolved, native?, tools?)
      },
      params
    )
  end

  defp check_strict_output(_, _, _), do: :ok

  defp strict_output_projection!(model, resolved, %{output_strict: true} = params) do
    case strict_output_projection(model, resolved, params) do
      {:ok, wire} -> wire
      {:error, _} -> fail!({:unsupported, :strict_output})
    end
  end

  defp strict_output_projection!(_, _, _), do: nil

  defp strict_function_projection(model, resolved, %{strict_tools: true, function_tools: tools}) do
    if strict_function_tools?(model, resolved, tools_supported?(model, resolved)) do
      case StrictSchema.function_tools(tools) do
        {:error, {name, path, _reason}} -> StrictTools.unsupported(name, path)
        ok -> ok
      end
    else
      {:error, {:unsupported, :strict_tools}}
    end
  end

  defp strict_function_projection(_, _, _), do: {:ok, %{}}

  @impl true
  def request(model, messages, settings, params),
    do: interaction(model, messages, settings, params, :buffered)

  @impl true
  def validate_resume(model, messages, settings, params),
    do: interaction(model, messages, settings, params, :preflight)

  # --- continuation binding --------------------------------------------------

  @impl true
  def continuation_binding(model) do
    with {:ok, resolved} <- ModelSpec.resolve(model.model) do
      model = settle!(model)
      validate_provider_defaults!(resolved)
      validate_profile!(model, resolved)
      validate_reasoning_mode!(model, resolved)
      model_binding(model, resolved)
    else
      _ -> {:error, :invalid_model_binding}
    end
  rescue
    _ -> {:error, :invalid_model_binding}
  catch
    {:req_llm_adapter, {:unsupported_options, :provider_defaults} = reason} -> {:error, reason}
    _, _ -> {:error, :invalid_model_binding}
  end

  # Text has no tool effects to pause on and keeps the 2.x nil binding.
  defp model_binding(%{profile: :text_v1}, _resolved), do: {:ok, nil}

  defp model_binding(model, resolved) do
    route = request_route!(model, resolved)

    {:ok,
     %{
       "version" => 2,
       "adapter" => "req_llm",
       "provider" => to_string(resolved.provider),
       "model" => resolved.id,
       "endpoint" => route.base_url || route.endpoint,
       "profile" => to_string(model.profile),
       "reasoning_mode" => to_string(model.reasoning_mode),
       "reasoning_effort" => model.reasoning_effort,
       "capabilities" => binding_capabilities(model, resolved),
       "routing" => route.identity
     }}
  end

  # Catalogue facts the Chat profiles' wire behavior depends on, as 2.x bound them.
  defp binding_capabilities(%{profile: :chat_tools_v1}, %{provider: :deepseek} = resolved) do
    if reasoning?(resolved), do: %{"thinking" => "disabled"}
  end

  defp binding_capabilities(%{profile: :chat_tools_v1}, resolved) do
    if reasoning?(resolved), do: chat_capabilities(resolved, none_reasoning(resolved))
  end

  defp binding_capabilities(%{profile: :openrouter_chat_tools_v1} = model, resolved) do
    reasoning =
      cond do
        model.reasoning_mode == :enabled -> %{"enabled" => true}
        reasoning?(resolved) -> none_reasoning(resolved)
        true -> %{"enabled" => false}
      end

    chat_capabilities(resolved, reasoning)
  end

  defp binding_capabilities(_model, _resolved), do: nil

  defp chat_capabilities(resolved, reasoning) do
    %{
      "tools" =>
        Continuation.metadata!(Map.take(resolved.capabilities.tools, [:enabled, :strict])),
      "reasoning" => reasoning,
      "protocol" => "openai_chat"
    }
  end

  defp none_reasoning(resolved) do
    %{
      "enabled" => true,
      "disable_supported" => true,
      "effort_supported" => true,
      "effort_values" => resolved |> effort_values() |> Enum.uniq() |> Enum.sort()
    }
  end

  @doc false
  # Binding v1 (2.x) in the v2 vocabulary: `tool_profile` becomes `profile`, nil
  # and "none" become "disabled" and `output_profile` disappears, because native
  # output is a property of the profile. 2.x never bound the effort.
  def canonical_binding(%{"version" => 1, "adapter" => "req_llm"} = stored, current) do
    mode = if stored["reasoning_mode"] == "enabled", do: "enabled", else: "disabled"

    effort =
      case current do
        %{"adapter" => "req_llm", "reasoning_effort" => effort} when mode == "enabled" -> effort
        _ -> nil
      end

    %{
      "version" => 2,
      "adapter" => "req_llm",
      "provider" => stored["provider"],
      "model" => stored["model"],
      "endpoint" => stored["endpoint"],
      "profile" => stored["tool_profile"],
      "reasoning_mode" => mode,
      "reasoning_effort" => effort,
      "capabilities" => stored["capabilities"],
      "routing" => stored["routing"]
    }
  end

  def canonical_binding(stored, _current), do: stored

  defp effective_endpoint(%{profile: profile} = model, %{provider: :azure} = resolved)
       when profile in [:chat_tools_v1, :openai_responses_v1],
       do: CloudRoute.azure_endpoint(model, resolved)

  defp effective_endpoint(model, resolved) do
    {:ok, provider} = Backend.provider(resolved.provider)
    Backend.Provider.Options.effective_base_url(provider, resolved, base_url: model.base_url)
  end

  # --- interaction -----------------------------------------------------------

  defp interaction(model, messages, settings, params, mode) do
    with {:ok, resolved} <- ModelSpec.resolve(model.model) do
      pricing_options!(model, resolved)
      model = settle!(model)
      validate_provider_defaults!(resolved)
      validate_profile!(model, resolved)
      route = request_route!(model, resolved)
      output_projection = strict_output_projection!(model, resolved, params)

      function_projections =
        case strict_function_projection(model, resolved, params) do
          {:ok, projections} -> projections
          {:error, reason} -> fail!(reason)
        end

      credential = credential!(model, resolved)
      validate_auth!(model, resolved)
      validate_reasoning_mode!(model, resolved)
      validate_text_anthropic!(model, resolved, messages)

      cache =
        PromptCache.resolve!(model.prompt_cache, resolved.provider, catalogue_profile(resolved))

      settings = settings || %ModelSettings{}
      settings = stream_settings!(model, settings, mode)
      settings = reasoning_settings!(model, resolved, settings)

      definitions =
        prepare_definitions(model, resolved, params, output_projection, function_projections)

      opts =
        model
        |> options!(resolved, settings, params, route, definitions, credential, output_projection)
        |> PromptCache.put_options(cache)

      {context, prefix, resets} =
        HistoryCodec.request_context!(
          messages,
          history_target(model, resolved, route, params),
          model.foreign_history,
          definitions,
          opts
        )

      unless ReasoningPrefix.retry_safe?(resets, params.idempotency_key),
        do: fail!(:retry_model_request_changed)

      if mode == :preflight do
        :ok
      else
        case ExAgent.Observability.ReqLLM.check_ownership() do
          :ok -> :ok
          {:error, reason} -> fail!(reason)
        end

        context = PromptCache.put_breakpoints(context, cache)
        ReasoningPrefix.report(resets, resolved, params.attempt_observation)

        case invoke(model, resolved, context, opts, params.deadline, mode) do
          {:ok, response} ->
            prefix =
              ReasoningPrefix.provider_result(
                response,
                prefix,
                resolved,
                params.attempt_observation
              )

            finish = resolved |> catalogue_profile() |> finish_reason(response)
            response = %{response | finish_reason: Model.normalize_finish(finish)}
            streamed? = mode != :buffered

            cond do
              Map.get(params, :output_strict) == true and
                  Backend.Response.refusals(response) != [] ->
                response_error(
                  {:unsupported, :refused_output},
                  response,
                  resolved,
                  route,
                  model,
                  params.output_mode,
                  streamed?
                )

              Model.complete_finish?(response.finish_reason) ->
                accepted =
                  response!(response, resolved, route, model, params.output_mode, streamed?)

                {:ok, ReasoningPrefix.bind_response(accepted, prefix), model}

              true ->
                response_error(
                  {:incomplete_response, response.finish_reason},
                  response,
                  resolved,
                  route,
                  model,
                  params.output_mode,
                  streamed?
                )
            end

          {:error, error} ->
            {:error, safe_error(error, resolved.provider)}
        end
      end
    else
      {:error, _} -> {:error, %RequestError{provider: :req_llm, reason: :invalid_model}}
    end
  rescue
    _ in [ArgumentError, KeyError, FunctionClauseError] ->
      {:error, %RequestError{provider: :req_llm, reason: :invalid_message_or_options}}

    error ->
      {:error, safe_error(error, :req_llm)}
  catch
    {:req_llm_adapter, %RequestError{} = error} -> {:error, error}
    {:req_llm_adapter, reason} -> {:error, %RequestError{provider: :req_llm, reason: reason}}
  end

  defp request_route!(
         %{profile: :anthropic_messages_v1} = model,
         %{provider: :amazon_bedrock} = resolved
       ) do
    if model.base_url, do: fail!({:unsupported_options, :base_url})
    validate_options!(model, resolved, nil)
    CloudRoute.bedrock_invoke_route!(model, resolved)
  end

  defp request_route!(model, resolved) do
    {endpoint, base_url} = endpoints(model, resolved)
    validate_options!(model, resolved, base_url)
    {options, identity} = CloudRoute.options!(model, resolved, base_url)

    %{
      endpoint: endpoint,
      base_url: base_url,
      provider_options: options,
      identity: identity || routing_identity(model)
    }
  end

  # Use the history endpoint, which can differ from the request URL on 2.x Chat.
  defp history_target(model, resolved, route, params) do
    %{
      profile: model.profile,
      provider: resolved.provider,
      model: resolved.id,
      endpoint: route.endpoint,
      routing: route.identity,
      reasoning_mode: model.reasoning_mode,
      reasoning_effort: model.reasoning_effort,
      reasoning_binding: reasoning_binding(model, resolved),
      strict_tools: Map.get(params, :strict_tools, false),
      catalogue_reasoning?: reasoning?(resolved),
      responses?: catalogue_profile(resolved) == :openai_responses_v1,
      tool_profile?: model.profile in @tool_profiles,
      image_tool_results?: image_results?(model, resolved),
      input_modalities: (resolved.modalities || %{})[:input] || []
    }
  end

  defp reasoning_binding(model, resolved),
    do: ReasoningPrefix.binding(model.profile, resolved.provider_model_id || resolved.id)

  # The 2.x OpenAI Chat, OpenRouter and text paths keep their historical
  # endpoint identity. The new routes bind the effective endpoint they call.
  defp endpoints(%{profile: profile, base_url: override}, %{provider: :google_vertex})
       when profile in [:gemini_v1, :anthropic_messages_v1] do
    if override, do: fail!({:unsupported_options, :base_url})
    {nil, nil}
  end

  defp endpoints(%{profile: profile} = model, %{provider: provider} = resolved)
       when profile in [:openai_responses_v1, :anthropic_messages_v1, :gemini_v1] or
              (profile == :chat_tools_v1 and provider != :openai) do
    endpoint = effective_endpoint(model, resolved)
    {endpoint, endpoint}
  end

  defp endpoints(%{profile: profile} = model, resolved) when profile in @chat_profiles,
    do: {model.base_url || resolved.base_url, effective_endpoint(model, resolved)}

  defp endpoints(model, resolved) do
    endpoint = model.base_url || resolved.base_url
    {endpoint, endpoint}
  end

  # Stock reads every Responses status except "incomplete" as a stop, including
  # "failed", "cancelled", "in_progress" and a missing one. Only a completed
  # response may authorize tools or output (R1.2).
  defp finish_reason(:openai_responses_v1, response) do
    case Map.get(response.provider_meta || %{}, "status") do
      "completed" -> response.finish_reason
      "failed" -> :error
      "cancelled" -> :cancelled
      _ when Model.complete_finish?(response.finish_reason) -> :incomplete
      _ -> response.finish_reason
    end
  end

  # Stock reads a Gemini candidate without `finishReason` (or a body without
  # candidates, such as a blocked prompt) as a stop. Only Gemini's own `STOP`
  # may authorize tools or output.
  defp finish_reason(:gemini_v1, response) do
    meta = response.provider_meta || %{}

    case Map.get(meta, "finish_reason_raw", Map.get(meta, :finish_reason_raw)) do
      "STOP" ->
        response.finish_reason

      _ when is_nil(response.finish_reason) or Model.complete_finish?(response.finish_reason) ->
        :incomplete

      _ ->
        response.finish_reason
    end
  end

  defp finish_reason(_profile, response), do: response.finish_reason

  defp partial_response(response, resolved, route, model, output_mode, streamed?) do
    response!(response, resolved, route, model, output_mode, streamed?)
  rescue
    _ -> usage_only_response(response, model, resolved)
  catch
    _, _ -> usage_only_response(response, model, resolved)
  end

  defp response_error(reason, response, resolved, route, model, output_mode, streamed?) do
    {:error,
     %RequestError{
       provider: resolved.provider,
       reason: reason,
       partial_response:
         partial_response(response, resolved, route, model, output_mode, streamed?)
     }}
  end

  # Bad or truncated tool arguments can prevent projection without erasing a
  # stock usage report. No unvalidated content is retained on this path.
  defp usage_only_response(response, model, resolved) do
    output? =
      match?(%BackendMessage{content: [_ | _]}, response.message) or
        match?(%BackendMessage{tool_calls: [_ | _]}, response.message)

    Message.new_response([],
      model_name: resolved.id,
      finish_reason: response.finish_reason,
      usage: usage(response, model, resolved, output?)
    )
  end

  @impl true
  def request_stream(model, messages, settings, params) do
    with {:ok, resolved} <- ModelSpec.resolve(model.model),
         :ok <- pricing_options!(model, resolved),
         model = settle!(model),
         :ok <- check_strict_output(model, resolved, params),
         {:ok, _} <- strict_function_projection(model, resolved, params),
         %{profile: profile, total_timeout: timeout} when profile in @tool_profiles <- model do
      if is_integer(timeout) and timeout in 1..@max_total_timeout do
        ExAgent.Models.ReqLLMStream.new(
          fn register, emit ->
            # Tool-argument previews are opt-in; other consumers never see them.
            emit =
              if params.tool_call_deltas,
                do: emit,
                else: fn
                  {:tool_call_delta, _} -> :ok
                  event -> emit.(event)
                end

            case interaction(model, messages, settings, params, {:stream, register, emit}) do
              {:ok, response, final_model} -> {:response, response, final_model}
              {:error, _} = error -> error
            end
          end,
          timeout,
          params.deadline
        )
      else
        {:error, %RequestError{provider: :req_llm, reason: {:invalid_option, :total_timeout}}}
      end
    else
      {:error, {:unsupported, feature} = reason}
      when feature in [:strict_output, :strict_tools] ->
        {:error, %RequestError{provider: :req_llm, reason: reason}}

      {:error, {:unsupported, {:strict_tools, _, _}} = reason} ->
        {:error, %RequestError{provider: :req_llm, reason: reason}}

      {:error, _} ->
        {:error, %RequestError{provider: :req_llm, reason: :invalid_model}}

      _ ->
        {:error, %RequestError{provider: :req_llm, reason: {:unsupported, :streaming}}}
    end
  rescue
    _ in ArgumentError ->
      {:error, %RequestError{provider: :req_llm, reason: :invalid_message_or_options}}
  catch
    {:req_llm_adapter, reason} ->
      {:error, %RequestError{provider: :req_llm, reason: reason}}
  end

  defp stream_settings!(_, settings, mode) when mode in [:buffered, :preflight], do: settings

  defp stream_settings!(model, settings, {:stream, _, _}) do
    unless model.profile in @tool_profiles, do: fail!({:unsupported, :streaming})

    if Keyword.has_key?(model.http_options, :adapter),
      do: fail!({:unsupported_options, :stream_http_adapter})

    max_tokens = if is_nil(settings.max_tokens), do: 4096, else: settings.max_tokens

    unless is_integer(max_tokens) and max_tokens > 0 and max_tokens <= 4096,
      do: fail!({:invalid_option, :stream_max_tokens})

    %{settings | max_tokens: max_tokens}
  end

  defp invoke(model, resolved, context, opts, deadline, :buffered) do
    ExAgent.Models.ReqLLMBuffered.run(
      fn ->
        Backend.generate_text(resolved, context, Keyword.put(opts, :total_timeout, :infinity))
      end,
      model.total_timeout,
      deadline
    )
  end

  defp invoke(model, resolved, context, opts, _, {:stream, register, emit}) do
    case Backend.stream_text(resolved, context, Keyword.put(opts, :total_timeout, :infinity)) do
      {:ok, stream} ->
        register.(stream)
        ExAgent.Models.ReqLLMStream.process(stream, emit, model.profile)

      {:error, _} = error ->
        error
    end
  end

  defp fail!(reason), do: throw({:req_llm_adapter, reason})

  # --- capabilities ----------------------------------------------------------

  defp tools_supported?(%{profile: profile}, resolved) when profile in @tool_profiles do
    local? =
      profile == :chat_tools_v1 and ModelSpec.local_provider?(resolved.provider) and
        is_nil(resolved.capabilities)

    (caps(resolved, [:tools, :enabled]) == true or local?) and
      (profile != :chat_tools_v1 or caps(resolved, [:tools, :strict]) != true)
  end

  defp tools_supported?(_, _), do: false

  defp image_results?(model, resolved) do
    tools_supported?(model, resolved) and :image in ((resolved.modalities || %{})[:input] || []) and
      case {resolved.provider, model.profile} do
        {:openai, :openai_responses_v1} ->
          true

        {:anthropic, :anthropic_messages_v1} ->
          true

        {:google, :gemini_v1} ->
          name = resolved.provider_model_id || resolved.model || resolved.id
          Regex.match?(~r/^gemini-(?:[3-9]|[1-9][0-9]+)(?:[.-]|$)/, name)

        _ ->
          false
      end
  end

  defp native_supported?(%{profile: :chat_tools_v1} = model, %{provider: :openai} = resolved),
    do: tools_supported?(model, resolved)

  defp native_supported?(%{profile: :openai_responses_v1} = model, resolved),
    do: tools_supported?(model, resolved)

  defp native_supported?(
         %{profile: :anthropic_messages_v1} = model,
         %{provider: :anthropic} = resolved
       ),
       do: tools_supported?(model, resolved) and caps(resolved, [:json, :schema]) == true

  defp native_supported?(_, _), do: false

  defp strict_output_modes(
         %{profile: :openai_responses_v1},
         %{provider: provider},
         native?,
         tools?
       )
       when provider in [:openai, :azure],
       do: for({mode, true} <- [native: native?, tool: tools?], do: mode)

  defp strict_output_modes(%{profile: profile}, %{provider: provider}, true, _)
       when {profile, provider} in [
              {:chat_tools_v1, :openai},
              {:anthropic_messages_v1, :anthropic}
            ],
       do: [:native]

  defp strict_output_modes(_, _, _, _), do: []

  defp strict_function_tools?(%{profile: :openai_responses_v1}, %{provider: provider}, true),
    do: provider in [:openai, :azure]

  defp strict_function_tools?(_, _, _), do: false

  defp validate_profile!(model, resolved) do
    unless model.profile == :text_v1 or model.profile == catalogue_profile(resolved),
      do: fail!({:unsupported, :profile})
  end

  defp validate_reasoning_mode!(model, resolved) do
    valid? =
      case model.reasoning_mode do
        :disabled -> can_disable?(model.profile, resolved)
        :enabled -> can_enable?(model.profile, resolved)
      end

    unless valid?, do: fail!({:unsupported, :reasoning_mode})

    effort = model.reasoning_effort

    if effort &&
         (model.reasoning_mode != :enabled or model.profile == :text_v1 or
            not Map.has_key?(@efforts, effort) or
            (is_list(caps(resolved, [:reasoning, :effort, :values])) and
               effort not in effort_values(resolved))),
       do: fail!({:invalid_option, :reasoning_effort})
  end

  # The 2.x text path cannot replay Anthropic reasoning through stock; only
  # `:anthropic_messages_v1` stores it. Keep the 2.x single-turn admission guard.
  defp validate_text_anthropic!(
         %{profile: :text_v1} = model,
         %{provider: :anthropic} = resolved,
         messages
       ) do
    if Keyword.has_key?(model.provider_options, :thinking) or
         caps(resolved, [:reasoning, :enabled]) != false or
         Enum.any?(messages, &match?(%Message.Response{}, &1)),
       do: fail!({:unsupported, :anthropic_reasoning_continuation})
  end

  defp validate_text_anthropic!(_, _, _), do: :ok

  # OpenAI Chat and OpenRouter turn reasoning off with `none`, which these
  # endpoints only qualify without temperature and within the stream budget.
  defp reasoning_settings!(%{profile: profile, reasoning_mode: :disabled}, resolved, settings)
       when profile in @chat_profiles and resolved.provider in [:openai, :openrouter] do
    if reasoning?(resolved) do
      unless is_nil(settings.temperature),
        do: fail!({:invalid_option, :reasoning_none_temperature})

      max_tokens = if is_nil(settings.max_tokens), do: 4096, else: settings.max_tokens

      unless is_integer(max_tokens) and max_tokens in 1..4096,
        do: fail!({:invalid_option, :reasoning_none_max_tokens})

      %{settings | max_tokens: max_tokens}
    else
      settings
    end
  end

  # Stock Responses sends no sampling controls; reject instead of dropping them.
  defp reasoning_settings!(%{profile: :openai_responses_v1}, _resolved, settings) do
    for {key, value} <- [
          temperature: settings.temperature,
          top_p: settings.top_p,
          presence_penalty: settings.presence_penalty,
          frequency_penalty: settings.frequency_penalty
        ],
        not is_nil(value),
        do: fail!({:unsupported_options, key})

    settings
  end

  # Stock Gemini accepts penalties but never sends them; reject instead.
  defp reasoning_settings!(%{profile: :gemini_v1}, _resolved, settings) do
    for {key, value} <- [
          presence_penalty: settings.presence_penalty,
          frequency_penalty: settings.frequency_penalty
        ],
        not is_nil(value),
        do: fail!({:unsupported_options, key})

    settings
  end

  # Stock removes or rewrites sampling controls when thinking is on, and enlarges
  # `max_tokens` when a fixed budget does not fit. Both reject here instead.
  defp reasoning_settings!(%{profile: :anthropic_messages_v1} = model, resolved, settings) do
    if model.reasoning_mode == :enabled do
      for {key, value} <- [temperature: settings.temperature, top_p: settings.top_p],
          not is_nil(value),
          do: fail!({:unsupported_options, key})

      unless Backend.ModelHelpers.adaptive_thinking_required?(resolved) do
        budget =
          Backend.Providers.Anthropic.map_reasoning_effort_to_budget(
            anthropic_effort(model, resolved)
          )

        max_tokens =
          settings.max_tokens || get_in(resolved.limits || %{}, [:output]) || 4096

        unless is_integer(max_tokens) and max_tokens > budget,
          do: fail!({:unsupported, :thinking_budget})
      end
    end

    settings
  end

  defp reasoning_settings!(_, _, settings), do: settings

  defp anthropic_effort(%{reasoning_effort: effort}, _resolved) when is_binary(effort),
    do: Map.fetch!(@efforts, effort)

  defp anthropic_effort(_model, resolved) do
    if Backend.ModelHelpers.adaptive_thinking_required?(resolved), do: :default, else: :medium
  end

  # In ReqLLM 1.31.0, Provider.Options.Namespace.normalize/4 calls Defaults.merge/4
  # after explicit normalization. It fills unset options from the provider's
  # application config and model.extra, bypassing our allowlist and C7 binding.
  # Reject both sources without reflecting their values.
  defp validate_provider_defaults!(resolved) do
    config = Application.get_env(:req_llm, resolved.provider, [])

    for container <- [config, resolved.extra],
        value <- provider_defaults(container) do
      unless value in [nil, [], %{}], do: fail!({:unsupported_options, :provider_defaults})
    end
  end

  defp provider_defaults(container) when is_map(container),
    do: container |> Map.take([:provider_options, "provider_options"]) |> Map.values()

  defp provider_defaults(container) when is_list(container),
    do:
      for(
        {key, value} <- container,
        key in [:provider_options, "provider_options"],
        do: value
      )

  defp provider_defaults(_), do: []

  # Read per request and never stored: the struct, binding and snapshots stay
  # credential-free in the environment form.
  # An explicit credential never falls back, not even an empty one.
  defp credential!(%{auth_token: token}, _resolved) when is_binary(token) do
    if token == "", do: fail!(:missing_credentials), else: {:auth_token, token}
  end

  defp credential!(%{api_key: key}, _resolved) when is_binary(key) do
    if key == "", do: fail!(:missing_credentials), else: {:api_key, key}
  end

  defp credential!(%{api_key: nil, auth_token: nil, credentials: source}, %{provider: :ollama})
       when source in [:instance, :environment],
       do: nil

  defp credential!(%{profile: profile}, %{provider: :google_vertex})
       when profile in [:gemini_v1, :anthropic_messages_v1],
       do: nil

  defp credential!(%{credentials: :environment, profile: profile}, %{provider: :azure})
       when profile in [:chat_tools_v1, :openai_responses_v1] do
    case CloudRoute.azure_environment_key() do
      key when is_binary(key) and key != "" -> {:api_key, key}
      _ -> missing_environment_key!("AZURE_OPENAI_API_KEY")
    end
  end

  defp credential!(
         %{credentials: :environment, profile: :anthropic_messages_v1},
         %{provider: :amazon_bedrock}
       ) do
    case CloudRoute.bedrock_environment_key() do
      key when is_binary(key) and key != "" -> {:api_key, key}
      _ -> missing_environment_key!("AWS_BEARER_TOKEN_BEDROCK")
    end
  end

  defp credential!(%{credentials: :environment, api_key: nil, auth_token: nil}, resolved) do
    found =
      try do
        Backend.Keys.get(resolved.provider, [])
      rescue
        _ -> :error
      end

    case found do
      {:ok, key, _source} when is_binary(key) and key != "" ->
        {:api_key, key}

      _ ->
        missing_environment_key!(Backend.Keys.env_var_name(resolved.provider))
    end
  end

  defp credential!(_, _), do: fail!(:missing_credentials)

  @spec missing_environment_key!(String.t()) :: no_return()
  defp missing_environment_key!(env_var) do
    fail!(%RequestError{
      provider: :req_llm,
      reason: :missing_credentials,
      body: %{"env_var" => env_var}
    })
  end

  defp validate_options!(model, resolved, endpoint) do
    unless is_integer(model.total_timeout) and model.total_timeout in 1..@max_total_timeout,
      do: fail!({:invalid_option, :total_timeout})

    if endpoint do
      uri = URI.parse(endpoint)

      unless uri.scheme in ["http", "https"] and is_binary(uri.host) and
               is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment),
             do: fail!(:invalid_base_url)
    end

    allow_keys!(model.http_options, [:adapter, :receive_timeout], :http_options)

    unless model.foreign_history in [:reject, :portable],
      do: fail!({:invalid_option, :foreign_history})

    allow_keys!(
      model.provider_options,
      allowed_provider_options(model, resolved),
      :provider_options
    )

    if model.profile == :openai_responses_v1 and
         Keyword.get(model.provider_options, :store, false) != false,
       do: fail!({:invalid_option, :store})

    unless valid_reasoning_summary?(model), do: fail!({:invalid_option, :reasoning_summary})

    if model.profile == :openrouter_chat_tools_v1 do
      routing!(model.provider_options[:openrouter_provider])

      for key <- [:app_title, :app_referer],
          value = model.provider_options[key],
          not is_nil(value) do
        unless is_binary(value) and byte_size(value) <= 512 and
                 not String.contains?(value, ["\r", "\n"]),
               do: fail!({:invalid_option, key})
      end
    end
  end

  defp allowed_provider_options(%{profile: profile} = model, %{provider: :azure})
       when profile in [:chat_tools_v1, :openai_responses_v1],
       do: [:deployment, :api_version] ++ allowed_provider_options(model, nil)

  defp allowed_provider_options(%{profile: profile}, %{provider: :google_vertex})
       when profile in [:gemini_v1, :anthropic_messages_v1],
       do: [:project_id, :region]

  defp allowed_provider_options(
         %{profile: :anthropic_messages_v1},
         %{provider: :amazon_bedrock}
       ),
       do: [:region]

  defp allowed_provider_options(%{profile: :text_v1} = model, %{provider: :amazon_bedrock}),
    do: [:region | allowed_provider_options(model, nil)]

  defp allowed_provider_options(%{profile: :openrouter_chat_tools_v1}, _),
    do: [:openrouter_provider, :app_title, :app_referer]

  defp allowed_provider_options(%{profile: :anthropic_messages_v1}, _),
    do: [:anthropic_version, :stop_sequences]

  defp allowed_provider_options(%{profile: :openai_responses_v1}, _),
    do: [:store, :reasoning_summary]

  defp allowed_provider_options(%{profile: :text_v1}, _),
    do: [:anthropic_version, :anthropic_top_k, :stop_sequences, :store]

  defp allowed_provider_options(_, _), do: []

  defp valid_reasoning_summary?(model) do
    case Keyword.fetch(model.provider_options, :reasoning_summary) do
      :error ->
        true

      {:ok, value} ->
        model.profile == :openai_responses_v1 and model.reasoning_mode == :enabled and
          value in [:auto, :concise, :detailed, "auto", "concise", "detailed"]
    end
  end

  defp routing!(nil), do: :ok

  defp routing!(routing) when is_map(routing) do
    Continuation.routing!(routing)
    :ok
  rescue
    _ -> fail!({:invalid_option, :openrouter_provider})
  end

  defp routing!(_), do: fail!({:invalid_option, :openrouter_provider})

  defp routing_data(model),
    do: Continuation.metadata!(model.provider_options[:openrouter_provider] || %{})

  defp routing_identity(%{profile: :openrouter_chat_tools_v1} = model), do: routing_data(model)
  defp routing_identity(_model), do: nil

  defp valid_endpoint?(endpoint) do
    is_nil(endpoint) or
      (is_binary(endpoint) and
         match?(
           %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}
           when scheme in ["http", "https"] and is_binary(host),
           URI.parse(endpoint)
         ))
  end

  defp validate_auth!(%{profile: profile, auth_token: nil, api_key: key}, %{
         provider: :google_vertex
       })
       when profile in [:gemini_v1, :anthropic_messages_v1] and not is_nil(key),
       do: fail!({:unsupported, :api_key})

  defp validate_auth!(%{auth_token: nil}, _), do: :ok
  defp validate_auth!(_, %{provider: :anthropic}), do: :ok

  defp validate_auth!(%{profile: profile}, %{provider: :google_vertex})
       when profile in [:gemini_v1, :anthropic_messages_v1],
       do: :ok

  defp validate_auth!(_, _), do: fail!({:unsupported, :auth_token})

  defp allow_keys!(opts, allowed, kind) do
    unless Keyword.keyword?(opts) and
             length(Keyword.keys(opts)) == length(Enum.uniq(Keyword.keys(opts))) and
             Enum.all?(Keyword.keys(opts), &(&1 in allowed)),
           do: fail!({:unsupported_options, kind})
  end

  # Without `strict: true`, Responses models can drop the mandatory envelope (GPT-6
  # Luna does on parallel calls); the envelope is still checked after decoding.
  defp strict_tool?(%{profile: :openai_responses_v1}, wire), do: Envelope.strict?(wire)
  defp strict_tool?(_model, _wire), do: false

  defp prepare_definitions(model, resolved, params, projection, function_projections) do
    if tools_supported?(model, resolved) do
      outputs = projected_tools(params, projection)
      Envelope.prepare!(params.function_tools ++ outputs, function_projections)
    else
      %{}
    end
  end

  defp projected_tools(%{output_mode: :tool, output_tools: tools}, projection)
       when is_map(projection) do
    Enum.map(tools, fn tool ->
      %{"properties" => %{"arguments" => schema}} = Map.fetch!(projection, tool.name)
      %{tool | parameters_json_schema: schema}
    end)
  end

  defp projected_tools(params, _), do: params.output_tools

  defp options!(model, resolved, settings, params, route, definitions, credential, projection) do
    unless settings.extra == %{}, do: fail!({:unsupported_options, :extra})

    if Enum.any?(params.function_tools, &match?(%ExAgent.Tool{result_mode: :multimodal}, &1)) and
         not image_results?(model, resolved),
       do: fail!({:unsupported, :image_tool_results})

    if params.function_tools ++ params.output_tools != [] and
         not tools_supported?(model, resolved),
       do: fail!({:unsupported, :tools})

    provider_options =
      provider_options!(model, resolved, params, route.provider_options, projection)

    receive_timeout = receive_timeout!(settings.timeout, model.http_options, params.deadline)

    tools =
      Enum.map(params.function_tools ++ params.output_tools, fn tool ->
        Backend.Tool.new!(
          name: tool.name,
          description: tool.description || "",
          parameter_schema: Map.fetch!(definitions, tool.name).wire,
          strict: strict_tool?(model, Map.fetch!(definitions, tool.name).wire),
          callback: fn _ -> {:error, :execution_owned_by_exagent} end
        )
      end)

    (auth_options(credential, resolved.provider) ++
       [
         base_url: route.base_url,
         tools: tools,
         tool_choice: tool_choice(model, resolved, params),
         max_retries: 0,
         telemetry: [payloads: :none],
         json_repair: false,
         on_unsupported: :error,
         provider_options: provider_options,
         req_http_options: http_options!(model, resolved, params, receive_timeout),
         max_tokens: settings.max_tokens,
         temperature: settings.temperature,
         top_p: settings.top_p,
         presence_penalty: settings.presence_penalty,
         frequency_penalty: settings.frequency_penalty,
         receive_timeout: receive_timeout
       ])
    |> Enum.reject(fn {_, value} -> is_nil(value) end)
    |> reasoning_options!(model, resolved, settings)
    |> output_tokens!(model, resolved)
  end

  # Stock fills a missing limit with the catalogue's as `max_tokens` and then
  # renames it for reasoning models, or raises one below 16; with
  # `on_unsupported: :error` both are failures. Responses always sends the name
  # the endpoint takes, with the same default.
  defp output_tokens!(options, %{profile: :openai_responses_v1}, resolved) do
    {tokens, options} = Keyword.pop(options, :max_tokens)

    tokens =
      tokens ||
        Backend.Provider.Options.put_model_max_tokens_default([], resolved)[:max_tokens]

    cond do
      is_nil(tokens) ->
        options

      is_integer(tokens) and tokens >= 16 ->
        Keyword.update!(
          options,
          :provider_options,
          &Keyword.put(&1, :max_completion_tokens, tokens)
        )

      true ->
        fail!({:invalid_option, :max_tokens})
    end
  end

  # xAI stock warns when it translates max_tokens, including a catalogue
  # default. Supply its Chat option directly so strict option handling stays on.
  defp output_tokens!(options, %{profile: :chat_tools_v1}, %{provider: :xai} = resolved) do
    case options
         |> Backend.Provider.Options.put_model_max_tokens_default(resolved)
         |> Keyword.pop(:max_tokens) do
      {nil, options} ->
        options

      {tokens, options} ->
        Keyword.update!(
          options,
          :provider_options,
          &Keyword.put(&1, :max_completion_tokens, tokens)
        )
    end
  end

  defp output_tokens!(options, _model, _resolved), do: options

  defp receive_timeout!(requested, http_options, deadline) do
    timeout = if is_nil(requested), do: http_options[:receive_timeout], else: requested
    timeout = if is_nil(timeout), do: 60_000, else: timeout

    unless timeout == :infinity or (is_integer(timeout) and timeout > 0),
      do: fail!({:invalid_option, :receive_timeout})

    case ExAgent.ExecutionScope.remaining_timeout(deadline, timeout) do
      0 -> fail!({:timeout, :total})
      remaining -> remaining
    end
  end

  defp forced_tool_choice?(%{reasoning_mode: :enabled, profile: profile}, _resolved)
       when profile in [:openrouter_chat_tools_v1, :anthropic_messages_v1],
       do: false

  defp forced_tool_choice?(_model, resolved), do: ModelSpec.forced_tool_choice?(resolved)

  defp tool_choice(model, resolved, params) do
    choice = tool_choice(params)

    cond do
      choice in [:auto, :none] ->
        choice

      not forced_tool_choice?(model, resolved) ->
        :auto

      # Stock Gemini reads named choices in the function form.
      model.profile == :gemini_v1 and is_map(choice) ->
        %{type: "function", function: %{name: choice.name}}

      true ->
        choice
    end
  end

  # The final step keeps tool definitions visible (providers can reject tool
  # history without them) and only lets the model answer.
  defp tool_choice(%{final_step: true, allow_text_output: false, output_tools: [%{name: name}]}),
    do: %{type: "tool", name: name}

  defp tool_choice(%{
         final_step: true,
         output_tools: [],
         function_tools: [_ | _],
         allow_text_output: true
       }),
       do: :none

  defp tool_choice(%{allow_text_output: true}), do: :auto
  defp tool_choice(_), do: :required

  defp reasoning_options!(options, %{profile: :text_v1}, _resolved, _settings), do: options

  # DeepSeek Chat disables its default thinking with its own stock option.
  defp reasoning_options!(
         options,
         %{profile: :chat_tools_v1},
         %{provider: :deepseek} = resolved,
         _
       ) do
    if reasoning?(resolved) do
      Keyword.update!(
        options,
        :provider_options,
        &Keyword.put(&1, :thinking, %{type: "disabled"})
      )
    else
      options
    end
  end

  defp reasoning_options!(options, %{reasoning_mode: :disabled} = model, resolved, settings) do
    cond do
      not reasoning?(resolved) ->
        options

      model.profile == :chat_tools_v1 ->
        options
        |> Keyword.delete(:max_tokens)
        |> Keyword.put(:reasoning_effort, :none)
        |> Keyword.update!(
          :provider_options,
          &Keyword.put(&1, :max_completion_tokens, settings.max_tokens)
        )

      true ->
        Keyword.put(options, :reasoning_effort, :none)
    end
  end

  defp reasoning_options!(options, %{profile: :anthropic_messages_v1} = model, resolved, _),
    do: Keyword.put(options, :reasoning_effort, anthropic_effort(model, resolved))

  defp reasoning_options!(options, %{reasoning_effort: effort}, _resolved, _)
       when is_binary(effort),
       do: Keyword.put(options, :reasoning_effort, Map.fetch!(@efforts, effort))

  defp reasoning_options!(options, _, _, _), do: options

  defp provider_options!(model, resolved, params, options, projection) do
    # Stateless Responses: no stored conversation and, for reasoning models,
    # the encrypted reasoning that replaces it.
    base =
      cond do
        model.profile != :openai_responses_v1 ->
          options

        reasoning?(resolved) ->
          [store: false, include: ["reasoning.encrypted_content"]] ++
            Keyword.take(options, [:reasoning_summary, :deployment, :api_version])

        true ->
          [store: false] ++ Keyword.take(options, [:deployment, :api_version])
      end

    base =
      if model.service_tier,
        do: Keyword.put(base, :service_tier, tier_name(model.service_tier)),
        else: base

    case params.output_mode do
      :native when is_map(projection) ->
        base ++ native_format(model.profile, projection, true)

      :native ->
        unless native_supported?(model, resolved), do: fail!({:unsupported, :native_output})

        unless params.output_tools == [] and is_map(params.output_object),
          do: fail!({:unsupported, :native_output_contract})

        schema = Envelope.schema!(params.output_object.json_schema)
        unless is_map(schema), do: fail!({:unsupported, :native_schema_root})

        base ++ native_format(model.profile, schema)

      mode when mode in [:text, :tool] ->
        base

      _ ->
        fail!({:unsupported, :native_output})
    end
  end

  defp native_format(profile, schema), do: native_format(profile, schema, false)

  # JSON Schema selects constrained decoding on Anthropic Messages.
  defp native_format(:anthropic_messages_v1, schema, strict?) do
    wire = if strict?, do: schema, else: anthropic_projection!(schema)
    [output_config: %{format: %{type: "json_schema", schema: wire}}]
  end

  defp native_format(_profile, schema, strict?),
    do: [
      response_format: %{
        type: "json_schema",
        json_schema: %{name: "final_result", strict: strict?, schema: schema}
      }
    ]

  defp strict_anthropic_projection(schema) do
    {:ok, anthropic_projection!(Envelope.schema!(schema))}
  catch
    {:req_llm_adapter, {:unsupported, {:native_schema, keyword}}} ->
      {:error, "Anthropic native output cannot express #{keyword}"}

    {:req_llm_adapter, reason} ->
      {:error, "Anthropic native output cannot express the schema (#{inspect(reason)})"}
  end

  defp anthropic_projection!(schema) do
    wire = anthropic_schema!(schema)
    {optional, unions} = anthropic_complexity(wire, {0, 0})
    if optional > 24, do: fail!({:unsupported, {:native_schema, "optional properties"}})
    if unions > 16, do: fail!({:unsupported, {:native_schema, "union types"}})
    wire
  end

  # Anthropic's constrained decoding accepts a subset of JSON Schema and answers
  # 400 to the rest. Constraints it cannot express leave the wire schema only:
  # JSV and the changeset still check the answer against the full schema and
  # ask for a correction. A shape it cannot express fails before IO: dynamic or
  # free-form object keys, tuples, `anyOf` beside `type` and untyped values.
  @anthropic_relaxed ~w(minimum maximum exclusiveMinimum exclusiveMaximum multipleOf minLength
                        maxLength pattern maxItems uniqueItems contains minContains maxContains
                        minProperties maxProperties not propertyNames if then else
                        dependentSchemas examples deprecated readOnly writeOnly)
  @anthropic_formats ~w(date-time time date duration email hostname uri ipv4 ipv6 uuid)

  defp anthropic_schema!(schema) when is_map(schema) do
    if Map.has_key?(schema, "oneOf") and Map.has_key?(schema, "anyOf"),
      do: fail!({:unsupported, {:native_schema, "oneOf"}})

    for key <- ~w(prefixItems patternProperties),
        Map.has_key?(schema, key),
        do: fail!({:unsupported, {:native_schema, key}})

    schema =
      schema
      |> Map.drop(@anthropic_relaxed)
      |> Map.reject(fn
        {"format", format} -> format not in @anthropic_formats
        {"minItems", count} -> count not in [0, 1]
        _ -> false
      end)
      |> Map.new(fn
        {"properties", properties} when is_map(properties) ->
          {"properties", Map.new(properties, fn {k, v} -> {k, anthropic_schema!(v)} end)}

        {key, value} when key in ~w(items additionalProperties) and is_map(value) ->
          {key, anthropic_schema!(value)}

        {key, list} when key in ~w(anyOf allOf oneOf) and is_list(list) ->
          {if(key == "oneOf", do: "anyOf", else: key), Enum.map(list, &anthropic_schema!/1)}

        pair ->
          pair
      end)

    type = List.wrap(schema["type"])

    cond do
      Enum.any?(List.wrap(schema["enum"]), &(is_map(&1) or is_list(&1))) ->
        fail!({:unsupported, {:native_schema, "enum"}})

      is_map(schema["const"]) or is_list(schema["const"]) ->
        fail!({:unsupported, {:native_schema, "const"}})

      match?([_, _ | _], schema["allOf"]) ->
        fail!({:unsupported, {:native_schema, "allOf"}})

      Map.has_key?(schema, "anyOf") and
          map_size(Map.drop(schema, ~w(anyOf title description default))) > 0 ->
        fail!({:unsupported, {:native_schema, "anyOf"}})

      "array" in type and not is_map(schema["items"]) ->
        fail!({:unsupported, {:native_schema, "items"}})

      "object" in type and
          (not is_map(schema["properties"]) or schema["additionalProperties"] not in [nil, false]) ->
        fail!({:unsupported, {:native_schema, "additionalProperties"}})

      "object" in type ->
        unless Enum.all?(
                 Map.get(schema, "required", []),
                 &Map.has_key?(schema["properties"], &1)
               ),
               do: fail!({:unsupported, {:native_schema, "required"}})

        Map.put(schema, "additionalProperties", false)

      type == [] and not Enum.any?(~w(anyOf allOf enum const), &Map.has_key?(schema, &1)) ->
        fail!({:unsupported, {:native_schema, "type"}})

      true ->
        schema
    end
  end

  defp anthropic_schema!(_schema), do: fail!({:unsupported, {:native_schema, "type"}})

  # Count schema nodes on the actual wire projection. Property names and
  # user data in defaults or annotations cannot introduce extra branches.
  defp anthropic_complexity(schema, {optional, unions}) do
    properties = Map.get(schema, "properties", %{})
    required = Map.get(schema, "required", [])
    optional = optional + length(Map.keys(properties) -- required)
    unions = if schema["anyOf"] || is_list(schema["type"]), do: unions + 1, else: unions
    children = Map.values(properties) ++ List.wrap(schema["anyOf"]) ++ List.wrap(schema["allOf"])
    children = if is_map(schema["items"]), do: [schema["items"] | children], else: children
    Enum.reduce(children, {optional, unions}, &anthropic_complexity/2)
  end

  defp http_options!(model, resolved, params, receive_timeout) do
    http = model.http_options |> Keyword.delete(:receive_timeout) |> Keyword.put(:redirect, false)

    # Vertex's buffered provider reads the Req timeout from this option list.
    http =
      if resolved.provider == :google_vertex,
        do: Keyword.put(http, :receive_timeout, receive_timeout),
        else: http

    case params.idempotency_key do
      nil ->
        http

      key ->
        # The stock regional transports drop custom streaming headers.
        # Preflight does not select a transport, so either could drop the retry key.
        unless resolved.provider not in [:google_vertex, :amazon_bedrock] and
                 tools_supported?(model, resolved) and
                 ExAgent.Continuation.Retry.key?(key),
               do: fail!({:unsupported, :idempotency_transport})

        Keyword.put(http, :headers, [{"idempotency-key", key}])
    end
  end

  defp auth_options({:api_key, key}, _), do: [api_key: key]
  defp auth_options({:auth_token, token}, :google_vertex), do: [access_token: token]
  defp auth_options({:auth_token, token}, _), do: [auth_mode: :oauth, access_token: token]
  defp auth_options(nil, _), do: []

  # --- response projection ---------------------------------------------------

  defp response!(response, resolved, route, model, output_mode, streamed?) do
    if output_mode == :native and Backend.Response.refusals(response) != [],
      do: fail!({:unsupported, :refused_output})

    tools? = tools_supported?(model, resolved)

    if Backend.Response.tool_calls(response) != [] and not tools?,
      do: fail!({:unsupported, :response_part})

    %BackendMessage{} = message = response.message

    if Map.has_key?(message.metadata || %{}, :responses_replay),
      do: fail!({:unsupported, :response_part})

    if model.profile == :text_v1 and resolved.provider == :anthropic and
         ((message.reasoning_details || []) != [] or
            Enum.any?(message.content, &(&1.type == :thinking))),
       do: fail!({:unsupported, :anthropic_reasoning_continuation})

    responses? = catalogue_profile(resolved) == :openai_responses_v1

    {parts, items} =
      if model.profile == :gemini_v1,
        do: gemini_content!(message, streamed?),
        else: content!(model, message, output_mode, responses?, resolved.provider)

    parts =
      if responses? and streamed?,
        do: ResponsesPhase.terminal(parts, message.metadata),
        else: parts

    calls =
      Enum.map(Backend.Response.tool_calls(response), fn call ->
        if Backend.ToolCall.builtin?(call) or Backend.ToolCall.provider_native?(call),
          do: fail!({:unsupported, :provider_owned_tool})

        {args, codec} = Envelope.decode!(call)

        %Part.ToolCall{
          tool_name: call.function.name,
          args: args,
          tool_call_id: call.id,
          metadata:
            Backend.ToolCall.metadata(call)
            |> Continuation.metadata!()
            |> Map.put("arguments_codec", codec)
        }
      end)

    ids = Enum.map(calls, & &1.tool_call_id)

    unless Enum.all?(ids, &(is_binary(&1) and &1 != "")) and length(ids) == length(Enum.uniq(ids)),
      do: fail!(:invalid_tool_call_ids)

    items =
      if model.profile == :gemini_v1,
        do: HistoryCodec.gemini_items!(parts ++ calls, model.reasoning_mode),
        else: items

    continuation = %{
      "version" => 5,
      "profile" => to_string(model.profile),
      "provider" => to_string(resolved.provider),
      "model" => resolved.id,
      "endpoint" => route.endpoint,
      "reasoning_mode" => to_string(model.reasoning_mode),
      "reasoning_effort" => model.reasoning_effort,
      "routing" => route.identity,
      "arguments_codec" => if(tools?, do: Envelope.codec()),
      "message_metadata" => Continuation.metadata!(message_metadata(model, message, responses?)),
      "reasoning_details" => reasoning_details!(model, message, resolved.provider, streamed?),
      "reasoning" => items
    }

    usage = usage(response, model, resolved, parts != [] or calls != [])

    Message.new_response(parts ++ calls,
      model_name: resolved.id,
      finish_reason: response.finish_reason,
      usage: usage,
      continuation: Continuation.validate!(continuation),
      citations: Citations.project(model.profile, response, parts)
    )
  end

  # Stock keeps a raw copy of a Gemini turn with native call ids, replayed only
  # with server-side tools; this profile replays from its own items instead.
  defp message_metadata(%{profile: :gemini_v1}, message, _),
    do: Citations.drop_metadata(Map.delete(message.metadata || %{}, "google_tool_history"))

  defp message_metadata(_, message, true) do
    # The effective text parts carry the phase. A second copy from the original
    # model message would take precedence in ReqLLM after a hook rewrites text.
    (message.metadata || %{})
    |> Map.drop([:phase, :phase_items, "phase", "phase_items"])
    |> Citations.drop_metadata()
  end

  defp message_metadata(%{profile: :anthropic_messages_v1}, message, _) do
    # Stock may keep a second copy for replaying an unedited native message.
    # Its snapshot contains backend structs. This profile always rebuilds from
    # typed reasoning, effective parts and envelope-checked tool calls.
    message.metadata
    |> Map.drop([:anthropic_content_blocks, :anthropic_content_snapshot])
    |> Citations.drop_metadata()
  end

  defp message_metadata(_model, message, _), do: message.metadata

  # Stock fills counters a provider omitted with zero, so a dimension is
  # available only with evidence: the `usage_reported` flag stock sets
  # (input and output on every built-in wire, plus cache read and write across
  # built-in providers since ReqLLM 1.33.0), else a positive cache count, which
  # stock never invents.
  # Reasoning needs the provider's own detail: stock may infer a Chat count
  # from reasoning text as the whole completion count, and Anthropic reports
  # no thinking count. Each 3.0 profile also states its input semantics (cached
  # tokens included in input except on Anthropic) and that output includes
  # reasoning. A price computed with an unavailable billed dimension is a
  # partial subtotal; a provider-reported charge is not computed from them.
  # Cache counts are billed unless input is inclusive and the catalogue has no
  # cache rate: then every cached token is already priced as input.
  @usage_dimensions [
    input: [:input_tokens, :input],
    output: [:output_tokens, :output],
    cache_read: [:cached_tokens, :cached_input],
    cache_write: [:cache_creation_tokens, :cache_creation],
    reasoning: [:reasoning_tokens, :reasoning]
  ]

  defp usage(response, model, resolved, output?) do
    public =
      response
      |> Backend.Response.usage()
      |> honest_usage(output?)
      |> reported_usage(model, resolved)

    tier = returned_tier(resolved.provider, response.provider_meta)
    usage = public |> Usage.normalized(usage_currency(resolved)) |> Usage.with_service_tier(tier)
    accounting = usage.accounting

    cache =
      if accounting["input_semantics"] == "inclusive" and not cache_priced?(resolved),
        do: [],
        else: ~w(cache_read cache_write)

    reasoning =
      if accounting["reasoning_semantics"] == "included_in_output", do: [], else: ["reasoning"]

    billed = ~w(input output) ++ cache ++ reasoning

    available = Enum.filter(billed, &(accounting["availability"][&1] == "available"))

    cond do
      provider_cost?(public) ->
        usage

      # Stock prices unreported counters as zero. Keep no cost in the absence
      # of all billed measurements.
      available == [] ->
        Usage.with_cost(usage, nil, "req_llm")

      unresolved_tier_price?(resolved, tier, model.service_tier) or
          unresolved_cache_price?(resolved, model.prompt_cache, usage) ->
        Usage.with_unpriced_cost(usage, "req_llm")

      available == billed ->
        usage

      true ->
        case Usage.estimated_cost(usage) do
          nil -> usage
          cents -> Usage.with_cost(usage, cents, "req_llm", false)
        end
    end
  end

  defp returned_tier(provider, metadata) do
    tier =
      case provider do
        :openai -> Backend.PricingContext.from_openai(nil, metadata)[:service_tier]
        :anthropic -> Backend.PricingContext.from_anthropic(nil, metadata)[:service_tier]
        _ -> nil
      end

    if Usage.service_tier?(tier), do: :binary.copy(tier)
  end

  # Stock selects prices with returned facts. Preserve the distinction between
  # an unpriced report and a report whose token tariff could not be selected.
  defp unresolved_tier_price?(resolved, nil, requested) do
    tier_name(requested) in @openai_nondefault_tiers or
      Enum.any?(pricing_components(resolved), fn component ->
        price_condition(component, :applies_when, :service_tier) != nil or
          price_condition(component, :excludes_when, :service_tier) != nil
      end)
  end

  defp unresolved_tier_price?(%{provider: :openai} = resolved, tier, _requested)
       when tier != "default" do
    not Enum.any?(pricing_components(resolved), fn component ->
      price_condition(component, :applies_when, :service_tier) == tier
    end)
  end

  defp unresolved_tier_price?(_, _, _), do: false

  defp unresolved_cache_price?(%{provider: :openai} = resolved, opts, usage) when is_list(opts) do
    opts[:ttl] == "12h" and (Usage.detail(usage, "cache_creation_input_tokens") || 0) > 0 and
      not Enum.any?(pricing_components(resolved), fn component ->
        cache_component?(component, "token.cache_write") and
          price_condition(component, :applies_when, :cache_ttl) == "12h"
      end)
  end

  defp unresolved_cache_price?(_, _, _), do: false

  defp price_condition(component, selector, key) when is_map(component) do
    case usage_field(component, selector) do
      condition when is_map(condition) -> usage_field(condition, key)
      _ -> nil
    end
  end

  defp price_condition(_, _, _), do: nil

  defp reported_usage(public, model, resolved) when is_map(public) do
    flags = usage_field(public, :usage_reported)
    flags = if is_map(flags), do: flags, else: %{}
    output = usage_counter(public, [:output_tokens, :output])
    anthropic? = model.profile == :anthropic_messages_v1 or resolved.provider == :anthropic

    public =
      Enum.reduce(@usage_dimensions, public, fn {dimension, keys}, acc ->
        value = usage_counter(acc, keys)

        reported? =
          cond do
            value == nil ->
              true

            dimension == :reasoning and anthropic? ->
              false

            is_boolean(usage_field(flags, dimension)) ->
              usage_field(flags, dimension)

            dimension in [:input, :output] ->
              # Converse fills omitted counters with zero and supplies no presence flag.
              resolved.provider != :amazon_bedrock or value > 0

            dimension == :reasoning and model.profile != :openai_responses_v1 ->
              value > 0 and value != output

            true ->
              value > 0
          end

        if reported?, do: acc, else: Map.drop(acc, keys ++ Enum.map(keys, &Atom.to_string/1))
      end)

    {includes_cached, reasoning_in_output} =
      cond do
        model.profile == :anthropic_messages_v1 -> {false, true}
        model.profile in @tool_profiles -> {true, true}
        true -> {nil, nil}
      end

    public
    |> put_usage_semantics(:input_includes_cached, includes_cached)
    |> put_usage_semantics(:add_reasoning_to_cost, if(reasoning_in_output, do: false))
  end

  defp reported_usage(public, _model, _resolved), do: public

  defp put_usage_semantics(public, _key, nil), do: public

  defp put_usage_semantics(public, key, value) do
    if usage_field(public, key) == nil, do: Map.put(public, key, value), else: public
  end

  defp usage_field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp usage_counter(map, keys) do
    case Enum.find_value(keys, &usage_field(map, &1)) do
      n when is_integer(n) and n >= 0 -> n
      _ -> nil
    end
  end

  defp cache_priced?(resolved),
    do: Enum.any?(pricing_components(resolved), &cache_component?(&1, "token.cache"))

  defp cache_component?(%{} = component, prefix),
    do: String.starts_with?(to_string(usage_field(component, :id)), prefix)

  defp cache_component?(_, _), do: false

  defp pricing_components(%{pricing: pricing}) when is_map(pricing),
    do: pricing |> usage_field(:components) |> List.wrap()

  defp pricing_components(_), do: []

  defp provider_cost?(%{} = public) do
    case usage_field(public, :provider_cost) do
      %{} = charge -> is_number(usage_field(charge, :cost))
      _ -> false
    end
  end

  defp provider_cost?(_public), do: false

  # A report of zero input and zero output alongside output cannot be a real
  # count: stock fills absent metrics with zero for some providers.
  @token_keys [:input_tokens, :input, :output_tokens, :output, :total_tokens]
  defp honest_usage(public, true) when is_map(public) do
    case ExAgent.Message.Usage.normalized(public) do
      %{input_tokens: 0, output_tokens: 0} ->
        Map.drop(public, @token_keys ++ Enum.map(@token_keys, &Atom.to_string/1))

      _ ->
        public
    end
  end

  defp honest_usage(public, _output?), do: public

  # Stock reasoning details are replayed as-is only by the 2.x text profile and
  # OpenRouter with reasoning; the 3.0 profiles store typed items instead.
  defp reasoning_details!(%{profile: :text_v1}, message, _, _),
    do: Enum.map(message.reasoning_details || [], &portable_reasoning/1)

  defp reasoning_details!(
         %{profile: :openrouter_chat_tools_v1, reasoning_mode: :enabled},
         message,
         _,
         _
       ),
       do: Enum.map(message.reasoning_details || [], &portable_reasoning/1)

  # Stock's Chat stream builder mirrors each plain thinking chunk in details.
  # Wire details always carry a provider_data map, even if it is empty.
  defp reasoning_details!(%{profile: :chat_tools_v1}, message, provider, true) do
    unless Enum.all?(message.reasoning_details || [], &chat_thinking_fragment?(&1, provider)),
      do: fail!({:unsupported, :response_part})

    []
  end

  defp reasoning_details!(%{profile: profile}, message, _, _) when profile in @chat_profiles do
    unless (message.reasoning_details || []) == [], do: fail!({:unsupported, :response_part})
    []
  end

  defp reasoning_details!(_model, _message, _, _), do: []

  defp chat_thinking_fragment?(
         %ReasoningDetails{
           text: text,
           signature: nil,
           encrypted?: false,
           provider: provider,
           format: "openai-reasoning-content-v1",
           provider_data: nil
         },
         provider
       )
       when is_binary(text),
       do: true

  defp chat_thinking_fragment?(_, _), do: false

  defp content!(%{profile: :anthropic_messages_v1}, message, _output_mode, _, _) do
    {parts, blocks} =
      Enum.reduce(message.content, {[], []}, fn part, {parts, blocks} ->
        case part do
          %Content{type: :text} = part ->
            {[text_part(part, true) | parts], blocks}

          %Content{type: :thinking} = part ->
            {[thinking_part(part) | parts], blocks}

          %Content{type: :provider_block, data: %{"type" => "redacted_thinking", "data" => data}}
          when is_binary(data) ->
            {parts, [%{"kind" => "anthropic_redacted", "data" => data} | blocks]}

          %Content{type: :provider_block, data: %{"type" => "thinking"} = block} ->
            text = block["thinking"] || block["text"] || ""
            signature = if block["signature"] in [nil, ""], do: nil, else: block["signature"]

            {[%Part.Thinking{content: text, signature: signature} | parts],
             [
               %{"kind" => "anthropic_thinking", "text" => text, "signature" => signature}
               | blocks
             ]}

          %Content{type: :provider_block} ->
            fail!({:unsupported, :provider_owned_tool})

          _ ->
            fail!({:unsupported, :response_part})
        end
      end)

    # Stock keeps thinking before any server-side block as reasoning details
    # (with the streamed signature) and later reasoning as ordered blocks; its
    # own encoder replays them in this order.
    thinking =
      (message.reasoning_details || [])
      |> Enum.sort_by(& &1.index)
      |> Enum.map(fn
        %ReasoningDetails{provider: :anthropic, provider_data: %{"data" => data}}
        when is_binary(data) ->
          %{"kind" => "anthropic_redacted", "data" => data}

        %ReasoningDetails{provider: :anthropic} = detail ->
          %{
            "kind" => "anthropic_thinking",
            "text" => detail.text || "",
            "signature" => detail.signature
          }

        _ ->
          fail!({:unsupported, :response_part})
      end)

    {Enum.reverse(parts), thinking ++ Enum.reverse(blocks)}
  end

  defp content!(%{profile: :openai_responses_v1}, message, output_mode, true, _) do
    parts =
      Enum.map(message.content, fn
        %{type: :object, object: object} when output_mode == :native and is_map(object) ->
          %Part.Text{content: Jason.encode!(object)}

        %Content{type: :text} = part ->
          text_part(part, true, true)

        %Content{type: :thinking} = part ->
          thinking_part(part)

        %Content{type: :provider_block} ->
          fail!({:unsupported, :provider_owned_tool})

        _ ->
          fail!({:unsupported, :response_part})
      end)

    items =
      (message.reasoning_details || [])
      |> Enum.sort_by(& &1.index)
      |> Enum.map(fn
        %ReasoningDetails{provider: :openai} = detail ->
          data = Continuation.metadata!(detail.provider_data || %{})

          summary =
            case data["summary"] do
              summary when is_list(summary) ->
                summary

              _ when is_binary(detail.text) ->
                [%{"type" => "summary_text", "text" => detail.text}]

              _ ->
                []
            end

          %{
            "kind" => "responses_reasoning",
            "id" => data["id"],
            "encrypted_content" => detail.signature,
            "summary" => summary
          }

        _ ->
          fail!({:unsupported, :response_part})
      end)

    {parts, items}
  end

  defp content!(model, message, output_mode, responses?, provider) do
    chat? = model.profile in @chat_profiles
    reasoning? = model.reasoning_mode == :enabled
    groq_chat? = chat? and provider == :groq
    plain_chat? = model.profile == :chat_tools_v1

    parts =
      Enum.map(message.content, fn
        %{type: :object, object: object}
        when output_mode == :native and chat? and is_map(object) ->
          %Part.Text{content: Jason.encode!(object)}

        %Content{type: :text, text: text} = part when is_binary(text) ->
          text_part(part, responses?, responses?)

        # Groq stock normalizes decoded buffered text into a plain map.
        %{type: :text, text: text} = part
        when groq_chat? and map_size(part) == 2 and is_binary(text) ->
          %Part.Text{content: text}

        %Content{type: :thinking} = part when not chat? or reasoning? ->
          thinking_part(part)

        %Content{type: :thinking, text: text, metadata: metadata}
        when plain_chat? and is_binary(text) and metadata in [nil, %{}] ->
          %Part.Thinking{content: text}

        # Groq stock also decodes buffered <think> text into a plain map.
        %{type: :thinking, text: text} = part
        when plain_chat? and groq_chat? and map_size(part) == 2 and is_binary(text) ->
          %Part.Thinking{content: text}

        _ ->
          fail!({:unsupported, :response_part})
      end)

    {parts, []}
  end

  # Stock's reasoning details are the thoughts: one per thought part when
  # buffered (empty ones included), one per non-empty fragment when streamed,
  # each with its own signature. Streaming keeps no part boundaries, so
  # consecutive fragments form one thought that a signed fragment closes. The
  # thinking content stock shows must be the same text; other parts keep their
  # order after the thoughts, which Gemini emits first and stock replays first.
  defp gemini_content!(message, stream?) do
    details =
      (message.reasoning_details || [])
      |> Enum.sort_by(& &1.index)
      |> Enum.map(fn
        %ReasoningDetails{provider: :google, text: text, signature: signature}
        when is_binary(text) or is_nil(text) ->
          {text || "", signature}

        _ ->
          fail!({:unsupported, :response_part})
      end)

    shown = for %Content{type: :thinking} = part <- message.content, do: part.text || ""

    unless IO.iodata_to_binary(shown) == Enum.map_join(details, &elem(&1, 0)),
      do: fail!({:unsupported, :response_part})

    thoughts =
      for {text, signature} <- if(stream?, do: gemini_fragments(details), else: details),
          text != "" or not is_nil(signature),
          do: %Part.Thinking{content: text, signature: signature}

    rest =
      Enum.flat_map(message.content, fn
        %Content{type: :thinking} -> []
        %Content{type: :text} = part -> [text_part(part, true)]
        %Content{type: :provider_block} -> fail!({:unsupported, :provider_owned_tool})
        _ -> fail!({:unsupported, :response_part})
      end)

    {thoughts ++ rest, []}
  end

  defp gemini_fragments(details) do
    {thoughts, open} =
      Enum.reduce(details, {[], nil}, fn {text, signature}, {thoughts, open} ->
        text = (open || "") <> text
        if is_nil(signature), do: {thoughts, text}, else: {[{text, signature} | thoughts], nil}
      end)

    Enum.reverse(if(open, do: [{open, nil} | thoughts], else: thoughts))
  end

  defp text_part(part, extract_citations?, responses? \\ false)

  defp text_part(%Content{text: text, metadata: metadata}, extract_citations?, responses?)
       when is_binary(text) do
    phase = if responses?, do: ResponsesPhase.phase(metadata)
    metadata = if extract_citations?, do: Citations.drop_metadata(metadata), else: metadata
    metadata = Continuation.metadata!(metadata)
    extra = Map.drop(metadata, if(responses?, do: ["id", "phase"], else: ["id"]))
    %Part.Text{content: text, id: metadata["id"], phase: phase, metadata: extra}
  end

  defp text_part(_, _, _), do: fail!({:unsupported, :response_part})

  defp thinking_part(%Content{text: text, metadata: metadata}) do
    metadata = Continuation.metadata!(metadata)

    %Part.Thinking{
      content: text || "",
      id: metadata["id"],
      signature: metadata["signature"],
      metadata: Map.drop(metadata, ["id", "signature"])
    }
  end

  defp usage_currency(%{pricing: pricing}) when is_map(pricing) do
    case Map.get(pricing, :components, Map.get(pricing, "components", [])) do
      [] -> "USD"
      _ -> Map.get(pricing, :currency, Map.get(pricing, "currency"))
    end
  end

  defp usage_currency(_), do: "USD"

  defp portable_reasoning(detail) do
    %{
      "text" => detail.text,
      "signature" => detail.signature,
      "encrypted" => detail.encrypted?,
      "provider" => if(detail.provider, do: to_string(detail.provider)),
      "format" => detail.format,
      "index" => detail.index,
      "provider_data" => Continuation.metadata!(detail.provider_data)
    }
  end

  defp safe_error(%Backend.Error.API.Timeout{kind: :total}, provider),
    do: %RequestError{provider: provider, reason: {:timeout, :total}}

  defp safe_error(error, provider) do
    status = if is_map(error), do: Map.get(error, :status)
    {reason, partial} = ExAgent.Models.ReqLLM.ContextOverflow.classify(error, provider)

    %RequestError{
      provider: provider,
      status: status,
      retry_after_ms:
        if(is_integer(status),
          do: ExAgent.Models.RetryAfter.from_error(error, provider, status)
        ),
      reason: reason,
      partial_response: partial,
      transport: transport(error)
    }
  end

  defp transport(%Backend.Error.API.Stream{cause: :timeout}), do: :timeout

  defp transport(%Backend.Error.API.Stream{cause: %Finch.TransportError{reason: reason}}),
    do: transport_reason(reason)

  defp transport(error), do: request_transport(error)

  defp request_transport(%Backend.Error.API.Request{cause: cause}), do: request_transport(cause)
  defp request_transport(%Req.TransportError{reason: reason}), do: transport_reason(reason)
  defp request_transport(_), do: nil

  defp transport_reason(reason) when is_atom(reason), do: reason
  defp transport_reason(_), do: :error
end
