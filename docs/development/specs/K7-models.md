# K7 — Modelos multiproveedor (propuesta)

Depende de K1 (validación en `new/1`, una sola clave `:output`), K2 (`%RequestError{}`,
`{:continuation_mismatch, …}`), K3 (validación de `final_result`, `{:retry, msg}`) y K5 (stream
tipado). Solo ReqLLM 1.31 stock; no toca el gate R1.2, los límites ni la autoridad local.

## 1. Problema y objetivo

Tools y stream solo existen con `:openai`/`:openrouter` y un `extra.wire.protocol: "openai_chat"`
explícito (`req_llm.ex:548-556`). En llm_db 2026.11.4 hay 66 modelos OpenAI `openai_responses`
frente a 13 `openai_chat`, y ningún Anthropic, Google u OpenRouter declara wire: un spec de
catálogo nunca tiene tools. Anthropic queda bloqueado incluso en texto multiturno por un guard
temporal (`:631-640`, `:1174-1179`). Un modelo real pide ~15 líneas sin validar
(`models-and-limits.md:25-41`, `req_llm.ex:191`). Los defaults son incoherentes: `reasoning_mode`
`nil | :none` (`:183`, `:312`), 60 s en stream frente a `:infinity` en buffered (`:459`,
`req_llm_buffered.ex:11`), Fallback que solo salta el mismatch de destino (`fallback.ex:263-271`)
y una regla sin continuación distinta por perfil (`req_llm.ex:958-985`). Quedan restos:
`ModelProfile`/`output_mode` muertos (`model.ex:12`), salida única `"final_result"`
(`exagent.ex:78`, `output_resolution.ex:16`) y resultado como mapa abierto (`exagent.ex:58-76`).

**Objetivo 3.0:** `ExAgent.new(model: "anthropic:claude-sonnet-5-5", tools: [...])` funciona a la
primera con tools y streaming, igual con OpenAI Responses y Gemini, sin elegir perfil y con los
mismos guards. Perfil, binding, continuación, salida y `Result` quedan congelados para que 3.x sea
aditivo.

## 2. Diseño propuesto

### 2.1 Un modelo en una línea y resolución del perfil

```elixir
agent = ExAgent.new(model: "anthropic:claude-sonnet-5-5", tools: [MyApp.Weather])
{:ok, %ExAgent.Result{output: text}} = ExAgent.run(agent, "¿Qué tiempo hace en Bilbao?")
{:ok, stream} = ExAgent.run_stream(agent, "¿Y mañana?")     # tools + streaming, mismo perfil

# Forma explícita (multitenant, endpoint propio, reasoning): misma resolución, sin env.
model = ExAgent.Models.ReqLLM.new(model: "openai:gpt-5.5", api_key: key,
          reasoning_mode: :enabled, reasoning_effort: "medium", total_timeout: 120_000)
ExAgent.new(model: model, tools: [MyApp.Weather], output: MyApp.Invoice)
```

`Model.resolve/2` envía cualquier `"proveedor:id"` a `Models.ReqLLM.new/1`. Ese constructor valida
con el helper de K1 (`ArgumentError` que nombra la clave sin su valor) y resuelve llm_db en local,
sin IO.

```elixir
@spec new(keyword()) :: t()
opts :: [model: String.t() | LLMDB.Model.t() | map(), profile: :auto | profile(),
         api_key: String.t(), auth_token: String.t(), base_url: String.t(),
         reasoning_mode: :disabled | :enabled, reasoning_effort: String.t(),
         total_timeout: 1..300_000, foreign_history: :reject | :portable,
         prompt_cache: boolean(), provider_options: keyword(), http_options: keyword()]
@type profile :: :chat_tools_v1 | :openrouter_chat_tools_v1 | :openai_responses_v1
               | :anthropic_messages_v1 | :gemini_v1 | :text_v1
```

`profile: :auto` es el default. `new/1` lo resuelve a un átomo concreto y lo guarda. La
resolución usa el proveedor y la superficie que declara el catálogo, nunca el nombre del modelo, e
ignora la inferencia por nombre de `request_plan.ex:256-316` cuando el wire es nil. Un perfil
explícito que contradice al catálogo da `ArgumentError`.

| Perfil persistido | `:auto` si | tools+stream | `:native` | reasoning |
|---|---|---|---|---|
| `:chat_tools_v1` (actual) | `:openai` y wire `openai_chat` | sí | `json_schema`, strict false | `:disabled` |
| `:openrouter_chat_tools_v1` (actual) | `:openrouter` (su única superficie es chat) | sí | no | ambos (`:enabled` con `auto`) |
| `:openai_responses_v1` | `:openai` y wire `openai_responses` | sí | `text.format`, strict false | ambos |
| `:anthropic_messages_v1` | `:anthropic` | sí | no en 3.0 | ambos |
| `:gemini_v1` | `:google` | sí | no en 3.0 | `:enabled` si no se puede desactivar |
| `:text_v1` | otro proveedor, o `:openai` con wire nil | solo texto buffered | no | `:disabled` (hoy `tool_profile: nil`) |

Qué se cualifica con stock en cada perfil, sin parser propio:

- **Anthropic.** El `tool_use.input` objeto llega como `function.arguments` JSON, así que el sobre
  R1.2 se valida igual que en chat. El thinking firmado (`signature`) y `redacted_thinking`
  (`data`) viajan en claves que ya están en `@metadata_keys` (`req_llm.ex:1307`), y el perfil las
  preserva en cualquier modo. Se retiran los guards `:631-640` y `:1174-1179`; su condición de
  retirada («argument identity and complete reasoning continuation») pasa a ser el test de K7.3.
  Con thinking activo no se fuerza `tool_choice`, porque stock lo desactiva en silencio
  (`anthropic.ex:1786-1813`); se usa `auto` con `output_retries`. `:disabled` envía el tipo de
  apagado del catálogo, sin prometer cero thinking.
- **Responses.** Se fuerza `store: false` con `include: ["reasoning.encrypted_content"]`, y nunca
  se envía `previous_response_id` (`responses_api.ex:894-904`), que stock usaría como estado de
  servidor. El reasoning cifrado se reenvía desde la continuación. Las tools van con `strict: false`
  aunque el catálogo marque `tools.strict` (`gpt-4o-mini`).
- **Gemini.** Stock borra `additionalProperties` en el wire (`schema.ex:670-682`), así que manda la
  doble validación local, como ya exige R1.2. La `thought_signature` se reenvía tal cual; si falta
  en una continuación nativa, falla cerrada, y el dummy de stock (`google.ex:3143-3196`) solo
  aparece en historia portable. Un usage todo a cero con salida (`google.ex:770-830`) cuenta como
  desconocido, no como 0.

**Reasoning.** `reasoning_mode` pasa a `:disabled | :enabled` (`:none` se renombra y desaparece
`nil`). Si se omite, queda `:disabled` cuando el modelo lo admite (`reasoning.enabled != true` o
`thinking.disable_supported`) y `:enabled` en otro caso (gpt-5.5, Gemini 3.x, Opus 5.5); siempre se
guarda explícito. Un `:disabled` explícito no admitido da `ArgumentError`, y `reasoning_effort` se
valida contra `effort.values`.

**Tiempo y límites.** `total_timeout` vale 120_000 por defecto y acepta `1..300_000`, igual en
buffered y en stream. Se acaban el `:infinity` heredado y la lectura de `config :req_llm`. Los
límites del stream no cambian: `max_tokens ≤ 4096`, 4096 chunks, 64 KiB y 1 MiB. Un presupuesto
de thinking que no cabe en `max_tokens` se rechaza antes del IO, para evitar el ajuste silencioso
de stock (`anthropic.ex:1771-1784`).

### 2.2 Errores de capacidad y regla de continuación (vocabulario de K2)

- **Estáticos, en `new/1`:** tools en `:text_v1`, `:native` en Anthropic o Gemini, unión de salida
  con `:native` y `:disabled` no admitido. Dan `ArgumentError` con modelo, perfil y alternativa.
  Ejemplo: `"anthropic:claude-sonnet-5-5" (profile :anthropic_messages_v1) does not support
  output_mode :native; use :tool`.
- **En runtime, sin IO:** `%RequestError{reason: {:unsupported, cap}, status: nil, transport:
  nil}`, con `cap` en `:streaming`, `:provider_owned_tool`, `:response_part`, `:request_part`,
  `:modality` o `:thinking_budget`. Desaparece `:anthropic_reasoning_continuation`.
- **Regla única:** una respuesta es nativa si su continuación es válida y su forma canónica
  coincide con el binding actual. Si no, es ajena, incluida la continuación nil en cualquier
  perfil. Solo hay una excepción sin opt-in: continuación nil con solo partes de texto, porque no
  pierde nada. Con `foreign_history: :portable` la respuesta ajena se envía como texto y tool calls
  sin reasoning. Con `:reject` (el default) devuelve `{:continuation_mismatch, cls}`: `:target`
  (nil, o proveedor, modelo, endpoint o perfil distintos), `:routing` (routing de OpenRouter) o
  `:mode` (modo o esfuerzo de reasoning). Fallback salta las tres en el preflight y en el resume.

### 2.3 Formatos persistidos

- **Binding v2** (ReqLLM y Fallback): `version: 2, adapter, provider, model, endpoint, profile,
  reasoning_mode ("disabled"|"enabled"), reasoning_effort, capabilities, routing`. `profile`
  sustituye a `tool_profile` y `output_profile` (el modo nativo es propiedad del perfil y su huella
  ya está en el descriptor C7). El v1 se lee canonicalizado (`tool_profile`→`profile`, nil o
  `"none"`→`"disabled"`, sin `output_profile`), así que un registro 2.x coincide con la misma
  configuración. El lector v1 se retira en 4.0.
- **`Response.continuation` v5:** schema cerrado con los campos de v1–v4 más `profile` y
  `reasoning: [item]`, de `kind` `"anthropic_thinking"` (texto, `signature`), `"anthropic_redacted"`
  (`data`), `"responses_reasoning"` (`id`, `encrypted_content`, `summary`) o `"gemini_signature"`
  (`part_index`, `thought_signature`). Cuenta en la retención post-decode. Solo se escribe v5 y los
  lectores v1–v4 siguen (K0). La auditoría 03 decía que v5 «solo compensa si se añade otro
  perfil», y se añaden tres.
- **Descriptor de salida C7 v2:** `{"version":2,"mode":"tool","allow_text":bool,"outputs":[{"name",
  "kind","fingerprint"}]}`. El v1 se sigue leyendo. Al restaurar se resuelve por nombre contra la
  definición actual, sin reconstruir módulos desde JSON. Si la huella no coincide, falla cerrado.

### 2.4 `ModelProfile` y `output_mode`

```elixir
defmodule ExAgent.ModelProfile do
  defstruct supports_tools: false, supports_json_schema_output: false, accounting_quality: :unknown
  @type t :: %__MODULE__{supports_tools: boolean(), supports_json_schema_output: boolean(),
                         accounting_quality: :exact | :normalized | :estimated | :unknown}
end
# ExAgent.Model: @type output_mode :: :text | :tool | :native   (default :tool)
```

Se retiran `supports_json_object_output`, `supports_thinking` y `default_output_mode`, que solo
copia `fallback.ex:200-202`; Fallback intersecta los tres campos que quedan. `:prompted` y `:auto`
salen del tipo. `:prompted` puede volver en 3.x como modo aditivo: viaja como `:text`, con
instrucciones y validación local (I:pydantic-ai 3).

### 2.5 Salida: uniones, nombres persistidos y funciones

```elixir
agent = ExAgent.new(model: "openai:gpt-5.5", tools: [LookupOrder],
          output: [MyApp.Invoice, ExAgent.Output.tool(MyApp.Refund, name: "refund"), :text])
case ExAgent.run(agent, "Procesa el ticket 42") do
  {:ok, %ExAgent.Result{status: :succeeded, output: %MyApp.Invoice{} = inv}} -> book(inv)
  {:ok, %ExAgent.Result{output: %MyApp.Refund{}, output_name: "refund"}} -> :refund
  {:ok, %ExAgent.Result{output: text}} when is_binary(text) -> {:reply, text}
  {:ok, %ExAgent.Result{status: :paused, continuation: ref}} -> {:approve, ref}
  {:error, %ExAgent.RunError{reason: reason}} -> {:error, reason}
end
```

- **Tipo de `output`:** `:text | module() | Output.spec() | [module() | Output.spec() | :text]`,
  con `Output.tool(module, name: String.t(), description: String.t())`.
- **Nombres:** una salida única sigue llamándose `"final_result"`, compatible con 2.x. En una unión
  cada salida es `"final_result_" <> Macro.underscore(último alias)` o el `name:` explícito.
- **Validación en `new/1`:** `^[a-zA-Z0-9_-]{1,64}$`, únicos frente a las tools, y prefijo
  `final_result` reservado para tools y skills (generaliza `skills.ex:82`); colisión →
  `ArgumentError`. `:text` en la lista activa `allow_text_output`; una unión exige `:tool`.
- **Funciones de salida** (K7.6b, aditivo): `Output.function(name, schema_module, (struct,
  RunContext.t() -> {:ok, term()} | {:retry, String.t()} | {:error, term()}))`. Se ejecutan una
  vez al aceptar la salida, antes de persistir `OutputResolution`; deben ser puras o idempotentes,
  porque un crash antes del persist las repite (los efectos van en tools con aprobación).
  `{:retry, msg}` produce un `Part.Retry` que cuenta en `output_retries` (K3). Con C7 el valor
  debe ser JSON; si no, `{:output_not_persistable, name}`.

### 2.6 `%ExAgent.Result{}`, eventos y usage

```elixir
defmodule ExAgent.Result do
  @enforce_keys [:status, :output, :messages, :new_messages, :usage, :run_id, :root_run_id]
  defstruct @enforce_keys ++ [:output_name, :parent_run_id, :attempt_id, :model, :model_request_id,
    :pending_response, :continuation, :continuation_checkpoint, :max_checkpoint_bytes,
    :historical_uncertainty, :cost_cents, :retention, run_step: 0, request_count: 0,
    tool_calls: 0, usage_status: :complete, cost_status: :unknown, effect_attempts: %{}]
  @type status :: :succeeded | :paused | :failed | :cancelled
end
```

`t()` tipa los campos de `exagent.ex:58-76` y los que hoy se añaden con `Map.put`
(`:4061-4163`). `{:ok, r}` solo trae `:succeeded` o `:paused`; `:failed` y `:cancelled` solo
aparecen en `RunError.partial`, y `:running` sale del tipo (el progreso usa el tipo de K5). Sin
derive Jason: contiene el modelo con credenciales, y hoy `Jason.encode!` ya falla por ese struct.

**Eventos, stream y usage.** El evento y el span de petición añaden `exagent.model.profile` y
`exagent.reasoning_mode`, sin contenido y sin tipos nuevos. El `on_thinking` stock
(`stream_response.ex:415,506`) alimenta `{:thinking_delta, text}` (`model.ex:99`,
`exagent.ex:2238`) dentro de los mismos límites. El usage sigue `normalized` (cache y reasoning
tokens cuando stock los da), y los contadores exactos del host no cambian.

**Descartadas.** Parser propio o fork: lo prohíbe 8.22. Capacidades por nombre de modelo:
contradice §6 y se rompe con cada modelo nuevo. Un perfil genérico `:reqllm_v1` que confíe en
stock: ocultaría `store`, el `tool_choice` forzado y el schema recortado, que rompen guards en
silencio. `:portable` por defecto: Fallback dejaría de saltar y se perdería reasoning sin aviso.
`final_result_<Tipo>` también para salida única: rompe los registros 2.x. Mantener `tool_profile`
y `output_profile`: dos claves para una sola decisión.

## 3. Migración

**Módulos.** `Models.ReqLLM` (`profile`, validación, binding v2, `response!` por perfil, fin de
los guards); `ReqLLMStream` (`on_thinking`) y `ReqLLMBuffered` (timeout); `Model` (tipos,
`resolve/2`, error de stream) y `ModelProfile`; `Fallback` (tres mismatch, intersección);
`Message.Continuation` (v5, canonicalización); `OutputResolution` y `Frame` (descriptor v2);
`ExAgent` (`output_config`, nombres de salida en `handle_tool_calls/2` `:2445`,
`check_model_requirements`, `result/3` como struct); `Skills` (prefijo); `Event`, `Eval` y
`OpenTelemetry` dejan el `Access` sobre el resultado (`event.ex:171-188`, `eval.ex:358-380`,
`open_telemetry.ex:344-351`). Guías: getting started de una línea, `models-and-limits.md` (y sus
versiones obsoletas `:69-75`) y `support.md`.

**Qué rompe en 2.x y cómo migrar.**
1. `tool_profile:`/`output_profile:` se borran (queda `:auto`) o pasan a `profile:`.
2. `reasoning_mode: :none` → `:disabled`. El `nil` implícito pasa a resolverse y guardarse
   explícito.
3. El buffered tiene un default de 120 s. Para más, `total_timeout` (≤ 300_000) o stream.
4. `{:error, {:unsupported, :streaming}}` desnudo → `%RequestError{}` (K2).
5. Un `Model` propio que use `%ModelProfile{supports_thinking: …}` no compila: hay que quitar los
   campos retirados.
6. La historia con tool calls sin continuación (por ejemplo del `Test` llevada a ReqLLM) exige
   `foreign_history: :portable`.
7. `result[:x]` → `result.x`. `Map.get` y `%{status: s}` siguen funcionando.
8. `:output_type` desaparece (K1).

**Registros.** Siguen leyéndose v1–v4, el binding v1 y el descriptor v1. Un C7 pausado en 2.x
reanuda en 3.0 si su binding canónico coincide. Lo escrito por 3.0 no se lee en 2.x: no hay
downgrade, y el changelog §2.2 lo dirá.

## 4. Plan por cortes

Offline con `ExAgent.Test.ReqTransport` (`test/support/req_fixture_transport.ex`), en los tres
modos del gate (`:buffered`, `:stream`, `:fragmented`). Los fixtures de wire se graban con
autorización o salen de la documentación del proveedor.

- **K7.1 Contrato base.** Poda de `ModelProfile`/`output_mode`, `reasoning_mode` y su resolución,
  un solo `total_timeout`, `RequestError` en toda la capa, mismatch con Fallback y regla sin
  continuación. Tests: (a) Fallback cuyo primer candidato da `:routing` y luego `:mode` salta sin
  ninguna petición a ese candidato; (b) fixtures de historia v1/v3/v4 de 2.x se reproducen con su
  configuración y dan `{:continuation_mismatch, :mode}` si cambia el modo; (c) continuación nil
  con solo texto se acepta en todos los perfiles, y con tool calls da `:target` salvo `:portable`;
  (d) un transporte lento falla con el mismo `RequestError` en buffered y en stream.
- **K7.2 `:auto`, binding v2 y continuación v5** (los perfiles actuales ya escriben v5). Tests:
  (a) `new(model: "openai:gpt-5.5", tools: [T])` resuelve `:openai_responses_v1` con un transporte
  que falla ante cualquier IO; (b) `:openai` con wire nil y tools → `ArgumentError`, sin inferir
  por nombre; (c) el binding v1 de un C7 pausado en 2.x reanuda sin mismatch; (d) Anthropic con
  `:native` → `ArgumentError`.
- **K7.3 Anthropic Messages.** Tests: (a) la suite R1.2 parametrizada por perfil (sobre no objeto,
  truncado o inválido → cero ejecuciones; vacío o no vacío → exactamente una; terminal incompleto
  → ninguna); (b) el turno 2 reenvía el thinking con la `signature` byte a byte, el mismo
  `tool_use.input` y el mismo `redacted_thinking.data`; (c) thinking con salida obligatoria →
  `tool_choice` `auto` y el thinking se conserva; (d) los thinking deltas emiten `:thinking_delta`,
  y al exceder el límite de chunks hay terminal incompleto con cero efectos.
- **K7.4 OpenAI Responses.** Tests: (a) la suite R1.2; (b) el turno 2 lleva el reasoning con
  `encrypted_content` y `store: false`, sin `previous_response_id`; (c) una tool de `gpt-4o-mini`
  (catálogo con `tools.strict`) viaja con `strict: false`; (d) ida y vuelta de `:native`.
- **K7.5 Gemini.** Tests: (a) la suite R1.2, más un sobre con clave extra rechazado en local con
  cero efectos; (b) la `thought_signature` se reenvía byte a byte; (c) usage a cero con salida →
  desconocido.
- **K7.6 Salida y `Result`** (las funciones van en K7.6b). Tests: (a) con `[A, B, :text]` cada
  rama devuelve su struct y su `output_name`, y el texto un binario; (b) pausa y restauración C7
  con unión devuelven el mismo struct, y un descriptor v1 de 2.x restaura; (c) una colisión de
  nombres → `ArgumentError`; (d) `run`, `run_stream` y `RunError.partial` devuelven
  `%ExAgent.Result{}`.
- **K7.7 Cualificación real y getting started.** `test/support/live_qualification/` (antes `openrouter_qualification`) se
  generaliza a un escenario por perfil (tool, stream y segundo turno con reasoning, con
  presupuesto USD). Se excluye con `EXAGENT_OFFLINE=1` y se lanza solo con autorización del autor.
  El getting started se valida con Anthropic, OpenAI y Gemini.

**Imprescindible para congelar 3.0:** K7.1, K7.2, K7.3, K7.4, K7.6 sin funciones y K7.7, porque
fijan los formatos persistidos y el objetivo de adopción. **3.x aditivo:** K7.5 si no llega a
tiempo; funciones de salida; `:prompted`; `:native` para Anthropic y Gemini; Bedrock (SigV4),
Vertex, Azure y otros OpenAI-compatibles (Groq, Mistral, DeepSeek) cualificados uno a uno;
`ReqLLM.Router` y `fallback_on`/`on_limit` (I:pydantic-ai 9); un techo de stream medido y usage
por perfil.

## 5. Riesgos y preguntas abiertas

1. **Credenciales en una línea.** El §6 fija «por instancia, sin env», así que `"anthropic:…"` no
   funcionaría a la primera. *Recomiendo:* que solo el spec string de `ExAgent.new/1` resuelva la
   clave en cada petición con `ReqLLM.Keys` (opción > `config :req_llm` > variable de entorno).
   No se guarda en el struct, el binding ni las trazas; si falta, `:missing_credentials` antes del
   IO, nombrando la variable. `Models.ReqLLM.new/1` sigue explícito para multitenant.
2. **Reasoning por defecto en modelos no desactivables** (gpt-5.5, Gemini 3.x, Opus 5.5).
   *Recomiendo:* `:enabled` explícito y persistido. Un `:disabled` estricto con `ArgumentError`
   rompería la línea única en los modelos insignia.
3. **Alcance 3.0 (Gemini y funciones de salida).** Gemini suma más incertidumbre en stock: schema
   recortado, firma dummy y usage a cero. *Recomiendo:* Gemini en 3.0 si K7.5 pasa sus fixtures
   antes de congelar, y si no en 3.1 con `:gemini_v1` y su `kind` reservados. Las funciones de
   salida en 3.1, con la API de §2.5 ya fijada.
4. **Límites de stream con thinking.** Con `max_tokens ≤ 4096` y 4096 chunks queda poco margen si
   el thinking consume salida. *Recomiendo:* mantenerlos en 3.0, preferir thinking adaptativo,
   rechazar antes del IO los presupuestos que no caben y subir el techo en 3.x con medidas reales.
5. **Regla única sin continuación.** Rompe la historia `Test` con tool calls que hoy acepta
   `chat_tools_v1`. *Recomiendo:* aceptar la ruptura. Solo el texto se transfiere sin pérdida, y
   `:portable` explícito deja constancia de lo que se pierde. Ponerlo por defecto anularía el salto
   de Fallback.

## Decisiones del coordinador (2026-11-23)

1. **Credenciales:** solo la forma de una línea lee la variable de entorno del proveedor, en cada petición, sin guardar la clave en el struct, el binding ni los snapshots.
2. **Reasoning:** nunca hay un valor implícito `nil`.
   - Por defecto es `:disabled` si el catálogo permite desactivarlo, y `:enabled` si el modelo no lo permite (gpt-5.5, Gemini 3.x, Opus 5.5…).
   - El valor resuelto queda explícito en el binding persistido.
   - Si el host pide `:disabled` y el modelo no lo admite, se lanza `ArgumentError` en `new/1`.
3. **Gemini** entra en 3.0 solo si pasa sus fixtures. Las funciones de salida, `:prompted` y Bedrock/Vertex/Azure van a 3.1 o más adelante.
4. **Límites del stream:** se mantienen 4096 tokens y chunks en 3.0, y se suben en 3.x con medidas reales.
5. **Historias `Test` con tool calls:** se acepta que la regla única de respuestas sin continuación las rompa. La guía de migración indica `foreign_history: :portable`.
6. **Orden y prueba real:** K7 va después de K1 (helper de opciones) y de K3 (validación en la ruta de reintento). La prueba real (K7.7) es parte de G3 y necesita autorización del autor.

## Entró en 3.0: funciones de salida (2026-11-25)

El titular pidió adelantar a 3.0 todo lo previsto para 3.1. K7.6b se implementó con la API de §2.5
y estos ajustes:

- `Output.function(name, schema, fun, opts \\ [])`: el cuarto argumento solo admite `:description`.
  El nombre es libre también con una sola salida, porque la función nombra su propia tool.
- Orden: JSV, changeset, `:output_validators` y después la función, una sola vez. Si un validador
  reemplaza la salida, la función recibe el reemplazo.
- Los fallos son `{:output_function_failed, name, r}`: `r` es `{:raised, msg}` para una excepción y
  `{:invalid_result, _}` para un retorno inesperado.
- La regla «con C7 el valor debe ser JSON» se aplica a todo run con continuación (C7, frames 10/11 y
  delegación durable) y exige JSON exacto: claves string, sin structs ni más átomos que `true`,
  `false` y `nil`.
- El descriptor de salida pasa a v2 si hay alguna función y marca su rama con
  `"kind" => "function"`. El nombre de cada función llega en `ModelRequestParameters.output_functions`.

## Entró en 3.0: native en Anthropic, Gemini sin native (2026-11-25)

- Anthropic: `output_config.format` por la opción stock `output_config` si el catálogo declara
  `json.schema`. El schema del cable es una copia reducida a lo que admite la decodificación
  restringida; lo que no tiene forma (claves dinámicas, objetos libres) da `ArgumentError` en `new/1`.
- Gemini: sin native. Stock solo envía `responseJsonSchema` desde la operación `:object`, cuya
  decodificación une el texto de los thoughts al JSON y lee como stop un prompt bloqueado, los
  huecos que K7.5 cerró en `:chat`. Gemini usa `:tool` o `:prompted`.
- `:prompted` va en su propio corte.

## Entró en 3.0: salida `:prompted` (2026-11-25)

Como preveía §2.4, viaja como `:text`, con instrucciones y validación local:

- `output_mode: :prompted` con un único módulo Ecto. El modo y el esquema quedan en los parámetros
  del run y en el descriptor C7; el modelo recibe `output_mode: :text` sin `output_object`.
- La instrucción es un `Part.System` de la proyección, tras las instrucciones de función y de
  capabilities, con el esquema en JSON canónico. No entra en el historial.
- Se acepta la respuesta entera o un único fence Markdown; el texto alrededor pide corrección.
  Después, JSV y el changeset.
- Las composiciones durables la rechazan con `{:unsupported, :composition_request_projection}`.
