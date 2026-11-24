defmodule ExAgent.Models.ReqLLM do
  @moduledoc """
  Model adapter over ReqLLM's public one-interaction APIs.

  `:model` accepts a catalogue string or an explicit model spec. Supply `:api_key`
  explicitly; `:base_url` selects an instance/gateway. Anthropic also accepts
  explicit `:auth_token` (Bearer), which takes precedence over `:api_key` through
  stock public OAuth options without enabling subscription behavior. Neither mode
  reads credentials from the environment. Model capabilities for tools
  and image input must be declared in the spec when absent from the catalogue.

  `:http_options` currently accepts `:adapter` (trusted transport injection) and
  `:receive_timeout`. `:provider_options` accepts Anthropic version/top-k,
  stop sequences and Responses `:store` (use `false` for stateless continuation).
  The explicit `:openrouter_chat_tools_v1` profile additionally permits bounded
  `:openrouter_provider` routing and `:app_title`/`:app_referer` attribution.
  Other options fail explicitly, never override auth, tools,
  history, model or retries. Non-empty ReqLLM provider-option defaults from
  application configuration or model `extra` metadata reject before IO and
  continuation binding; supply supported options on this adapter instance.
  Native JSON output requires the separate explicit
  `output_profile: :chat_json_schema_v1` alongside `tool_profile: :chat_tools_v1`.
  It sends a reference-free object schema via the public `response_format` option,
  with `strict: false`, preserving optional fields and inert defaults. Set the
  agent's `output_mode: :native` with an Ecto module; local schema validation and
  the actual changeset are authoritative, with counted corrective retries.
  Streaming is
  limited to the explicit Chat tool profiles below and rejects HTTP `:adapter`
  injection (stock streaming uses its own public transport path).

  `:prompt_cache` (default `nil`; `false` also disables it) enables provider
  prompt caching without
  changing history, tools or continuation binding. On OpenRouter, `true` or
  `[ttl: "5m" | "1h"]` adds `cache_control` breakpoints to the last system
  message and the newest message (used by Anthropic and Gemini routes). OpenAI
  caches automatically; `[key: key]` sends a stable `prompt_cache_key` to
  improve cache hits. Other providers reject the option before IO. Cache reads
  and writes appear in the usage details when the provider reports them.

  Public ReqLLM Response metrics retain this adapter's conservative normalized
  accounting contract. ReqLLM 1.26 adds usage-presence metadata, but its complete
  provider/surface semantics are not qualified as observed host accounting. Metrics are
  exposed as `Usage.accounting` quality `"normalized"`, including zero; unavailable
  metrics remain nil. Public USD totals are estimates converted once to cents.
  Strict metric limits reject this declared normalized contract before IO. Opt in
  to `UsageLimits.accounting: :estimated` with a finite effective request limit
  for retrospective thresholds; neither mode promises an invoice or monetary cap.

  Tools and Ecto tool output require `tool_profile: :chat_tools_v1` (OpenAI) or
  `:openrouter_chat_tools_v1` (OpenRouter), explicit
  `extra: %{wire: %{protocol: "openai_chat"}}` model metadata, tools enabled and
   reasoning disabled, or explicit `reasoning_mode: :none` with truthful reasoning
   enabled, effort supported with `"none"` among its values, and
   thinking.disable_supported=true. None mode sends public reasoning_effort:none,
   requires nil temperature, and maps the sole ModelSettings.max_tokens authority
   (1..4096, default4096) to max_completion_tokens for OpenAI, or canonical
   max_tokens for OpenRouter, without duplicate budget keys.
   It rejects exposed reasoning and does not qualify reasoning continuation.
   This non-strict profile validates a mandatory
  wire envelope and a reference-free logical schema subset locally. Defaults remain
  inert and optional fields stay optional. Strict tools and additional provider
  options reject. Callers/hooks use logical objects; continuation2 and call metadata
   identify `exagent.arguments/1`. OpenAI none writes continuation3 with an explicit
   reasoning_mode binding and rejects legacy/different-mode response history.
   Persisted Chat tool profiles bind the effective ReqLLM base URL before and
   after app-codec load, even before a first response exists.
   OpenRouter writes continuation4 with bounded routing and disabled/none/enabled
   mode; every mode binds routing statically and rejects changed or legacy routed
   history.

   `reasoning_mode: :enabled` (OpenRouter profile only) keeps provider reasoning on
   for models whose capabilities declare `reasoning.enabled: true`, including
   endpoints where reasoning is mandatory. Returned thinking parts and stock
   `reasoning_details` (text, signatures, encrypted data) are stored in the
   response continuation and replayed unchanged on the next request of the same
   route and mode. Optional `reasoning_effort` (`:minimal`, `:low`, `:medium`,
   `:high`, `:xhigh`) is sent as-is and, when the model declares effort values,
   must be one of them. Forced tool choices are never sent in this mode, because
   reasoning endpoints such as Claude 5.x reject them: typed tool output and the
   final step use `auto`, the loop retries an answer that skipped the output tool,
   and calls on the final step are still not executed.
   Pre-envelope call history rejects, without repair
  or migration by guessing. Other profiles reject tool requests because
  stock normalization can turn non-object arguments into `{}`. Select the
  explicit compatible profile described in the model and migration guides.
  Custom Model and Test remain independent. Anthropic thinking-enabled
  requests and response continuation are unsupported. ReqLLM 1.26 preserves
  opaque redacted provider blocks; this adapter rejects them because its
  canonical continuation contract cannot round-trip them;
  accepting the `:thinking` option for validation does not enable that route.

  Receive timeout precedence is request `ModelSettings.timeout`, instance
  `http_options[:receive_timeout]`, then 60 seconds. A run deadline caps the
  selected value at the remaining time. The receive timeout applies to inactivity.
  Stock ReqLLM also uses a finite receive value as its pool-checkout default.
  `:total_timeout` is an optional positive millisecond budget for this single
  buffered ReqLLM operation. Nil inherits the public ReqLLM application default
  (normally infinity). A host guardian applies the earlier of the run and
  operation deadlines and owns one linked worker. ReqLLM's internal total timeout
  is disabled to avoid orphaned nolink HTTP work on caller death. Success,
  exception, timeout and caller death terminate the owned worker. Completed
  effects and arbitrary external callback descendants are outside this cleanup.
  Instructions come from the supplied canonical/projected message history;
  `ModelRequestParameters.instructions` is not independently prepended.
  Qualified function tools add one backend-only system message explaining their
  mandatory arguments envelope. Caller messages and canonical history stay unchanged;
  this guidance does not repair or admit invalid tool arguments.

  Streaming is lazy, consumes `ReqLLM.StreamResponse.process_stream/2` once, and
  shares buffered schema/history/response validation. Deltas are provisional;
  only a validated complete terminal authorizes tools or final output. Each new
  enumeration starts one new interaction. Halt, exception, deadline and owner
  death close the public backend response and terminate owned work.

  The qualified stream profile admits at most 4096 public chunks, 65,536 bytes
  per chunk and 1,048,576 bytes summed across chunks, measured **after decode**
  using `:erlang.external_size/1` (serialized representation, not heap size).
  The rejecting chunk has already been allocated upstream. The bridge holds one
  unacknowledged delta; the upstream collector retains O(response) data, and
  upstream queues/accumulators can run ahead. This is not end-to-end backpressure
  or a hard RAM/predecode limit. Canonical input/history and caller-retained events
  are separate; scope request/concurrency/deadline limits remain app-configured.

  Streaming requests default to `max_tokens: 4096` when unset and reject explicit
  values outside 1..4096 before IO. Streaming `total_timeout: nil` means 60,000ms,
  unlike buffered's inherited default. Explicit values must be in 1..300,000ms
  for this qualified profile. The earlier run or operation deadline bounds the
  stream, including slow-consumer waiting.
  Completion is timestamped before delivery, preserving timely queued results and
  rejecting late completion even if the guardian timer was delayed. Cancellation
  cannot undo effects from previously completed interactions. Errors without a
  public usage snapshot remain unavailable; this profile does not certify a live
  provider or all ReqLLM models.

  Native stream text is preserved when stock exposes text. Object content, if
  exposed by stock, becomes JSON Text history without promising original
  whitespace/key ordering. Any publicly exposed
  refusal rejects. Stock Chat 1.26 can discard a wire refusal field alongside
  valid JSON content, so that content can still produce a locally valid output;
  refusal detection is not a wire-fidelity guarantee. A refusal without valid
  output, malformed/non-object JSON and incomplete terminals never succeed.
  Native output with qualified function tools is supported; tools retain their
  envelope, authority and effect accounting. Provider strict enforcement and
  `parallel_tool_calls: false` are not promised. Verify the exact endpoint/model
  configuration before relying on its native output behavior.
  """
  @behaviour ExAgent.Model
  alias Elixir.ReqLLM, as: Backend
  alias ExAgent.{Message, ModelProfile, ModelSettings, RequestError}
  alias Message.{Part, Continuation}
  alias Backend.Message, as: BackendMessage
  alias Backend.Message.ContentPart, as: Content
  alias ExAgent.Models.ReqLLMEnvelope, as: Envelope
  alias ExAgent.Models.ReqLLMPromptCache, as: PromptCache

  @label "Models.ReqLLM"
  @reasoning_efforts [:minimal, :low, :medium, :high, :xhigh]
  @envelope_instruction "All function calls must use one outer JSON object with an \"arguments\" object containing the declared parameters. For a function with no parameters, use {\"arguments\": {}}. Do not send declared parameters at the top level."

  @derive {Inspect, except: [:api_key, :auth_token, :http_options]}
  defstruct [
    :model,
    :api_key,
    :auth_token,
    :base_url,
    :total_timeout,
    :tool_profile,
    :output_profile,
    :reasoning_mode,
    :reasoning_effort,
    :prompt_cache,
    foreign_history: :reject,
    provider_options: [],
    http_options: []
  ]

  @type t :: %__MODULE__{
          model: String.t() | map() | tuple(),
          api_key: String.t() | nil,
          auth_token: String.t() | nil,
          base_url: String.t() | nil,
          total_timeout: pos_integer() | nil,
          tool_profile: :chat_tools_v1 | :openrouter_chat_tools_v1 | nil,
          output_profile: :chat_json_schema_v1 | nil,
          reasoning_mode: :none | :enabled | nil,
          reasoning_effort: :minimal | :low | :medium | :high | :xhigh | nil,
          prompt_cache: boolean() | keyword() | nil,
          foreign_history: :reject | :portable,
          provider_options: keyword(),
          http_options: keyword()
        }
  @doc """
  Build an adapter instance from a keyword list of its fields; `:model` is
  required. Unknown, duplicate or missing options and values of the wrong type
  or outside their enumeration raise `ArgumentError`, offline and without
  reading credentials. Provider qualification (profiles, reasoning, tools and
  credentials) is still checked before each request.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    model = ExAgent.Options.struct!(__MODULE__, opts, @label, [:model])
    spec? = is_binary(model.model) or is_map(model.model) or is_tuple(model.model)
    check!(spec?, :model, "a catalogue string or a model spec")
    check!(nil_or_binary?(model.api_key), :api_key, "nil or a string")
    check!(nil_or_binary?(model.auth_token), :auth_token, "nil or a string")
    check!(valid_endpoint?(model.base_url), :base_url, "nil or an http(s) URL without userinfo")

    timeout? =
      is_nil(model.total_timeout) or (is_integer(model.total_timeout) and model.total_timeout > 0)

    check!(timeout?, :total_timeout, "nil or a positive integer")
    profiles = [nil, :chat_tools_v1, :openrouter_chat_tools_v1]
    check!(model.tool_profile in profiles, :tool_profile, enumeration(profiles))

    check!(
      model.output_profile in [nil, :chat_json_schema_v1],
      :output_profile,
      "nil or :chat_json_schema_v1"
    )

    check!(
      model.reasoning_mode in [nil, :none, :enabled],
      :reasoning_mode,
      "nil, :none or :enabled"
    )

    efforts = [nil | @reasoning_efforts]
    check!(model.reasoning_effort in efforts, :reasoning_effort, enumeration(efforts))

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
    model
  end

  defp check!(valid?, key, expected), do: ExAgent.Options.check!(valid?, @label, key, expected)
  defp nil_or_binary?(value), do: is_nil(value) or is_binary(value)
  defp enumeration(values), do: Enum.map_join(values, ", ", &inspect/1)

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
    thinking =
      case Backend.model(model.model) do
        {:ok, resolved} ->
          model.reasoning_mode == :enabled or
            (model.reasoning_mode != :none and resolved.provider == :openai and
               get_in(resolved.capabilities || %{}, [:reasoning, :enabled]) == true and
               get_in(resolved.capabilities || %{}, [:reasoning, :thinking, :supported]) != false)

        _ ->
          false
      end

    %ModelProfile{
      supports_tools: tools_supported?(model),
      supports_json_schema_output: native_supported?(model),
      supports_json_object_output: false,
      supports_thinking: thinking,
      accounting_quality: :normalized
    }
  end

  @impl true
  def request(model, messages, settings, params),
    do: interaction(model, messages, settings, params, :buffered)

  @impl true
  def validate_resume(model, messages, settings, params),
    do: interaction(model, messages, settings, params, :preflight)

  @impl true
  def continuation_binding(model) do
    with {:ok, resolved} <- Backend.model(model.model) do
      validate_provider_defaults!(resolved)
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

  defp model_binding(%{tool_profile: :openrouter_chat_tools_v1} = model, resolved) do
    with true <- tools_supported?(model),
         true <- is_nil(model.output_profile) do
      endpoint = effective_endpoint(model, resolved)
      validate_config!(model, endpoint)

      {:ok,
       %{
         "version" => 1,
         "adapter" => "req_llm",
         "provider" => "openrouter",
         "model" => resolved.id,
         "endpoint" => endpoint,
         "tool_profile" => "openrouter_chat_tools_v1",
         "reasoning_mode" => mode_name(model),
         "capabilities" => %{
           "tools" =>
             Continuation.metadata!(Map.take(resolved.capabilities.tools, [:enabled, :strict])),
           "reasoning" =>
             case model.reasoning_mode do
               :none ->
                 %{
                   "enabled" => true,
                   "disable_supported" => true,
                   "effort_supported" => true,
                   "effort_values" =>
                     resolved.capabilities.reasoning.effort.values |> Enum.uniq() |> Enum.sort()
                 }

               :enabled ->
                 %{"enabled" => true}

               nil ->
                 %{"enabled" => false}
             end,
           "protocol" => "openai_chat"
         },
         "routing" => routing_data(model)
       }}
    else
      _ -> {:error, :unsupported_tool_profile}
    end
  end

  defp model_binding(%{tool_profile: :chat_tools_v1, reasoning_mode: nil} = model, resolved) do
    with true <- chat_tools_model?(resolved, nil, :chat_tools_v1),
         endpoint = effective_endpoint(model, resolved),
         true <- valid_endpoint?(endpoint) do
      {:ok,
       %{
         "version" => 1,
         "adapter" => "req_llm",
         "provider" => to_string(resolved.provider),
         "model" => resolved.id,
         "endpoint" => endpoint,
         "tool_profile" => "chat_tools_v1",
         "output_profile" => model.output_profile && to_string(model.output_profile),
         "reasoning_mode" => nil
       }}
    else
      _ -> {:error, :invalid_model_binding}
    end
  end

  defp model_binding(%{reasoning_mode: nil}, _resolved), do: {:ok, nil}

  defp model_binding(%{reasoning_mode: :none} = model, resolved) do
    with true <- none_supported?(model, resolved),
         endpoint = effective_endpoint(model, resolved),
         true <- valid_endpoint?(endpoint),
         true <- model.output_profile in [nil, :chat_json_schema_v1] do
      binding = %{
        "version" => 1,
        "adapter" => "req_llm",
        "provider" => to_string(resolved.provider),
        "model" => resolved.id,
        "endpoint" => endpoint,
        "tool_profile" => to_string(model.tool_profile),
        "output_profile" => if(model.output_profile, do: to_string(model.output_profile)),
        "reasoning_mode" => "none",
        "capabilities" => %{
          "tools" => Map.take(resolved.capabilities.tools, [:enabled, :strict]),
          "reasoning" => %{
            "enabled" => true,
            "disable_supported" => true,
            "effort_supported" => true,
            "effort_values" =>
              resolved.capabilities.reasoning.effort.values |> Enum.uniq() |> Enum.sort()
          },
          "protocol" => "openai_chat"
        }
      }

      {:ok, binding}
    else
      _ -> {:error, :unsupported_reasoning_mode}
    end
  end

  defp model_binding(_, _), do: {:error, :unsupported_reasoning_mode}

  defp effective_endpoint(model, resolved) do
    {:ok, provider} = Backend.provider(resolved.provider)
    Backend.Provider.Options.effective_base_url(provider, resolved, base_url: model.base_url)
  end

  defp request_endpoint(%{tool_profile: profile} = model, resolved, _)
       when profile in [:chat_tools_v1, :openrouter_chat_tools_v1],
       do: effective_endpoint(model, resolved)

  defp request_endpoint(_, _, endpoint), do: endpoint

  defp interaction(model, messages, settings, params, mode) do
    with {:ok, resolved} <- Backend.model(model.model) do
      validate_provider_defaults!(resolved)
      # Preserve endpoint metadata for existing response history.
      endpoint = model.base_url || resolved.base_url
      request_endpoint = request_endpoint(model, resolved, endpoint)
      validate_config!(model, request_endpoint)
      validate_auth!(model, resolved)
      validate_reasoning_mode!(model, resolved)
      validate_tool_profile!(model, resolved)
      validate_output_profile!(model)
      validate_continuation_support!(model, resolved, messages)
      cache = PromptCache.resolve!(model.prompt_cache, resolved.provider)
      settings = settings || %ModelSettings{}
      settings = stream_settings!(model, settings, mode)
      settings = reasoning_settings!(model, settings)

      definitions =
        if tools_supported?(model),
          do: Envelope.prepare!(params.function_tools ++ params.output_tools),
          else: %{}

      opts =
        model
        |> options!(settings, params, request_endpoint, definitions)
        |> PromptCache.put_key(cache)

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
            if response.finish_reason in [:stop, :tool_calls] do
              {:ok,
               response!(response, resolved, endpoint, model, definitions, params.output_mode),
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
                     definitions,
                     params.output_mode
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
    {:req_llm_adapter, reason} -> {:error, %RequestError{provider: :req_llm, reason: reason}}
  end

  defp partial_response(response, resolved, endpoint, model, definitions, output_mode) do
    response!(response, resolved, endpoint, model, definitions, output_mode)
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  @impl true
  def request_stream(%{tool_profile: nil}, _, _, _), do: {:error, {:unsupported, :streaming}}

  def request_stream(model, messages, settings, params) do
    timeout = model.total_timeout || 60_000

    if is_integer(timeout) and timeout > 0 and timeout <= 300_000 do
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
  end

  defp stream_settings!(_, settings, mode) when mode in [:buffered, :preflight], do: settings

  defp stream_settings!(model, settings, {:stream, _, _}) do
    unless tools_supported?(model), do: fail!({:unsupported, :streaming})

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

  defp tools_supported?(%{tool_profile: profile} = model)
       when profile in [:chat_tools_v1, :openrouter_chat_tools_v1] do
    case Backend.model(model.model) do
      {:ok, resolved} -> chat_tools_model?(resolved, model.reasoning_mode, profile)
      _ -> false
    end
  end

  defp tools_supported?(_), do: false

  defp native_supported?(
         %{tool_profile: :chat_tools_v1, output_profile: :chat_json_schema_v1} = model
       ),
       do: tools_supported?(model)

  defp native_supported?(_), do: false

  defp validate_output_profile!(%{output_profile: nil}), do: :ok

  defp validate_output_profile!(model) do
    unless native_supported?(model), do: fail!({:unsupported, :output_profile})
  end

  defp chat_tools_model?(resolved, mode, profile) do
    ((profile == :chat_tools_v1 and resolved.provider == :openai) or
       (profile == :openrouter_chat_tools_v1 and resolved.provider == :openrouter)) and
      (mode != :enabled or profile == :openrouter_chat_tools_v1) and
      reasoning_admitted?(resolved, mode) and
      get_in(resolved.capabilities || %{}, [:tools, :enabled]) == true and
      get_in(resolved.capabilities || %{}, [:tools, :strict]) != true and
      get_in(Continuation.metadata!(resolved.extra || %{}), ["wire", "protocol"]) == "openai_chat"
  end

  defp validate_tool_profile!(%{tool_profile: nil}, _), do: :ok

  defp validate_tool_profile!(%{tool_profile: profile} = model, resolved)
       when profile in [:chat_tools_v1, :openrouter_chat_tools_v1] do
    unless chat_tools_model?(resolved, model.reasoning_mode, profile),
      do: fail!({:unsupported, :tool_profile})
  end

  defp validate_tool_profile!(_, _), do: fail!({:unsupported, :tool_profile})

  defp reasoning_admitted?(resolved, nil),
    do: get_in(resolved.capabilities || %{}, [:reasoning, :enabled]) == false

  defp reasoning_admitted?(resolved, :none) do
    caps = resolved.capabilities || %{}

    get_in(caps, [:reasoning, :enabled]) == true and
      get_in(caps, [:reasoning, :effort, :supported]) == true and
      "none" in (get_in(caps, [:reasoning, :effort, :values]) || []) and
      get_in(caps, [:reasoning, :thinking, :disable_supported]) == true
  end

  # Reasoning stays on and its returned blocks are replayed unchanged. Only the
  # routed OpenRouter profile qualifies this: stock ReqLLM round-trips its
  # `reasoning_details`, while OpenAI Chat does not return reasoning to replay.
  defp reasoning_admitted?(resolved, :enabled),
    do: get_in(resolved.capabilities || %{}, [:reasoning, :enabled]) == true

  defp reasoning_admitted?(_, _), do: false

  defp none_supported?(model, resolved),
    do:
      model.tool_profile in [:chat_tools_v1, :openrouter_chat_tools_v1] and
        chat_tools_model?(resolved, :none, model.tool_profile)

  defp validate_reasoning_mode!(%{reasoning_effort: effort, reasoning_mode: mode}, _)
       when not is_nil(effort) and (mode != :enabled or effort not in @reasoning_efforts),
       do: fail!({:invalid_option, :reasoning_effort})

  defp validate_reasoning_mode!(%{reasoning_mode: nil}, _), do: :ok

  defp validate_reasoning_mode!(%{reasoning_mode: :enabled} = model, resolved) do
    unless model.tool_profile == :openrouter_chat_tools_v1 and
             chat_tools_model?(resolved, :enabled, model.tool_profile),
           do: fail!({:unsupported, :reasoning_mode})

    values = get_in(resolved.capabilities || %{}, [:reasoning, :effort, :values])

    if model.reasoning_effort && is_list(values) &&
         to_string(model.reasoning_effort) not in Enum.map(values, &to_string/1),
       do: fail!({:unsupported, :reasoning_effort})
  end

  defp validate_reasoning_mode!(%{reasoning_mode: :none} = model, resolved) do
    unless none_supported?(model, resolved), do: fail!({:unsupported, :reasoning_mode})
  end

  defp validate_reasoning_mode!(_, _), do: fail!({:invalid_option, :reasoning_mode})

  defp reasoning_settings!(%{reasoning_mode: :none}, settings) do
    unless is_nil(settings.temperature), do: fail!({:invalid_option, :reasoning_none_temperature})
    max_tokens = if is_nil(settings.max_tokens), do: 4096, else: settings.max_tokens

    unless is_integer(max_tokens) and max_tokens in 1..4096,
      do: fail!({:invalid_option, :reasoning_none_max_tokens})

    %{settings | max_tokens: max_tokens}
  end

  defp reasoning_settings!(_, settings), do: settings

  # Remove these temporary admission guards only after the public dependency
  # preserves argument identity and complete reasoning continuation data.
  defp validate_continuation_support!(model, %{provider: :anthropic} = resolved, messages) do
    if Keyword.has_key?(model.provider_options, :thinking) or
         get_in(resolved.capabilities || %{}, [:reasoning, :enabled]) != false or
         Enum.any?(messages, &match?(%Message.Response{}, &1)),
       do: fail!({:unsupported, :anthropic_reasoning_continuation})
  end

  defp validate_continuation_support!(_, _, _), do: :ok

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

  defp validate_config!(model, endpoint) do
    credential = if is_nil(model.auth_token), do: model.api_key, else: model.auth_token
    unless is_binary(credential) and credential != "", do: fail!(:missing_credentials)

    unless is_nil(model.total_timeout) or
             (is_integer(model.total_timeout) and model.total_timeout > 0),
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

    allowed =
      if model.tool_profile == :openrouter_chat_tools_v1,
        do: [:openrouter_provider, :app_title, :app_referer],
        else: [:thinking, :anthropic_version, :anthropic_top_k, :stop_sequences, :store]

    allow_keys!(
      model.provider_options,
      allowed,
      :provider_options
    )

    if model.tool_profile == :openrouter_chat_tools_v1 do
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

  defp valid_endpoint?(nil), do: true

  defp valid_endpoint?(endpoint) when is_binary(endpoint) do
    uri = URI.parse(endpoint)

    uri.scheme in ["http", "https"] and is_binary(uri.host) and
      is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment)
  end

  defp valid_endpoint?(_), do: false

  defp validate_auth!(%{auth_token: nil}, _), do: :ok
  defp validate_auth!(_, %{provider: :anthropic}), do: :ok
  defp validate_auth!(_, _), do: fail!({:unsupported, :auth_token})

  defp allow_keys!(opts, allowed, kind) do
    unless Keyword.keyword?(opts) and
             length(Keyword.keys(opts)) == length(Enum.uniq(Keyword.keys(opts))) and
             Enum.all?(Keyword.keys(opts), &(&1 in allowed)),
           do: fail!({:unsupported_options, kind})
  end

  defp options!(model, settings, params, endpoint, definitions) do
    if tools_supported?(model) and model.provider_options != [] and
         model.tool_profile != :openrouter_chat_tools_v1,
       do: fail!({:unsupported_options, :tool_profile})

    unless settings.extra == %{}, do: fail!({:unsupported_options, :extra})
    provider_options = output_options!(model, params)

    if params.function_tools ++ params.output_tools != [] and not profile(model).supports_tools,
      do: fail!({:unsupported, :tools})

    tools =
      Enum.map(params.function_tools ++ params.output_tools, fn tool ->
        Backend.Tool.new!(
          name: tool.name,
          description: tool.description || "",
          parameter_schema: Map.fetch!(definitions, tool.name).wire,
          strict: false,
          callback: fn _ -> {:error, :execution_owned_by_exagent} end
        )
      end)

    (auth_options(model) ++
       [
         base_url: endpoint,
         tools: tools,
         tool_choice: tool_choice(model, params),
         max_retries: 0,
         telemetry: [payloads: :none],
         json_repair: false,
         total_timeout: model.total_timeout,
         on_unsupported: :error,
         provider_options: provider_options,
         req_http_options: retry_http_options!(model, params),
         max_tokens: settings.max_tokens,
         temperature: settings.temperature,
         top_p: settings.top_p,
         presence_penalty: settings.presence_penalty,
         frequency_penalty: settings.frequency_penalty,
         receive_timeout: receive_timeout!(settings.timeout, model.http_options, params.deadline)
       ])
    |> Enum.reject(fn {_, value} -> is_nil(value) end)
    |> reasoning_options!(model, settings)
  end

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
  # `any`/named choices). Keep `auto`: the loop already retries a text answer
  # that skipped the output tool, and never executes calls on the final step.
  defp tool_choice(%{reasoning_mode: :enabled}, params) do
    case tool_choice(params) do
      choice when choice in [:auto, :none] -> choice
      _forced -> :auto
    end
  end

  defp tool_choice(_model, params), do: tool_choice(params)

  # The final step keeps tool definitions visible (providers can reject tool
  # history without them) and only lets the model answer.
  defp tool_choice(%{final_step: true, output_tools: [%{name: name}]}),
    do: %{type: "tool", name: name}

  defp tool_choice(%{final_step: true, function_tools: [_ | _], allow_text_output: true}),
    do: :none

  defp tool_choice(%{allow_text_output: true}), do: :auto
  defp tool_choice(_), do: :required

  defp reasoning_options!(
         options,
         %{reasoning_mode: :none, tool_profile: :openrouter_chat_tools_v1},
         _settings
       ),
       do: Keyword.put(options, :reasoning_effort, :none)

  defp reasoning_options!(options, %{reasoning_mode: :none}, settings) do
    options
    |> Keyword.delete(:max_tokens)
    |> Keyword.put(:reasoning_effort, :none)
    |> Keyword.update!(
      :provider_options,
      &Keyword.put(&1, :max_completion_tokens, settings.max_tokens)
    )
  end

  defp reasoning_options!(options, %{reasoning_mode: :enabled, reasoning_effort: effort}, _)
       when not is_nil(effort),
       do: Keyword.put(options, :reasoning_effort, effort)

  defp reasoning_options!(options, _, _), do: options

  defp output_options!(model, %{output_mode: :native} = params) do
    unless native_supported?(model), do: fail!({:unsupported, :native_output})

    unless params.output_tools == [] and is_map(params.output_object),
      do: fail!({:unsupported, :native_output_contract})

    schema = Envelope.schema!(params.output_object.json_schema)
    unless is_map(schema), do: fail!({:unsupported, :native_schema_root})

    [
      response_format: %{
        type: "json_schema",
        json_schema: %{name: "final_result", strict: false, schema: schema}
      }
    ]
  end

  defp output_options!(model, %{output_mode: mode}) when mode in [:text, :tool, :auto],
    do: model.provider_options

  defp output_options!(_, _), do: fail!({:unsupported, :native_output})

  defp retry_http_options!(model, params) do
    http = model.http_options |> Keyword.delete(:receive_timeout) |> Keyword.put(:redirect, false)

    case params.idempotency_key do
      nil ->
        http

      key ->
        unless tools_supported?(model) and ExAgent.Continuation.Retry.key?(key),
          do: fail!({:unsupported, :idempotency_transport})

        Keyword.put(http, :headers, [{"idempotency-key", key}])
    end
  end

  defp auth_options(%{auth_token: nil, api_key: key}), do: [api_key: key]

  defp auth_options(%{auth_token: token}),
    do: [auth_mode: :oauth, access_token: token]

  defp context!(messages, resolved, endpoint, model, definitions) do
    unless ExAgent.Retention.executable?(messages), do: fail!(:omitted_payload_history)
    msgs = Enum.flat_map(messages, &message!(&1, resolved, endpoint, model, definitions))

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

  defp message!(%Message.Request{} = request, resolved, _, _, _) do
    prefix =
      if is_binary(request.instructions),
        do: [%BackendMessage{role: :system, content: [Content.text(request.instructions)]}],
        else: []

    prefix ++
      Enum.map(request.parts, fn
        %Part.System{content: text} ->
          %BackendMessage{role: :system, content: text_content!(text)}

        %Part.User{content: content} ->
          %BackendMessage{role: :user, content: user_content!(content, resolved)}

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

  # Tool-call history carries the arguments the model sent; it is encoded by
  # the envelope rule alone, never revalidated against the current schemas.
  defp message!(%Message.Response{} = response, resolved, endpoint, model, _definitions) do
    continuation = Continuation.validate!(response.continuation)

    case foreign_reason(continuation, resolved, endpoint, model) do
      nil ->
        native_message!(response, continuation, resolved, model)

      _ when model.foreign_history == :portable ->
        portable_message!(response, continuation, model)

      reason ->
        fail!(reason)
    end
  end

  defp message!(_, _, _, _, _), do: fail!(:invalid_history)

  # nil when the response was produced by this exact target and mode.
  defp foreign_reason(continuation, resolved, endpoint, model) do
    openrouter? = model.tool_profile == :openrouter_chat_tools_v1

    cond do
      openrouter? and
          not (match?(%{"version" => 4}, continuation) and
                   continuation["routing"] == routing_data(model)) ->
        {:continuation_mismatch, :routing}

      openrouter? and continuation["reasoning_mode"] != mode_name(model) ->
        {:continuation_mismatch, :mode}

      not openrouter? and
          not ((model.reasoning_mode == :none and
                  match?(%{"version" => 3, "reasoning_mode" => "none"}, continuation)) or
                   (is_nil(model.reasoning_mode) and
                      not match?(%{"version" => v} when v in [3, 4], continuation))) ->
        {:continuation_mismatch, :mode}

      continuation &&
          (continuation["provider"] != to_string(resolved.provider) or
             continuation["model"] != resolved.id or continuation["endpoint"] != endpoint) ->
        {:continuation_mismatch, :target}

      true ->
        nil
    end
  end

  # Another model's response, sent as plain text and tool calls. Its reasoning,
  # signatures and provider metadata only make sense to the model that made it.
  defp portable_message!(response, continuation, model) do
    {parts, calls} = Enum.split_with(response.parts, &(not match?(%Part.ToolCall{}, &1)))
    tool_codec!(calls, continuation, model)

    content =
      Enum.flat_map(parts, fn
        %Part.Text{content: text} -> [Content.text(text)]
        %Part.Thinking{} -> []
        _ -> fail!({:unsupported, :response_part})
      end)

    tool_calls = Enum.map(calls, &backend_call!(&1, %{}))
    content = if content == [] and tool_calls == [], do: [Content.text("")], else: content
    [%BackendMessage{role: :assistant, content: content, tool_calls: tool_calls}]
  end

  defp tool_codec!([], _continuation, _model), do: :ok

  defp tool_codec!(_calls, continuation, model) do
    unless tools_supported?(model), do: fail!({:unsupported, :tool_argument_fidelity})

    unless match?(
             %{"version" => version, "arguments_codec" => "exagent.arguments/1"}
             when version in [2, 3, 4],
             continuation
           ),
           do: fail!({:unsupported, :tool_history_codec})
  end

  defp backend_call!(call, metadata) do
    unless is_binary(call.tool_call_id) and call.tool_call_id != "",
      do: fail!(:missing_tool_call_id)

    Backend.ToolCall.new(call.tool_call_id, call.tool_name, Envelope.encode!(call))
    |> Backend.ToolCall.put_metadata(metadata)
  end

  defp native_message!(response, continuation, resolved, model) do
    {parts, calls} = Enum.split_with(response.parts, &(not match?(%Part.ToolCall{}, &1)))

    if model.reasoning_mode != :enabled and
         ((tools_supported?(model) and continuation) && continuation["reasoning_details"] != []),
       do: fail!({:unsupported, :tool_profile_content})

    tool_codec!(calls, continuation, model)

    content =
      Enum.map(parts, fn
        %Part.Text{} = part ->
          Content.text(part.content, part.metadata |> metadata!() |> put_if(:id, part.id))

        %Part.Thinking{} = part ->
          if tools_supported?(model) and model.reasoning_mode != :enabled,
            do: fail!({:unsupported, :tool_profile_content})

          Content.thinking(
            part.content,
            part.metadata
            |> metadata!()
            |> put_if(:id, part.id)
            |> put_if(:signature, part.signature)
          )

        _ ->
          fail!({:unsupported, :response_part})
      end)

    tool_calls = Enum.map(calls, &backend_call!(&1, metadata!(&1.metadata)))

    [
      %BackendMessage{
        role: :assistant,
        content: content,
        tool_calls: tool_calls,
        metadata: if(continuation, do: metadata!(continuation["message_metadata"]), else: %{}),
        reasoning_details:
          if(continuation,
            do: Enum.map(continuation["reasoning_details"], &reasoning!(&1, resolved)),
            else: nil
          )
      }
    ]
  end

  defp text_content!(text) when is_binary(text), do: [Content.text(text)]
  defp text_content!(_), do: fail!({:unsupported, :system_content})
  defp user_content!(text, _) when is_binary(text), do: [Content.text(text)]

  defp user_content!(parts, resolved) when is_list(parts) do
    Enum.map(parts, fn part ->
      part = Continuation.metadata!(part)

      case part do
        %{"type" => "text", "text" => text} when is_binary(text) and map_size(part) == 2 ->
          Content.text(text)

        %{"type" => "image_url", "url" => url} when is_binary(url) and map_size(part) == 2 ->
          image_allowed!(resolved)
          unless URI.parse(url).scheme in ["http", "https", "data"], do: fail!(:invalid_image_url)
          Content.image_url(url)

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
            do: fail!({:unsupported, :input_content})

          document_allowed!(resolved, media)

          case Base.decode64(data) do
            {:ok, bytes} -> Content.file(bytes, filename, media)
            :error -> fail!(:invalid_file_data)
          end

        _ ->
          fail!({:unsupported, :input_content})
      end
    end)
  end

  defp user_content!(_, _), do: fail!({:unsupported, :input_content})

  # Providers whose stock ReqLLM encoding sends documents; OpenAI Chat and most
  # OpenAI-compatible transports accept only image attachments.
  @document_providers [:openrouter, :anthropic, :google]

  defp document_allowed!(resolved, media) do
    unless media == "application/pdf" and resolved.provider in @document_providers and
             :pdf in ((resolved.modalities || %{})[:input] || []),
           do: fail!({:unsupported, :document_input})
  end

  defp image_allowed!(resolved) do
    unless :image in ((resolved.modalities || %{})[:input] || []),
      do: fail!({:unsupported, :image_input})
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

  defp response!(response, resolved, endpoint, model, _definitions, output_mode) do
    if output_mode == :native and Backend.Response.refusals(response) != [],
      do: fail!({:unsupported, :refused_output})

    if Backend.Response.tool_calls(response) != [] and not tools_supported?(model),
      do: fail!({:unsupported, :tool_argument_fidelity})

    %BackendMessage{} = message = response.message

    reasoning? = model.reasoning_mode == :enabled

    if tools_supported?(model) and
         (((message.reasoning_details || []) != [] and not reasoning?) or
            Enum.any?(message.content, fn part ->
              part.type != :text and not (reasoning? and part.type == :thinking) and
                not (output_mode == :native and part.type == :object)
            end)),
       do: fail!({:unsupported, :tool_profile_content})

    if resolved.provider == :anthropic and
         ((message.reasoning_details || []) != [] or
            Enum.any?(message.content, &(&1.type == :thinking))),
       do: fail!({:unsupported, :anthropic_reasoning_continuation})

    parts =
      Enum.map(message.content, fn
        %{type: :object, object: object} when output_mode == :native and is_map(object) ->
          %Part.Text{content: Jason.encode!(object)}

        %Content{type: :text, text: text, metadata: metadata} when is_binary(text) ->
          metadata = Continuation.metadata!(metadata)
          %Part.Text{content: text, id: metadata["id"], metadata: Map.delete(metadata, "id")}

        %Content{type: :thinking, text: text, metadata: metadata} ->
          metadata = Continuation.metadata!(metadata)

          %Part.Thinking{
            content: text || "",
            id: metadata["id"],
            signature: metadata["signature"],
            metadata: Map.drop(metadata, ["id", "signature"])
          }

        _ ->
          fail!({:unsupported, :output_content})
      end)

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

    continuation = %{
      "version" => 1,
      "provider" => to_string(resolved.provider),
      "model" => resolved.id,
      "endpoint" => endpoint,
      "message_metadata" => Continuation.metadata!(message.metadata),
      "reasoning_details" => Enum.map(message.reasoning_details || [], &portable_reasoning/1)
    }

    continuation =
      if tools_supported?(model),
        do: continuation |> Map.put("version", 2) |> Map.put("arguments_codec", Envelope.codec()),
        else: continuation

    continuation =
      if model.reasoning_mode == :none,
        do: continuation |> Map.put("version", 3) |> Map.put("reasoning_mode", "none"),
        else: continuation

    continuation =
      if model.tool_profile == :openrouter_chat_tools_v1 do
        continuation
        |> Map.put("version", 4)
        |> Map.put("reasoning_mode", mode_name(model))
        |> Map.put("routing", routing_data(model))
      else
        continuation
      end

    Message.new_response(parts ++ calls,
      model_name: resolved.id,
      finish_reason: response.finish_reason,
      usage:
        ExAgent.Message.Usage.normalized(
          Backend.Response.usage(response),
          usage_currency(resolved)
        ),
      continuation: Continuation.validate!(continuation)
    )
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

    %BackendMessage.ReasoningDetails{
      text: data["text"],
      signature: data["signature"],
      encrypted?: data["encrypted"],
      provider: provider,
      format: data["format"],
      index: data["index"],
      provider_data: data["provider_data"]
    }
  end

  @metadata_keys ~w(response_id signature thought_signature id encrypted? redacted data is_error)a
  defp metadata!(data) do
    data = Continuation.metadata!(data)

    Enum.reduce(@metadata_keys, data, fn key, acc ->
      case Map.pop(acc, Atom.to_string(key)) do
        {nil, _} -> acc
        {value, rest} -> Map.put(rest, key, value)
      end
    end)
  end

  defp mode_name(%{reasoning_mode: :none}), do: "none"
  defp mode_name(%{reasoning_mode: :enabled}), do: "enabled"
  defp mode_name(_), do: "disabled"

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
