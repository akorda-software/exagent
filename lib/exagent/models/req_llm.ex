defmodule ExAgent.Models.ReqLLM do
  @moduledoc """
  Model adapter over ReqLLM's public one-interaction APIs (`generate_text/3`,
  `stream_text/3` and `StreamResponse.process_stream/2`), used as published.

  ## Construction

  `new/1` takes `:model` (a catalogue string such as `"anthropic:claude-sonnet-5-5"`,
  an `LLMDB.Model` or an explicit model spec) and validates every option offline,
  raising `ArgumentError` that names the key. It resolves the catalogue locally,
  without IO, and stores a concrete `:profile` and `:reasoning_mode`.

      ExAgent.Models.ReqLLM.new(model: "openai:gpt-5.5", api_key: key,
        reasoning_mode: :enabled, reasoning_effort: "medium", total_timeout: 120_000)

  `ExAgent.new(model: "provider:id")` builds the same instance and, without
  explicit credentials, reads the provider's key on each request through
  `ReqLLM.Keys` (the `:api_key` option, then `config :req_llm`, then the
  provider's environment variable such as `ANTHROPIC_API_KEY`). The key is never
  stored in the struct, the continuation binding or a snapshot. An instance built
  with `new/1` never reads the environment: pass `:api_key`, or Anthropic's
  `:auth_token` (an OAuth bearer that takes precedence over `:api_key`). A
  missing key fails with `:missing_credentials` before IO.

  ## Profiles

  `profile: :auto` (the default) picks the profile from the provider and the
  wire surface the catalogue declares, never from the model name. An explicit
  profile must equal it, or be `:text_v1`.

  | Profile | `:auto` when | Tools and stream | `output_mode: :native` | Reasoning |
  |---|---|---|---|---|
  | `:chat_tools_v1` | `:openai`, wire `openai_chat` | yes | yes | `:disabled` |
  | `:openrouter_chat_tools_v1` | `:openrouter` | yes | no | both |
  | `:openai_responses_v1` | `:openai`, wire `openai_responses` | yes | yes | both |
  | `:anthropic_messages_v1` | `:anthropic` | yes | with catalogue `json.schema` | both |
  | `:gemini_v1` | `:google` (Gemini API) | yes | no | both |
  | `:text_v1` | any other provider, or `:openai` without wire | buffered text only | no | `:disabled` |

  The wire is the one `ReqLLM.model/1` declares: stock itself declares
  `openai_responses` for the OpenAI ids it routes to Responses (o-series,
  `gpt-4o`, `gpt-4.1`, `gpt-5`), so the profile follows the endpoint stock will
  call. Google models resolve to `:gemini_v1`; `profile: :text_v1` keeps the 2.x
  buffered text path. An agent's `output_mode: :prompted` reaches every profile,
  `:text_v1` included, as a text request whose instructions carry the schema.
  Tools also need `tools.enabled` in the catalogue; OpenAI Chat additionally
  rejects a catalogue `tools.strict`. Tools are sent with `strict: false`, except
  on `:openai_responses_v1` when the envelope schema stays the same under
  OpenAI strict mode: every object property required, no other properties, and
  only `type`, `properties`, `required`, `additionalProperties`, `items`,
  `anyOf`, `enum`, `minItems`/`maxItems`, numeric bounds, `pattern`,
  `description` and `title`. The envelope is validated either way.

  ## Reasoning

  `reasoning_mode` is `:disabled` or `:enabled`. When omitted it resolves to
  `:disabled` if the model can turn reasoning off (`reasoning.enabled` is not
  true, or the catalogue declares how to disable it) and to `:enabled` otherwise,
  for example gpt-5.5 or Claude Opus 5.5. An explicit `:disabled` the model
  cannot honour, or `:enabled` on a profile that cannot replay reasoning, raises.
  `:disabled` sends the catalogue's off control (`reasoning_effort: none`,
  Anthropic's off thinking type) and does not promise zero thinking: whatever
  reasoning a provider still returns is preserved. `reasoning_effort` is a string
  from the catalogue's `effort.values` (one of `minimal`, `low`, `medium`,
  `high`, `xhigh`, `max`) and requires `:enabled`.

  - **Anthropic.** Signed `thinking` and `redacted_thinking` blocks are stored in
    the response continuation and replayed byte for byte with the same
    `tool_use.input`. With `:enabled`, a forced tool choice becomes `auto`
    (stock would silently drop thinking), and the loop's output retries enforce
    required output. A fixed thinking budget that does not fit `max_tokens`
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
    output uses `text.format` with `strict: false`. `max_tokens` is sent as
    `max_completion_tokens` and must be at least 16. Stock reads every status
    but `incomplete` as a stop; here only `completed` can authorize tools or
    output, `failed` is `:error` and any other status `:incomplete`. Responses
    has no sampling controls in stock, so `temperature`, `top_p` and penalties
    reject.
  - **OpenRouter.** `:enabled` replays stock `reasoning_details` unchanged and
    never forces a tool choice. Bounded `openrouter_provider` routing and
    `app_title`/`app_referer` attribution are bound to the continuation.
  - **OpenAI Chat.** `:disabled` on a reasoning model sends
    `reasoning_effort: none` and `max_completion_tokens`; it requires a nil
    temperature and `max_tokens` in 1..4096 (default 4096). Exposed reasoning
    rejects.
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
  it. Stock can turn non-object arguments into `{}`; the envelope makes that loss
  fatal: a non-object, truncated or invalid envelope never executes a
  tool. The logical schema and the tool name are validated by the core, which
  returns a correctable `:validation_error`. The history keeps the logical
  arguments the model sent; continuation and call metadata name the
  `exagent.arguments/1` codec.

  Each response stores a closed, versioned continuation (v5: profile, target,
  mode, effort, routing, codec, metadata and provider reasoning). A response is
  *native* when its continuation is valid and matches this instance; it is then
  replayed with its reasoning. Otherwise it is *foreign*, including a response
  without continuation (from `ExAgent.Models.Test` or a custom model), except a
  text-only response without continuation, which loses nothing. With
  `foreign_history: :reject` (the default) a foreign response fails with
  `{:continuation_mismatch, :target | :routing | :mode}` before IO; with
  `:portable` it is sent as text and tool calls without reasoning or signatures.
  Continuations written by 2.x (v1-v4) are still read.

  ## Time, streaming and limits

  `total_timeout` bounds one operation, buffered or streamed: 120,000 ms by
  default, 1..300,000. A host guardian applies the earlier of the run and
  operation deadlines and owns one linked worker; ReqLLM's own total timeout is
  disabled to avoid orphaned work. The receive timeout (inactivity) is
  `ModelSettings.timeout`, then `http_options[:receive_timeout]`, then 60 s,
  capped by the run deadline.

  Streaming needs a tool profile and no `http_options[:adapter]`. It defaults to
  `max_tokens: 4096` and rejects values outside 1..4096. Deltas, including
  `{:thinking_delta, text}`, are provisional: only the validated terminal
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
  `:provider_options` accepts Anthropic `:anthropic_version`/`:stop_sequences`,
  OpenRouter routing and attribution, and Responses `:store` only for
  `:text_v1`; anything else rejects. Non-empty provider-option defaults from
  application configuration or model `extra` reject before IO.
  `:prompt_cache` is a cost optimization outside the binding: OpenRouter and
  Anthropic take `true` or `[ttl: "5m" | "1h"]`, OpenAI `true` or `[key: key]`;
  any other provider rejects it in `new/1`. OpenRouter marks the last system
  message and the newest message. Anthropic uses stock ReqLLM's breakpoints on
  the last tool, the last system block and the newest message, so each request
  reads the prefix the previous one wrote; cache reads and writes are reported
  as exact usage. Gemini caches implicitly: cached prompt tokens are reported
  as `cache_read` without configuration, and `:prompt_cache` rejects.
  """
  @behaviour ExAgent.Model
  alias Elixir.ReqLLM, as: Backend
  alias ExAgent.{Message, ModelProfile, ModelSettings, RequestError}
  alias Message.{Part, Continuation}
  alias Backend.Message, as: BackendMessage
  alias Backend.Message.ContentPart, as: Content
  alias Backend.Message.ReasoningDetails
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
  @gemini_levels ["minimal", "low", "medium", "high"]
  @gemini_efforts ["low", "medium", "high"]

  @efforts %{
    "minimal" => :minimal,
    "low" => :low,
    "medium" => :medium,
    "high" => :high,
    "xhigh" => :xhigh,
    "max" => :max
  }
  @max_total_timeout 300_000
  @options ~w(model profile api_key auth_token base_url reasoning_mode reasoning_effort total_timeout foreign_history prompt_cache provider_options http_options)a
  @envelope_instruction "All function calls must use one outer JSON object with an \"arguments\" object containing the declared parameters. For a function with no parameters, use {\"arguments\": {}}. Do not send declared parameters at the top level."

  @derive {Inspect, except: [:api_key, :auth_token, :http_options]}
  defstruct [
    :model,
    :api_key,
    :auth_token,
    :base_url,
    :reasoning_mode,
    :reasoning_effort,
    :prompt_cache,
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
          foreign_history: :reject | :portable,
          provider_options: keyword(),
          http_options: keyword(),
          credentials: :instance | :environment
        }

  @doc """
  Build an adapter instance; `:model` is required.

  Options: `:model`, `:profile` (`:auto` or a profile atom), `:api_key`,
  `:auth_token`, `:base_url`, `:reasoning_mode` (`:disabled` or `:enabled`),
  `:reasoning_effort` (a string), `:total_timeout` (1..300,000 ms, default
  120,000), `:foreign_history` (`:reject` or `:portable`), `:prompt_cache`,
  `:provider_options` and `:http_options`. Unknown, duplicate or missing options,
  values of the wrong type, a model the catalogue cannot resolve, a profile that
  contradicts the catalogue, an unsupported reasoning mode or effort and a
  `:prompt_cache` the provider cannot honour raise `ArgumentError`, offline and
  without reading credentials. The result stores the resolved profile and
  reasoning mode.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    opts = ExAgent.Options.validate!(opts, @label, @options, [:model])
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
      case Backend.model(model.model) do
        {:ok, resolved} -> resolved
        _ -> ExAgent.Options.invalid!(@label, :model, "a model the ReqLLM catalogue resolves")
      end

    profile = resolve_profile!(model.profile, resolved)
    mode = resolve_mode!(model.reasoning_mode, profile, resolved)
    model = %{model | profile: profile, reasoning_mode: mode}
    validate_effort!(model, resolved)
    validate_prompt_cache!(model.prompt_cache, resolved.provider)
    model
  end

  # The request repeats this check as a guard for structs built without `new/1`.
  defp validate_prompt_cache!(cache, provider) do
    PromptCache.resolve!(cache, provider)
    :ok
  catch
    {:req_llm_adapter, _reason} ->
      expectation =
        case provider do
          provider when provider in [:openrouter, :anthropic] ->
            ~s(nil, a boolean or [ttl: "5m" | "1h"] for #{inspect(provider)})

          :openai ->
            "nil, a boolean or [key: a 1..256-byte string] for :openai"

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

  # Provider and declared wire surface only: model names never select a profile.
  defp catalogue_profile(resolved) do
    case {resolved.provider, wire(resolved)} do
      {:openai, "openai_chat"} -> :chat_tools_v1
      {:openai, "openai_responses"} -> :openai_responses_v1
      {:openrouter, wire} when wire in [nil, "openai_chat"] -> :openrouter_chat_tools_v1
      {:anthropic, wire} when wire in [nil, "anthropic_messages"] -> :anthropic_messages_v1
      {:google, nil} -> :gemini_v1
      _ -> :text_v1
    end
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

      profile in @chat_profiles ->
        none_capable?(resolved)

      profile == :openai_responses_v1 ->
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
    {:ok, resolved} = Backend.model(model.model)
    name = "#{label(resolved)} (profile #{inspect(model.profile)})"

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

    if output_mode == :native and is_atom(output) and output != nil,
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

    {:req_llm_adapter, _} ->
      :ok
  end

  @impl true
  def model_name(model) do
    case Backend.model(model.model) do
      {:ok, resolved} -> resolved.id
      _ -> "unresolved"
    end
  end

  @impl true
  def system(model) do
    case Backend.model(model.model) do
      {:ok, resolved} -> to_string(resolved.provider)
      _ -> "req_llm"
    end
  end

  @impl true
  def profile(model) do
    {tools, native} =
      with {:ok, resolved} <- Backend.model(model.model),
           model = settle!(model) do
        {tools_supported?(model, resolved), native_supported?(model, resolved)}
      else
        _ -> {false, false}
      end

    %ModelProfile{
      supports_tools: tools,
      supports_json_schema_output: native,
      accounting_quality: :normalized
    }
  rescue
    _ -> %ModelProfile{accounting_quality: :normalized}
  end

  @impl true
  def request(model, messages, settings, params),
    do: interaction(model, messages, settings, params, :buffered)

  @impl true
  def validate_resume(model, messages, settings, params),
    do: interaction(model, messages, settings, params, :preflight)

  # --- continuation binding --------------------------------------------------

  @impl true
  def continuation_binding(model) do
    with {:ok, resolved} <- Backend.model(model.model) do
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
    endpoint = effective_endpoint(model, resolved)
    validate_options!(model, endpoint)

    {:ok,
     %{
       "version" => 2,
       "adapter" => "req_llm",
       "provider" => to_string(resolved.provider),
       "model" => resolved.id,
       "endpoint" => endpoint,
       "profile" => to_string(model.profile),
       "reasoning_mode" => to_string(model.reasoning_mode),
       "reasoning_effort" => model.reasoning_effort,
       "capabilities" => binding_capabilities(model, resolved),
       "routing" => routing_identity(model)
     }}
  end

  # Catalogue facts the Chat profiles' wire behavior depends on, as 2.x bound them.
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

  defp effective_endpoint(model, resolved) do
    {:ok, provider} = Backend.provider(resolved.provider)
    Backend.Provider.Options.effective_base_url(provider, resolved, base_url: model.base_url)
  end

  # --- interaction -----------------------------------------------------------

  defp interaction(model, messages, settings, params, mode) do
    with {:ok, resolved} <- Backend.model(model.model) do
      model = settle!(model)
      validate_provider_defaults!(resolved)
      validate_profile!(model, resolved)
      {endpoint, request_endpoint} = endpoints(model, resolved)
      credential = credential!(model, resolved)
      validate_options!(model, request_endpoint)
      validate_auth!(model, resolved)
      validate_reasoning_mode!(model, resolved)
      validate_text_anthropic!(model, resolved, messages)
      cache = PromptCache.resolve!(model.prompt_cache, resolved.provider)
      settings = settings || %ModelSettings{}
      settings = stream_settings!(model, settings, mode)
      settings = reasoning_settings!(model, resolved, settings)

      definitions =
        if tools_supported?(model, resolved),
          do: Envelope.prepare!(params.function_tools ++ params.output_tools),
          else: %{}

      opts =
        model
        |> options!(resolved, settings, params, request_endpoint, definitions, credential)
        |> PromptCache.put_options(cache)

      context =
        messages
        |> context!(resolved, endpoint, model, definitions)
        |> PromptCache.put_breakpoints(cache)

      if mode == :preflight do
        :ok
      else
        case ExAgent.Observability.ReqLLM.check_ownership() do
          :ok -> :ok
          {:error, reason} -> fail!(reason)
        end

        case invoke(model, resolved, context, opts, params.deadline, mode) do
          {:ok, response} ->
            response = %{response | finish_reason: finish_reason(model, response)}
            streamed? = mode != :buffered

            if response.finish_reason in [:stop, :tool_calls] do
              {:ok, response!(response, resolved, endpoint, model, params.output_mode, streamed?),
               model}
            else
              {:error,
               %RequestError{
                 provider: resolved.provider,
                 reason: {:incomplete_response, response.finish_reason},
                 partial_response:
                   partial_response(
                     response,
                     resolved,
                     endpoint,
                     model,
                     params.output_mode,
                     streamed?
                   )
               }}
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

  # The Chat and text profiles keep the 2.x history endpoint (`base_url` or the
  # catalogue's); the 3.0 profiles bind the effective endpoint they call.
  defp endpoints(%{profile: profile} = model, resolved)
       when profile in [:openai_responses_v1, :anthropic_messages_v1, :gemini_v1] do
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
  defp finish_reason(%{profile: :openai_responses_v1}, response) do
    case Map.get(response.provider_meta || %{}, "status") do
      "completed" -> response.finish_reason
      "failed" -> :error
      _ when response.finish_reason in [:stop, :tool_calls] -> :incomplete
      _ -> response.finish_reason
    end
  end

  # Stock reads a Gemini candidate without `finishReason` (or a body without
  # candidates, such as a blocked prompt) as a stop. Only Gemini's own `STOP`
  # may authorize tools or output.
  defp finish_reason(%{profile: :gemini_v1}, response) do
    meta = response.provider_meta || %{}

    case Map.get(meta, "finish_reason_raw", Map.get(meta, :finish_reason_raw)) do
      "STOP" -> response.finish_reason
      _ when response.finish_reason in [nil, :stop, :tool_calls] -> :incomplete
      _ -> response.finish_reason
    end
  end

  defp finish_reason(_model, response), do: response.finish_reason

  defp partial_response(response, resolved, endpoint, model, output_mode, streamed?) do
    response!(response, resolved, endpoint, model, output_mode, streamed?)
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  @impl true
  def request_stream(model, messages, settings, params) do
    with {:ok, resolved} <- Backend.model(model.model),
         %{profile: profile, total_timeout: timeout} when profile in @tool_profiles <-
           settle!(model) do
      if is_integer(timeout) and timeout in 1..@max_total_timeout do
        _ = resolved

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
      {:error, _} ->
        {:error, %RequestError{provider: :req_llm, reason: :invalid_model}}

      _ ->
        {:error, %RequestError{provider: :req_llm, reason: {:unsupported, :streaming}}}
    end
  rescue
    _ in ArgumentError ->
      {:error, %RequestError{provider: :req_llm, reason: :invalid_message_or_options}}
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

  defp invoke(_, resolved, context, opts, _, {:stream, register, emit}) do
    case Backend.stream_text(resolved, context, Keyword.put(opts, :total_timeout, :infinity)) do
      {:ok, stream} ->
        register.(stream)
        ExAgent.Models.ReqLLMStream.process(stream, emit)

      {:error, _} = error ->
        error
    end
  end

  defp fail!(reason), do: throw({:req_llm_adapter, reason})

  # --- capabilities ----------------------------------------------------------

  defp tools_supported?(%{profile: profile}, resolved) when profile in @tool_profiles do
    caps(resolved, [:tools, :enabled]) == true and
      (profile != :chat_tools_v1 or caps(resolved, [:tools, :strict]) != true)
  end

  defp tools_supported?(_, _), do: false

  defp native_supported?(%{profile: profile} = model, resolved)
       when profile in [:chat_tools_v1, :openai_responses_v1],
       do: tools_supported?(model, resolved)

  defp native_supported?(%{profile: :anthropic_messages_v1} = model, resolved),
    do: tools_supported?(model, resolved) and caps(resolved, [:json, :schema]) == true

  defp native_supported?(_, _), do: false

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
       when profile in @chat_profiles do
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

  # ReqLLM 1.29 merges these defaults after this adapter has validated its
  # explicit options. Inheriting them would bypass the allowlist and the C7
  # routing binding. Read both key forms without reflecting their values.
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
        # Name the variable consulted, never a value.
        fail!(%RequestError{
          provider: :req_llm,
          reason: :missing_credentials,
          body: %{"env_var" => Backend.Keys.env_var_name(resolved.provider)}
        })
    end
  end

  defp credential!(_, _), do: fail!(:missing_credentials)

  defp validate_options!(model, endpoint) do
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

    allow_keys!(model.provider_options, allowed_provider_options(model), :provider_options)

    if model.profile == :openai_responses_v1 and
         Keyword.get(model.provider_options, :store, false) != false,
       do: fail!({:invalid_option, :store})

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

  defp allowed_provider_options(%{profile: :openrouter_chat_tools_v1}),
    do: [:openrouter_provider, :app_title, :app_referer]

  defp allowed_provider_options(%{profile: :anthropic_messages_v1}),
    do: [:anthropic_version, :stop_sequences]

  defp allowed_provider_options(%{profile: :openai_responses_v1}), do: [:store]

  defp allowed_provider_options(%{profile: :text_v1}),
    do: [:anthropic_version, :anthropic_top_k, :stop_sequences, :store]

  defp allowed_provider_options(_), do: []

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

  defp validate_auth!(%{auth_token: nil}, _), do: :ok
  defp validate_auth!(_, %{provider: :anthropic}), do: :ok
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

  defp options!(model, resolved, settings, params, endpoint, definitions, credential) do
    unless settings.extra == %{}, do: fail!({:unsupported_options, :extra})

    if params.function_tools ++ params.output_tools != [] and
         not tools_supported?(model, resolved),
       do: fail!({:unsupported, :tools})

    provider_options = provider_options!(model, resolved, params)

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

    (auth_options(credential) ++
       [
         base_url: endpoint,
         tools: tools,
         tool_choice: tool_choice(model, params),
         max_retries: 0,
         telemetry: [payloads: :none],
         json_repair: false,
         on_unsupported: :error,
         provider_options: provider_options,
         req_http_options: retry_http_options!(model, resolved, params),
         max_tokens: settings.max_tokens,
         temperature: settings.temperature,
         top_p: settings.top_p,
         presence_penalty: settings.presence_penalty,
         frequency_penalty: settings.frequency_penalty,
         receive_timeout: receive_timeout!(settings.timeout, model.http_options, params.deadline)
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

  # Reasoning endpoints reject forced tool use (Claude 5.x returns 400 for
  # `any`/named choices, and stock Anthropic silently drops thinking for a named
  # one). Keep `auto`: the loop retries a text answer that skipped the output
  # tool, and never executes calls on the final step.
  defp tool_choice(%{reasoning_mode: :enabled, profile: profile}, params)
       when profile in [:openrouter_chat_tools_v1, :anthropic_messages_v1] do
    case tool_choice(params) do
      choice when choice in [:auto, :none] -> choice
      _forced -> :auto
    end
  end

  # Stock Gemini only reads a named choice in the function form; any other map
  # would silently become AUTO.
  defp tool_choice(%{profile: :gemini_v1}, params) do
    case tool_choice(params) do
      %{type: "tool", name: name} -> %{type: "function", function: %{name: name}}
      choice -> choice
    end
  end

  defp tool_choice(_model, params), do: tool_choice(params)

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

  defp provider_options!(model, resolved, params) do
    # Stateless Responses: no stored conversation and, for reasoning models,
    # the encrypted reasoning that replaces it.
    base =
      cond do
        model.profile != :openai_responses_v1 -> model.provider_options
        reasoning?(resolved) -> [store: false, include: ["reasoning.encrypted_content"]]
        true -> [store: false]
      end

    case params.output_mode do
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

  # Anthropic takes the schema as `output_config.format` (stock merges the
  # reasoning effort into the same map); OpenAI as a non-strict
  # `response_format`.
  defp native_format(:anthropic_messages_v1, schema),
    do: [output_config: %{format: %{type: "json_schema", schema: anthropic_schema!(schema)}}]

  defp native_format(_profile, schema),
    do: [
      response_format: %{
        type: "json_schema",
        json_schema: %{name: "final_result", strict: false, schema: schema}
      }
    ]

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
      Map.has_key?(schema, "oneOf") and Map.has_key?(schema, "anyOf") ->
        fail!({:unsupported, {:native_schema, "oneOf"}})

      Map.has_key?(schema, "anyOf") and
          (Map.has_key?(schema, "type") or Map.has_key?(schema, "properties")) ->
        fail!({:unsupported, {:native_schema, "anyOf"}})

      "object" in type and
          (not is_map(schema["properties"]) or schema["additionalProperties"] not in [nil, false]) ->
        fail!({:unsupported, {:native_schema, "additionalProperties"}})

      "object" in type ->
        Map.put(schema, "additionalProperties", false)

      type == [] and not Enum.any?(~w(anyOf allOf enum const), &Map.has_key?(schema, &1)) ->
        fail!({:unsupported, {:native_schema, "type"}})

      true ->
        schema
    end
  end

  defp anthropic_schema!(_schema), do: fail!({:unsupported, {:native_schema, "type"}})

  defp retry_http_options!(model, resolved, params) do
    http = model.http_options |> Keyword.delete(:receive_timeout) |> Keyword.put(:redirect, false)

    case params.idempotency_key do
      nil ->
        http

      key ->
        unless tools_supported?(model, resolved) and ExAgent.Continuation.Retry.key?(key),
          do: fail!({:unsupported, :idempotency_transport})

        Keyword.put(http, :headers, [{"idempotency-key", key}])
    end
  end

  defp auth_options({:api_key, key}), do: [api_key: key]
  defp auth_options({:auth_token, token}), do: [auth_mode: :oauth, access_token: token]

  # --- history projection ----------------------------------------------------

  defp context!(messages, resolved, endpoint, model, definitions) do
    unless ExAgent.Retention.executable?(messages), do: fail!(:omitted_payload_history)
    msgs = Enum.flat_map(messages, &message!(&1, resolved, endpoint, model))

    # Wire guidance belongs to this qualified transport profile. Keep the
    # caller's canonical history and logical tool arguments unchanged; the
    # mandatory envelope and local validators remain authoritative.
    msgs =
      if map_size(definitions) > 0,
        do: [Backend.Context.system(@envelope_instruction) | msgs],
        else: msgs

    case Backend.Context.normalize(msgs) do
      {:ok, context} -> context
      {:error, _} -> fail!(:invalid_history)
    end
  end

  defp message!(%Message.Request{} = request, resolved, _, model) do
    prefix =
      if is_binary(request.instructions),
        do: [%BackendMessage{role: :system, content: [Content.text(request.instructions)]}],
        else: []

    prefix ++
      Enum.map(request.parts, fn
        %Part.System{content: text} ->
          %BackendMessage{role: :system, content: text_content!(text)}

        %Part.User{content: content} ->
          %BackendMessage{role: :user, content: user_content!(content, resolved, model.profile)}

        %Part.ToolReturn{} = part ->
          tool_result(part.tool_call_id, part.tool_name, part.content, part.status != :succeeded)

        %Part.Retry{tool_call_id: id} = part when is_binary(id) ->
          tool_result(id, part.tool_name, part.content, true)

        %Part.Retry{content: content} ->
          %BackendMessage{role: :user, content: [Content.text(stringify(content))]}

        _ ->
          fail!({:unsupported, :request_part})
      end)
  end

  # One rule for every profile: a response is native when its continuation is
  # valid and identifies this instance. Anything else is foreign, including a
  # response without continuation, except plain text without one, which loses
  # nothing. Tool-call history is encoded by the envelope rule alone, never
  # revalidated against the current schemas.
  defp message!(%Message.Response{} = response, resolved, endpoint, model) do
    continuation = Continuation.validate!(response.continuation)

    case classify(continuation, response, resolved, endpoint, model) do
      :native ->
        native_message!(response, continuation, resolved, model)

      :lossless ->
        portable_message!(response, nil, model)

      _ when model.foreign_history == :portable ->
        portable_message!(response, continuation, model)

      class ->
        fail!({:continuation_mismatch, class})
    end
  end

  defp message!(_, _, _, _), do: fail!(:invalid_history)

  defp classify(nil, response, _resolved, _endpoint, _model) do
    if Enum.all?(response.parts, &match?(%Part.Text{}, &1)), do: :lossless, else: :target
  end

  defp classify(continuation, _response, resolved, endpoint, model) do
    identity = Continuation.identity(continuation)

    cond do
      identity["profile"] != to_string(model.profile) or
        identity["provider"] != to_string(resolved.provider) or
        identity["model"] != resolved.id or identity["endpoint"] != endpoint ->
        :target

      identity["routing"] != routing_identity(model) ->
        :routing

      (identity["reasoning_mode"] != :unbound and
         identity["reasoning_mode"] != to_string(model.reasoning_mode)) or
        (identity["reasoning_effort"] != :unbound and
           identity["reasoning_effort"] != model.reasoning_effort) or
          (is_boolean(identity["legacy_reasoning"]) and
             identity["legacy_reasoning"] != reasoning?(resolved)) ->
        :mode

      true ->
        :native
    end
  end

  # Another model's response, sent as plain text and tool calls. Its reasoning,
  # signatures and provider metadata only make sense to the model that made it.
  defp portable_message!(response, continuation, model) do
    {parts, calls} = Enum.split_with(response.parts, &(not match?(%Part.ToolCall{}, &1)))

    if calls != [] do
      unless model.profile in @tool_profiles, do: fail!({:unsupported, :request_part})

      unless is_nil(continuation) or
               continuation["arguments_codec"] == Envelope.codec(),
             do: fail!({:unsupported, :tool_history_codec})
    end

    content =
      Enum.flat_map(parts, fn
        %Part.Text{content: text} -> [Content.text(text)]
        %Part.Thinking{} -> []
        _ -> fail!({:unsupported, :request_part})
      end)

    tool_calls =
      Enum.map(calls, fn call ->
        # A response without continuation (Test or a custom model) carries
        # logical arguments without the codec marker; they are wrapped once.
        arguments =
          if is_nil(continuation), do: portable_arguments!(call), else: Envelope.encode!(call)

        backend_call!(call, arguments, %{})
      end)

    content = if content == [] and tool_calls == [], do: [Content.text("")], else: content
    [%BackendMessage{role: :assistant, content: content, tool_calls: tool_calls}]
  end

  defp portable_arguments!(call) do
    case ExAgent.Tool.JSON.normalize(call.args) do
      {:ok, args} when is_map(args) -> Jason.encode!(%{"arguments" => args})
      _ -> fail!(:invalid_tool_history)
    end
  end

  defp tool_codec!([], _continuation, _model), do: :ok

  defp tool_codec!(_calls, continuation, model) do
    unless model.profile in @tool_profiles, do: fail!({:unsupported, :request_part})

    unless continuation["arguments_codec"] == Envelope.codec(),
      do: fail!({:unsupported, :tool_history_codec})
  end

  defp backend_call!(call, arguments, metadata) do
    unless is_binary(call.tool_call_id) and call.tool_call_id != "",
      do: fail!(:missing_tool_call_id)

    Backend.ToolCall.new(call.tool_call_id, call.tool_name, arguments)
    |> Backend.ToolCall.put_metadata(metadata)
  end

  # Anthropic and Responses replay provider reasoning from the continuation, the
  # only authority for signatures and encrypted payloads; visible thinking parts
  # are not resent.
  defp native_message!(response, continuation, _resolved, %{profile: profile} = model)
       when profile in [:anthropic_messages_v1, :openai_responses_v1] do
    {parts, calls} = Enum.split_with(response.parts, &(not match?(%Part.ToolCall{}, &1)))
    tool_codec!(calls, continuation, model)

    content =
      Enum.flat_map(parts, fn
        %Part.Text{} = part ->
          [Content.text(part.content, part.metadata |> metadata!() |> put_if(:id, part.id))]

        %Part.Thinking{} ->
          []

        _ ->
          fail!({:unsupported, :request_part})
      end)

    tool_calls =
      Enum.map(calls, &backend_call!(&1, Envelope.encode!(&1), metadata!(&1.metadata)))

    # Without `store`, an item lacking encrypted content names nothing the
    # provider can resolve; it is kept in history but not resent.
    items =
      Enum.reject(continuation["reasoning"], fn item ->
        item["kind"] == "responses_reasoning" and is_nil(item["encrypted_content"])
      end)

    # Stateless Responses: no response id may become `previous_response_id`.
    metadata =
      continuation
      |> reasoning_metadata()
      |> metadata!()
      |> Map.delete(:response_id)

    [
      %BackendMessage{
        role: :assistant,
        content: content,
        tool_calls: tool_calls,
        metadata: metadata,
        reasoning_details:
          items
          |> Enum.with_index()
          |> Enum.map(fn {item, index} -> reasoning_detail(item, index) end)
      }
    ]
  end

  # Gemini signs text, thought and function-call parts. The continuation's
  # items are the only authority: each names its part, the part's own copy must
  # agree, and with reasoning the first call must be signed, so stock's dummy
  # signature never stands in for a lost one. A signature only travels with the
  # text it was issued for: a text or thought whose content changed since the
  # response (a capability may rewrite parts) goes unsigned, and unsigned
  # thoughts are not resent.
  defp native_message!(response, continuation, _resolved, %{profile: :gemini_v1} = model) do
    indexed = Enum.with_index(response.parts)
    signed = gemini_signatures!(continuation["reasoning"], response.parts)
    signatures = Map.new(signed, fn {index, {signature, _digest}} -> {index, signature} end)
    first_call_signed!(model, response.parts, signatures, :invalid_history)
    calls = for {%Part.ToolCall{} = call, _} <- indexed, do: call
    tool_codec!(calls, continuation, model)
    intact = fn part, index -> intact_signature(signed[index], part) end

    content =
      for {%Part.Text{} = part, index} <- indexed do
        Content.text(part.content, part.metadata |> metadata!() |> signed(intact.(part, index)))
      end

    thoughts =
      Enum.flat_map(indexed, fn
        {%Part.Thinking{} = part, index} ->
          case intact.(part, index) do
            nil -> []
            signature -> [{part.content, signature}]
          end

        _ ->
          []
      end)

    tool_calls =
      for {%Part.ToolCall{} = call, index} <- indexed do
        backend_call!(
          call,
          Envelope.encode!(call),
          call.metadata |> metadata!() |> signed(signatures[index])
        )
      end

    for {part, _} <- indexed,
        not match?(%Part.Text{}, part) and not match?(%Part.Thinking{}, part) and
          not match?(%Part.ToolCall{}, part),
        do: fail!({:unsupported, :request_part})

    [
      %BackendMessage{
        role: :assistant,
        content: content,
        tool_calls: tool_calls,
        metadata: metadata!(continuation["message_metadata"]),
        reasoning_details:
          thoughts
          |> Enum.with_index()
          |> Enum.map(fn {{text, signature}, index} ->
            %ReasoningDetails{
              text: text,
              signature: signature,
              encrypted?: true,
              provider: :google,
              format: "google-gemini-v1",
              index: index,
              provider_data: %{"thought" => true}
            }
          end)
      }
    ]
  end

  defp native_message!(response, continuation, resolved, model) do
    {parts, calls} = Enum.split_with(response.parts, &(not match?(%Part.ToolCall{}, &1)))
    chat? = model.profile in @chat_profiles
    reasoning? = model.reasoning_mode == :enabled

    if chat? and not reasoning? and continuation["reasoning_details"] != [],
      do: fail!({:unsupported, :request_part})

    tool_codec!(calls, continuation, model)

    content =
      Enum.map(parts, fn
        %Part.Text{} = part ->
          Content.text(part.content, part.metadata |> metadata!() |> put_if(:id, part.id))

        %Part.Thinking{} = part ->
          if chat? and not reasoning?, do: fail!({:unsupported, :request_part})

          Content.thinking(
            part.content,
            part.metadata
            |> metadata!()
            |> put_if(:id, part.id)
            |> put_if(:signature, part.signature)
          )

        _ ->
          fail!({:unsupported, :request_part})
      end)

    tool_calls =
      Enum.map(calls, &backend_call!(&1, Envelope.encode!(&1), metadata!(&1.metadata)))

    [
      %BackendMessage{
        role: :assistant,
        content: content,
        tool_calls: tool_calls,
        metadata: metadata!(continuation["message_metadata"]),
        reasoning_details: Enum.map(continuation["reasoning_details"], &reasoning!(&1, resolved))
      }
    ]
  end

  defp reasoning_metadata(continuation), do: continuation["message_metadata"]

  # Stock keeps a raw copy of a Gemini turn with native call ids, replayed only
  # with server-side tools; this profile replays from its own items instead.
  defp message_metadata(%{profile: :gemini_v1}, message),
    do: Map.delete(message.metadata || %{}, "google_tool_history")

  defp message_metadata(_model, message), do: message.metadata

  defp signed(metadata, nil), do: Map.delete(metadata, :thought_signature)
  defp signed(metadata, signature), do: Map.put(metadata, :thought_signature, signature)

  defp gemini_signature(%Part.Text{metadata: metadata}),
    do: (metadata || %{})["thought_signature"]

  defp gemini_signature(%Part.Thinking{signature: signature}), do: signature

  defp gemini_signature(%Part.ToolCall{metadata: metadata}),
    do: (metadata || %{})["thought_signature"]

  defp gemini_signature(_part), do: nil

  # Text and thought signatures are bound to the content they were issued for;
  # a function call's arguments are the canonical history, as in every profile.
  defp gemini_digest(%Part.ToolCall{}), do: nil

  defp gemini_digest(%{content: content}),
    do: Base.encode16(:crypto.hash(:sha256, content), case: :lower)

  defp intact_signature({signature, nil}, _part), do: signature

  defp intact_signature({signature, digest}, part),
    do: if(gemini_digest(part) == digest, do: signature)

  defp intact_signature(nil, _part), do: nil

  defp gemini_items!(model, parts) do
    items =
      parts
      |> Enum.with_index()
      |> Enum.flat_map(fn {part, index} ->
        case gemini_signature(part) do
          nil ->
            []

          signature when is_binary(signature) and signature != "" ->
            [
              %{
                "kind" => "gemini_signature",
                "part_index" => index,
                "thought_signature" => signature,
                "content_sha256" => gemini_digest(part)
              }
            ]

          _ ->
            fail!({:unsupported, :response_part})
        end
      end)

    first_call_signed!(
      model,
      parts,
      Map.new(items, &{&1["part_index"], &1["thought_signature"]}),
      {:unsupported, :response_part}
    )

    items
  end

  # Each item names a distinct part of its kind, and every part's own
  # signature matches. Returns part index => {signature, content digest}.
  defp gemini_signatures!(items, parts) do
    parts = List.to_tuple(parts)

    signed =
      Enum.reduce(items, %{}, fn
        %{
          "kind" => "gemini_signature",
          "part_index" => index,
          "thought_signature" => signature,
          "content_sha256" => digest
        },
        acc
        when index < tuple_size(parts) and not is_map_key(acc, index) ->
          call? = match?(%Part.ToolCall{}, elem(parts, index))
          unless call? == is_nil(digest), do: fail!(:invalid_history)
          Map.put(acc, index, {signature, digest})

        _, _ ->
          fail!(:invalid_history)
      end)

    for {part, index} <- parts |> Tuple.to_list() |> Enum.with_index(),
        gemini_signature(part) != elem(Map.get(signed, index, {nil, nil}), 0),
        do: fail!(:invalid_history)

    signed
  end

  # Gemini signs the first function call of a reasoning turn; without it stock
  # would send its validator-skipping dummy.
  defp first_call_signed!(%{reasoning_mode: :enabled}, parts, signatures, reason) do
    case Enum.find_index(parts, &match?(%Part.ToolCall{}, &1)) do
      nil -> :ok
      index -> unless is_binary(signatures[index]), do: fail!(reason)
    end
  end

  defp first_call_signed!(_model, _parts, _signatures, _reason), do: :ok

  defp reasoning_detail(%{"kind" => "anthropic_thinking"} = item, index) do
    %ReasoningDetails{
      text: item["text"],
      signature: item["signature"],
      encrypted?: item["signature"] != nil,
      provider: :anthropic,
      format: "anthropic-thinking-v1",
      index: index,
      provider_data: %{"type" => "thinking"}
    }
  end

  defp reasoning_detail(%{"kind" => "anthropic_redacted", "data" => data}, index) do
    %ReasoningDetails{
      text: nil,
      signature: nil,
      encrypted?: true,
      provider: :anthropic,
      format: "anthropic-thinking-v1",
      index: index,
      provider_data: %{"type" => "redacted_thinking", "data" => data}
    }
  end

  defp reasoning_detail(%{"kind" => "responses_reasoning"} = item, index) do
    %ReasoningDetails{
      text: nil,
      signature: item["encrypted_content"],
      encrypted?: item["encrypted_content"] != nil,
      provider: :openai,
      format: "openai-responses-v1",
      index: index,
      provider_data: %{"id" => item["id"], "type" => "reasoning", "summary" => item["summary"]}
    }
  end

  defp reasoning_detail(_item, _index), do: fail!({:unsupported, :request_part})

  defp text_content!(text) when is_binary(text), do: [Content.text(text)]
  defp text_content!(_), do: fail!({:unsupported, :request_part})
  defp user_content!(text, _, _) when is_binary(text), do: [Content.text(text)]

  defp user_content!(parts, resolved, profile) when is_list(parts) do
    Enum.map(parts, fn part ->
      part = Continuation.metadata!(part)

      case part do
        %{"type" => "text", "text" => text} when is_binary(text) and map_size(part) == 2 ->
          Content.text(text)

        %{"type" => "image_url", "url" => url} when is_binary(url) and map_size(part) == 2 ->
          image_allowed!(resolved)

          case URI.parse(url).scheme do
            scheme when scheme in ["http", "https"] -> Content.image_url(url)
            "data" -> data_image!(url)
            _ -> fail!(:invalid_image_url)
          end

        %{"type" => "image", "data" => data, "media_type" => media}
        when is_binary(data) and is_binary(media) and map_size(part) == 3 ->
          image_allowed!(resolved)

          case Base.decode64(data) do
            {:ok, bytes} -> Content.image(bytes, media)
            :error -> fail!(:invalid_image_data)
          end

        %{"type" => "file", "data" => data, "media_type" => media} = file
        when is_binary(data) and is_binary(media) ->
          {filename, rest} = Map.pop(file, "filename", "document.pdf")

          unless map_size(rest) == 3 and is_binary(filename),
            do: fail!({:unsupported, :request_part})

          document_allowed!(resolved, profile, media)

          case Base.decode64(data) do
            {:ok, bytes} -> Content.file(bytes, filename, media)
            :error -> fail!(:invalid_file_data)
          end

        _ ->
          fail!({:unsupported, :request_part})
      end
    end)
  end

  defp user_content!(_, _, _), do: fail!({:unsupported, :request_part})

  # Stock sends an `image_url` as a URL source, and Anthropic rejects `data:` URLs
  # there (HTTP 400). Inline bytes take each provider's native form instead
  # (OpenAI Chat and Responses send the same data URL back).
  defp data_image!("data:" <> rest) do
    with [meta, payload] <- String.split(rest, ",", parts: 2),
         [media | params] <- String.split(meta, ";"),
         true <- String.starts_with?(media, "image/") and List.last(params) == "base64",
         {:ok, bytes} <- Base.decode64(payload, ignore: :whitespace, padding: false) do
      Content.image(bytes, media)
    else
      _ -> fail!(:invalid_image_url)
    end
  end

  defp data_image!(_url), do: fail!(:invalid_image_url)

  # Transports whose stock ReqLLM encoding sends documents: OpenRouter, Anthropic,
  # Google and OpenAI Responses (`input_file`). OpenAI Chat and most
  # OpenAI-compatible transports accept only image attachments.
  @document_providers [:openrouter, :anthropic, :google]

  defp document_allowed!(resolved, profile, media) do
    unless media == "application/pdf" and document_transport?(resolved.provider, profile) and
             :pdf in ((resolved.modalities || %{})[:input] || []),
           do: fail!({:unsupported, :modality})
  end

  defp document_transport?(:openai, profile), do: profile == :openai_responses_v1
  defp document_transport?(provider, _profile), do: provider in @document_providers

  defp image_allowed!(resolved) do
    unless :image in ((resolved.modalities || %{})[:input] || []),
      do: fail!({:unsupported, :modality})
  end

  defp tool_result(id, name, content, error?) do
    %BackendMessage{
      role: :tool,
      tool_call_id: id,
      name: name,
      content: [Content.text(stringify(content))],
      metadata: %{is_error: error?}
    }
  end

  defp stringify(text) when is_binary(text), do: text

  defp stringify(data) do
    encoded = Jason.encode!(data)

    case String.trim_leading(encoded) do
      <<?", _::binary>> -> Jason.decode!(encoded)
      _ -> encoded
    end
  end

  # --- response projection ---------------------------------------------------

  defp response!(response, resolved, endpoint, model, output_mode, streamed?) do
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

    {parts, items} =
      if model.profile == :gemini_v1,
        do: gemini_content!(message, streamed?),
        else: content!(model, message, output_mode)

    calls =
      Enum.map(Backend.Response.tool_calls(response), fn call ->
        if Backend.ToolCall.builtin?(call) or Backend.ToolCall.provider_native?(call),
          do: fail!({:unsupported, :provider_owned_tool})

        %Part.ToolCall{
          tool_name: call.function.name,
          args: Envelope.decode!(call),
          tool_call_id: call.id,
          metadata:
            Backend.ToolCall.metadata(call)
            |> Continuation.metadata!()
            |> Map.put("arguments_codec", Envelope.codec())
        }
      end)

    ids = Enum.map(calls, & &1.tool_call_id)

    unless Enum.all?(ids, &(is_binary(&1) and &1 != "")) and length(ids) == length(Enum.uniq(ids)),
      do: fail!(:invalid_tool_call_ids)

    items =
      if model.profile == :gemini_v1,
        do: gemini_items!(model, parts ++ calls),
        else: items

    continuation = %{
      "version" => 5,
      "profile" => to_string(model.profile),
      "provider" => to_string(resolved.provider),
      "model" => resolved.id,
      "endpoint" => endpoint,
      "reasoning_mode" => to_string(model.reasoning_mode),
      "reasoning_effort" => model.reasoning_effort,
      "routing" => routing_identity(model),
      "arguments_codec" => if(tools?, do: Envelope.codec()),
      "message_metadata" => Continuation.metadata!(message_metadata(model, message)),
      "reasoning_details" => reasoning_details!(model, message),
      "reasoning" => items
    }

    usage = usage(response, model, resolved, parts ++ calls)

    Message.new_response(parts ++ calls,
      model_name: resolved.id,
      finish_reason: response.finish_reason,
      usage: usage,
      continuation: Continuation.validate!(continuation)
    )
  end

  # Stock fills counters a provider omitted with zero, so a dimension is
  # available only with evidence: the `usage_reported` flag stock sets
  # (input and output on every built-in wire, cache read and write on
  # Anthropic), else a positive cache count, which stock never invents.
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

  defp usage(response, model, resolved, parts) do
    public =
      response
      |> Backend.Response.usage()
      |> honest_usage(parts)
      |> reported_usage(model, resolved)

    usage = ExAgent.Message.Usage.normalized(public, usage_currency(resolved))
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
      provider_cost?(public) or available == billed ->
        usage

      # Stock prices unreported counters as zero; with none reported there is
      # no subtotal to keep.
      available == [] ->
        ExAgent.Message.Usage.with_cost(usage, nil, "req_llm")

      true ->
        ExAgent.Message.Usage.with_cost(
          usage,
          ExAgent.Message.Usage.estimated_cost(usage),
          "req_llm",
          false
        )
    end
  end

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
              true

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

  defp cache_priced?(%{pricing: pricing}) when is_map(pricing) do
    pricing
    |> usage_field(:components)
    |> List.wrap()
    |> Enum.any?(fn
      %{} = component ->
        String.starts_with?(to_string(usage_field(component, :id)), "token.cache")

      _ ->
        false
    end)
  end

  defp cache_priced?(_resolved), do: false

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
  defp honest_usage(public, [_ | _]) when is_map(public) do
    case ExAgent.Message.Usage.normalized(public) do
      %{input_tokens: 0, output_tokens: 0} ->
        Map.drop(public, @token_keys ++ Enum.map(@token_keys, &Atom.to_string/1))

      _ ->
        public
    end
  end

  defp honest_usage(public, _parts), do: public

  # Stock reasoning details are replayed as-is only by the 2.x text profile and
  # OpenRouter with reasoning; the 3.0 profiles store typed items instead.
  defp reasoning_details!(%{profile: :text_v1}, message),
    do: Enum.map(message.reasoning_details || [], &portable_reasoning/1)

  defp reasoning_details!(
         %{profile: :openrouter_chat_tools_v1, reasoning_mode: :enabled},
         message
       ),
       do: Enum.map(message.reasoning_details || [], &portable_reasoning/1)

  defp reasoning_details!(%{profile: profile}, message) when profile in @chat_profiles do
    unless (message.reasoning_details || []) == [], do: fail!({:unsupported, :response_part})
    []
  end

  defp reasoning_details!(_model, _message), do: []

  defp content!(%{profile: :anthropic_messages_v1}, message, _output_mode) do
    {parts, blocks} =
      Enum.reduce(message.content, {[], []}, fn part, {parts, blocks} ->
        case part do
          %Content{type: :text} = part ->
            {[text_part(part) | parts], blocks}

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

  defp content!(%{profile: :openai_responses_v1}, message, output_mode) do
    parts =
      Enum.map(message.content, fn
        %{type: :object, object: object} when output_mode == :native and is_map(object) ->
          %Part.Text{content: Jason.encode!(object)}

        %Content{type: :text} = part ->
          text_part(part)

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

  defp content!(model, message, output_mode) do
    chat? = model.profile in @chat_profiles
    reasoning? = model.reasoning_mode == :enabled

    parts =
      Enum.map(message.content, fn
        %{type: :object, object: object}
        when output_mode == :native and chat? and is_map(object) ->
          %Part.Text{content: Jason.encode!(object)}

        %Content{type: :text, text: text} = part when is_binary(text) ->
          text_part(part)

        %Content{type: :thinking} = part when not chat? or reasoning? ->
          thinking_part(part)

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
        %Content{type: :text} = part -> [text_part(part)]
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

  defp text_part(%Content{text: text, metadata: metadata}) when is_binary(text) do
    metadata = Continuation.metadata!(metadata)
    %Part.Text{content: text, id: metadata["id"], metadata: Map.delete(metadata, "id")}
  end

  defp text_part(_), do: fail!({:unsupported, :response_part})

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

  defp reasoning!(data, resolved) do
    provider =
      Enum.find(
        [nil, resolved.provider, :openai, :anthropic, :google, :openrouter, :unknown],
        fn value -> if(value, do: to_string(value)) == data["provider"] end
      )

    if data["provider"] && is_nil(provider), do: fail!(:invalid_reasoning_provider)

    %ReasoningDetails{
      text: data["text"],
      signature: data["signature"],
      encrypted?: data["encrypted"],
      provider: provider,
      format: data["format"],
      index: data["index"],
      provider_data: data["provider_data"]
    }
  end

  @metadata_keys ~w(response_id signature thought_signature id encrypted? redacted data is_error phase)a
  defp metadata!(data) do
    data = Continuation.metadata!(data)

    Enum.reduce(@metadata_keys, data, fn key, acc ->
      case Map.pop(acc, Atom.to_string(key)) do
        {nil, _} -> acc
        {value, rest} -> Map.put(rest, key, value)
      end
    end)
  end

  defp put_if(map, _, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  defp safe_error(%Backend.Error.API.Timeout{kind: :total}, provider),
    do: %RequestError{provider: provider, reason: {:timeout, :total}}

  defp safe_error(error, provider) do
    status = if is_map(error), do: Map.get(error, :status)

    %RequestError{
      provider: provider,
      status: status,
      retry_after_ms:
        if(is_integer(status),
          do: ExAgent.Models.RetryAfter.from_headers(Map.get(error, :headers))
        ),
      reason: :model_request_failed,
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
