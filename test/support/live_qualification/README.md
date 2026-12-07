# Live qualification gate (per profile)

## Coordination under load on direct Anthropic Haiku 5.5

`coordload32` starts 64 Bus subscribers, opens up to 16 concurrent provider
requests and measures their overlap from Finch's completed send to completed
receive. It records individual actor deliveries, HTTP status, token counts
and adapter latency. Offline fixtures exercise the 429 and 529 error paths.

The cancellation case permutes 50 trials across four boundaries with a
recorded seed. During-send trials stop after Finch writes the first 32 body
bytes. A completed tool turn has a priced HTTP receipt even when the
interrupted job reports unknown usage. The topology case uses the private
PostgreSQL 18 bootstrap in `test/support/postgres_acceptance/run.py` and two
actor runtimes. The composition case kills the owner after committed steps
2, 5 and 10. The process relay case tracks the IDs of delivered and lost
events across owner replacement.

The soak samples the same runtime over ten minutes, with a cycle every ten
seconds. It compares actor, job and Bus telemetry with the submitted work,
checks ETS table identities and Registry entries, and records memory and
process drift against a warmed baseline. Offline mode uses the same 60 cycles
at 100 ms intervals. It still runs a real private PostgreSQL server.

```bash
python3 test/support/live_qualification/run.py --suite coordload32 --offline-check \
  --pg-bin /path/to/postgres-18/bin --budget-usd 0.30 \
  --artifacts .exagent-local/live/coordload32-preflight
python3 test/support/live_qualification/run.py --suite coordload32 --live --dotenv .env \
  --pg-bin /path/to/postgres-18/bin --budget-usd 0.30 \
  --artifacts .exagent-local/live/coordload32-01
```

Each invocation creates a fresh artifact directory. Use `--cases` with a
comma-separated subset for a focused run. Only `topology_crash_pg` needs
`--pg-bin`. The six cases reserve US$0.243936 at the suite's 154-admission
ceiling, 8,192 request bytes and 96 output tokens. Ledger entries precede
transport. Totals report the known price subtotal and the number of unpriced
admissions. [Anthropic pricing](https://platform.claude.com/docs/en/about-claude/pricing)

## Agent core stress on direct Anthropic Haiku 5.5

The checkout-only `stress32` suite exercises a 30-tool-turn run, JSON and ETS
history restoration with ten more tool turns, adaptive high reasoning, prompt
caching, four needles in a roughly 390k-token input, 100 nested tool extractions
plus a native strict extraction, an exclusive six-call batch, 20 interrupted
streams and four deliberate HTTP errors. Each case records individual boolean
checks. A failure exits 1 after the independent cases finish.

```sh
python3 test/support/live_qualification/run.py --suite stress32 --offline-check \
  --budget-usd 2.50 --artifacts .exagent-local/live/stress32-preflight
python3 test/support/live_qualification/run.py --suite stress32 --live --dotenv .env \
  --budget-usd 2.50 --artifacts .exagent-local/live/stress32-01
```

Use a fresh artifact directory. `--cases` accepts comma-separated case names.
Include `long_agent` when selecting `history_roundtrip` and both when selecting
`reasoning_multiturn`. The manifest records per-case ceilings before dispatch.
Receipts keep HTTP status, byte counts, usage, signature hashes, tool pairing
and estimated list price. Missing measurements remain null. Each admission is
persisted before transmission. The ledger prices each request at five times the
base rates above 100,000 prompt tokens, including reads and writes. Estimates
use global inference and the five-minute cache. The transport permits one copy
of each request per trial and the suite configures zero retries. The stream
case uses a one-shot loopback relay to witness client disconnect while the
upstream leg goes directly to Anthropic. Offline runs exercise the same cases
with synthetic Messages and SSE fixtures. [Anthropic pricing](https://platform.claude.com/docs/en/about-claude/pricing#long-context-pricing)

## P1 de la ola 44 con modelos abiertos

`open_models.py` ejecuta `mix exagent.qualify --model <ruta> --json --yes`
una vez por modelo y repite el oráculo de la tarea 12 del marcador en buffered
y stream. Usa la misma consulta de `RIVET-42` y verifica una
ejecución local de `lookup_stock` con los argumentos esperados, el recibo
ligado a la llamada en el segundo POST y la frase final exacta del marcador.
El informe recoge por separado el resultado de ese recorrido y la forma del
sobre de cada llamada.
[Tarea 12 del marcador](../skills_scorecard/tasks/ollama-tool.exs)

Ejecuta desde la raíz del checkout con Python 3, las dependencias de `MIX_ENV=test`
y el tooling del proyecto. Este comando presupone un servidor Ollama autorizado
con los cinco tags ya instalados. [Tooling del proyecto](../../../docs/development/environment.md)

```sh
python3 test/support/live_qualification/open_models.py --live --backend ollama \
  --endpoint http://127.0.0.1:11434 \
  --plan test/support/live_qualification/open_models_ollama.json \
  --repetitions 100 --seed 44 --temperature 0 \
  --artifacts /var/tmp/exagent-p1-ollama-01
```

El directorio de artefactos se crea con permisos `0700` y debe ser nuevo. Cada
modelo tiene 100 ensayos por modo, con hasta un POST de seguimiento por ensayo.
`qualify` añade hasta 10 peticiones por modelo. El relay local añade los mismos
`seed` y `temperature` a todos los POST y entrega las respuestas a ReqLLM stock
en su modalidad original. Los valores fijados son los enviados al servidor.
El ensayo repite una única consulta y caracteriza la configuración ensayada.

### Lista propuesta antes de medir

Los cinco tags `Q4_K_M` corresponden a las familias con mayor número de
descargas que mostraba la biblioteca de Ollama con la etiqueta `tools` y una
variante local de este tamaño. La cifra cuenta descargas de la familia. Los
tamaños son los pesos que anuncia Ollama. Comprobar que el servidor carga un
modelo cada vez y deja memoria para la caché KV en la GPU de 24 GB.
[Biblioteca de Ollama](https://ollama.com/library)

| Tag | Parámetros | Pesos | Descargas de la familia |
|---|---:|---:|---:|
| `llama3.1:8b` | 8,03 B | 4,9 GB | 121,5 M. [Ficha](https://ollama.com/library/llama3.1:8b) |
| `deepseek-r1:8b` | 8,19 B | 5,2 GB | 95,5 M. [Ficha](https://ollama.com/library/deepseek-r1:8b) |
| `llama3.2:3b` | 3,21 B | 2,0 GB | 88,6 M. [Ficha](https://ollama.com/library/llama3.2:3b) |
| `qwen2.5:7b` | 7,62 B | 4,7 GB | 47,4 M. [Ficha](https://ollama.com/library/qwen2.5:7b) |
| `qwen3:14b` | 14,8 B | 9,3 GB | 45 M. [Ficha](https://ollama.com/library/qwen3:14b) |

Para un servidor Ollama, la inferencia de ReqLLM usa `/v1/chat/completions`. El
arnés comprueba antes y después de la medición la versión nativa en `/api/version`
y el digest y la cuantización de los tags instalados en `/api/tags`.
Un campo `digest` en el plan fija el valor que debe tener el tag al arrancar.
[Compatibilidad OpenAI](https://docs.ollama.com/api/openai-compatibility) · [Inventario de Ollama](https://docs.ollama.com/api/tags)

### Otro servidor compatible con OpenAI

Fija un plan JSON con `server_version` y una lista `models`. Cada entrada lleva
`route` (`vllm:<id>` para vLLM o llama.cpp, `lmstudio:<id>` para LM Studio),
`digest` y `quantization`. El `<id>` es el identificador que sirve el endpoint.
Registra la versión o revisión del servidor y el SHA-256 del GGUF o manifiesto del
checkpoint. Ese servidor aporta los metadatos mediante el plan del operador.
Un servidor que carga un solo modelo usa un plan por instancia.

```sh
python3 test/support/live_qualification/open_models.py --live --backend openai-compatible \
  --endpoint http://127.0.0.1:8000/v1 --plan /var/tmp/exagent-p1-compatible.json \
  --repetitions 100 --seed 44 --temperature 0 \
  --artifacts /var/tmp/exagent-p1-compatible-01
```

Si el servidor pide autenticación, el relay lee `EXAGENT_OPEN_MODELS_API_KEY`
del entorno y lo usa como bearer en ese endpoint.

### Lectura del resultado y decisión P1

`manifest.json` fija el plan y el inventario inicial. Cada directorio de modelo
conserva `qualify.json`, `trials.ndjson` y `summary.json`. El resumen de la pasada
recoge las tasas globales por modelo y por modo. `trials.ndjson` incluye las
llamadas de cada primer turno y los eventuales turnos de seguimiento.

| Clase | Evidencia del primer turno |
|---|---|
| `correct` | `lookup_stock` con un único `arguments` de tipo objeto. |
| `flattened` | Objeto sin la clave exterior `arguments`. |
| `double_envelope` | Dos niveles consecutivos con `arguments` como única clave. |
| `truncated` | Fin por límite de salida con una llamada presente o JSON de argumentos que termina antes de completarse. |
| `wrong_tool` | Sobre correcto con otro nombre de tool. |
| `no_call` | Respuesta con terminal y sin llamada. |
| `invalid_envelope` | Otra infracción del sobre, como `arguments: null`, claves extra o JSON inválido. |
| `unobserved` | Falta evidencia de respuesta completa, por ejemplo tras un HTTP 503. |

La tasa divide `flattened + double_envelope + truncated + invalid_envelope`
por las llamadas observadas en los primeros turnos. Un nombre equivocado con
sobre correcto cuenta en el denominador. `no_call`, `unobserved` y las
pruebas deliberadas de truncado de `qualify` tienen su propio recuento. La tasa
es `null` con cero llamadas observadas y se expresa como fracción en JSON.
La salida del arnés vale `0` al completar la matriz de observaciones, `1` si
la evidencia queda incompleta o el inventario de Ollama cambia, y `2` si falla
el arranque o el plan. Los fallos de modelo se consultan en los artefactos.

Para P1, comprueba la cobertura buffered y stream y el objetivo de al menos
100 llamadas con tool por modelo. **≥ 5 % de fallos de sobre en algún modelo
implica despachar P2. Si todos quedan por debajo del 1 %, se descarta P2.
Entre ambos umbrales decide el dueño con la tabla.**

La prueba focal se lanza manualmente y usa el servidor HTTP de loopback de la
suite. Cubre las clases en ambos modos y comprueba los POST del runner.

```sh
TMPDIR=/var/tmp EXAGENT_OFFLINE=1 MIX_ENV=test \
  mix run test/support/live_qualification/open_models_offline.exs
```

## Erasure while a provider request is in flight

The `erase30` case uploads one synthetic file to Anthropic and makes one
Claude Haiku 5.5 Messages request with that file. A Finch receive barrier
holds the return after the HTTP request was sent. The first erasure retains
the live C7 journal and identifies the uploaded file in the receipt.
After the request settles, the second call deletes the journal and seals
the key. The harness deletes the file and checks the provider acknowledgement.

```sh
python3 test/support/live_qualification/run.py --suite erase30 --offline-check \
  --budget-usd 0.30 --artifacts /var/tmp/exagent-erase30-preflight

python3 test/support/live_qualification/run.py --suite erase30 --live \
  --dotenv /path/to/.env --budget-usd 0.30 --artifacts /var/tmp/exagent-erase30-live
```

The case reserves US$0.01. It bills at most one 64-token generation with the
fixed short input and records the exact list-price calculation using the
returned token counts. The observed invoice charge is unknown. File IDs and
credentials stay out of the artifacts.
[Haiku pricing](https://platform.claude.com/docs/en/models/haiku-5-5/overview)
· [Files API billing](https://platform.claude.com/docs/en/build-with-claude/files#usage-and-billing)

## Embeddings and rerank

Each selected case performs one bounded request. The receipt records quota
and spend admission, vector dimensions or rank order, qualified usage and
estimated price. It contains no vectors, inputs or keys.

```bash
python3 test/support/live_qualification/run.py --suite embeddings --offline-check \
  --artifacts /tmp/exagent-embeddings-offline

python3 test/support/live_qualification/run.py --suite embeddings --live \
  --dotenv /path/to/.env --budget-usd 0.20 \
  --cases openai_embed,google_embed,rerank --artifacts /tmp/exagent-embeddings-live
```

Select cases according to the keys available in the mode-0600 dotenv.
`openai_embed` uses `OPENAI_API_KEY` and `google_embed` uses `GOOGLE_API_KEY`.
`rerank` uses the first available key for Cohere, Superlinked or Albert,
in that order. OpenRouter's catalogue lists rerank models as catalogue-only
in ReqLLM 1.32.0. Each selected case reserves US$0.02, with a combined cap of
US$0.20. A passing receipt can retain a pending hold and an unknown cost
when the provider's public result lacks pricing evidence.

## Text and tool profiles

`test/support/live_qualification/` qualifies the K7 model profiles against real
APIs (gate G3, roadmap K7.7). The runner uses Python 3, Elixir and the
project's stock ReqLLM 1.32 graph. The entry checks the
exact ReqLLM release before Model IO and records the runtime in the manifest.

| `--model` | Provider and profile | Key | Cases |
|---|---|---|---|
| `openai:gpt-6-luna` (**G3 default**) | OpenAI direct, `:openai_responses_v1`, reasoning `:enabled` with effort `low` | `OPENAI_API_KEY` | 18 (four phase cases) |
| `anthropic:claude-haiku-5-5` (optional) | Anthropic direct, `:anthropic_messages_v1`, reasoning `:disabled` | `ANTHROPIC_API_KEY` | 12 (no native) |
| `google:gemini-3.5-flash-lite` (optional) | Gemini API direct, `:gemini_v1`, reasoning `:enabled` with effort `low` | `GOOGLE_API_KEY` | 12 (no native) |
| `openai/gpt-6-luna`, `openai/gpt-4o-mini` | OpenRouter, Chat profiles below | `OPENROUTER_API_KEY` | 14 |
| `z-ai/glm-5.3-flash`, `deepseek/deepseek-v4.1-flash` | OpenRouter, buffered text only | `OPENROUTER_API_KEY` | 1 |

The direct profiles resolve from the local catalogue with `profile: :auto`, and
the entry asserts the resolved profile and reasoning mode before any IO. They send
no sampling controls (Responses rejects them; Claude Haiku 5.5 rejects a
non-default temperature). Responses gets `max_tokens` 1024 and Gemini 2048
because reasoning spends part of it; Anthropic keeps 256; the length cases keep 16. Besides the
common oracles, every response must carry a v5 continuation with the expected
profile, mode and provider, and Responses reasoning items must keep their
encrypted payload (`continuation_profile`, `encrypted_reasoning_kept`). A profile
without native output has no native cases, and selecting one is rejected.

## Running the gate

Run from any directory with the project's verified toolchain and isolated
Mix/Hex/Rebar environment (`docs/development/environment.md`); the child runs
from the repository root and compiles normally through `mix run`. Use a stable
worktree while the gate runs. Every execution computes and rechecks its own
source fingerprint over the library, configuration, mix files, README and
qualification scripts and docs. `--source-id` is only a label.

Choose a **new** artifact directory each time:

```sh
python3 test/support/live_qualification/run.py \
  --live --dotenv .env --model openai:gpt-6-luna \
  --artifacts /tmp/exagent-g3/openai-luna-01 --max-admissions 40 --budget-usd 1.0

python3 test/support/live_qualification/run.py \
  --live --dotenv .env --model anthropic:claude-haiku-5-5 \
  --artifacts /tmp/exagent-g3/anthropic-haiku-01 --max-admissions 40 --budget-usd 1.0
```

## OpenAI Responses assistant phases

Select the four phase cases on direct Luna with the default reasoning effort.
Only the Responses profile offers these cases.

```sh
python3 test/support/live_qualification/run.py \
  --live --dotenv .env --model openai:gpt-6-luna \
  --cases phase_tools_sync,phase_tools_stream,phase_continue_sync,phase_continue_stream \
  --artifacts /tmp/exagent-g3/openai-phases-01 --max-admissions 8 --budget-usd 0.10
```

- `phase_tools_sync` and `phase_tools_stream` require provider-labeled
  `commentary` in the first response alongside one call to `record_marker`.
  They check one local effect and a matching tool receipt.
- `phase_continue_sync` and `phase_continue_stream` require a complete
  commentary-only response to advance to the second request in the same run.
  The run allows two steps, two requests and zero tools.
- All four cases check the encoded second request for stateless
  `commentary` replay and require an accepted native result made up of
  the exact final JSON object. The SSE cases also check the ordered step
  events and the separation of commentary and answer deltas. The runner reads
  Finch request telemetry in memory and records the check results.

The model controls its response phases. If it returns a final answer
immediately in a continuation case, the case reports
`phase_evidence: "no_evidence"` with `commentary_only_terminal_absent`.
An otherwise successful tool case without first-step commentary also lacks
evidence. The same applies if the final JSON arrives without a
`final_answer` phase. The runner proceeds to the next selected case, records
the reason in the summary and exits 1 if any case lacks evidence.

Allow up to eight admissions with 1,024 output tokens per request and a
total reservation of US$0.08. The invocation caps the ledger at US$0.10
and permits one effect per tool case. Actual billing is recorded as unknown.
Real phase evidence is pending. See the offline loopback command below.

## Additional selections

`--reasoning-effort low|medium|high|xhigh|max` qualifies reasoning replay on a
direct profile: reasoning is enabled at that effort (Anthropic turns adaptive
thinking on), the output budget is 2048 and the tools prompt asks for a small
deduction first. Each tools case records `replay_evidence` when its first
response carried replayable reasoning (encrypted Responses items, signed or
redacted Anthropic thinking, Gemini thought signatures) and the provider accepted the second request; a
live run is accepted only if at least one case evidences it. A model that chose
not to reason is recorded, never counted as replay. Select the relevant cases:

```sh
python3 test/support/live_qualification/run.py \
  --live --dotenv .env --model anthropic:claude-haiku-5-5 --reasoning-effort high \
  --cases text_sync,tools_sync,tools_stream_text,tools_stream \
  --artifacts /tmp/exagent-g3/anthropic-replay-01 --max-admissions 20 --budget-usd 0.5
```

`--suite integration` runs `test/exagent/scenarios/real_providers_test.exs`
(basic run, the getting-started model string, tool round trip, history restored
from JSON, streaming, structured output) for `--providers` (default `openai`;
OpenRouter only when listed):

```sh
python3 test/support/live_qualification/run.py \
  --live --suite integration --providers openai,anthropic --dotenv .env
```

Only the selected providers' keys reach the child: from the caller's environment,
or else from `--dotenv`, which must be mode 0600 and define each key once. The
file is read in memory and never copied; the child environment is an allowlist
and every key is redacted from the captured output.

For a targeted audio qualification, select only the Gemini WAV integration
test with `GOOGLE_API_KEY` in the environment. It makes one streamed request
and checks the count of beeps in a synthesized clip.

```sh
EXAGENT_LIVE_PROVIDERS=google EXAGENT_OFFLINE=1 MIX_ENV=test \
  mix test --only gemini_audio test/exagent/scenarios/real_providers_test.exs
```

## Document citations

The `citations` suite selects only the six tagged cases in
`real_providers_test.exs`. They are excluded by default and skipped in the
general integration suite. The command accepts any subset of the three direct
providers. Google Search grounding requires a billing-enabled Gemini project.

```sh
python3 test/support/live_qualification/run.py \
  --live --suite citations --providers openai,google,anthropic --dotenv .env
```

Each model answers a question about a small synthetic post. Responses and
Gemini use the public JSONPlaceholder example with their hosted search.
Messages receives the same fact in an inline text document with native
citations enabled. [Synthetic post](https://jsonplaceholder.typicode.com/posts/1)

| Profile | Required evidence in buffered and streaming modes |
|---|---|
| Responses, GPT-6 Luna | Stock exposes a URL annotation with offsets and the expected source. ExAgent retains that reference with no answer range because stock flattened the annotation's association with the original text part. |
| Gemini, 3.5 Flash-Lite | The answer carries a citation to the synthetic source, with a UTF-8 byte range that covers its claim. The source may be a Google grounding redirect with a JSONPlaceholder title. |
| Messages, Haiku 5.5 | The native response cites the inline document with matching source offsets and excerpt. A loopback relay returns the same JSON or SSE body to stock. Stock and ExAgent both expose zero citations. Missing native evidence or a change in this behavior fails the case. |

The cases use stock ReqLLM 1.32.0 directly to enable hosted retrieval. They
pass its real terminals through ExAgent's citation projector. A local
one-response script checks the accepted text result, content-free event
export, persisted snapshot and C7 Server restoration. Restoration makes no
provider request. The cases qualify citations and their host projections.

The full suite makes at most six model requests, two per provider, with zero
retries. The output caps are 1,024 tokens on Responses, 2,048 on Gemini and
256 on Messages. Responses allows at most one hosted search call per request.
Gemini receives a single narrow search task but chooses its own query count.
The case reports the count when the response supplies it. At standard rates,
budget about US$0.07 if Gemini makes one billable search per request. Search
content tokens and any additional Gemini queries affect the actual charge.
[OpenAI pricing](https://developers.openai.com/api/docs/pricing),
[Gemini pricing](https://ai.google.dev/gemini-api/docs/pricing.md),
[Anthropic pricing](https://platform.claude.com/docs/en/about-claude/pricing)

The offline selection compiles the same cases and skips the six selected
tests without credentials. Real citation behavior remains pending.

```sh
python3 test/support/live_qualification/run.py \
  --offline-check --suite citations --providers openai,google,anthropic
```

## Runner opt-in

The runner requires **`--live` as the explicit paid opt-in**.
`MIX_ENV=test` and `EXAGENT_OFFLINE=1` stay set and this command selects its own
live cases. Without an opt-in it exits 64 before key reads, artifact creation,
Mix or network IO; a missing key or a loose dotenv fails before any of them.
Never delete or reset an old ledger to rerun.

## Media operations and hosted files

The media suite requires FFmpeg to decode the fixtures and provider artifacts.
It loads only the selected OpenAI and Anthropic keys directly from the
mode-0600 file supplied with `--dotenv`. A full run reserves US$0.19 for at
most 11 model and media requests with zero retries. The Files API allows
three uploads and three deletes at no charge. Its uploads expire after
one hour as a fallback if deletion is interrupted.
[Anthropic Files API](https://platform.claude.com/docs/en/build-with-claude/files#usage-and-billing)

```sh
python3 test/support/live_qualification/run.py \
  --suite media --live --dotenv .env --budget-usd 0.19 \
  --artifacts /tmp/exagent-g3/media-01
```

`--cases whisper,tts,gpt_image,anthropic_files` selects a subset by name.
Each case produces a receipt with checks, HTTP counts and estimated spend.
The overall summary records unpriced requests and leaves observed billing
unknown. It uses stock estimates when available, standard uncached rates
for short chat requests with reported tokens, and the published rates for
Whisper duration and TTS-1 characters. For GPT Image the receipt carries
the stock cost and its coverage. Artifacts include the synthetic outputs
`speech.wav` and `image.png`. When TTS-1 returns open-ended RIFF sizes, the
runner saves a second `speech-finalized.wav` with the lengths filled in
and decodes it. Request payloads, file IDs and keys stay out of the receipts.
[Whisper](https://developers.openai.com/api/docs/models/whisper-1) ·
[TTS-1](https://developers.openai.com/api/docs/models/tts-1)

`--suite media --offline-check --artifacts /tmp/exagent-g3/media-preflight`
loads the scripts, resolves the models and decodes the local media fixtures
without provider IO. The 1.57-second fixture was synthesized with
`ffmpeg -f lavfi -i 'flite=text=The lantern is green.:voice=slt' -ar 16000 -ac 1 -c:a pcm_s16le lantern.wav`.
The hosted files contain two synthetic codes and a picture of three blue circles.
The Vertex OCR case needs a regional Google Cloud project and authorized
credentials. Stock OCR uses the Vertex route.
[Google Cloud Mistral models](https://docs.cloud.google.com/gemini-enterprise-agent-platform/models/partner-models/mistral)

## OpenRouter profiles

Without `--catalog`, a live run reads the public unauthenticated OpenRouter models
catalog and records its exact selected entry. `--catalog path.json` accepts an
explicit previously captured public snapshot with a `models` array for reproducible
offline checks or a deliberate fixed-catalog run; preserve its date/provenance.
Luna requires nonmandatory reasoning and explicit none support. Model IDs are an
allowlist; no fallback/substitution or generic forced capabilities are provided.

- GPT-4o-mini:14 text/tools/Ecto/native/empty/length cases, three surfaces;
  temperature0.0, max256/length16, synthetic prompts/schema and public oracles.
- GPT-6 Luna: the same cases with truthful reasoning capabilities,
  `reasoning_mode: :disabled`, nil temperature, canonical max_tokens256/16 translated
  by the product to stock max_completion_tokens; continuation3 checks included.
- GLM5.3Flash and DeepSeek4.1Flash: **buffered text only**, truthful reasoning,
  existing stock OpenRouter provider, max256 and zero tools. They are not accepted
  by the non-reasoning tools profile. The default case is text_sync; other cases
  are rejected. Reasoning content is not logged, only public counts/usage metadata.

Optional `--cases tools_stream,native_sync` selects a relevant subset explicitly.

The length fixture requests a harmless paragraph of at least120words with a
16-token output cap. The2026-10-03 dependency qualification found that the earlier
request to enumerate1000integers can receive a short refusal with `stop`, leaving
the intended truncation stimulus untested. Preserve that failed receipt. The new
prompt passes sync/stream controls with actual `length`; the oracle still requires
an incomplete-response error and zero tool effects. This is a fixture correction,
not permission to classify every short response or HTTP error as truncation.

## Wave 28

`--suite wave28` selects explicit cases from `real_providers_test.exs`.
Each invocation requires a new artifact directory, a reservation ceiling in
USD and an admission ceiling. Before the cases run, the harness checks the
stock model catalogue and reserves the full allowance for the selection. It
keeps those reservations through failures. A live invocation takes its key
only from `--dotenv`. An offline invocation records the plan with zero provider
calls. Keep the sum of all invocation ceilings within the authorized wave budget.

| Model | Case names | Allowance for all listed cases |
|---|---|---|
| `openai:gpt-6.2-sol` | `openai_prefix` | 5 admissions, USD 0.25 |
| `anthropic:claude-fable-5-2` | `fable_search,fable_skill,fable_summary` | 10 admissions, USD 0.50 |
| `openai:gpt-6-luna` | `classifier,judge_approval,wrap_up,code_mode,stream_guard,recovery` | 12 admissions, USD 0.12 |
| `anthropic:claude-haiku-5-5`, `google:gemini-3.5-flash-lite` | `judge_approval,wrap_up,code_mode` | 8 admissions, USD 0.08 per model |
| `openai/gpt-5.4-nano` (OpenRouter) | `budget` | 1 admission, USD 0.01 |

The Fable case checks stock prices of USD 8 per million input tokens and
USD 40 per million output tokens before allowing provider IO. Decisions is
tested on Luna through its own endpoint. [Fable pricing](https://platform.claude.com/docs/en/models/fable-5-2/overview#specifications)

```sh
python3 test/support/live_qualification/run.py --live --suite wave28 --dotenv .env \
  --model anthropic:claude-fable-5-2 --cases fable_search,fable_skill,fable_summary \
  --artifacts /tmp/exagent-g3/fable-01 --budget-usd 0.50 --max-admissions 10
```

Create the artifact directory's parent before running. For `budget` and
`recovery`, pass `--pg-port PORT` for a private PostgreSQL cluster with an
empty `exagent_test` database accessible to the local test Repo. The recovery
case stops its isolated peer after Finch sends the actual HTTPS request and
checks the same Oban delivery ID after Lifeline rescues it.

The manifest records the catalogue price, configured output cap and source
hashes. `results.jsonl` keeps one receipt per case, with stock usage prices
and a separate `provider_usd` when the adapter received an explicit charge.
A request whose charge could not be observed has a null price. The owner can
compare the `budget` case with the OpenRouter activity or invoice using the
model and UTC timestamp in the manifest. The SDK Tasks case uses a local
peer without an inference provider. [MCP SDK harness](../mcp_sdk_interop/README.md#tasks-on-july-2026)

## Results and stopping

The default qualification keeps model, output and tool retries at zero.
Execution concurrency within an invocation is one.
A failed case stops the selection and exits 1 with its result and reservation.
A phase case that lacks evidence also fails the gate and allows the remaining
selected cases to run. The gate checks accepted terminals and behavior.
Failed and pre-IO attempts reach the admission ledger before the input budget
hook. The hook rejects excess input and preserves messages and arguments.

An earlier Luna run yielded **13/14**, with length_stream unqualified:
ExAgent safely returned invalid_tool_arguments rather than a consumable length
terminal. A separate diagnostic exposed tool_calls+args_lost. The portable gate
keeps the real-length assertion and can still exit1 on this scenario; it does not
hide the red to make normal online use appear green. The later independent terminal
priority correction does not establish or reclassify that original live terminal.

## OpenAI service tiers (wave 29)

This probe sends one Flex request through buffered Responses and one Priority
request through streamed Responses on GPT-6 Luna. Each uses the same short
synthetic prompt and at most 256 output tokens. The probe reserves USD 0.02
and requires a cap up to USD 0.30. The mode-0600 dotenv supplies the only
provider key passed to the child.

```sh
python3 test/support/live_qualification/run.py \
  --suite pricing29 --live --dotenv .env --budget-usd 0.30 \
  --artifacts /path/to/new-artifact-directory
```

Use `--offline-check` in place of `--live --dotenv .env` to validate both
configurations and write the plan. Receipts distinguish the requested and
returned tiers, the selected stock price estimate and ExAgent's cost
coverage. For Luna, Priority can return `"fast"` at the same stock rate.

## Structured permissions (wave 30)

This probe uses four fixed buffered requests per model on GPT-6 Luna, Claude
Haiku 5.5 and Gemini 3.5 Flash-Lite. It checks an allowed command, a compound
command, an in-scope HTTP path and a traversal outside that path. Each tool
callback records its arguments in memory. The runner reserves USD 0.12 for the
twelve admissions and loads the three keys from a mode-0600 dotenv.

```sh
python3 test/support/live_qualification/run.py \
  --suite perms30 --live --dotenv .env --budget-usd 0.30 \
  --artifacts /path/to/new-artifact-directory
```

Use `--offline-check` in place of `--live --dotenv .env` to check the model
configuration and save the plan. Receipts include the arguments and return
status, a count of synthetic invocations, reported token counts and stock
ReqLLM's rounded cost estimate.

## Luna fallback and Gemini tool history (wave 30)

`models30` uses stock ReqLLM 1.32.0 and LLMDB 2026.11.6. It tries Flex on
Luna, then uses a local 429 and a real Standard request if Flex succeeds.
It exercises two Gemini calls to the same tool in one batch, sends the
results in reverse order and starts a new turn after supplying cancelled
tool results in a separate history message. It waits before retrying
Google HTTP 429 and allows two such retries across the run.

```sh
python3 test/support/live_qualification/run.py \
  --suite models30 --live --dotenv .env --budget-usd 0.30 \
  --artifacts /path/to/new-artifact-directory
```

The mode-0600 dotenv supplies both keys. Use `--offline-check` in place of
`--live --dotenv .env` to record the plan. The probe reserves USD 0.07 for
up to seven real requests. `calls.jsonl` records each HTTP attempt and
`summary.json` records the observed provider behavior and the measured
subtotal at published rates. Invoice data is outside the probe.

## Conversation forks (wave 31)

The `fork31` suite uses stock ReqLLM 1.32.0 with Haiku 5.5 and GPT-6 Luna.
It verifies that the source yields signed or encrypted reasoning, restores
the fork with zero accumulated usage, and sends a second request with
the historical context and no reasoning blocks. The provider replies
with the source turn's test tag. The suite allows up to two requests
per model and reserves USD 0.08.

```sh
python3 test/support/live_qualification/run.py \
  --suite fork31 --live --dotenv .env --budget-usd 0.20 \
  --artifacts /path/to/new-artifact-directory
```

Use `--offline-check` to save a plan. The live receipt computes decimal
costs from provider-reported tokens at published Standard rates.
[Haiku 5.5 rates](https://platform.claude.com/docs/en/models/haiku-5-5/overview) ·
[Luna rates](https://developers.openai.com/api/docs/models/gpt-6-luna)

## Coordination on direct Anthropic Haiku (3.2)

`coord32` qualifies a bus-to-actor job with a local tool, a reconciled team,
and a two-step composition resumed after killing its owner at the committed
tool boundary. It also checks ETS actor recovery, an eight-actor broadcast,
a model-visible tool error and retirement during a real request. The broadcast
holds all eight jobs at a barrier and grants one provider turn at a time.
The cancellation case observes Finch after send, retires the actor, starts a
fresh incarnation and waits for the actor-owned job's cancellation. It checks
the delivery outcome, process exits and missing usage separately.

```bash
python3 test/support/live_qualification/run.py --suite coord32 --offline-check \
  --budget-usd 0.17 --artifacts .exagent-local/live/coord32-offline-01
python3 test/support/live_qualification/run.py --suite coord32 --live --dotenv .env \
  --budget-usd 0.17 --artifacts .exagent-local/live/coord32-01
```

Use a fresh directory for each command. Offline mode uses an in-memory Req
adapter and synthetic responses to exercise the same cases without credentials
or provider IO. Its call records are marked `live: false`. Live mode accepts
only HTTPS POST to Anthropic Messages with `claude-haiku-5-5`, up to 8,192
request bytes and 96 output tokens. Each case persists its reservation before
starting, then records each admission before transport. The seven cases allow
17 admissions at USD 0.01 each. At standard global list prices the reserve
covers 8,192 input tokens plus 2,048 tokens of framing and 96 output tokens
with room to spare. Cases execute sequentially and stop on first failure.
Receipts contain boolean checks, counts and HTTP statuses. Summary cost covers
only measured calls. Missing counters or an interrupted reply leave the
estimate unknown for that admission. [Anthropic pricing](https://platform.claude.com/docs/en/about-claude/pricing)

## Fixed tool bridge (wave 33)

`toolsearch33` runs one search, one description, one bridged call and one
final answer per model on Haiku 5.5 and GPT-6 Luna. It checks the raw `tools`
array and the cache reads reported after search. The suite reserves USD 0.04
under a USD 0.05 cap. Use `--offline-check` to record the plan without IO.

    python3 test/support/live_qualification/run.py --suite toolsearch33 \
      --live --dotenv .env --artifacts /path/to/new-artifact-directory

## Simulated evaluation user (wave 33)

Run one scenario with Haiku 5.5 as the simulator and TestModel as the target.
The probe caps Haiku at two small requests, records both roles in one
cassette and replays with all live model dispatch denied.

```sh
python3 test/support/live_qualification/run.py \
  --suite evalk33 --live --dotenv .env --budget-usd 0.05 \
  --artifacts /path/to/new-artifact-directory
```

Use `--offline-check` without `--dotenv` to save the plan. The live receipt
prices the observed tokens at published short-prompt rates.
[Haiku 5.5 rates](https://platform.claude.com/docs/en/models/haiku-5-5/overview)

## Budget and privacy assumptions

Every new artifact directory starts its own count0/reservation0 ledger. The
direct profiles reserve 0.01 per admission: both list USD0.10/M input and
0.50/M output, so a 16KiB request with 1024 output tokens costs about a tenth of that. Allocate
the overall authorized wave across model invocations; separate new directories
are not permission to exceed a shared wave budget. Defaults:30 admissions/USD2,
hard accepted CLI maxima80/USD5. Reservations per admission default to0.025GPT4,
0.05Luna,0.60reasoning text; `--reserve-usd` can raise, not lower, those defaults.
The cap is on **operational reservations**, not a promise of measured billing.

Luna's0.05 reservation was explicitly approved for this bounded synthetic input:
16KiB projected canonical input including instructions, function/output envelopes,
native schema and history, at most10 messages, max output256/length16. The source
experiment confirmed actual TCP bodies≤16KiB and boundary16384/+1 rejection before
IO. A64Ki token allowance with worst observed rates0.0000005input and0.0000015output
gives0.033152USD, rounded to0.05. The allowance is conservative operational reasoning,
**not a mathematical tokenizer bound or an invoice**. Recheck catalog/endpoint
prices and reservation assumptions when changing the target, rates or fixture.
Reasoning tokens are already included in output usage, never added again.

Artifacts contain only synthetic prompts/receipts, public semantic messages and
allowlisted metadata. No user-provided data belongs in this gate. They include
manifest, results, exact admission ledger, input measurements, summary and process
log; a refused directory reuse does not overwrite the prior log. Default offline
suite integration should only check opt-in/fixtures, never invoke `--live` silently.

## Offline checks

```sh
python3 test/support/live_qualification/run.py
# expected exit64, zero Model/network/key IO

# Responses phase cases use loopback JSON and SSE with a synthetic credential.
python3 test/support/live_qualification/run.py \
  --offline-check --model openai:gpt-6-luna \
  --cases phase_tools_sync,phase_tools_stream,phase_continue_sync,phase_continue_stream \
  --artifacts /tmp/exagent-g3/offline-phases-01 --max-admissions 8 --budget-usd 0.10

# Other direct cases validate agent definitions without Model IO.
python3 test/support/live_qualification/run.py \
  --offline-check --model anthropic:claude-haiku-5-5 --artifacts /tmp/exagent-g3/plan-anthropic

# Integration suite: compiles and skips every case (no key reaches the child).
python3 test/support/live_qualification/run.py \
  --offline-check --suite integration --providers openai,anthropic,openrouter

python3 test/support/live_qualification/run.py \
  --offline-check --model openai/gpt-6-luna \
  --catalog /path/to/public-catalog-snapshot.json \
  --artifacts /tmp/opencode/exagent-gate-fixture-new \
  --cases tools_stream,native_sync --max-admissions 10 --budget-usd 1.0
```

The supplied worker verification used no extra live inference: no-optin64; two
Luna fixture cases3TCP/1effect with a fresh ledger3; reasoning-text fixture1TCP/
0effects with a separate ledger1; directory reuse exit1 with old ledger unchanged.
ROOT integration records its own hashes and offline executions in the unit archive,
not a relabeling of those earlier worker results. Temporary artifact paths above
are examples, not required machine-specific source IDs or runtime dependencies.
