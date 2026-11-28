# Models, budgets and limits

ExAgent uses **official stock ReqLLM** as its general backend. Custom adapters
implement `ExAgent.Model`; the Test adapter runs locally. A model being present
in a catalogue is distinct from its tools, output and streaming behavior being
qualified for your endpoint.

## Choose by task

| Application task | Starting configuration | Evidence and next check |
|---|---|---|
| Test a tool, a pause or a restart locally | `ExAgent.new(model: "test")` or a scripted `ExAgent.Models.Test` | Deterministic runtime execution. Use a real endpoint to evaluate prompt quality. |
| Call tools, stream and return an Ecto struct | `ExAgent.new(model: "anthropic:claude-sonnet-5-5", tools: tools, output: YourSchema)` with the provider key in its environment variable | The profile comes from the catalogue. Verify a tool call, a streamed completion and an extraction against your model before production. |
| Own credentials or the endpoint (multitenant, gateway) | `ExAgent.Models.ReqLLM.new/1` with `api_key:` and, when needed, `base_url:` and an explicit model map | Pin the destination with the provider's routing options. A Bedrock instance with its own key requires a region. |
| Extract native structured output | An OpenAI Chat or Responses model, or an Anthropic model whose catalogue declares `json.schema`, with `output_mode: :native` | JSV checks the response locally. Ecto modules also apply their changeset. OpenRouter and Gemini use tool or prompted output. |
| Extract a JSON map or Ecto struct on a text model | `output_mode: :prompted` | The schema travels as a request instruction. Local validation checks the JSON answer and asks for corrections. |

### Image results from tools

`Model.profile(model).supports_image_tool_results` declares support for inline
images returned by a function call. Fallback requires every candidate to
support them. Offering a multimodal tool or replaying typed image results on
an unsupported model fails before dispatch with `{:unsupported, :image_tool_results}`.
The model must also advertise tools and image input.

| ReqLLM profile | Wire on the next model request |
|---|---|
| OpenAI Responses | The matching `function_call_output.output` contains `input_text` and `input_image` with a data URL. [OpenAI function calling](https://developers.openai.com/api/docs/guides/function-calling) |
| Anthropic Messages | `tool_result.content` contains text and a base64 image source under the original tool use ID. [Claude tool results](https://platform.claude.com/docs/en/agents-and-tools/tool-use/handle-tool-calls) |
| Gemini generateContent, Gemini 3 and later | `functionResponse.response.content` joins captions and `functionResponse.parts` contains the images in order. Stock uses the proto names `inline_data` and `mime_type`. [Google multimodal function responses](https://docs.cloud.google.com/vertex-ai/generative-ai/docs/multimodal/function-calling#multimodal) · [ProtoJSON field names](https://protobuf.dev/programming-guides/json/#field-names) |

Offline HTTP fixtures verify both model turns for buffered, streamed and
fragmented SSE responses. Other profiles default to unsupported. Qualification
against a live image-producing tool remains pending.

### Copy a tested gateway configuration

This constructor reaches a model through OpenRouter's OpenAI Chat endpoint with
reasoning disabled. The model map declares the OpenAI Chat wire, so the adapter
selects `:chat_tools_v1`.

```elixir
model = ExAgent.Models.ReqLLM.new(
  model: %{
    provider: :openai, id: "openai/gpt-6-luna",
    capabilities: %{
      tools: %{enabled: true},
      reasoning: %{enabled: true, effort: %{supported: true, values: ["none"]},
        thinking: %{supported: true, disable_supported: true}}
    },
    modalities: %{input: [:text, :image], output: [:text]},
    extra: %{wire: %{protocol: "openai_chat"}}
  },
  base_url: "https://openrouter.ai/api/v1",
  api_key: System.fetch_env!("OPENROUTER_API_KEY"),
  profile: :chat_tools_v1, reasoning_mode: :disabled, total_timeout: 45_000
)
```

For your own Ecto schema and tools, build the agent with
`ExAgent.new(model: model, tools: tools, output: YourSchema, model_settings: [max_tokens: 512])`.
Use `ExAgent.run_stream/3` for progress and read the typed output from the
terminal result. When changing the model, gateway or backend version, open a
fresh run and verify a tool call, a streamed completion and an extraction
against that combination. [Supported features and limits](support.md) lists the
supported profiles and their boundaries.

## Connect a catalogue model in one line

```elixir
agent = ExAgent.new(model: "anthropic:claude-sonnet-5-5", tools: tools)
```

`ExAgent.new/1` resolves `"provider:id"` from the local catalogue, without IO,
and selects the profile. Without explicit credentials it reads the provider's
key on each request through `ReqLLM.Keys` for providers such as OpenAI and
Anthropic. It checks the `config :req_llm` key, then the provider's environment
variable. The key is never stored in the agent, the model, a
continuation binding or a snapshot. A missing required key fails the run with
`{:model_request_failed, %RequestError{reason: :missing_credentials}}` before
IO, naming the variable in `body`. ReqLLM's startup environment loading is
described in [Getting started](getting-started.md).

### Local models

Use an installed model ID with Ollama's OpenAI-compatible endpoint at
`http://localhost:11434/v1`. Stock Ollama uses no API key.

```elixir
agent = ExAgent.new(model: "ollama:llama3.3", tools: tools)
```

Run `mix exagent.doctor --model ollama:llama3.3` to check profile and tool
admission for the ID. Ollama, LM Studio and vLLM use `:chat_tools_v1` and
admit tool requests for local IDs without catalogue capabilities. ExAgent
retains metadata for listed IDs and uses stock inline model specs for unlisted
deployment IDs without the unverified-model warning. Catalogue entries can opt
out of tools. Use `base_url:` on `Models.ReqLLM.new/1` for a
custom endpoint. LM Studio uses `LMSTUDIO_API_KEY` and vLLM uses
`OPENAI_API_KEY` through stock ReqLLM. Pass `api_key:` to bind the key for
your own server explicitly.

The three routes have HTTP and SSE loopback evidence, including a persisted
Ollama approval with thinking. Run `mix exagent.qualify --model PROVIDER:ID`
to check the deployed model and its server's tool parser. Ordinary Chat probes
allow up to 2,048 output tokens per request. The 32-token truncation case can
fail with `:length_without_tool_evidence` if reasoning exhausts the budget
before invalid tool arguments are observed. The adapter requires the outer
`{"arguments": {...}}` object before running
any tool. For structured output use `:tool` or `:prompted`.
[Qualification status](support.md)

## Resolve a model with instance credentials

`ExAgent.Model.resolve/2` and `ExAgent.Models.ReqLLM.new/1` take the key as an
option and never read the environment, so ownership stays explicit:

```elixir
{:ok, model} = ExAgent.Model.resolve({:openai, id: "gpt-4o-mini"},
  api_key: System.fetch_env!("OPENAI_API_KEY")
)
agent = ExAgent.new(model: model, instructions: "Be concise.")
```

Calling `ExAgent.run/3` with it makes a real provider request. Never place a
key in a prompt or persist the complete live model. Anthropic also accepts
`auth_token:`, an OAuth bearer that takes precedence over `api_key:`. Vertex
accepts an OAuth access token through the same option. [Cloud credentials](#azure-vertex-bedrock)

Catalogue updates can remove a model or change its prices, limits and
capabilities. Resolving an absent ID can still succeed as an unverified model
without catalogue metadata; do not read that success as tool qualification or
known pricing. A library's lockfile does not constrain consuming applications:
after updating ExAgent, update the application lock with
`mix deps.update exagent req_llm llm_db` and review the resulting model metadata.

Applications that need stable metadata can pass an explicit model map with the
provider, exact `id`, verified `capabilities`, `limits`, `cost` and wire
protocol they rely on. Maintain those facts against the actual provider;
ExAgent does not restore retired catalogue entries or invent prices. Review a
model change before resuming persisted work, and keep continuation mismatch
checks intact.

ReqLLM can merge `provider_options` from its application configuration or the
resolved model's `extra` metadata. ExAgent rejects non-empty defaults with
`{:unsupported_options, :provider_defaults}` before IO and continuation binding:
these options would otherwise bypass the instance allowlist and persisted route.
Pass supported options explicitly as `ExAgent.Models.ReqLLM.new(provider_options: ...)`.

## Profiles

`profile: :auto`, the default, picks the profile from the provider and the
wire surface the catalogue declares or the stock module defaults to. The
instance stores the result. An explicit `profile:` must equal that result or be
`:text_v1`; anything else raises `ArgumentError` with the profile to use.

| Profile | Selected for | Tools and streaming | `output_mode: :native` | Reasoning modes |
|---|---|---|---|---|
| `:chat_tools_v1` | `:openai` with wire `openai_chat` | yes | yes | `:disabled` |
| `:chat_tools_v1` | Ollama, LM Studio, vLLM, Groq, DeepSeek, Mistral and xAI with Chat Completions | loopback qualified | no | `:disabled` |
| `:chat_tools_v1` | `:azure` with OpenAI Chat Completions | loopback qualified, pending G3 | no | `:disabled` |
| `:openrouter_chat_tools_v1` | `:openrouter` | yes | no | both |
| `:openai_responses_v1` | `:openai` with wire `openai_responses` | yes | yes | both |
| `:openai_responses_v1` | `:azure` with wire `openai_responses` | loopback qualified, pending G3 | yes | both |
| `:anthropic_messages_v1` | `:anthropic` | yes | with catalogue `json.schema` | both |
| `:anthropic_messages_v1` | `:google_vertex` with Claude Messages | loopback qualified, pending G3 | no | both |
| `:anthropic_messages_v1` | `:amazon_bedrock` with Claude InvokeModel and catalogue tools | loopback qualified, pending G3 | no | both |
| `:gemini_v1` | `:google` (Gemini API) | yes | no | both |
| `:gemini_v1` | `:google_vertex` with Gemini generateContent | loopback qualified, pending G3 | no | both |
| `:text_v1` | any other provider, or `:openai` without a wire | buffered text only | no | catalogue default |

ReqLLM itself declares the Responses wire for the OpenAI IDs it routes there
(o-series, `gpt-4o`, `gpt-4.1`, `gpt-5` and later); the profile follows the
endpoint stock will call. Google models resolve to `:gemini_v1`;
`profile: :text_v1` keeps the 2.x buffered text path. `output_mode: :prompted`
needs no column: every profile, `:text_v1` included, receives it as a text
request whose instructions carry the schema. Tools require `tools.enabled`
in the catalogue or a [local deployment ID](#local-models) without catalogue
capabilities. DeepSeek Chat uses stock `thinking.type: disabled` for models
that declare reasoning. Use `profile: :text_v1` for text on Chat Completions
models whose required reasoning the profile cannot turn off.
[DeepSeek Chat tool calls](https://api-docs.deepseek.com/guides/tool_calls/)

A `:chat_tools_v1` provider can return plain thinking in `:disabled` mode.
ExAgent records it in `Part.Thinking` and streams it through `:thinking_delta`.
It omits this thinking when sending history and rejects provider-supplied
`reasoning_details` and signed or opaque thinking blocks.

Cerebras stays on `:text_v1`. Stock ReqLLM 1.31.0 can change `strict` or remove
constraints inside the wrapped argument schema. The loopback captures show
the removal of `minimum` in both HTTP and streaming requests.

Tools are sent with `strict: false`, except on
`:openai_responses_v1` when OpenAI strict mode would not change the schema:
every property of every object is required and no other keys are allowed. Under
strict mode OpenAI guarantees the mandatory `{"arguments": ...}` envelope, which
GPT-6 Luna otherwise drops on parallel calls. To opt a tool in, make each
optional property required and nullable (`anyOf` with `null`) and keep to
`type`, `properties`, `required`, `additionalProperties`, `items`, `anyOf`,
`enum`, `minItems`/`maxItems`, numeric bounds, `pattern`, `description` and
`title`. Set `additionalProperties: false` explicitly on every object,
including empty ones. Qualification counts the mandatory envelope and all
branches together. It allows 5,000 properties, 10 nesting levels, 1,000 enum
entries and 120,000 characters of property names and enum strings. In a single
enum of more than 250 entries, its strings may total up to 15,000 characters.
Schemas beyond these limits use `strict: false` and retain local validation.
[OpenAI Structured Outputs limits](https://developers.openai.com/api/docs/guides/structured-outputs#limitations-on-enum-size)

### Tool argument envelope

Every tool call must carry a complete JSON object whose only field is
`"arguments"` and whose value is an object. For a tool with no parameters,
send `{"arguments": {}}`. A malformed envelope blocks every call in the batch
before tool hooks, permissions, approvals or execution.

If every call's arguments are a complete object with unique keys and
ReqLLM reports no argument error, the model can correct the batch. Each
call receives a notice to resend it as `{"arguments": {...}}`. A function
batch spends one `max_retries` allowance per distinct tool name. If an
output tool is present, the batch spends one `output_retries` allowance.
Incomplete or unparseable JSON, a non-object value or a stock argument
error rejects the model request immediately. With an exhausted budget or
in Frame 10/11, a malformed envelope also rejects the request with
`:invalid_tool_arguments`. A live capability can answer for the failed
request via `on_model_request_error`. If the failure reaches the caller,
`RunError.reason` is
`{:model_request_failed, %ExAgent.RequestError{reason: :invalid_tool_arguments}}`.

History keeps the received object for a shape rejection and replays it as
received. A correctly enveloped sibling keeps its envelope on replay. The
per-call codec survives JSON history exports and Frame 3 checkpoints.
Replay to hosted strict Responses, Anthropic Messages and Gemini was tested
in loopback. Live verification of these profiles is pending G3.

ExAgent rejects duplicate JSON keys when ReqLLM passes through the original
argument string. In stock ReqLLM 1.31.0 this holds for buffered OpenAI and
Azure Responses. Other qualified routes, including Responses over SSE,
normalize arguments before handing them to ExAgent. The loopback fixtures
show stock keeping the first occurrence of each duplicate key on those
routes. Use buffered Responses if your application requires duplicate-key
rejection at the wire boundary.

What a profile can never do fails in `ExAgent.new/1` with an `ArgumentError`
naming the model and profile, for example
`"google:gemini-3.5-flash-lite" (profile :gemini_v1) does not support output_mode :native; use :tool or :prompted`.
Tools on `:text_v1` fail the same way. Checks that depend on a request
(modality, history, options changed after `new/1`) return
`%RequestError{reason: {:unsupported, what}}` before IO.

### Azure, Vertex, Bedrock

**Azure OpenAI.** Supply `AZURE_OPENAI_BASE_URL` and `AZURE_OPENAI_API_KEY`
for the one-line form. Stock also accepts the generic `AZURE_BASE_URL`
and `AZURE_API_KEY` fallbacks. The catalogue selects Chat Completions or
Responses. To name a deployment explicitly, use the instance form.

```elixir
model = ExAgent.Models.ReqLLM.new(
  model: "azure:gpt-4o-mini",
  base_url: "https://my-resource.openai.azure.com/openai/v1",
  api_key: System.fetch_env!("AZURE_OPENAI_API_KEY"),
  provider_options: [deployment: "support-assistant"]
)
agent = ExAgent.new(model: model, tools: tools)
```

The example uses Responses. With a Microsoft Entra token, pass
`api_key: "Bearer " <> token` so stock sends the bearer header. A named
Responses deployment uses the v1 API shown above or a Foundry endpoint.
For a versioned endpoint, an instance can set `provider_options[:api_version]`.
The resource, deployment and explicit API version are part of the saved model
identity.

**Vertex AI.** Set `GOOGLE_CLOUD_PROJECT` and optionally
`GOOGLE_CLOUD_REGION` (default `"global"`). ReqLLM uses Application Default
Credentials. An instance may pass `auth_token: token` and
`provider_options: [project_id: project, region: region]`. ReqLLM also
accepts `project_id`, `region`, `access_token` and `service_account_json`
as keys in the host's `:req_llm, :google_vertex` configuration. Gemini uses
`generateContent` and Claude uses `rawPredict`. The project, region and API
model ID are bound to the history and to persisted approvals. Use `:tool`
or `:prompted` for typed output. Vertex tool profiles reject model-request
retry keys because stock omits the custom header on its streaming transport.

Run `mix exagent.qualify --model azure:<catalogue-id>` when the deployment
uses that ID, or `mix exagent.qualify --model google_vertex:<catalogue-id>`
with the configured Vertex project and region. Azure accepts `--base-url`.
Vertex and Bedrock derive their hosts in ReqLLM and reject that switch.
Azure Chat and Responses and Vertex Gemini and Claude have loopback
evidence for all seven cases. Live G3 qualification is pending.
[Qualification checks](troubleshooting.md#qualify-a-model-endpoint)

### Amazon Bedrock InvokeModel

Claude models with catalogue tool support select `:anthropic_messages_v1`.
Set `AWS_BEARER_TOKEN_BEDROCK` for the one-line form. It takes the region
from `AWS_REGION` and defaults to `"us-east-1"`. When constructing an instance
with its own Bedrock `api_key:`, pass `provider_options: [region: region]`.
A missing or invalid region raises `ArgumentError` at construction.
The runtime host, region and API model ID bind the history and persisted
approvals. Use `:tool` or `:prompted` for typed output.
Model-request retry keys are rejected because the stock streaming transport
omits the retry header.

Run `mix exagent.qualify --model amazon_bedrock:<catalogue-id>` with the
configured region. Claude Haiku 4.5 passed all seven checks in loopback,
including AWS EventStream tool calls. Approval and resume also passed on
ETS and PostgreSQL. Stock keeps the first occurrence of a duplicate
argument key in both modes. Real endpoint qualification is pending.
[Tool argument envelope](#tool-argument-envelope)

### Amazon Bedrock Converse

Converse models use `:text_v1`. ExAgent rejects tool requests before
transport. Instances with their own Bedrock key also require a region.
Stock ReqLLM 1.31.0 merged two calls with distinct IDs
and identical arguments on `/model/{modelId}/converse`. It also dropped the
`server_tool_use` marker from buffered responses and stream chunks. The
loopback fixture used Claude 3 Haiku and SigV4.
[AWS tool use block](https://docs.aws.amazon.com/bedrock/latest/APIReference/API_runtime_ToolUseBlock.html)

## Choose the reasoning mode

`reasoning_mode` is `:disabled` or `:enabled` and is always stored explicitly.
When omitted it is `:disabled` if the model can turn reasoning off (the
catalogue declares no reasoning, or declares how to disable it) and `:enabled`
otherwise, as for gpt-5.5. An explicit `:disabled` the model cannot honour, or
`:enabled` on a profile that cannot replay reasoning, raises. `:disabled` sends
the catalogue's off control and does not promise zero thinking: whatever
reasoning a provider still returns is preserved. `reasoning_effort` is a string
from the catalogue's `effort.values` (`"minimal"`, `"low"`, `"medium"`,
`"high"`, `"xhigh"` or `"max"`) and requires `:enabled`:

```elixir
model = ExAgent.Models.ReqLLM.new(model: "openai:gpt-5.5", api_key: key,
  reasoning_mode: :enabled, reasoning_effort: "medium")
```

- **Anthropic Messages.** Signed `thinking` and `redacted_thinking` blocks are
  kept in the response continuation and replayed byte for byte with the same
  `tool_use.input`. With thinking on, a forced tool choice becomes `auto`
  (stock would silently drop the thinking), and the loop's output retries
  enforce required output. A fixed thinking budget that does not fit
  `max_tokens` rejects with `{:unsupported, :thinking_budget}` instead of
  stock's silent enlargement.
- **OpenAI Responses.** Always stateless: `store: false` with
  `include: ["reasoning.encrypted_content"]`, never `previous_response_id`.
  Encrypted reasoning items are replayed from the continuation. `max_tokens` is
  sent as `max_completion_tokens` and must be at least 16. A response whose
  status is not `completed` ends incomplete and never executes tools. Stock has
  no sampling controls here, so `temperature`, `top_p` and penalties reject.
- **OpenRouter.** `:enabled` replays stock `reasoning_details` unchanged and
  never forces a tool choice; see [below](#keep-reasoning-on-with-openrouter-tools).
- **OpenAI Chat.** `:disabled` on a reasoning model sends
  `reasoning_effort: none` with `max_completion_tokens`, requires a nil
  temperature and limits `max_tokens` to 1..4096 (4096 by default). Plain
  unsigned thinking is preserved in `Part.Thinking` and omitted when sending
  history; provider `reasoning_details` and signed or opaque thinking reject.
- **Gemini.** Thought signatures on thought, text and function-call parts are
  kept in the continuation and replayed byte for byte on their own part; a
  changed or lost one fails `:invalid_history` before IO. A text or thought
  signature is bound to the content it was issued for: if a capability or the
  host changes that text, the part is sent without its signature (an unsigned
  thought is not resent). With reasoning on, a
  response whose first function call is unsigned rejects before any effect.
  Gemini signs only the first of parallel calls, and stock sends its
  placeholder signature on the others. `reasoning_effort` becomes
  `thinkingLevel` on Gemini 3 and a thinking budget on 2.5. It accepts only
  the levels that reach the wire unchanged: those the catalog lists for the
  model (among `minimal`, `low`, `medium` and `high`), otherwise `low`,
  `medium` and `high`. `none`, `xhigh` and `max` raise `ArgumentError`. Only
  `finishReason: STOP` authorizes tools or output; a named tool choice is sent
  as `ANY` with `allowedFunctionNames`; penalties reject. Stock removes
  `additionalProperties` from the declared schema, so extra keys are caught
  only by the local envelope check. Gemini caches prompts implicitly and
  reports cached tokens as `cache_read`; `prompt_cache` rejects.

When supplying your own Gemini history on ReqLLM 1.31.0, send the results of a
parallel batch in the order of the model's calls. Gemini 3.5 Flash-Lite assigned
out-of-order results to the wrong calls in the live check.
[ReqLLM #1281](https://github.com/agentjido/req_llm/pull/1281)

Returned reasoning becomes `ExAgent.Message.Part.Thinking` parts; streamed
reasoning arrives as provisional `{:thinking_delta, text}` events. Output
budgets usually include reasoning tokens, and streaming keeps its `max_tokens`
limit of 4096, which can be too small for high effort.

## Preserve prefix-bound reasoning

`ExAgent.Model.profile(model).reasoning_binding` is `:prefix` for Claude
Fable and Mythos 5.1–5.2, Claude Opus, Sonnet and Haiku 5.5 on Messages, and
GPT-6.2 and newer GPT families on Responses. Fallback declares the constraint
when any leaf declares it. The selected ReqLLM leaf checks its own request.

Keep the instructions and advertised tools stable. Append messages in order.
Claude checks `system`, `tools` and earlier messages. Fable and Mythos 5.2
reject a mismatch with HTTP 400. Haiku, Sonnet and Opus 5.5 can also accept
stale thinking. Responses discards affected reasoning on GPT-6.2+. Stock
ReqLLM encodes Claude system messages in the top-level `system` field.
It sends Responses system messages in input order. [Claude prefix checks](https://platform.claude.com/docs/en/build-with-claude/preserved-thinking/prefix-checks) · [OpenAI prefix checks](https://developers.openai.com/api/docs/guides/keep-prefix-unchanged)

If a request changes the prefix, ReqLLM retires affected reasoning through
the newest invalid block, keeping a later compatible chain when possible.
The conversation retains its original messages, including tool calls and
results. Legacy responses without a local fingerprint also require a reset.
An explicit `foreign_history: :portable` switch reports retired reasoning.

`Tool.Search` and `Skills.Gate` change the advertised tools when they unlock
one. `Compaction.Summary` defaults to preserving the signed prefix on these
models. A request-local projection can still trigger a reset when a later
request no longer reproduces it. Keep tool declarations stable if your
application needs reasoning to carry across every tool step.

The check covers the context ExAgent hands to stock ReqLLM. Reuse the same
provider account and stable attachment content. Proxies and mutable URLs
can change the content the provider sees.
See the [reasoning reset event](observability.md#reasoning-prefix-resets).

## Configure an explicit endpoint

An explicit model map declares the protocol, tools and reasoning capability
of an endpoint the catalogue does not describe:

```elixir
model = ExAgent.Models.ReqLLM.new(
  model: %{
    provider: :openai,
    id: "gpt-4o-mini",
    capabilities: %{tools: %{enabled: true}, reasoning: %{enabled: false}},
    extra: %{wire: %{protocol: "openai_chat"}}
  },
  api_key: System.fetch_env!("OPENAI_API_KEY")
)
```

These declarations configure admission; they do not prove the endpoint behaves
correctly. Qualify the exact gateway/model combination you deploy. The
[supported profiles](support.md) describe the available combinations.
Unrepresented reasoning, modality and continuation combinations reject
explicitly.

Persisted runs bind the effective base URL, including when ReqLLM supplies it
from provider configuration or defaults. Finish pending runs before changing
that URL or upgrading dependencies that change the default. See
[the migration guide](migration.md#models-one-line-form-profiles-and-reasoning).

Custom adapters must supply tool call IDs as UTF-8 strings of 1 to 512 bytes,
distinct within each response. Use `nil` if the adapter has no ID. ExAgent
generates an ID in that case.

## Bound each model operation

`total_timeout` bounds one model operation, buffered or streamed: 120,000 ms by
default and at most 300,000. It no longer inherits the `config :req_llm`
total timeout. For longer generations, raise it within that range or stream.
The receive timeout measures inactivity: `ModelSettings.timeout`, then
`http_options[:receive_timeout]`, then 60 seconds, always capped by the run
deadline.

## Route OpenRouter Chat tools explicitly

`:openrouter` models select `:openrouter_chat_tools_v1`. The host supplies the
exact model ID and truthful capabilities for a qualified endpoint:

```elixir
model = ExAgent.Models.ReqLLM.new(
  model: %{
    provider: :openrouter,
    id: qualified_model_id,
    capabilities: %{tools: %{enabled: true}, reasoning: %{enabled: false}},
    extra: %{wire: %{protocol: "openai_chat"}}
  },
  api_key: System.fetch_env!("OPENROUTER_API_KEY"),
  provider_options: [
    openrouter_provider: %{only: [qualified_provider_id], allow_fallbacks: false}
  ]
)
```

Routing admits `order`, `only`, `ignore`, `allow_fallbacks` and
`require_parameters`. Provider lists contain 1–32 bounded identifiers. Optional
`app_title` and `app_referer` are attribution; other wire settings remain closed.
The mandatory tool argument envelope and validation still apply.

For a reasoning-capable model, `reasoning_mode: :disabled` requires declared
support for effort `"none"` and disabling thinking. It sends one `max_tokens`
budget. Declaring those capabilities does not establish real provider
compatibility. This profile does not enable native JSON output.

The route, reasoning mode and effort are bound before the first request and in
tool history. Changing them requires a fresh conversation; an existing approval
or uncertain request cannot resume through another route. See
[Migration](migration.md) for the continuation versions 2.x wrote.

## Keep reasoning on with OpenRouter tools

Some models cannot turn reasoning off; Claude 5.x on OpenRouter rejects requests
that try. Use `reasoning_mode: :enabled` to run tools with reasoning on:

```elixir
model = ExAgent.Models.ReqLLM.new(
  model: %{
    provider: :openrouter,
    id: qualified_model_id,
    capabilities: %{
      tools: %{enabled: true},
      reasoning: %{enabled: true, effort: %{supported: true, values: ["low", "medium", "high"]}}
    },
    extra: %{wire: %{protocol: "openai_chat"}}
  },
  api_key: System.fetch_env!("OPENROUTER_API_KEY"),
  reasoning_mode: :enabled,
  reasoning_effort: "medium",
  provider_options: [
    openrouter_provider: %{only: [qualified_provider_id], allow_fallbacks: false}
  ]
)
```

The provider's `reasoning_details` (including signatures and encrypted blocks)
are kept in the response's continuation and replayed unchanged on the next
request, as tool loops on these models require. `reasoning_effort` is optional
and must be one of the declared effort values when the model lists them.

These endpoints reject forced tool use, so this mode always sends `auto`: typed
output relies on the loop's output retries when the model answers in text, and
`on_max_steps: :final` still never executes calls on its last step. Pin the
upstream provider: one conversation must not move between upstreams that sign
reasoning differently. The mode is bound to the conversation like routing;
history from another mode is rejected unless `foreign_history: :portable` is set.

## Send images and documents

`ExAgent.run/3` also accepts a list of content parts instead of a string:

```elixir
ExAgent.run(agent, [
  %{type: "text", text: "Summarize the report and describe the chart."},
  %{type: "image", data: Base.encode64(png), media_type: "image/png"},
  %{type: "file", data: Base.encode64(pdf), media_type: "application/pdf",
    filename: "report.pdf"}
])
```

Prompt text and content-part fields, including filenames and URLs, must be
valid UTF-8. Decode text in its source encoding or wrap binary files in a
file part using `Base.encode64/1`.

Parts are `text`, `image_url` (`http`, `https` or `data` URL), `image`,
`file` (Base64 data) and `file_reference`. The list is checked and stored with string keys before
any request; an invalid part fails with `{:invalid_prompt_part, index}` and an
empty list with `:invalid_prompt`. The model then accepts or rejects each
modality before IO: images need `:image` in the model's input modalities, and
PDFs need `:pdf` and a transport that sends documents: OpenRouter, Anthropic,
Google or OpenAI on `:openai_responses_v1` (an `input_file` part). Stock OpenAI
Chat and the OpenAI `:text_v1` profile accept only images.

| Boundary | What it checks |
| --- | --- |
| Host upload or fetch | Limit raw bytes before building the prompt. Check the declared media type against the file and bound image dimensions or decoded size. The host chooses which remote URLs it trusts. |
| Prompt parts | ExAgent checks shape, UTF-8, Base64 and URL scheme. Valid Base64 with an `image/png` label can still encode text. |
| `:max_history_bytes` | Caps the complete retained history as uncompressed Erlang external terms. At admission this includes the new prompt, with Base64 data and part metadata. An oversized input returns `{:retention_limit_exceeded, %{boundary: :input, bytes: bytes, limit: limit}}`. |
| `:max_payload_bytes` | Caps individual decoded responses, outputs and tool payloads. A prompt attachment spends the history budget. An image **returned by a tool** spends its reserved return slot and the remaining history budget. |
| Model and transport | Check supported modalities and provider size and context limits separately. |

Use the host's upload limit when reading a file. Base64 adds roughly one
third to its byte size before history encoding.

### Attach a provider-hosted PDF to a Gemini turn

Use the URI returned by Gemini's Files API for a ready PDF. Pass the
reference with a Google model on `:gemini_v1` whose catalogue lists
`:pdf` as an input modality.

```elixir
alias ExAgent.Message.Part.User

agent = ExAgent.new(model: "google:gemini-3.5-flash-lite")
reference = User.file_reference(:google, pdf_uri, "application/pdf", pdf_size_bytes)
ExAgent.run(agent, [%{type: :text, text: "Summarize the report."}, reference])
```

The part is a portable map with `type: "file_reference"`, `version: 1`,
`provider`, `file_id`, `media_type` and `size_bytes`. ExAgent bounds
and validates the metadata. The ID is an opaque URI or ID of up to 2,048
UTF-8 bytes. The host supplies the positive declared size in bytes. MIME
types are case-insensitive and stored in lowercase. Parameters are invalid.
Gemini receives the URI and MIME in `fileData`.

Verify ownership, validity, file size and access for the effective
credential scope before running or resuming. Keep the file available under
that scope for later turns, Fallback attempts and authorized handoffs. The
history budget, handoff budget and C7 storage account for the retained
metadata. Provider usage depends on the document. Restoring a history or
continuation reads the reference from the record. The PDF stays at Gemini.

Check `Model.profile(model).file_references` when selecting attachments.
Custom adapters declare accepted pairs as `file_references: [{"google",
"application/pdf"}]` in their `ModelProfile`, using their own `system/1`.
`Model.profile/1` lowercases the MIME strings. The default is an empty list.
Fallback exposes the intersection of its leaves.

Admission checks the effective request and its history before writing a
model intent. A leaf with a different owning provider returns
`RequestError.reason == :file_reference_provider_mismatch`. A leaf missing the
pair returns `{:unsupported, :file_reference}`. Portable response history
still preserves the file's original owner.

Keep the full JSON history and C7 records in the host's trust boundary.
Text projections omit the ID. Export events with `ExAgent.Event.strip_content/1`.
When a cassette explicitly stores requests, use its `:redact_request` policy
before sharing it. [Sharing with a specialist](coordination.md#share-provider-file-references-with-a-destination)

Buffered and streamed requests were verified offline with stock ReqLLM 1.31.0.
The live `:gemini_file_reference` test is opt-in. It expects a ready,
synthetic PDF containing invoice number `INV-2026-0042` and its URI and size
in `EXAGENT_LIVE_GEMINI_PDF_URI` and `EXAGENT_LIVE_GEMINI_PDF_SIZE_BYTES`.
Select Google with `EXAGENT_LIVE_PROVIDERS=google` and enable the test with
`EXAGENT_LIVE_GEMINI_PDF_REFERENCE=1`.

### Attach audio to a Gemini turn

Use `:gemini_v1` with a model whose catalogue lists `:audio` under input
modalities. Pass the clip as a `file` part. With `stream_text: true` the
reply streams while the clip goes inline in the turn's request.

An attachment picker can read
`ExAgent.Model.profile(agent.model).supports_audio_input`. The default is
`false`. Fallback reports `true` when every candidate reports support.
The adapter validates each selected clip.

```elixir
agent = ExAgent.new(model: "google:gemini-3.5-flash-lite")

ExAgent.run(agent, [
  %{type: "text", text: "Summarize this recording."},
  %{type: "file", data: Base.encode64(wav), media_type: "audio/wav", filename: "clip.wav"}
], stream_text: true)
```

The exact MIME labels are `audio/wav`, `audio/mp3`, `audio/aiff`, `audio/aac`,
`audio/ogg`, `audio/flac`, `audio/mpeg`, `audio/m4a`, `audio/l16`,
`audio/opus`, `audio/alaw`, `audio/mulaw` and `audio/webm`. The optional filename stays in
portable history. Gemini receives the declared MIME and bytes, including
when replaying the turn with tool history. The host checks the file format
and duration before building a prompt. [Gemini audio formats](https://aistudio.google.com/docs/file-input-methods#audio-file-types)

Prompt validation checks Base64 syntax without decoding the file. The Gemini
adapter checks the encoded bound before decoding. Each clip may contain up to
1,048,576 decoded bytes. Oversized clips fail
before IO with `%RequestError{reason: {:attachment_limit, :audio}}`. An
unqualified MIME, model or profile fails with
`%RequestError{reason: {:unsupported, :modality}}`. The full Base64 history
still spends `:max_history_bytes` and the persisted continuation limits.

Later model requests resend audio that remains in their message history.
This includes text-only follow-ups after restoring a durable Server. The
`:chat` history projection renders text and can omit a clip still present in
the full history. Apply the host's retention policy when building
`:message_history` for a new turn. Remove expired clips or replace them
with a text summary while preserving the message structure. Pass the
filtered history explicitly to `ExAgent.run/3`, `Server.chat/3` or
`Server.send_message/3`. C7 resume uses the saved history. Apply storage
expiry separately to existing checkpoints, journals and backups.

The audio wire is verified offline with ReqLLM 1.31.0. A real WAV probe is
available as the opt-in `:gemini_audio` integration test.

A handoff forwards audio only with a grant on the destination.
Buffered and streamed WAV handoffs are verified on the stock transport
with a loopback fixture. With the Google key in the environment, select
the real probe explicitly.
[Audio handoff setup](coordination.md#share-audio-with-a-destination)

```bash
EXAGENT_LIVE_PROVIDERS=google EXAGENT_LIVE_GEMINI_AUDIO_HANDOFF=1 MIX_ENV=test \
  mix test test/exagent/scenarios/real_providers_test.exs --only gemini_audio_handoff
```

## Run bounded media operations

`ExAgent.Media` calls stock ReqLLM for transcription, speech synthesis,
image generation and text OCR. It returns a typed result with `usage`.
For transcription and OCR, pass `{:binary, bytes, mime}` or
`{:base64, encoded, mime}` from an authorized source. Speech and image
generation take UTF-8 text. OCR returns markdown and indexed pages.
Image items are maps with `:data`, `:media_type` and `:url`. Inline images
have bytes and a MIME type. Hosted images have a provider URL.
[ReqLLM API](https://req-llm.hexdocs.pm/ReqLLM.html)

```elixir
alias ExAgent.Media

defmodule MyApp.Voice do
  def transcript(bytes, quota) do
    Media.transcribe("openai:whisper-1", {:binary, bytes, "audio/wav"},
      rate_limiter: quota,
      max_input_bytes: 500_000,
      timeout: 10_000
    )
  end
end
```

`req_llm:` holds host-supplied provider options such as `voice:` or
`output_format:`. Input bytes, decoded result bytes and the number of
segments, images or pages are bounded per call. The provider can allocate
memory before stock decoding returns. A limiter shares RPM and concurrency.
When its bucket uses TPM, pass a positive `estimated_tokens:` reservation.
The quota window retains that estimate even when observed tokens are absent.
HTTP 429 cools down the selected bucket for the provider's positive
`Retry-After` or for one second when a positive hint is unavailable.
The current request returns `%Media.Error{reason: :provider_rejected, status: 429}`.

`Usage.units` uses integer milliseconds for input and output audio.
Transcription duration from stock is normalized because stock can infer it
from segment endpoints. A numeric zero in the stock result stays available
as a normalized zero. A missing duration is unavailable. The speech input
count measures Unicode graphemes.
Image and OCR counts measure returned items. An applicable dimension with
no evidence has a nil value and `"unavailable"` coverage. Available
subtotals for dimensions with gaps are marked `"partial"`. Use the
separate cost field when a stock estimate is available. A run with known
units and missing token totals reports `usage_status: :partial`.

When buffered speech returns a recognizable RIFF/WAVE with open length
fields (`0xffffffff`), Media fills those lengths before returning or
storing the audio. The open data chunk extends to the end of the buffered
body. Other layouts are passed through as received.

Expose an operation to the model with `Media.tools/1`. Give the host a
`Tool.ResultStore` and configure only the operations you want to expose.
The example uses a host-supervised `MyApp.MediaResults` ETS store.

```elixir
media_tools =
  ExAgent.Media.tools(
    result_store: {ExAgent.Tool.ResultStore.ETS, MyApp.MediaResults},
    speak: [model: "openai:tts-1", req_llm: [voice: "alloy"]],
    requires_approval: true
  )
```

The tool response returns a `ref` and byte count. Pass the originating
`run_id` and the reference to `Media.fetch/3`. Speech bytes and inline
image bytes in the fetched version 1 JSON envelope are Base64. The host's
store policy governs access, capacity and TTL. For `transcribe:` or `ocr:`,
supply `resolve_input: fn ctx, ref -> ... end` to resolve an authorized reference.

Media tools inherit the run's rate limiter, spend account and tracing.
The limiter and account configured on the tool serve as fallbacks. A tool
cancellation or deadline stops the local request worker. A provider may
already have accepted the request. On HTTP 5xx or an ambiguous transport
failure, direct calls return `:result_unconfirmed`. Durable tools record
an unknown effect for explicit reconciliation. The run keeps the tool's
unknown usage alongside measured subtotals.
[Reconcile an unknown effect](durability-and-approvals.md#reconcile-an-effect)

Pass `observability: OpenTelemetry.new()` to trace direct calls through the
host's SDK. Media Telemetry and client spans report qualified use and cost
with media content and raw provider errors excluded.
[Media request traces](observability.md#media-requests)

Run the offline example from the source checkout. `Models.Test` calls the
image, speech and transcription tools against Req fixtures. The example
fetches the three results by run ID and prints their qualified usage.

```bash
EXAGENT_OFFLINE=1 MIX_ENV=test mix run examples/media.exs
```

Before starting a run with a target that lacks audio input, call
`Media.preprocess_audio(target, parts, transcription_model, opts)`. Use the
returned user prompt and account for the returned usage in the host. Original
part order is preserved. A target that accepts audio keeps the supplied clips.

### Attach an Anthropic-hosted file

```elixir
reference = ExAgent.Message.Part.User.file_reference(:anthropic, uploaded_id, "application/pdf", size_bytes)
ExAgent.run(agent, [reference])
```

With `:anthropic_messages_v1`, the catalogue's modalities authorize
PDF, plain text and JPEG, PNG, GIF and WebP references. Pass the upload's
opaque ID and declared size. The host controls upload, authorization,
retention and cleanup. Check `Model.profile(model).file_references` before
changing models. [Anthropic Files API](https://platform.claude.com/docs/en/build-with-claude/files)

### Qualify media providers

G3 qualified these paths on 2026-11-26 with stock ReqLLM 1.31.0 and
small synthetic inputs.

| Provider and model | Live evidence |
|---|---|
| OpenAI `whisper-1` | Transcribed a 1.57-second WAV with voiced timing evidence, `audio/wav` and one request. Explicit preprocessing made one request with the same clip, preserved the part order and passed transcript text to `gpt-6-luna`, which lacks audio input. |
| OpenAI `tts-1`, called by `gpt-6-luna` | The media tool requested WAV explicitly and reported 22 measured input characters in `Usage.units`. The originating run could fetch the artifact, and another run scope was denied. The PCM audio decoded after finalizing the RIFF sizes. |
| OpenAI `gpt-image-2` | One low-quality 1024 × 1024 PNG decoded successfully. Usage reported one measured output image and a stock estimate of US$0.00596. |
| Anthropic Messages `claude-haiku-5-5` | Read a hosted PDF, plain-text file and PNG in buffered and streamed C7 runs. Both resumed with the same three file IDs and one approved tool effect. All three uploads were deleted. |

TTS-1 returned open-ended RIFF and data lengths in that run. The runner
retained the original WAV and decoded a copy with finalized lengths.

Vertex Mistral OCR (`google_vertex:mistral-ocr-2505`) has loopback evidence.
Live verification needs credentials for a regional Google Cloud project
with the partner model enabled. The Gemini Developer API has no stock
ReqLLM OCR route. The live case should verify markdown, page indexes and
the returned page count in usage.
[Google Cloud Mistral models](https://docs.cloud.google.com/gemini-enterprise-agent-platform/models/partner-models/mistral) ·
[Gemini API model catalogue](https://aistudio.google.com/docs/models)

From a source checkout, `test/support/live_qualification/run.py --suite media`
accepts `--live`, `--dotenv` and an explicit budget. The four live cases
reserve US$0.19 for eleven model and media requests.

## Embed text and rerank documents

`ExAgent.Embeddings` is a candidate API. Embedding accepts a UTF-8 string
or a list of strings and returns one vector per input in order. Rerank
returns zero-based indices and relevance scores ordered by descending score.

```elixir
alias ExAgent.Embeddings

{:ok, %{vectors: [vector], usage: usage}} =
  Embeddings.embed("openai:text-embedding-3-small", "a green lantern",
    rate_limiter: quota,
    spend_budget: budget,
    estimated_tokens: 32,
    req_llm: [dimensions: 128]
  )

{:ok, %{results: ranks}} =
  Embeddings.rerank("cohere:rerank-v3.5", query, documents,
    rate_limiter: quota,
    spend_budget: budget,
    estimated_tokens: 512,
    req_llm: [top_n: 3]
  )
```

Each call sends at most one provider request. The input byte limit includes
the query and all documents. The item limit defaults to 64 and can be
raised to 1,000. Byte limits apply to decoded results and serialized tool
artifacts. Providers can allocate response bytes during decoding. Provide
`:estimated_tokens` when the selected rate limiter bucket uses TPM.
HTTP 429 cools down the selected bucket for the provider's positive
`Retry-After` or for one second when a positive hint is unavailable.

Usage preserves observable tokens and rerank search units. Missing values
stay nil. Embeddings accepts `:price_per_token_cents` to price reported
input tokens. Rerank takes `:price_per_search_unit_cents` for reported
search units. The budget keeps a hold when a complete
estimate is unavailable. Stock embedding estimates are rounded and can
reach zero for short paid requests. A rounded zero leaves the cost unknown.
Pass `:observability` for traces on direct calls.

```elixir
tools =
  Embeddings.tools(
    result_store: {ExAgent.Tool.ResultStore.ETS, MyApp.SearchResults},
    embed: [model: "openai:text-embedding-3-small", estimated_tokens: 32],
    rerank: [model: "cohere:rerank-v3.5", estimated_tokens: 512, req_llm: [top_n: 3]],
    requires_approval: true
  )
```

The tools inherit the run's quota, spend account and tracing when configured.
Their dispatch contributes usage through the usual tool outcome, including
unknown coverage after an unconfirmed request. Each tool
returns a reference and a byte count. Read the version 1 envelope with
`Embeddings.fetch(store, run_id, ref)`. A durable run uses the ordinary
approval and write reconciliation rules. Keep the model and store bindings
available across resumes.

Embeddings, rerank and Media tools refuse a strict token limit before HTTP.
Their token evidence is normalized or unavailable. The tool error wraps
`{:accounting_unavailable, dimension, :normalized_only}`. To use these
tools with qualified token subtotals, configure estimated accounting and a
finite request limit.

Use the returned indices or vectors with the host's retrieval system.
[Request traces](observability.md#embedding-and-rerank-requests)

### Qualify embeddings and rerank

On 2026-11-26, G3 exercised one request each to OpenAI
`text-embedding-3-small` and Google `gemini-embedding-001` on ReqLLM 1.31.0.
OpenAI returned 16 dimensions and 40 input tokens. The budget settled the
stock estimate of US$0.000001. Google returned 128 dimensions with no
public token or cost report, so the hold stayed pending. The selected
cases reserved US$0.04 of the US$0.20 cap.

Cohere rerank has loopback evidence. The live selector requires a key
for Cohere, Superlinked or Albert. Those credentials were unavailable
for this qualification. Use `test/support/live_qualification/run.py
--suite embeddings` from the source checkout to select cases.

## Classify with a decision model

Use `ExAgent.Classifier` when a decision fits a closed set of labels.
Stock ReqLLM sends a single choice question. The confirmed result contains
the label, optional confidence and qualified usage. Use
`ReqLLM.evaluation_models/0` for the supported catalog.
[ReqLLM evaluation API](https://req-llm.hexdocs.pm/ReqLLM.html#evaluate/4)

```elixir
alias ExAgent.Classifier

classifier =
  Classifier.new(
    adapter: Classifier.ReqLLM.new("openai:gpt-6-luna"),
    instructions: "Which team should handle this request?",
    labels: %{"billing" => "Payments or refunds", "support" => "Other requests"}
  )

{:ok, decision} = Classifier.classify(classifier, "Can you refund my last payment?")
decision.label
```

State can be UTF-8 text or an object or array of JSON data. The default input
limit is 65,536 bytes and the call deadline is 30 seconds. A configured
provider quota can reserve RPM and concurrency. Supply `:estimated_tokens`
for a matching TPM bucket. The estimate is used for admission. Returned
usage preserves reported zero, available subtotals and unknown dimensions.

Use `Classifier.evaluator/3` to score a case. The `:input` callback picks
the content the evaluator sees. A backend error fails grading and preserves
available usage in the report.

```elixir
evaluator =
  Classifier.evaluator(classifier, "billing response",
    input: & &1.output,
    pass: ["billing"],
    version: "1"
  )
```

Use `Classifier.selector(%{"billing" => "billing_step", "support" => "support_step"})`
as a router's versioned `:select` callback. The host classifies before
`Flow.run/3` and supplies a trusted input such as
`%{"label" => decision.label, "prompt" => prompt}`. The host owns that
preflight usage. The Flow checkpoints the selected branch using its
existing selection journal.
[Flow routing](coordination.md#add-durable-orchestration)

Use `Classifier.tool(classifier, requires_approval: true)` to call a
classifier as a durable effect. C7 records the confirmed label and usage
in the ordinary tool receipt. An ambiguous result blocks for reconciliation.
An unreported charge stays unknown even after the host confirms the label.
In live runs, both classifier tools and guards consume a request slot for
each admitted inference. Their usage contributes to the execution scope.
[Live classifier guardrails](tools-and-output.md#check-a-value-with-a-classifier)

### Classify with an Nx serving

Add `{:nx, "~> 0.5 or ~> 1.0"}` to your application's dependencies. Pass an inline
`Nx.Serving` or the name of a serving supervised by your application to
`Classifier.NxServing.new/2`. The serving owns preprocessing and any
batching or distribution. Its model determines the categories. The classifier
validates the returned label against its configured set.

Each call classifies one input. Use `:decode` to return a string label or
`{label, confidence}`, where confidence is in `0..1` or `nil`. When the
serving already returns this shape, use the default decoder. Usage is
unknown. A serving failure or a deadline while waiting for a result returns
`:result_unconfirmed`. A named serving can finish its batch after the
classifier stops waiting.
[Nx Serving](https://hexdocs.pm/nx/Nx.Serving.html)

This sentiment classification example uses `{:bumblebee, "~> 0.8.0"}` and
Nx 1.x. It downloads a model and tokenizer from Hugging Face. The offline
suite uses a small local serving.
[Bumblebee text classification](https://hexdocs.pm/bumblebee/0.8.0/Bumblebee.Text.html#text_classification/3)

```elixir
alias ExAgent.Classifier

{:ok, model} = Bumblebee.load_model({:hf, "finiteautomata/bertweet-base-sentiment-analysis"})
{:ok, tokenizer} = Bumblebee.load_tokenizer({:hf, "vinai/bertweet-base"})
serving = Bumblebee.Text.text_classification(model, tokenizer, top_k: 1)

child =
  {Nx.Serving,
   name: MyApp.SentimentServing, serving: serving, batch_size: 4, batch_timeout: 10}

{:ok, _supervisor} = Supervisor.start_link([child], strategy: :one_for_one)

adapter =
  Classifier.NxServing.new({:local, MyApp.SentimentServing},
    decode: fn
      %{predictions: [%{label: label, score: score}]} -> {label, score}
      _ -> nil
    end
  )

classifier =
  Classifier.new(
    adapter: adapter,
    labels: %{"POS" => "Positive", "NEU" => "Neutral", "NEG" => "Negative"}
  )

{:ok, decision} = Classifier.classify(classifier, "I would use it again.")
decision.label
```

## Read assistant narration

OpenAI Responses can label assistant text `:commentary` or `:final_answer`.
Read the label in `Message.Part.Text.phase`. Unlabelled text has phase `nil`
and counts as answer text. `Message.Response.text/1`, structured validation
and the run's output use answer text. The provider's usage includes its
reported output across both phases.

Streamed commentary uses `{:commentary_delta, %{step: step, text: text}}`.
Use it for optional progress. `:text_delta` feeds answer drafts and
structured previews. An event reader on a buffered run receives one
`:commentary_delta` per accepted commentary part. A completed
narration-only response advances the run within the existing limits.

Native history resends the labelled text through ReqLLM. Portable foreign
history drops commentary. If stock first exposes the phase when SSE
completes, ExAgent can recover it in the terminal from the normalized
metadata that matches the decoded text. Earlier unlabelled deltas use the
usual provisional text channel and can appear briefly in a preview.
In buffered Responses, stock can collapse identical adjacent commentary
and final items into the final answer.
[Runtime events](runtime-and-events.md#event-envelope-content-and-replay)

## Read citations from a response

Use `ExAgent.Result.citations/1` when displaying an accepted answer. A citation
contains a source kind and reference, with a title, source range and excerpt
when available. The reference is a URL, an attachment ID or a document ID or
index. The application resolves those references. Use the answer range to
locate the cited span with `binary_part/3` on the accepted output.

This example uses a local model fixture and a document on page two.

```elixir
alias ExAgent.Message.{Citation, Part}

citation =
  Citation.new(:document, "2026-report",
    quote: "42 units",
    source_range: %Citation.Range{unit: :page, start: 2, end: 3},
    answer_range: %Citation.Range{unit: :byte, start: 0, end: 10}
  )

response =
  ExAgent.Message.new_response([%Part.Text{content: "The report states 42."}],
    citations: [citation],
    finish_reason: :stop
  )

agent = ExAgent.new(model: %ExAgent.Models.Test{script: [response]})
{:ok, result} = ExAgent.run(agent, "What does the report say?")
[%Citation{answer_range: %Citation.Range{start: first, end: last}}] =
  ExAgent.Result.citations(result)

binary_part(result.output, first, last - first)
# => "The report"
```

Ranges are half-open. Answer offsets are zero-based UTF-8 bytes. A source
range retains the provider's coordinates, such as one-based pages. A source
quotation can be shorter than the source range. Capped excerpts keep a valid
UTF-8 prefix. A response retains up to 32 citations and 16 KiB of citation
array JSON. Source references have a 2,048-byte limit, titles 256 bytes and
excerpts 1,024 bytes. Oversized identifiers are omitted whole. Citation data
counts towards the normal response and history limits.

`ExAgent.Message.Response.citations/1` reads citations against the response's
own concatenated text. History, snapshots and C7 retain that response, including
its citations. A hook that changes the response text clears its answer ranges.
Buffered and streaming model dispatch discard invalid citations while keeping
the terminal and its validated usage. A successful result records the
completion path in `output_mode`. Only an unchanged answer finalized as
`:text` keeps answer ranges in the accepted projection. Citation metadata travels
through history as references and excerpts, without copying file or image
parts into responses or including citation metadata in the next model request.

Stock ReqLLM Responses exposes URL and file annotations without the original
part association. Display these citations as references without an answer
range. A response with identified commentary omits those annotations because
their phase is unknown. The file citation exposes the attachment ID. Gemini
grounding exposes web sources, with an answer range where a leading-part
segment matches the normalized answer exactly. Anthropic Messages document
locations can be projected from normalized source metadata. Stock 1.31 drops
the native Messages citation blocks and citation deltas in the offline
fixtures. [Profile evidence and qualification status](support.md#citation-profiles)

Trusted history pages with the default `:messages` projection and trusted
event payloads carry citations. The `:model_response` event describes the
response. A `:run_finished` event's optional `payload.citations` describes the
accepted output. Treat excerpts, file IDs, titles and URLs as application
content and use `ExAgent.Event.strip_content/1` for export outside that boundary.

## Cache stable prompt prefixes

`prompt_cache` lowers the cost of long instructions and growing tool histories
without changing what is sent:

```elixir
model = ExAgent.Models.ReqLLM.new(
  model: openrouter_spec,
  api_key: System.fetch_env!("OPENROUTER_API_KEY"),
  prompt_cache: [ttl: "5m"]
)
```

On OpenRouter it marks the last system message and the newest message with a
`cache_control` breakpoint, which Anthropic and Gemini routes use; `ttl` is
`"5m"` or `"1h"`. On the Anthropic API, `true` or `[ttl: "5m" | "1h"]` enables
ReqLLM's own Anthropic caching: breakpoints on the last tool, the last system
block and the newest message, so the policy, the tool list and the history up to
the previous turn are read from the cache. A prefix shorter than the model's
minimum is simply not cached. OpenAI caches long prefixes automatically, and
`prompt_cache: [key: "tenant:42"]` sends a stable `prompt_cache_key` to improve
hits. On OpenAI models from GPT-5.6 that support cache policy options, set
`ttl: "30m"` for implicit caching. Responses also accepts `ttl: "12h"`.
`Models.ReqLLM.new/1` raises `ArgumentError` for unavailable combinations
such as `"12h"` on OpenAI Chat Completions or a key on Anthropic. Cache
reads show up in `result.usage.details["cached_tokens"]` when the provider
reports them. A write at `"12h"` leaves the estimate partial when the stock
catalogue lacks its rate.
[OpenAI cache lifetimes](https://developers.openai.com/api/docs/guides/prompt-caching#cache-lifetime)

## Choose an OpenAI service tier

Set `service_tier: :flex` or `service_tier: :priority` on a direct OpenAI
adapter when the model and project allow it. Flex requires a compatible
request mapping for the model and API in the installed LLMDB catalogue.
`Models.ReqLLM.new/1` raises `ArgumentError` for an ineligible Flex selection.
Request preflight returns `%ExAgent.RequestError{reason: {:invalid_option, :service_tier}}`
if the adapter reaches it with that configuration. Use
`ExAgent.Message.Usage.service_tier(result.usage)` to read the returned
level. Stock prices with the returned level. If different rates apply
and the level is unknown, the cost remains partial. Store-backed runs save
the returned service tier when available.
[OpenAI Responses parameters](https://developers.openai.com/api/reference/resources/responses/methods/create)

### Flex with fallback to Standard

Use two adapters for the same model and endpoint. Their C7 bindings match, so
either can continue the same history. Disable same-candidate retries to try
Standard immediately on HTTP 429.

```elixir
alias ExAgent.Models.{Fallback, ReqLLM}

opts = [model: "openai:gpt-6-luna", api_key: System.fetch_env!("OPENAI_API_KEY")]
flex = ReqLLM.new([service_tier: :flex] ++ opts)
standard = ReqLLM.new([service_tier: :default] ++ opts)

model = Fallback.new(models: [flex, standard], max_retries: 0, retry_statuses: [429])
agent = ExAgent.new(model: model)
```

OpenAI bills only the successful Standard request when Flex returns
`429 Resource Unavailable` without processing the request. The fallback
matches the HTTP status, which also includes other kinds of 429.
ExAgent can still mark usage and cost coverage partial when the failed attempt
supplies no usage. Reserve for Standard rates when budgeting this pair.
[OpenAI Flex capacity errors](https://developers.openai.com/api/docs/guides/flex-processing#resource-unavailable-errors)

## Compact long conversations

Clear older tool results locally before paying for a summary. The editor keeps
the call, status and pairing in the request and replaces just the result
content with a short marker. Offloaded results retain their reference and byte
count. The canonical history still contains each original model-visible return.

```elixir
alias ExAgent.Compaction

edit = Compaction.capability(Compaction.ClearToolResults,
  threshold_tokens: 12_000,
  keep_recent: 3,
  exclude_tools: ["decisions"],
  keep_call_ids: ["baseline"]
)

agent = ExAgent.new(model: %ExAgent.Models.Test{}, capabilities: [edit])
{:ok, %{status: :succeeded}} = ExAgent.run(agent, "Start")
```

The trailing window counts successful and tool-error returns, including
individual calls in a parallel batch. The editor pins the complete prefix
through the last exchange with thinking, signatures or opaque continuation
data. The `[:exagent, :compaction, :stop]` event reports
`estimated_tokens_saved` using the built-in estimator. A zero means that the
projection saved no estimated tokens. Billing uses the separate usage ledger.

Use `capabilities: [edit, summary]` to summarize only if the edited projection
still exceeds the summary threshold. Configure `preserve_signed_prefix: true`
on Summary to retain the same provider boundary. Each strategy has its own
recent window. Durable Composition and Flow reject a request changed by compaction
before model IO with `{:unsupported, :composition_request_projection}`.

### Recovering from a provider context overflow

A provider can reject a request that passed the local size estimate. Match
`{:model_request_failed, %ExAgent.RequestError{reason: :context_overflow}}`
in the run error. The ReqLLM adapter recognizes the explicit context-length
code and qualified Anthropic, Gemini and OpenRouter input-window errors.
An unrelated invalid argument or an incomplete output has its own failure path.

Supply a compactor specifically for this rejection to permit one extra model
request per live run. This example clears eligible tool results, including
the most recent one. The original results remain available in history.

```elixir
agent = ExAgent.new(
  model: %ExAgent.Models.Test{},
  context_overflow: {ExAgent.Compaction.ClearToolResults, [threshold_tokens: 0, keep_recent: 0]}
)
```

For long text conversations, pass `{ExAgent.Compaction.Summary, opts}` with a
trusted `:summarize` callback, `threshold_tokens: 0` and a short recent window.
The retry works from the request already shaped by capabilities. It retains
tool selection, guardrail decisions, signed prefixes, the active prompt and
accepted steering batches. Later unsigned tool results remain eligible for
editing. The retry also preserves trailing plan and final-step reminders.
If the active user request cannot
be identified, or the projection saves zero estimated tokens, the original
error ends the run. A second overflow also ends the run. An enabled policy
handles this error directly, ahead of capability model-error recovery.

The retry stays in the same step. It acquires a new request ID, a scope
admission and a rate reservation for the smaller projection. Usage reports
on the rejected request contribute their available dimensions. Missing
dimensions and costs remain unknown. Strict budgets can therefore stop
recovery. Input and completed tool checks run once. The successful retry goes
through the usual response, tool and output checks. Later steps start from
canonical history and retain the run-wide limit of one recovery.

Fallback applies its configured per-candidate policy first. With the default
statuses, an HTTP 400 reaches the compactor immediately. If the group is
configured to route HTTP 400, another candidate can answer before compaction.
A rejection carrying only usage is eligible for that route. Its reported
dimensions contribute to the group total once. Gemini output includes
reported candidate and thinking tokens, with cache reads recorded separately.
An explicit provider total can settle the rejected leaf's TPM reservation
even when individual dimensions are missing. The smaller request uses the
group's ordinary candidate selection.

In streaming, the first text, thinking or tool-argument fragment commits that
request. A subsequent rejection preserves its partial output and ends the run.
A successful reprojection emits `:context_compacted` with the step,
`reason: :context_overflow` and estimated tokens saved. Every compaction
attempt emits `[:exagent, :compaction, :stop]` with its status and reason.

Frame3 rejects the configured policy with `{:unsupported, :context_overflow_recovery}`.
Composition and Flow return `{:unsupported, :composition_request_projection}`.
The root checks every declared step before opening or claiming the workflow,
including unselected branches. A dynamically loaded delegate is checked as
soon as its definition becomes available.

### Estimating and summarizing context

The default estimate includes message content, advertised tool definitions
and the JSON Schema supplied in native output mode. The schema stays in
the request even after older messages have been summarized. If you set
`:token_counter`, your function supplies the entire estimate.

`ExAgent.Compaction.capability(ExAgent.Compaction.Summary, opts)` builds a
validated capability that replaces older messages in the request
with a summary once the estimated size exceeds a threshold; the canonical history is unchanged. Each request is compacted again
from that history, so by default every step past the threshold calls your
summarizer and sends a different prefix. Add an `ExAgent.Compaction.Memo` to
reuse the previous summary instead:

```elixir
# In your supervision tree:
children =
  for name <- [MyApp.SpanishSummaryV1, MyApp.EnglishSummaryV1] do
    Supervisor.child_spec({ExAgent.Compaction.Memo, name: name, max_entries: 1024}, id: name)
  end

compaction =
  ExAgent.Compaction.capability(ExAgent.Compaction.Summary,
    threshold_tokens: 60_000,
    keep_recent: 8,
    summarize: &MyApp.Summaries.spanish/1,
    memo: MyApp.SpanishSummaryV1
  )
```

An unknown option, a missing `:summarize` or an invalid value raises
`ArgumentError` when the capability is built. A compaction failure is never
fatal: the request keeps its incoming projection, and
`[:exagent, :compaction, :stop]` reports `status: :error` with a bounded
diagnostic (`:compacted` and `:no_change` otherwise).

A custom compactor implements `compact(messages, opts, ctx)`, where `ctx` is
`%{deadline, params, run_id, step}`, and may implement `validate(opts)` so
`ExAgent.Compaction.capability/2` rejects bad options at construction. Its
output must be a valid projection of its input, or the request keeps the
input.

An agent with `:instructions` keeps those instructions and the first user
prompt in one message. On later turns, a summary of subsequent updates
appears after that first message. If imported history contains other
groups with both instructions and conversational content, the summarizer
only receives eligible messages between the nearest such groups on either
side of the active prompt. Material outside that interval stays verbatim
and may keep the request above the token threshold.

Use `keep_recent: {:turns, 1}` when the current prompt and the tool
results that follow it must reach the model in their original order. The
compactor can still summarize earlier work. For the two most recent user
turns, use `{:turns, 2}`. Each request containing a user part starts one
turn, even when that request has several user parts. A turn window can
exceed the provider's context limit during a long tool loop. Bound large
results with `ExAgent.Tool.OutputLimit` where appropriate.

Turn counting uses the incoming request projection. Place compaction before
`ExAgent.Tool.RepeatGuard` and other capabilities that insert user-level
messages, or their notes will also count as turns. The built-in skill
restorer runs after compaction when you use the agent's `:skills` option.

The memo accepts `:name` and `:max_entries`. Put
supervision settings such as `:id` and `:restart` in the second argument to
`Supervisor.child_spec/2`, as shown above for `:id`.

The memo reuses a summary while the messages it covered are still the earliest
eligible ones, with the same positions and content. If the summary plus newer
messages fits the threshold, the next request uses the cached text. If more
messages become eligible after those already summarized and the projection is
too large, the summarizer receives the previous summary followed by those messages.

A new user turn can release an earlier prompt whose subsequent tool results
were already summarized. For an over-threshold history, the summarizer then
receives all eligible originals in chronological order, even if the previous
projection would fit. This can increase summarizer calls and input tokens.

The memo key is derived from the first message. If the English agent uses the Spanish memo on the same
history, it can receive a Spanish summary without calling its own summarizer.
Pair each policy with its own memo, and use a fresh one when you change the
instructions, language or model. Each memo has its own entry limit. If the
store is unavailable, compaction calls the summarizer directly.

With a run deadline, built-in compaction waits at most the remaining time for
each memo read or write, up to five seconds. If that wait exhausts the
deadline, the main model request expires. Compaction checks the deadline
again before starting a summary. A token counter or summarizer already
running can finish later. A memo write sent before expiry can still populate
the cache when the memo process becomes available.

A two-argument summarizer receives the old messages and the effective run
deadline. The latter is an absolute monotonic timestamp in milliseconds on
the current node. It is `nil` for a run without a deadline and for a direct
call to `ExAgent.Compaction.Summary.compact/3` with `%{deadline: nil}`. The following callback gives
the summary model at most two seconds and reserves 100 ms for the main run.

```elixir
summarize = fn old_messages, deadline ->
  cutoff = System.monotonic_time(:millisecond) + 2_000
  cutoff = if deadline, do: min(cutoff, deadline - 100), else: cutoff

  case ExAgent.run(summarizer_agent, summarize_prompt.(old_messages), deadline: cutoff) do
    {:ok, %{output: text}} -> text
    {:error, reason} -> {:error, reason}
  end
end
```

Pass this function as `:summarize`. Giving the summary model the full
deadline can leave no time for the main request. For a client that takes a
relative timeout, compute `max(cutoff - System.monotonic_time(:millisecond), 0)`
before dispatch and skip the call when it reaches zero. The nested run has
its own execution scope, cancellation and usage accounting.

If the summarizer produces empty or whitespace-only text, the model receives
the incoming request projection for that turn. The memo keeps any earlier
valid summary. A live memo containing a blank entry recomputes it from the
original messages eligible for compaction. Return `{:no_change}` to skip
compaction deliberately. Leading and trailing whitespace in a nonblank
summary is preserved.

## Retry and fall back to another model

`ExAgent.Models.Fallback` retries transient provider failures and then tries
the next model:

```elixir
primary = ExAgent.Models.ReqLLM.new(Keyword.put(primary_options, :foreign_history, :portable))
backup = ExAgent.Models.ReqLLM.new(Keyword.put(backup_options, :foreign_history, :portable))

model = ExAgent.Models.Fallback.new(models: [primary, backup], max_retries: 2)
agent = ExAgent.new(model: model, tools: tools)
```

For an `LLMDB.Model` catalogue entry, first call
`{:ok, candidate} = ExAgent.Model.resolve(entry, options)` and put
`candidate` in the list. Fallback checks all candidates, including nested
groups, before trying the primary. Each custom model must implement
`request/4`, `model_name/1` and `system/1`. An adapter that only
serves streaming requests can implement `request/4` to return
`{:error, {:unsupported, :buffered}}`.

To disable retries on the same candidate for one agent, set `max_retries: 0`.

Only failures that returned no output are retried: HTTP 408, 429, 500, 502,
503, 504 and 529 by default (`:retry_statuses`). A gateway may still bill an
upstream attempt behind a 502 or 504. Connection failures and total timeouts
may already have been processed and billed, so they need
`retry_transport: true`. Backoff is exponential with jitter. Each ReqLLM
attempt uses `ModelSettings.timeout` or inherits the candidate's receive
timeout. The run `deadline` bounds all attempts together and caps each receive
timeout at the remaining time. Once the deadline expires, Fallback stops
checking candidates, including those inside a nested group. A compatibility
check already in progress can finish. If a previous attempt returned a
provider error, you receive that error and its reported state. With no
dispatched error you receive a total timeout. A stream can retry when its
first **model** event is an eligible error. A cumulative `:usage` event
commits the stream, even if the caller saw no text deltas. A subsequent
503 ends the stream with the reported usage and avoids another potentially
billable attempt. With `retry_transport: true`, an eligible transport
failure before the first event can also retry.

In streaming mode, the ReqLLM adapter exposes a direct HTTP error's status
and its `Retry-After` delay when available. A 429 asking for 60 seconds
exceeds the default `max_backoff_ms` of 8,000. In that case Fallback tries
the next candidate immediately or returns the error if none remains. If
the wait fits both the ceiling and the run deadline, the same candidate
waits for the larger of the provider delay and its local backoff. Custom
models can supply the same minimum via `RequestError.retry_after_ms`.
Provider logs and native telemetry use their own privacy settings.
[ReqLLM logs and native telemetry](observability.md#reqllm-logs-and-native-telemetry)

Even without a provider hint, a local backoff that would use up the deadline
skips the remaining retries on that candidate. If time remains, Fallback can
send a billable request to the next configured model. With no backup, the
caller receives the original error immediately.

With stock ReqLLM 1.31, the buffered OpenAI chat path can return HTTP 429
without exposing the provider's `Retry-After` header to ExAgent. Fallback's
local backoff can therefore expire before the provider's requested wait. To
avoid another attempt on that candidate, set `max_retries: 0`. Fallback can
still try the next candidate on an eligible error. Choose models with
independent quotas if you use backups to handle rate limits. To return 429
directly to your application, remove 429 from `retry_statuses`.

A retried request is still one admitted request: `request_limit` and
`result.request_count` count model requests, not HTTP attempts. Each retry
decision emits `[:exagent, :model, :retry]` telemetry. Fallback checks the
remaining deadline after the retry wait and again after the candidate's
history validation. The event's `delay_ms` is the scheduled wait in milliseconds.
Synchronous handlers consume part or all of that wait. If the deadline
passes during a handler, Fallback returns the last provider error as soon
as the handler finishes. A deadline that expires before the first dispatch
produces a request error with reason `{:timeout, :total}`.

If a dispatched candidate fails without reporting usage, a later success
leaves `result.usage_status` as `:partial` and the full cost unknown. This
includes successes that follow a 429 or 503. Strict token and cost limits
can stop the run before tools execute. A candidate skipped by preflight
adds no unknown usage.

If a later attempt fails with a partial response, its token counts and any
reported cost subtotal are still available in `RequestError.partial_response.usage`.
An earlier attempt with unreported usage makes the group's total cost unknown.
An estimator that prices the sample receives that partial coverage too.

When one Fallback is a candidate of another, each outer retry restarts the
inner Fallback at its first eligible candidate. Each candidate in that inner
list can receive up to `(outer.max_retries + 1) × (inner.max_retries + 1)`
attempts per admitted request. Set `max_retries: 0` on the outer Fallback
to try each group once and let the inner policies handle retries.
A terminal preflight error in an inner group stops the entire request. This
holds even when the error carries a status such as 503.

When a candidate reports updated state in `RequestError.model`, later attempts
use that state. After any retry delay, Fallback checks the updated state's
optional continuation preflight before sending the history again. A mismatch
skips the remaining retries on this candidate. If no compatible backup is
left, the caller receives the earlier provider error and its retry hint.
A terminal preflight error stops the request. An error returned by Fallback
may carry the updated group in that field, so a Server can keep its backups
for the next turn.

For a buffered success, a candidate must return a `Message.Response` and a
model struct. A malformed return ends the request with
`:invalid_model_result` before ExAgent uses the response or state.
Retry policies apply to eligible provider errors.

For C7 with ReqLLM candidates, pass
`model_codec: ExAgent.Models.Fallback.codec(ExAgent.Models.ReqLLM.codec())`.
For a mixed tree, pass a function that selects the codec for each leaf.
Every selected codec needs `dump/1` and `load/2`, including an unused backup.
An incomplete codec fails before persisting with
`{:model_state_not_persistable, leaf_module}`.
Stateful leaves must store their state, such as a TestModel script index.
Keep the same versioned definition and ordered tree on restore.

During a run, a two-argument `estimate_cost` callback receives the
`Fallback` struct and token usage. Neither identifies the candidate that
answered. For a conservative flat-rate estimate, take the highest input
rate and the highest output rate separately across all candidates. For
example, with illustrative rates in cents per 1,000 tokens:

```elixir
# Primary charges 1 for input and 5 for output. Backup charges 4 and 2.
estimate = ExAgent.CostGuard.estimator(%{
  input_per_1k_cents: max(1, 4),
  output_per_1k_cents: max(5, 2)
})
ExAgent.run(agent, "Hello!", estimate_cost: estimate)
```

Switching models mid-conversation sends one model's responses to another.
`Models.ReqLLM` rejects that by default. With `foreign_history: :portable` it
sends history it cannot replay natively (another model's responses, or its
own from another route or reasoning mode) as plain text and tool calls,
without their reasoning, signatures or provider metadata, instead of
rejecting it. Tool calls keep ExAgent's argument codec, so tool history stays
exact. A conversation that only uses one model and route is sent exactly as
before. Fallback skips a candidate whose optional preflight reports a
history from another target, routing or mode
(`{:continuation_mismatch, :target | :routing | :mode}`), without IO or retry
telemetry. A persisted backup conversation can therefore continue with that
compatible model. Any other preflight error
ends the request before dispatch. If all remaining candidates are skipped after
a dispatched request fails, Fallback returns the last provider error with its
status and retry delay. If every candidate reports a mismatch before dispatch,
Fallback returns the first mismatch.

For persisted continuations, each candidate must implement
`c:ExAgent.Model.validate_resume/4`, including candidates in nested fallbacks.
Before opening or claiming the record, Fallback checks callback presence and
the capabilities of the whole group. Every leaf must support the offered tools,
native output when requested, and any image tool results offered or already
in history. Direct buffered and streaming requests enforce the same profile.
On resume, an unchanged static binding still requires these checks. For
example, adding a text-only Bedrock backup prevents an approved tool batch
from executing and leaves the approval ready for a compatible group.
History selection then runs candidate preflights in order and stops at the
first acceptance or terminal error. Ordinary fallbacks can use adapters
without a continuation preflight callback.

### Report the answering route

An adapter can include a `model_name` in each accepted response. Map it to a
configured route only when that name is unique across the candidate leaves.
Use a host label and the pair `{Model.system(model), Model.model_name(model)}`
in your route inventory. The pair can distinguish two providers with the
same model ID. Multiple endpoints for one provider and model need their own
labels.

```elixir
alias ExAgent.{Message.Response, Model}

routes = [{"primary", primary}, {"backup", backup}]
by_name = Enum.group_by(routes, fn {_, model} -> Model.model_name(model) end)

answers =
  for %Response{model_name: name} <- result.new_messages do
    case by_name[name] do
      [{route, model}] -> %{route: route, provider: Model.system(model), model: name}
      _ -> %{route: :unknown, model: name}
    end
  end

%{
  answers: answers,
  total_cents: result.cost_cents,
  known_subtotal_cents: result.usage.accounting["cost"]["subtotal_cents"]
}
```

For shared model names, record a host route label where the adapter or
transport observes the actual attempt. Join that receipt to your report.
Keep the route unknown when the evidence is missing. The run totals can
include failed attempts and children, so an answering route gives no
per-route bill.

## Share a provider quota across runs

Add a named limiter to the host application's supervision tree. Point each
agent sharing an upstream quota at that name. For an offline example:

```elixir
children = [
  {ExAgent.RateLimiter,
   name: MyApp.ModelQuota,
   limits: %{"test" => [rpm: 60, tpm: 100_000, concurrency: 4]}}
]
{:ok, _supervisor} = Supervisor.start_link(children, strategy: :one_for_one)

agent = ExAgent.new(model: "test", rate_limiter: MyApp.ModelQuota,
                    model_settings: [max_tokens: 512])
{:ok, result} = ExAgent.run(agent, "Hello")
```

Use the string returned by `Model.system/1` as the provider key. For separate
per-model quotas, use `{provider, model_name}` pairs for that provider.
The constructor rejects mixing the two granularities for the same provider.
Unconfigured keys pass through. Delegated runs inherit the parent's limiter.
Separate root agents, Jobs, Conversations, Eval targets and workflow branches
share capacity when their definitions reference the same name.

RPM and TPM cover a rolling minute from dispatch. Expirations round up to
whole seconds. TPM reserves the estimated input (messages, advertised tools
and native output schema) plus `max_tokens`. The input heuristic uses roughly
four encoded bytes per token. If the request has no output cap, the limiter
uses the key's `:default_output_tokens` estimate (4096 by default). A complete
terminal input/output report replaces that reservation in either direction.
Missing or partial usage leaves it charged until expiry. Quota estimates are
independent of the run's usage and cost ledger.

The input estimate includes native replay of reasoning, including encrypted
Responses items and Anthropic redacted blocks. Visible copies of those blocks
do not add to the estimate. Foreign portable history can send less content.

Attempts queue FIFO per key. A 429 or 503 carrying a delay postpones new
admissions for the key. On Google, the adapter also reads a typed
`google.rpc.RetryInfo.retryDelay` from the bounded error details and uses the
longer hint when both it and `Retry-After` are valid. Fallback observes the
selected leaf's quota for every retry and backup. It waits for the first
compatible candidate in selection order. By default a quota refusal ends
selection.

### Fall back after a confirmed quota refusal

```elixir
model =
  ExAgent.Models.Fallback.new(
    models: [primary, backup],
    fallback_on_quota_denial: true
  )

agent = ExAgent.new(model: model, rate_limiter: MyApp.ModelQuota)
deadline = System.monotonic_time(:millisecond) + 5_000
ExAgent.run(agent, "Summarize the report.", deadline: deadline)
```

Assign independent quota keys to the candidates. Buffered and streamed
requests skip remaining retries on a leaf when the limiter confirms a
refusal. The option applies throughout the group's subtree. A local queue
continues to serve its waiters in order. Opted-in leaves request immediate
capacity, with or without `deadline:`. The example uses a deadline to bound
the run and its quota acknowledgements. A lost acknowledgement, unavailable
limiter or expired deadline ends selection.

If all compatible leaves refuse before a dispatch, the run returns
`{:rate_limited, key, wait}` for the shortest finite delay. When all waits
are nonnumeric, the order is `:queue_full`, `:unknown`, then `:infinity`.
If a provider attempt already failed and the rest are refused or
incompatible, the run keeps the last provider error and its usage evidence.
Refused leaves consume no permit and add no unknown model usage. The
first granted permit still precedes the logical request and C7 intent. An
eligible durable Job can defer an initial all-leaf refusal with a
schedulable wait. An unknown wait leaves the claim for host recovery.

### Quota errors and deadlines

A known quota delay that cannot fit the run deadline gives
`{:rate_limited, key, wait_ms}` immediately. A request larger than the entire
TPM budget gives `:infinity`. A full queue gives `:queue_full`. The
`:max_queue` child option defaults to 1024 waiting callers per key.
Immediate local admission returns `:unknown` if blocked by running
attempts or queued callers without a known delay.
A configured limiter that is down gives `:rate_limiter_unavailable`.

Reservation, authorization and terminal settlement share the remaining run
deadline. If a queue wait or quota reply misses it, `RunError.reason` is
`:deadline_exceeded`. This is the run deadline passed through Server, Session,
Composition, Flow or a background agent's options. It can be tightened by a
parent scope or a continuation lease. Refusal before the first intent adds no
model request or cost.

A delay above 4,294,967,295 ms cannot fit a VM timer. The limiter rejects
new and queued callers immediately with `{:rate_limited, key, :infinity}`.
After the provider confirms that calls can resume, clear that key's cooldown
with `ExAgent.RateLimiter.reset_cooldown(MyApp.ModelQuota, "test")`. Other
keys, rolling usage and concurrency reservations keep their current values.
Pass `timeout:` to bound the reset acknowledgement in milliseconds
(default 5,000). If the limiter is absent you receive
`{:error, :rate_limiter_unavailable}`. A lost acknowledgement returns
`{:error, :result_unconfirmed}`. The dispatched reset may still take effect.

Unused permits expire at the run deadline. The limiter also monitors their
owners for cleanup. A durable run writes its first model intent after the
quota authorization reply. Dispatch checks the deadline again after the
durable acknowledgement. If settlement times out, the limiter still applies
the terminal report when it processes it. Observed usage stays in the run's
partial result. A complete provider reply is diagnostic in
`partial.pending_response`. An incomplete terminal keeps its own reason.
An open durable intent requires reconciliation before resuming.

A granted local permit survives a limiter restart. Resume uses the host's
current limiter, and a local restart resets quota history and cooldowns.

### Share a provider quota across replicas

Set `shared:` on the supervised limiter. The PostgreSQL adapter uses the
host's Ecto Repo. Install its [quota schema](migration.md#share-provider-quotas-in-postgresql)
and start the Repo, Registry and supervisor before accepting requests.
Use the same database, scope, keys and limits in every participating replica.
A scope identifies one provider account or a host-defined quota partition.

```elixir
alias ExAgent.RateLimiter
alias ExAgent.RateLimiter.Postgres

account = "provider-account-1"
name = {:via, Registry, {MyApp.TenantQuotas, account}}
handle = Postgres.new(MyApp.Repo, scope: account)

{:ok, _limiter} =
  DynamicSupervisor.start_child(
    MyApp.TenantQuotaSupervisor,
    {RateLimiter,
     name: name,
     limits: %{"test" => [rpm: 60, tpm: 100_000, concurrency: 4]},
     shared: [adapter: {Postgres, handle}, lease_ms: 120_000, timeout: 5_000]}
  )

agent = ExAgent.new(model: "test", rate_limiter: name, model_settings: [max_tokens: 512])
{:ok, result} = ExAgent.run(agent, "Hello")
```

Shared admission returns a quota refusal immediately. `{:rate_limited, key,
wait_ms}` gives a retry hint based on the committed state. A terminal can free
concurrency sooner. `:infinity` covers estimates above the entire TPM budget
and cooldowns that require a reset. Use `RateLimiter.reset_cooldown/3` on any
replica to clear the shared cooldown. Other quota charges stay in effect.

`:lease_ms` caps the model attempt and is shortened by the remaining run
deadline. `:timeout` caps backend operations and is also limited by the time
left on the permit. Both options use positive milliseconds. Fallback obtains
a fresh permit for each physical attempt. The first acquire must commit and
acknowledge before the run counts a model request or writes its first C7
intent. An unacknowledged acquire returns `:rate_limiter_unavailable`, or
`:deadline_exceeded` if the attempt's deadline elapsed. Only acknowledged
attempts reach the provider. Resume follows the usual C7 recovery rules.

A confirmed quota schema problem returns
`{:rate_limiter_migration_required, 1}` in `RunError.reason` or
`RateLimiter.reset_cooldown/3`. The adapter checks the same tables, columns
and indexes as Doctor, including the `settled` column's default and nullability.
Apply quota migration 1 on the Repo's search path to install or repair the
schema. Lost usage counts can hold TPM until live charges expire.
A reset with an ambiguous acknowledgement still returns `:result_unconfirmed`.
[Quota migration](migration.md#share-provider-quotas-in-postgresql) ·
[Installation diagnostics](troubleshooting.md#inspect-an-installation)

PostgreSQL releases unsettled concurrency when the lease expires. The RPM
charge and the token estimate then last one more minute. An acknowledged
terminal frees concurrency immediately and caps the remaining charge at
one minute from settlement. A confirmed unused permit drops its charge.
The first settlement wins and records the reported total and its quality.
An unknown total keeps the estimate. The run's usage ledger is separate
from quota accounting. If the model attempt returns a terminal and its
settlement fails or times out before the permit deadline, the limiter retries
in the background with the same attempt ID and outcome. Backoff starts
at 25 ms and caps at 1 second. Retries stop on
acknowledgement or when the next retry cannot fit before the permit deadline.
If the deadline passes before the initial settlement is acknowledged,
the run retains observed usage and makes one final background report
within the backend timeout.
[Retry metrics](observability.md#livedashboard-and-telemetry-metrics-reporters)

Schedule `Postgres.cleanup_expired(MyApp.Repo, 500)` on the host to reclaim
expired attempts and cooldowns in batches. Changing a limiter's local name
or restarting its process preserves quota for the same database scope.
A provider may continue processing after the host stops waiting. Only calls
using this quota count toward its reservations. Custom backends implement
`ExAgent.RateLimiter.Adapter`.

### Allocate a limiter per tenant

Start a unique Registry and a DynamicSupervisor once per node. Use the tenant
ID from the host's authenticated context as the Registry key. Each tenant
gets a separate limiter and can use the same provider keys.

```elixir
children = [
  {Registry, keys: :unique, name: MyApp.TenantQuotas},
  {DynamicSupervisor, strategy: :one_for_one, name: MyApp.TenantQuotaSupervisor}
]
{:ok, _supervisor} = Supervisor.start_link(children, strategy: :one_for_one)

tenant_id = "team-42"
name = {:via, Registry, {MyApp.TenantQuotas, tenant_id}}

{:ok, limiter} =
  DynamicSupervisor.start_child(
    MyApp.TenantQuotaSupervisor,
    {ExAgent.RateLimiter, name: name, limits: %{"test" => [rpm: 60, concurrency: 4]}}
  )

agent = ExAgent.new(model: "test", rate_limiter: name)
{:ok, result} = ExAgent.run(agent, "Hello")
```

Pass the same name to `RateLimiter.reset_cooldown/2`. A registered atom or
via name resolves the current instance. Agent definitions and cooldown resets
also accept a local PID, which addresses that instance. Missing references
return `:rate_limiter_unavailable`. Retire the child with
`DynamicSupervisor.terminate_child(MyApp.TenantQuotaSupervisor, limiter)`.
Use a stable registered name for persisted handoffs that must reopen after
process replacement.

### Offline limiter measurements

On an Intel Core Ultra 9 275HX with four BEAM schedulers, three interleaved
pairs on Elixir 1.20 and OTP 29 measured 10,000 owners and two saturated
queues. These are medians of the three samples for each revision. The prior
November 26 run measured reservation p50 / p95 of 8 / 72 µs, 33.8 MB of VM
memory for the held permits and 251 ms to reclaim them after owner death.

| Workload | Before indexing | With indexes and a shared deadline timer |
|---|---:|---:|
| 10,000 permits, reserve p50 / p95 | 16 / 119 µs | 9 / 78 µs |
| 10,000 permits, VM memory and limiter reductions during setup | 33.7 MB and 3.70 M | 32.7 MB and 2.71 M |
| Cleanup after 10,000 owners die, elapsed and limiter reductions | 319 ms and 50.76 M | 25 ms and 0.94 M |
| Fill 256 / 1,024 waiters, limiter reductions | 0.46 / 6.65 M | 0.078 / 0.327 M |
| Cancel 256 / 1,024 waiters on owner death, limiter reductions | 0.60 / 9.20 M | 0.041 / 0.171 M |

All 5,000 dispatched attempts remained charged after owner death. In a
separate expiry case, both revisions released all 256 unused permits by
100 ms after their deadline while the owners were still alive.

The wave 22 PostgreSQL baseline used 200 runs with a 10 ms scripted model,
32 connections and PostgreSQL 17.4 on loopback. Each figure is the median
across three passes.

| Quota workload | Acquire p50 / p95 | Settle p50 / p95 |
|---|---:|---:|
| Two pools, one bucket | 215.6 / 377.0 ms | 229.9 / 357.9 ms |
| Four pools, one bucket | 209.2 / 369.4 ms | 220.7 / 353.7 ms |
| Four pools, separate accounts | 49.0 / 77.1 ms | 41.3 / 64.9 ms |

One hot bucket had up to 31 waiting locks. In a separate release probe,
the background acknowledgement took 6.3 / 12.4 ms at p50 / p95.
A simulated lost settlement acknowledgement was confirmed on retry in 27.6 ms.

A three-pass rerun of the four-pool hot bucket measured acquire p95 at
360.1 ms before combining occupancy and insert, and 301.1 ms afterwards.
The 400 lock statements accumulated 14.79 / 12.58 s of SQL time.
Both builds peaked at 31 waiting locks.

## Bound requests and tool calls

```elixir
agent = ExAgent.new(
  model: "test",
  usage_limits: %ExAgent.UsageLimits{request_limit: 3, tool_calls_limit: 2}
)
{:ok, result} = ExAgent.run(agent, "Hello!")
result.request_count
# => 1
```

Set a default with `ExAgent.new(usage_limits: limits, ...)`. Pass a
`%ExAgent.UsageLimits{}` as `usage_limits:` to tighten a single invocation of
`ExAgent.run/3`, `run_stream/3`, `resume/3` or `resume_stream/3`, or a Server
turn. Each threshold uses the smallest configured value. Strict accounting
applies when any policy requires it. A resume also applies the saved C7
limits. Invalid limits raise `ArgumentError` at the call boundary.

Request and tool counters are host observations. ExAgent checks the whole
tool-call batch before execution. If the model requests two tools and only
one call remains, both returns in the partial history have status
`:not_executed` and neither tool runs. Scoped child runs inherit ancestor authority and budgets;
a child cannot enlarge the parent's allowance. Parent usage is inclusive of its
children, so adding every span's totals would count delegated work twice.
In ordinary runs, ExAgent checks the reserved batch against the latest accounted
usage after resolving permissions for each tool. A call blocked by this check
is `:not_executed` and still counts toward the reservation. Tools already
dispatched can finish. With strict accounting, another request in flight can
leave required usage or cost temporarily unavailable and block a waiting tool.

ExAgent also rechecks shared token and cost limits after model request
admission, just before dispatch. A request blocked at this check still counts
toward `request_limit` and leaves its usage unknown. The check uses the
usage recorded at that instant. Another model request can report usage between
the check and the send. A durable intent already acknowledged by the store
can remain without an outcome and require recovery, as when a deadline expires
after the acknowledgement.

Advisor uses the shared scope in ordinary runs. A durable Advisor consultation
would run separately, so it returns an unavailable note before model IO if
any ancestor has a model request, token, cost or model concurrency limit.
Use a continuation-aware delegation for a consultation that must share those
budgets. An allowed separate consultation inherits the scope's deadline.

With token or cost thresholds, `accounting: :estimated` requires a finite
`request_limit` in the same scope or an ancestor. It can use a qualified
upstream cost estimate when you omit `estimate_cost`. If a model reports a
partial price, its known subtotal in cents counts toward the threshold.
Read it from `result.usage.accounting["cost"]["subtotal_cents"]`; the full
`result.cost_cents` stays `nil` while any price is missing. An explicit
estimator can also price partial usage when both token subtotals are
available. Its estimate goes into the same subtotal. When the token counts
are complete but a rate is missing, return `{:partial, cents}` for the
portion you can price. For example, at 1,000 cents per thousand input tokens,
eight input tokens cost eight cents. With two output tokens at an unknown
rate, `CostGuard.estimator/1` returns `{:partial, 8.0}`. An estimated cap
of eight cents stops the run before tools. A strict cost cap rejects the
incomplete price with `:cost_unknown`.

When loading a flat tariff from configuration, pass the two supported atom
keys, `:input_per_1k_cents` and `:output_per_1k_cents`, in cents per thousand
tokens. Either key can be omitted. If you read a larger catalog row, select
the rate fields and convert their units. For a JSON row, map the supported
string keys explicitly. An unrecognized key in the tariff raises
`ArgumentError` when you build the estimator.

If your host makes its own pre-request check, pass the quote for all usage
so far to `UsageLimits.check_before_request(limits, usage, admitted, quote)`.
With those eight cents of known charges, `{:partial, 8.0}` is below an
estimated cap of nine. An exhausted request limit still blocks the next
request. A numeric quote represents the full accumulated price. The flat
estimator tags its quote as partial when either token count is marked partial.
Pass the whole `result.usage` value when recalculating so it can read those
markers. A count marked unavailable yields `:unknown` even if the history
retains a number. This includes histories saved before accounting metadata was
recorded. A host with independently verified totals can supply a fresh
`ExAgent.Message.Usage` with those counts. The helper only checks the supplied
snapshot. A run reserves requests through its execution scope.

When a model returns usage imported from a history that predates accounting
metadata, the run retains those token counts in its aggregate. For example,
8 reported input tokens followed by 400 with unknown coverage produce 408
with partial coverage. An estimated input limit of 50 can therefore stop
the next tool or request. A strict input limit requires reported coverage.
For a measured subtotal, sum the original per-response counts for that
dimension with `"available"` or `"partial"` coverage. A previously aggregated
number alone cannot tell you how many tokens came from the old history.

Composition and Flow check the recorded subtotal before preparing successors,
including a Composition input mapper. Admission and dispatch can still stop a
request if another operation reports usage after preparation.

When a model stream fails without another usage report, the budget keeps
the last metered subtotal with partial coverage. Usage supplied explicitly
in `RequestError.partial_response` is still recorded.

Within one model request, successive stream usage reports are cumulative.
For example, suppose a report supplies eight input tokens and two output
tokens. If the next report supplies only an output count of 40, the estimator
receives eight input tokens with partial coverage and the updated 40 output
tokens. At one cent per token the subtotal is 48 cents. An estimated cap of
20 cents stops the tool before execution. A report that supplies zero for
a direction replaces its previous count. A report without either count
preserves the previous host estimate.

An independent `ExAgent.run/3` inside a tool has its own request counter and
budget. To count a helper's requests and cost toward the parent's limits, use
`Coordination.delegation_tool/2` or pass the current context to `ExAgent.run_child/4`.
See [Coordination](coordination.md).

Every new `%UsageLimits{}` defaults to `accounting: :strict`. When tightening
an estimated policy, include `accounting: :estimated` in the additional
struct, even for request-only limits. Any strict ancestor still applies.
Strict accounting can run without a request limit when the model reports
sufficient usage. A strict monetary budget also requires an explicit cost
estimator. Consult the quality and status fields before interpreting a
subtotal. In-flight requests can exceed a threshold, and the provider's
invoice can differ from the estimate. See `ExAgent.UsageLimits` and
`ExAgent.CostGuard`.

## Reserve a shared spend budget

Attach an `ExAgent.UsageLimits.Budget` to the agent definition with the
candidate `:spend_budget` option.
Choose the tenant in the host after authorization. The account can serve
multiple agent definitions, conversations and background Jobs. An execution
scope passes the budget to its descendants, Judge and Advisor consultations,
and classifier guards and tools. Each classifier inference reserves before
dispatch. A successful qualified price settles the hold. Failed attempts
keep their reservation or raise it to a known subtotal.

Apply unified ExAgent migration version 1 on the Repo and search path shared by the
replicas. [Migration](migration.md#upgrade-postgresql-and-roll-out-a-store-format-level)

```elixir
alias ExAgent.UsageLimits.Budget
alias ExAgent.UsageLimits.Budget.Postgres

account =
  Postgres.new(MyApp.BudgetRepo,
    scope: tenant_id,
    limit_cents: 250,
    window_ms: 86_400_000
  )

budget = Budget.new(adapter: {Postgres, account}, reservation_cents: 2)
agent = ExAgent.new(model: model, spend_budget: budget)
```

That account admits against 250 cents per UTC day. Each attempt initially
holds two cents. Fallback candidates and retries acquire their own holds.
Every replica uses the same ceiling and window for a given scope. Use the
same account from trusted definitions when restoring a C7 run. Replayed
model responses bypass reservation.

Full qualified cost replaces the hold, including a measured zero. A subtotal
can raise the hold. With no qualified final price, the hold carries forward
until you reconcile it. Use `Postgres.pending(account)` to read a bounded
page of pending IDs, their request or tool-call IDs and `held_cents`.
After verifying billing, call `Budget.reconcile(budget, id, billed_cents)`. An authorized operator
can use zero for a confirmed no-charge outcome. Retrying the same settlement
is idempotent. The database retains closed receipts for this purpose.

An account refusal returns `{:usage_limit_exceeded, :budget_cents, {:retry_after_ms, wait}}` with the
renewal delay in milliseconds or a category. `:unknown` means outstanding
holds prevent a reliable renewal estimate. `:infinity` means the quote
exceeds the ceiling. If the backend's receipt is missing, the run returns
`{:accounting_unavailable, "cost", :budget_unavailable}` and any committed hold remains. A first model refusal
adds no model effect or request count. A Job with a certified effect-free
preparation and finite delay records `Job.retry_at`.

Change an existing account's ceiling with
`{:ok, account} = Postgres.update_limits(account, limit_cents: 400)`.
The host authorizes the change. The active window, settled charges and
pending holds carry over. A reduced ceiling can refuse new reservations
until charges or holds clear. Rebuild the budget handles on each replica
with the active limits. Stale handles receive
`{:error, :spend_budget_policy_mismatch}` on reservation and can settle
their earlier holds. The update compares the previous policy in the handle
and accepts a repeat that requests the already active ceiling.

A full estimate may differ from the invoice, and an attempt can cost more
than its quote. Set the quote for the amount you intend to reserve.
Use `usage_limits:` for retrospective execution-tree thresholds.

For a development chat on `%ExAgent.Models.Test{}`, set
`usage: ExAgent.Message.Usage.with_estimated_cost(nil, 1)` for generated
replies or attach that `%Usage{}` to each explicit scripted response.
A complete one-cent estimate settles a two-cent reservation with
`charged_cents: 1` and `held_cents: 0` on a fresh account after one request.
The default unknown usage leaves the reservation held.
[TestModel settlement example](testing.md#settle-a-development-budget)

### Read the spend ledger

Call `Budget.balance(budget, [])` to read the current window from PostgreSQL
or `ExAgent.UsageLimits.Budget.ETS`. The result includes `window_start` in Unix
milliseconds, `limit_cents`, `charged_cents`, `held_cents` and `partial?`.
Pending holds carry over from earlier windows. While they remain, a known
charge is a subtotal. The charge is `nil` when no positive subtotal is known.
The read uses a committed snapshot without the admission lock.

Call `Postgres.statement(account, limit: 50)` to read receipt IDs, amounts
and attribution for the authorized account. The page returns `:items` and
`:cursor`. Pass a non-nil cursor as `:after`. Each page reflects the rows
committed at read time. An open receipt has `charged_cents: nil`. Labels can include
`model`, requested `tier`, host agent name and operation `kind`. The
runtime omits missing or invalid labels and values over 64 UTF-8 bytes.

Configure `thresholds: [80, 100]` on each account handle to receive the
candidate `[:exagent, :usage_limits, :budget, :threshold]` Telemetry event when
settled charges reach those percentages of the ceiling. The comparison
uses the charged receipt's window and the ceiling active at observation.
Each account claims a threshold once per window, including across
PostgreSQL replicas. Telemetry delivery is best effort. Use the
`[:exagent, :usage_limits, :budget, :settlement]` event to observe charged cents,
known subtotals and coverage. See `ExAgent.Telemetry`.

#### Isolate budget database connections

Give the spend ledger a separate supervised Ecto Repo with its own small
pool when the same database handles busy C7 Stores. Point the Budget Repo
at the search path where you installed the ledger. Reserve and any settlement
that increases a hold serialize per account. A final charge within its hold
locks only the receipt row. Set the pool size per replica to bound the
number of Budget operations using database connections while they wait.

In a PostgreSQL 17.4 loopback test with 256 concurrent synthetic model
attempts and a pool of 32, p95 reserve plus settle fell from 405 ms to
218 ms. The probe recorded one advisory lock per attempt for prices within
their holds. A dedicated four-connection budget pool limited sampled
advisory waiters to four and recorded 234 ms p95. With concurrent C7
resumes, p95 for the full turn was 2.50 s before the change, 2.60 s with
the shared pool and 2.65 s with separate pools. All 256 turns finished
in each arm. The test used simulated model latency and a 1,000 ms DB pool
queue target.

### Price media and tools

Pass `:spend_budget` to a direct `ExAgent.Media` operation. Media tools use
the enclosing run's account when present. The default quote applies to
each provider call. With `:price_per_unit_cents`, ExAgent prices available
measurements using the following units.

| Media operation | Unit |
|---|---|
| Transcription | Audio input millisecond |
| Speech | Input grapheme |
| Image generation | Output image |
| OCR | Output page |

When the unit is unavailable, the operation relies on any qualified stock
price. A stock response can settle a qualified price even if the decoded
result exceeds its output size limit. A request without a complete price
keeps the quote until reconciliation.

Give a separately billed tool a positive `:reservation_cents`. The run
reserves it after authorization and before dispatch. Return a complete
estimate or a known subtotal with `Message.Usage.with_estimated_cost/2`.
A fixed fee can be returned after the callable confirms the charge.

```elixir
ExAgent.Tool.new(
  name: "paid_lookup",
  reservation_cents: 0.5,
  call: fn _ctx, args ->
    case MyApp.lookup(args) do
      {:ok, value, billed_cents} ->
        {:ok, value, ExAgent.Message.Usage.with_estimated_cost(nil, billed_cents)}

      {:unconfirmed, reason} ->
        {:unknown, reason}
    end
  end
)
```

Use each quote for one charge. A tool that already bills an inner Media or
child agent call should declare a tool quote only for an additional fee.

## Track spend by tenant

Logical requests, model attempts, run results, Jobs and terminal events use
the same coverage rules. Use `:complete` for full input and output counts
with no dimension marked partial, `:partial` for a known subtotal and
`:unknown` when no qualified counts are available. A reported zero counts as a
measurement. Read the available dimensions and their quality from
`usage.accounting`. An unknown usage projection carries no reported token
quality. A cost estimate can be known even when token counts are unavailable.

Authorize the tenant and conversation in the host. Use a stable Server
`:namespace` and keep the budget in a database shared by the HTTP replicas.
Record each root `:run_finished` once, keyed by tenant, conversation and
`event.run_id`. Read `event.payload.cost_cents`, `cost_status`,
`usage_status` and `usage.accounting` from that result. For a resumed run,
the final includes earlier attempts. A pause is an interim observation.
Read terminal failure and cancellation accounting from `payload.partial`
when present. Confirm durable terminals and reconcile gaps against the
persisted run or the original receipt. For durable background work, read the
same usage and cost fields from `Jobs.Durable.status/2` and key those rows
by job ID.

For `cost_status: :unknown` store a null full price. Keep any known
`usage.accounting["cost"]["subtotal_cents"]` as a subtotal and mark the
remainder unknown. A lost model request may have been billed. Keep its
reserve until the provider's ledger or other evidence settles it, or use the
tenant's explicit policy for writing off an unknown amount. Telemetry can
help locate the attempt. The `:namespace` metadata is intended for
correlation, and the standard metric tags exclude tenant IDs.

At HTTP admission, look up or create a reservation for the logical turn in
one transaction, using the same admission key on retries. Refuse new work
when the balance cannot fund the reservation or the tenant's policy holds
unreconciled spend. After reserving, pass the reserved amount as a per-turn cap.

```elixir
limits = %ExAgent.UsageLimits{
  accounting: :estimated,
  request_limit: 4,
  max_budget_cents: reservation.cents
}

ExAgent.Server.send_message(server, prompt,
  idempotency_key: key,
  usage_limits: limits,
  estimate_cost: pricing
)
```

Reuse the recorded reservation, cap and pricing policy on a same-key retry.
Use a stable same-key estimator term, or configure pricing upstream and
omit the option. Read the original receipt if admission is unconfirmed.
Close or release the reserve only after the turn's disposition is known.
The smaller limit wins when combining with the agent's limits, and strict
accounting wins when both policies are present. C7 retains the turn's
original cap across pauses. Request and cost limits are retrospective:
an admitted request can exceed the reserved amount. Size reservations
and model output limits with this in mind. You can read an individual
conversation's accumulated usage with `Server.usage/2`.

### Qualify usage in an adapter

If the adapter has plain counts, leave `accounting: nil` and use `nil` for
unreported counts. ExAgent qualifies them as `"reported"`. For normalized
data, send the full string-keyed v1 map. `Message.new_response/2` names the
invalid field, for example `:usage.accounting.source`.

```elixir
alias ExAgent.Message
alias ExAgent.Message.{Part, Usage}

usage = %Usage{
  input_tokens: 120,
  output_tokens: nil,
  accounting: %{
    "version" => 1,
    "source" => "model",
    "quality" => "normalized",
    "provider_presence" => "unknown",
    "input_semantics" => "unknown",
    "reasoning_semantics" => "unknown",
    "availability" => %{
      "input" => "available",
      "output" => "unavailable",
      "cache_read" => "unavailable",
      "cache_write" => "unavailable",
      "reasoning" => "unavailable"
    },
    "cost" => %{
      "source" => "estimator",
      "quality" => "estimated",
      "availability" => "partial",
      "cents" => nil,
      "subtotal_cents" => 0.25
    }
  }
}

reply = Message.new_response([%Part.Text{content: "Answer."}],
  usage: usage,
  finish_reason: :stop
)
agent = ExAgent.new(model: %ExAgent.Models.Test{script: [reply]})
{:ok, result} = ExAgent.run(agent, "Read the source.")
%{"availability" => coverage, "quality" => quality, "cost" => cost} = result.usage.accounting

%{
  requests: result.request_count,
  tokens: %{
    quality: quality,
    input: {result.usage.input_tokens, coverage["input"]},
    output: {result.usage.output_tokens, coverage["output"]}
  },
  cost_cents: result.cost_cents,
  known_subtotal_cents: cost["subtotal_cents"]
}
```

Check coverage for each dimension before treating a token count as measured.
`request_count` counts host admissions, including a Fallback request as one.
The subtotal covers the priced portion. The total stays `nil` when some
cost is unknown.

## Close before a run limit

`UsageLimits.WrapUp` uses the next admissible model step for a final
answer when the run is near a configured request, token, tool-call, cost or
time limit. Put it at the end of the capability list. The closing request
appends a host instruction and offers no function tools. A structured answer
can still use its output tool.

```elixir
alias ExAgent.{UsageLimits, Models.Test}
alias ExAgent.UsageLimits.WrapUp

agent =
  ExAgent.new(
    model: %Test{label: "Here is what I found."},
    usage_limits: %UsageLimits{request_limit: 1},
    capabilities: [WrapUp.new(remaining_requests: 1)]
  )

{:ok, result} = ExAgent.run(agent, "Summarize what you know.")
:request_limit = WrapUp.reason(result)
```

Set a margin to `nil` to ignore that dimension. Use
`:remaining_tokens`, `:remaining_tool_calls`, `:remaining_budget_cents`
and `:remaining_ms` to tune the trigger. A known subtotal can trigger
closure early. Another request may cross a retrospective limit before
wrap-up has a chance to run. The closing step still needs to pass admission
and output validation. Transport retries, fallback and context-overflow
recovery follow the run's configured policies within the closing step.

Parent and child requests consume the same ancestor limit. For a single
delegation chain, give the child one slot to close and one slot for each
ancestor that still needs to answer. Use `WrapUp.new(remaining_requests: 2)`
on the child and the default on its parent. Use a margin of three for a
grandchild. With concurrent delegates, budget for all outstanding branches.

The `[:exagent, :usage_limits, :wrap_up]` event counts selections and includes
`:run_id` and `:reason`. Standalone continuations record the outgoing
projection in the model intent. A durable Composition or Flow rejects the
closing projection before dispatch.
When a closing request consumes the last slot in a C7 run, use
`Continuation.reconcile_model/5` with a confirmed provider result.
`Continuation.retry_effect/4` requires another request slot.

## Finish at the step limit

The default `on_max_steps: :error` gives the last step its regular tool
authority. If the model uses a tool and needs another request, the run fails
with `{:max_steps_exceeded, max_steps}`. The tool's return stays in the partial
history.

```elixir
alias ExAgent.Message.Part.ToolCall

lookup = ExAgent.Tool.new(name: "lookup", call: fn _, _ -> "Found." end)
call = %ToolCall{tool_name: "lookup", tool_call_id: "lookup-1", args: %{}}
model = %ExAgent.Models.Test{script: [{:tool_calls, [call]}]}
agent = ExAgent.new(model: model, tools: [lookup], max_steps: 1)

{:error, %ExAgent.RunError{reason: {:max_steps_exceeded, 1}, partial: partial}} =
  ExAgent.run(agent, "Look up the answer.")

partial
```

With `on_max_steps: :final`, the last allowed step asks for an answer.

```elixir
agent = ExAgent.new(model: model, tools: tools, max_steps: 8, on_max_steps: :final)
```

In step `max_steps` the function tools stay declared but cannot be called (the
model gets `tool_choice: none`, or the output tool for structured output), and
that request alone ends with a user instruction saying the limit was reached.
The instruction is not added to the conversation history. If the model still
calls a function tool, the call gets a `:not_executed` return and the run
fails with `{:max_steps_exceeded, max_steps}`. Each agent's `max_steps`
limits its own loop. The root [`request_limit`](#bound-requests-and-tool-calls)
caps admitted model requests across the parent and its scoped children, and
each admission can include several provider attempts with
[fallback and retries](#retry-and-fall-back-to-another-model).

## Configuration errors and run failures

Configuration that can be checked without running fails early with
`ArgumentError`. Constructors (`ExAgent.new/1`, `Models.ReqLLM.new/1`,
`Tool.new/1`, `Compaction.capability/2`, `MCP.Client.start_link/1` and
the others) and the call boundary (`run/3`, `run_stream/3`, `resume/3`,
`resume_stream/3`) accept options only as a keyword list. They reject unknown,
duplicate and missing required keys and values of the wrong type or range.
This happens before any model, tool, store or process IO. Messages name the
keys, never their values:

```text
run options must be a keyword list
unknown or duplicate ExAgent.new options: [:output_type]
missing required Tool.Search options: [:deferred]
invalid run option :deadline: expected absolute monotonic milliseconds
```

The run boundary checks the definition again. An agent changed with a map
update (`%{agent | max_steps: 0}`) raises there too. Fix these errors in code;
they are never transient.

A `RunError` reports something only known while running, together with the
progress made so far. Its reasons, grouped by cause:

| Cause | Reasons |
|---|---|
| Prompt data | `:invalid_prompt`, `{:invalid_prompt_part, index}` |
| Limits and budgets | `{:max_steps_exceeded, n}`, `{:usage_limit_exceeded, dimension, value}` (including `:requests` for `:request_limit`), `:cost_unknown`, `{:accounting_unavailable, dimension, why}`, `:deadline_exceeded`, `{:concurrency_limit_exceeded, n}`, `:cancelled` |
| Shared provider quota | `{:rate_limited, key, milliseconds_or_cause}`, `:rate_limiter_unavailable`, `{:rate_limiter_migration_required, 1}`, `:deadline_exceeded` |
| Retention | `{:retention_limit_exceeded, %{boundary, bytes, limit}}`, `{:retention_limit_exceeded, %{boundary: :stream, chunks: count, limit: 4096}}`, `:omitted_payload_history` |
| Model and profile | `{:model_request_failed, %RequestError{}}`, `{:incomplete_response, finish}`, `{:unsupported, :tools}`, `{:unsupported, :native_output}`, `:invalid_model_profile` |
| Model response | `:duplicate_tool_call_id`, `:invalid_tool_call_id`, `:invalid_model_usage`, `:invalid_model_response_transform` (an `after_model_request` result whose calls or size cannot be accepted) |
| Tools offered in a request | `{:invalid_tool_schema, name, errors}`, `{:duplicate_tool_name, name}`, `{:invalid_tool_callable, name}`, `{:invalid_tool_control, name, field}`, `:invalid_tool_definition` |
| Output | `{:invalid_output_schema, errors}`, `:invalid_output_configuration`, `{:output_validation_failed, reason}`, `{:output_retries_exhausted, error}` |
| Tool execution | `{:tool_execution_failed, name, reason}`, `{:tool_retries_exhausted, name, error}`, `{:tool_approval_failed, name, cause}`, `{:tool_admission_timeout, name}`, `{:invalid_tool_result, name, reason}` |
| Capabilities | `{:capability_failed, module, hook, reason}`; see `ExAgent.Capability` |
| Deferral | `{:tool_requires_deferral, name}` rejects a declared call before dispatch. `{:deferral_unsupported, name}` reports an incompatible return after dispatch in a volatile run. |
| Guardrail decision | `{:guardrail_tripped, name, stage, info}`; see `ExAgent.Guardrail` |
| Persisted continuation | `:invalid_continuation_configuration`, `:continuation_conflict`, `:model_continuation_preflight_required` (a model without `validate_resume/4`), `:invalid_model_continuation_preflight` (the callback raised or returned outside its contract) and store errors |
| Composition and Flow | Invalid workflow options raise `ArgumentError`. Invalid delegate loader results give `:invalid_delegation_definition`. |
| Anything else | `{:execution_failed, exception}` |

Tool and output reasons describe the set offered in each request, after
capability hooks, so they stay runtime errors. A hook can offer only tools of
the agent's inventory, which `ExAgent.new/1` already checked. Model adapters keep their own
checks before IO, which report through `:model_request_failed` (for example
`{:invalid_option, field}` for a struct changed after `new/1`).

Transport, protocol and model callback failures use
`{:model_request_failed, %ExAgent.RequestError{}}`. A
custom model may return its own `RequestError` or a bare reason; a bare
reason, a result outside the callback contract (`:invalid_model_result`),
an exception and the stream dispatch failures (`{:unsupported,
:streaming}`, `:incomplete_stream`, `:invalid_stream_event`) keep their
reason inside a `RequestError` with `provider: nil`. `Models.Test` uses
`provider: :test` and Fallback's own failures `provider: :fallback`. A
persisted run checks the model's `validate_resume/4` before resuming and
before each request; a failure it reports has the same shape, as if the
request had been dispatched, also when every Fallback candidate reports a
continuation mismatch. Only the two preflight reasons of the persisted
continuation row are reasons of their own.

### Model terminals

| Finish | Run handling |
|---|---|
| `:stop`, `:tool_calls` | Accept the response for normal output and tool validation. |
| `:length`, `:content_filter`, `:cancelled`, `:error`, `:incomplete`, `:unknown`, `nil` | Fail with `{:incomplete_response, finish}`. |
| Unrecognized finish | Fail with `{:incomplete_response, :unknown}`. |

The response parts drive dispatch once the finish is accepted. A tool call
can arrive with `:stop`. A text reply can arrive with `:tool_calls`.

Incomplete replies are diagnostic only. They bypass response and recovery hooks,
tool execution and history writes. Read the reply in `partial.pending_response`
and qualified usage in `partial.usage`. An earlier stream report contributes
a partial subtotal if the terminal lacks a report. An oversized reply keeps
its finish and usage with a `payload_omitted` marker. The streaming text bound
can stop consumption earlier with `{:retention_limit_exceeded, %{boundary: :stream}}`.

The same handling applies to an adapter's `RequestError` with an incomplete
finish. A provider's cancelled reply produces a failed run. Host cancellation
of a running attempt uses reason `:cancelled` and status `:cancelled`.
ReqLLM SSE requires finish evidence from a decoded chunk even when the
materialized response reports success. [ReqLLM 1.31 response finishes](https://hex.pm/packages/req_llm/1.31.0/files/lib/req_llm/response.ex)

`ExAgent.RunError` is an exception: `ExAgent.run!/3` raises the error that
`run/3` returns. A paused run raises `ExAgent.RunPaused` from `run!/3`; its
`result.continuation` is the reference for `ExAgent.resume/3`.
`Composition` and `Flow` do not go through `run/3`; they still report invalid
scope options, usage limits and retention limits as `RunError`. Reasons are
bounded to 4 KiB.

## Separate the timeout boundaries

| Boundary | Meaning |
|---|---|
| `ModelSettings.timeout` | Receive inactivity timeout; takes precedence over the model's receive setting. |
| ReqLLM `total_timeout` | Bound on one model operation, buffered or streaming: 120,000 ms by default, 1..300,000. |
| Run `deadline` | Absolute monotonic milliseconds, inherited and narrowed by child scope. |
| Continuation lease and active-time budget | Bounds one owned continuation attempt; not permission to retry an uncertain effect. |

ReqLLM stops in-flight IO at the earlier run or operation deadline, even while
the provider is sending data. Receive timeout still measures inactivity. When
the run deadline expires during the request, the run reports `:deadline_exceeded`.
Cleanup can take additional time, and application hooks and callbacks can keep
running. Stopping owned work cannot roll back external IO. Host retention
limits apply after stock decoding; no upstream hard RAM bound before decoding is
promised. [Migration](migration.md) documents option precedence and failure shapes.

An incomplete response stays in `RunError.partial.pending_response`, outside
executable history, and `{:incomplete_response, finish}` carries no copy of it.
For other model failures, the copy in `RequestError.partial_response` may carry
an explicit `payload_omitted` marker when it would exceed 4 KiB. Read the cause
from the bounded RequestError and diagnostic partial data from RunError;
neither authorizes tools or proves that a turn completed. Arbitrary oversized
error control still fails the original retention limit.

API: `ExAgent.Models.ReqLLM`,
`ExAgent.Models.Fallback`,
`ExAgent.Model`,
`ExAgent.ModelSettings`.
