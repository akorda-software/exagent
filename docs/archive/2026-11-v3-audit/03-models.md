### Capa de modelos

**Responsabilidad.** Frontera de *una* interacción con el proveedor: el core entrega
mensajes canónicos y `ModelRequestParameters` y recibe una `Message.Response`
validada (o un stream de eventos provisionales con un único terminal) junto al
modelo actualizado. El backend general es ReqLLM oficial stock. El loop, la
autoridad, la ejecución de tools, la validación Ecto, los límites y la persistencia
pertenecen a ExAgent. Fallback compone candidatos y Test ejecuta runs offline.

**Módulos.**
- `ExAgent.Model`: el behaviour y el dispatch (`request/4`, `request_stream/4`, `profile/1`, `continuation_binding/1`, `resolve/2`).
- `ExAgent.ModelRequestParameters`: el contrato de cada petición (tools, output, `final_step`, `deadline`, `idempotency_key`, `tool_call_deltas`).
- `ExAgent.ModelProfile`: las capacidades declaradas que el core negocia.
- `ExAgent.Models.ReqLLM`: el único adapter general, sobre `generate_text/3` y `stream_text/3`+`process_stream/2` públicos.
- `Models.ReqLLMEnvelope` (privado): el sobre `{"arguments": …}`, el subset de schema y el codec `exagent.arguments/1`.
- `Models.ReqLLMBuffered` y `Models.ReqLLMStream` (privados): guardian+worker que poseen el IO y aplican los plazos y los límites.
- `Models.ReqLLMPromptCache` y `Models.RetryAfter` (privados): `prompt_cache` y el parseo de `Retry-After`.
- `Message.Continuation` (privado): valida los datos de continuación persistidos en `Response.continuation`.
- `ExAgent.Models.Fallback`: reintentos y respaldo expuestos como un único Model.
- `ExAgent.Models.Test`: modelo guionizado sin red.
- `ExAgent.Observability.ReqLLM` (+ `.Metrics` y `.Maintenance`): el bridge OTel integrado.

**Contrato público.**

*Behaviour.*
- `request/4 :: {:ok, Response, model} | {:error, term}`. El modelo devuelto es el estado: Test lo avanza y ReqLLM lo devuelve sin cambios.
- `request_stream/4` es opcional y devuelve `Enumerable | {:error, _}`. Eventos: `{:text_delta, bin}`, `{:thinking_delta, bin}`, `{:usage, %Usage{}}` (snapshot acumulado que sustituye al anterior, no un delta) y `{:tool_call_delta, %{index, name | nil, fragment}}`, este último solo con `params.tool_call_deltas`. Siempre hay exactamente un terminal: `{:response, resp, model}` o `{:error, r}`.
- El dispatch del stream normaliza los casos anómalos: un evento ajeno da `{:invalid_stream_event, e}`, un final sin terminal da `:incomplete_stream` y la falta de callback da `{:unsupported, :streaming}`. Un halt cierra la fuente.
- `model_name/1` y `system/1` son obligatorias, locales y rápidas. Si fallan al abrir el ámbito, el run devuelve `{:model_request_failed, :invalid_model_identity}` sin contar ninguna petición.
- Callbacks opcionales:
  - `profile/1`: si falta, se usa `%ModelProfile{}` (todo false, `accounting_quality: :unknown`).
  - `validate_resume/4`: preflight sin IO, obligatorio para una continuación persistida (si falta, `:model_continuation_preflight_required`).
  - `continuation_binding/1`: JSON de ≤4096 B sin credenciales; si falta, `{:ok, nil}`. Sus errores se normalizan a `:invalid_model_continuation_binding` o `:model_continuation_binding_too_large`.
- Reglas de la respuesta: los IDs de tool call son strings UTF-8 de 1..512 B, distintos entre sí (con `nil`, ExAgent genera uno). La respuesta debe ser JSON-portable si se persiste. `Model.request` rechaza un historial con payload omitido (`:omitted_payload_history`).
- El core rechaza las tools sin `supports_tools: true` y el output native sin `supports_json_schema_output: true`. Un límite strict con `accounting_quality: :normalized` rechaza antes del IO.
- Campos de `ModelRequestParameters`:
  - `function_tools`: la lista ejecutable efectiva.
  - `final_step`: las tools siguen declaradas, pero sus llamadas no se ejecutan.
  - `deadline`: monotónico en ms; no se persiste.
  - `idempotency_key`: solo en los reintentos de continuación. ReqLLM lo envía como cabecera `idempotency-key`, y solo con un perfil de tools.
  - `instructions`: metadato. La fuente de instrucciones son los mensajes.
- `Model.resolve/2`:
  - Un struct custom se devuelve tal cual; si además lleva opciones, `:custom_model_options`.
  - `"test"` y `"test:label"` dan un modelo Test.
  - Un string, un mapa, una tupla o un `%LLMDB.Model{}` pasan por `ReqLLM.model/1` y `Models.ReqLLM.new/1`. Rechaza opciones duplicadas y nunca lee credenciales del entorno.
  - La presencia en el catálogo no habilita tools ni streaming.

*Models.ReqLLM.*
- Campos: `model`, `api_key` o `auth_token` (solo Anthropic, como OAuth bearer), `base_url`, `total_timeout`, `tool_profile`, `output_profile`, `reasoning_mode`, `reasoning_effort`, `prompt_cache`, `foreign_history` (`:reject` por defecto o `:portable`), `provider_options` y `http_options` (`:adapter`, `:receive_timeout`).
- Perfiles:
  - Sin perfil: texto buffered, sin tools ni stream.
  - `:chat_tools_v1`: provider `:openai`, `extra.wire.protocol: "openai_chat"`, `tools.enabled` sin strict y `provider_options: []`.
  - `:openrouter_chat_tools_v1`: provider `:openrouter`, el mismo wire, más `openrouter_provider` acotado (order/only/ignore con 1..32 ids, allow_fallbacks, require_parameters) y los campos de atribución `app_title`/`app_referer`.
  - `output_profile: :chat_json_schema_v1`: solo con `:chat_tools_v1` en modo nil o `:none`. Envía un `response_format` json_schema con `strict: false`.
- `reasoning_mode`:
  - `nil` exige `reasoning.enabled == false`.
  - `:none` exige reasoning enabled, effort con `"none"` y `thinking.disable_supported`. Envía `reasoning_effort: none`, exige temperature nil y limita max_tokens a 1..4096 (4096 por defecto). En OpenAI va como `max_completion_tokens` y en OpenRouter como `max_tokens`.
  - `:enabled` solo existe en OpenRouter. Guarda y reenvía `reasoning_details` y las partes Thinking sin transformarlas, y sustituye todo tool_choice forzado por `auto`. Admite `reasoning_effort` (`:minimal`..`:xhigh`) validado contra los valores declarados.
- `tool_choice`:
  - `final_step` con output tool: esa tool por nombre.
  - `final_step` con function tools y texto permitido: `none`.
  - Texto permitido: `auto`.
  - En otro caso: `required`.
- Opciones que el adapter fija siempre: `max_retries: 0`, `json_repair: false`, `strict: false`, callbacks noop, `telemetry: [payloads: :none]`, `on_unsupported: :error`, `redirect: false` y `total_timeout: :infinity` interno.
- Timeouts:
  - receive: `ModelSettings.timeout`, si no `http_options[:receive_timeout]`, si no 60 000 ms, siempre acotado por el plazo restante.
  - `total_timeout` en buffered: nil hereda `:req_llm, :total_timeout` (∞).
  - `total_timeout` en stream: nil es 60 000 ms; un valor explícito debe estar en 1..300 000.
  - El guardian aplica `min(deadline del run, plazo de la operación)`.
- Stream: solo con perfil de tools, sin `http_options[:adapter]` y con `max_tokens` de 1..4096 (4096 por defecto).
- Entrada: texto o partes `text`/`image_url`/`image`/`file`. Una imagen exige la modalidad `:image`. Un PDF exige la modalidad `:pdf` y un provider openrouter, anthropic o google.
- `prompt_cache`:
  - OpenRouter: `true` o `[ttl: "5m" | "1h"]` añade `cache_control` al último mensaje system y al último mensaje.
  - OpenAI: `[key: k]` envía `prompt_cache_key`.
  - El resto de providers lo rechaza. No forma parte del binding.
- Errores: siempre `%RequestError{}`.
  - Antes del IO, `provider: :req_llm` con `reason` del vocabulario `{:invalid_option, f}`, `{:unsupported_options, kind}`, `{:unsupported, what}`, `:missing_credentials`, `:invalid_base_url`, `:invalid_tool_arguments`, `:continuation_{target,routing,mode}_mismatch`, `{:stream_limit, :chunks | :chunk_bytes | :response_bytes}` o `{:observability_conflict, :req_llm_bridge}`.
  - Del proveedor: `reason: :model_request_failed` con `status`, `retry_after_ms` y `transport`, o bien `{:timeout, :total}`.
  - Un finish distinto de stop/tool_calls da `{:incomplete_response, finish}`, con `partial_response` validada o nil.

*Formatos persistidos.*
- `Response.continuation` (JSON con claves cerradas):
  - v1: `{version, provider, model, endpoint, message_metadata, reasoning_details[7 claves]}`.
  - v2: v1 + `arguments_codec: "exagent.arguments/1"`, con perfil de tools.
  - v3: v2 + `reasoning_mode: "none"`, para OpenAI none.
  - v4: v2 + `reasoning_mode: disabled | none | enabled` + `routing`, para OpenRouter.
- `ToolCall.metadata["arguments_codec"]`. El historial guarda argumentos lógicos y el sobre se aplica al proyectar.
- Binding ReqLLM v1: `adapter: "req_llm"`, provider, model, endpoint efectivo, tool_profile, output_profile y reasoning_mode, más `capabilities` en none/OpenRouter y `routing` en OpenRouter. Sin perfil y con modo nil, el binding es nil.
- Binding Fallback: `{"adapter": "exagent.fallback", "version": 1, "models": [...]}`.
- ReqLLM marca `Usage.accounting` v1 con `source: "req_llm"` y `quality: "normalized"`. El coste en USD del proveedor se convierte una vez a céntimos estimados.

*Models.Fallback.*
- `new/1` valida el árbol y la unicidad de claves, y lanza ArgumentError si falla. Defaults: `max_retries` 2 (0..10), `backoff_ms` 500, `max_backoff_ms` 8000, `retry_statuses` [408, 429, 500, 502, 503, 504, 529] y `retry_transport` false. Un grupo inválido en un run devuelve `{:model_request_failed, {:invalid_option, f}}` con cero peticiones.
- Plan: hasta `max_retries+1` intentos por candidato y después el siguiente.
- Solo reintenta un `RequestError` sin `partial_response` cuyo status esté en `retry_statuses`. Con `retry_transport: true` reintenta también los fallos de transporte y `{:timeout, :total}`.
- Espera: `max(backoff con jitter, Retry-After)`. Si supera `max_backoff_ms` o el plazo, salta al siguiente candidato.
- Preflight: `validate_resume/4` se llama al llegar a cada candidato y tras adoptar un estado nuevo. Solo `:continuation_target_mismatch` sin status, transporte ni parcial salta al candidato. Cualquier otro error es terminal, también dentro de un grupo anidado.
- Streaming: solo reintenta si el primer evento es un error; a partir de ahí el stream queda comprometido.
- Estado: adopta el `RequestError.model` válido de cada candidato, y el error del grupo lleva el grupo actualizado o nil. Un éxito malformado da `{:invalid_model_result, r}`.
- Uso: si un intento despachado anterior falló sin informar de uso, el uso de la respuesta (o del parcial) se marca `partial`.
- `profile` es la intersección de los perfiles, y `normalized` contamina al grupo. `model_name/1` y `system/1` informan del primer candidato.
- Emite `[:exagent, :model, :retry]` (`%{attempt, delay}`; `%{model, status, fallback}`) antes de la espera.
- Al agotar los candidatos devuelve el último error despachado (con status y Retry-After) o, si no hubo despacho, el primer mismatch. Si el plazo vence sin despacho: `RequestError{provider: :fallback, reason: {:timeout, :total}}`.

*Models.Test.*
- `%Test{}` responde un texto genérico y `label:` un texto fijo.
- `script:` acepta Response, string, `{:tool_calls, calls}` o una fn de aridad 0/1/2. Un script no vacío y agotado da error en vez de inventar una respuesta.
- En stream emite deltas por palabra (sin fragmentos vacíos) y un terminal. Cada respuesta informa de uso 1/1.
- Su `profile` solo declara `supports_tools: true`, sin native. `validate_resume/4` siempre devuelve `:ok` y no tiene binding.

*Observabilidad.*
- `ExAgent.Observability.ReqLLM.attach/1` acepta `content`, `langfuse` y `metrics: [models: ≤32 labels]`. Dentro de un span Model de ExAgent solo añade atributos permitidos; no crea, cierra ni cambia el estado del span. Fuera de ese contexto delega en el OTelAdapter stock.
- Otro bridge ReqLLM produce `{:error, :conflicting_req_llm_bridge}` en el attach y `{:observability_conflict, :req_llm_bridge}` antes del IO.
- `prune_stale_spans/1` y el hijo `Maintenance` (`ttl_ms`, `interval_ms`) limpian el ETS del bridge.

**Invariantes y guards.**
- Sobre obligatorio `{"arguments": obj}` con `additionalProperties: false`. Stock convierte los argumentos que no son un objeto en `{}`, y sin sobre una tool vacía se ejecutaría con datos perdidos.
- Validación local doble (sobre exterior y schema lógico con JSV) sobre JSON estricto sin claves duplicadas. Cualquier `:error`/`"error"` no nil en `ToolCall.metadata` rechaza: fail-closed ante la pérdida upstream.
- Subset de schema: raíz object o boolean, sin `$ref`, `$defs`, `$id` ni anchors. Anidar un schema bajo `arguments` cambiaría la resolución de sus refs.
- El historial de tools exige el codec `exagent.arguments/1`. Nunca se envuelve historia antigua ni se adivina su versión: eso legitimaría llamadas inválidas.
- El target, el modo y el routing de la continuación deben coincidir, salvo con `:portable`, que descarta reasoning, firmas y metadatos. Sin esta comprobación se reenviarían firmas a otro destino.
- El binding estático pre-IO de endpoint efectivo, ruta y modo cubre el primer POST incierto, que aún no tiene respuesta que lo identifique.
- `max_retries: 0` en el backend mantiene exactos los contadores host y deja en Fallback la decisión de reintentar.
- Ownership del IO: handshake antes del IO, worker enlazado, guardian que monitoriza al owner, `completed_at < deadline`, cierre del StreamResponse en halt, excepción, timeout o muerte del owner, y shutdown de 100 ms seguido de kill. El TimeoutBudget nolink de stock deja sockets huérfanos.
- Una vista y una interacción por enumeración. Los deltas son provisionales: solo el terminal validado autoriza tools u output.
- Límites postdecode del stream: 4096 chunks, 64 KiB por chunk y 1 MiB en total (`external_size`), con una delta sin ACK. No hay cota predecode ni backpressure de extremo a extremo.
- Unos `provider_options` por defecto no vacíos (en la config de la app o en `extra`) rechazan con `{:unsupported_options, :provider_defaults}`: eludirían la allowlist y el binding.
- Anthropic rechaza thinking, reasoning distinto de false, historial con Response y bloques redacted: la continuación canónica no puede hacer su round-trip.
- En native, un refusal expuesto rechaza. No se promete detectar un refusal que stock haya borrado.
- El accounting de ReqLLM es `normalized` porque la API pública no distingue ausente de cero. Los límites strict lo rechazan antes del IO.
- `Retry-After` es un mínimo y no se recorta al techo de backoff (RFC 9110). El plazo se comprueba antes de cada preflight y antes de despachar.

**Decisiones vigentes.**
- ReqLLM oficial stock como backend general único, sin fork, vendor, parche, parser wire propio ni runtime Jido. Así se retira responsabilidad duplicada; lo que stock pierde queda cerrado antes del IO.
- Las capacidades se declaran con un perfil explícito y metadata verdadera, nunca por catálogo o nombre: una spec válida no certifica tools ni streaming.
- Credenciales por instancia, sin lectura del entorno, para que el ownership sea explícito.
- Las instrucciones salen solo de los mensajes. Así no se duplican ni reaparece contenido que un hook retiró.
- Con tools se añade una única guía system sobre el sobre: mejora el cumplimiento sin reparar ni relajar.
- El output native es opt-in y separado (`output_profile` + `output_mode: :native`), con `strict: false` y el changeset como autoridad final. No hay fallback a tool.
- `reasoning_mode` es explícito: `:none` desactiva el razonamiento con evidencia de capacidad y `:enabled` solo existe en OpenRouter, con replay intacto y tool_choice `auto` (Claude 5.x rechaza el forzado).
- La continuación es versionada y existe un binding estático por instancia: un codec de app no puede ocultar un cambio de destino.
- Un terminal incompleto (`{:incomplete_response, f}`) tiene prioridad sobre un fallo de proyección, sin inventar uso.
- El uso es normalizado con cobertura y el coste es una estimación en céntimos. El modo `estimated` es opt-in y exige un `request_limit` finito.
- Fallback es un Model y cuenta una admisión por petición. Solo reintenta fallos sin salida; los de transporte son opt-in porque el proveedor puede haberlos cobrado.
- Cambiar de modelo a mitad de conversación exige `foreign_history: :portable` explícito.
- `tool_call_deltas` es opt-in y solo una vista previa, fuera del historial y de la retención.
- ExAgent es el único productor del span de generación; un bridge en conflicto rechaza antes del IO.
- `prompt_cache` queda fuera del binding porque no cambia la semántica.

**Límites conocidos.**
- Solo OpenAI Chat y OpenRouter Chat ofrecen tools, stream y native. Anthropic queda en texto de un turno (un historial con Response rechaza); Responses, Google y el resto, en texto buffered.
- El texto sin perfil no admite stream. El stream de ReqLLM no emite `thinking_delta` ni `usage` intermedio; el razonamiento llega en el terminal.
- `max_tokens` en stream ≤4096, razonamiento incluido, lo que se queda corto con effort alto.
- No hay cota de RAM predecode: `process_stream` es O(respuesta) y las colas upstream pueden adelantarse.
- Los siblings de tool call que stock borra no se pueden detectar. Un refusal perdido junto a JSON válido puede producir un output válido.
- En buffered, OpenAI Chat de ReqLLM 1.31 no expone `Retry-After`.
- Fallback:
  - `estimate_cost` recibe el grupo y `model_name`/`system` informan del primer candidato.
  - Los reintentos anidados se multiplican.
  - `:portable` no adopta tool calls de un historial sin codec (custom o Test).
- El binding comprueba las URLs configuradas, no DNS, proxies ni transportes custom. El texto sin perfil no tiene binding.
- Con `:enabled`, la compactación puede invalidar firmas. ReqLLM nunca alcanza la calidad `reported`.
- Test no cubre native, eventos de usage, thinking ni tool_call_deltas.

## Discrepancias

- **Fallback y mismatches de ReqLLM (grave).** `lib/exagent/models/fallback.ex:68-71` dice: «otherwise incompatible candidates are skipped». Pero `fallback.ex:263-271` solo salta `:continuation_target_mismatch`, y ReqLLM también devuelve `:continuation_routing_mismatch` y `:continuation_mode_mismatch` (`lib/exagent/models/req_llm.ex:958-976`), que Fallback trata como terminales.
  - Con `foreign_history: :reject`, fallan dos casos: OpenRouter con rutas distintas y OpenAI nil/none frente a OpenRouter. Un historial persistido por el respaldo termina en el primario en vez de continuar, y un 503 previo se pierde frente al mismatch.
  - Contradice `docs/guides/models-and-limits.md:512-513` («A persisted backup conversation can therefore continue») y la decisión «Error de proveedor al agotar candidatos» (design.md ~2707).
  - Ningún test combina Fallback con `openrouter_chat_tools_v1` o `reasoning_mode`.
- **Historial sin continuación (respuestas sembradas por la app o de Test/custom).** El trato depende del perfil:
  - OpenAI con modo nil las acepta como nativas (`req_llm.ex:970-976`, test `req_llm_reasoning_test.exs:307`).
  - OpenAI `:none` las rechaza con `:continuation_mode_mismatch`.
  - OpenRouter las rechaza con `:continuation_routing_mismatch`, salvo con `:portable`.
  - Ninguna guía documenta esta asimetría.
- **`reasoning_mode` nil persistido de dos formas.** El binding OpenAI guarda `"reasoning_mode" => nil` (`req_llm.ex:312`); el de OpenRouter y la continuación v4 guardan `"disabled"` (`req_llm.ex:269`, `req_llm.ex:1248`).
- **`total_timeout` en streaming.** `lib/exagent/settings.ex:12-13` dice que acota «a single buffered operation». El stream también lo usa (`req_llm.ex:458-462`, nil = 60 s, 1..300 000), como indica la tabla de `models-and-limits.md:667`.
- **Versiones desactualizadas en la guía.** `docs/guides/models-and-limits.md:69-75` dice «ExAgent 2.2.4 requires ReqLLM 1.30 … LLMDB 2026.11.2», pero `mix.exs:56` exige `~> 1.31.0`, `mix.lock` tiene llm_db 2026.11.4 y la línea 50 de la misma guía dice 3.0/1.31.
- **`support.md` y el modo `:none`.** `docs/guides/support.md:13` describe `:chat_tools_v1` como «Requires a compatible non-reasoning Chat endpoint». El código admite modelos con razonamiento con `reasoning_mode: :none` (`req_llm.ex:575-582`), y la configuración probada de la guía (`models-and-limits.md:25-41`) es justo ese caso.
- **Campos y modos sin uso:**
  - `ModelRequestParameters.output_mode` y `ModelProfile.output_mode` incluyen `:prompted | :auto` (`lib/exagent/model.ex:12`, `lib/exagent/model_profile.ex:26`), pero el core solo produce `:text | :tool | :native` (`lib/exagent.ex:42,246-267`), aunque ReqLLM acepta `:auto` (`req_llm.ex:869`).
  - `supports_json_object_output`, `supports_thinking` y `default_output_mode` no se consumen en el core: solo los usan Fallback y el profile de ReqLLM.
  - El moduledoc de `model_profile.ex:4-6` promete negociar «forced tool calls, or extended thinking».
- **Campo `received` de Test.** `lib/exagent/models/test.ex:31-33` lo describe como «set by callers in tests», pero el propio modelo lo rellena en `test.ex:113` y nadie lo lee. Crece con cada petición y viaja en el estado del modelo.
- **`thinking_delta` en ReqLLM.** El behaviour documenta `{:thinking_delta, _}` (`model.ex:99`) y stock ofrece `on_thinking`, pero `req_llm_stream.ex:27-42` no lo conecta, ni siquiera con `reasoning_mode: :enabled`. Las guías no lo advierten.
- **design.md:3951 frente al código.** La línea dice que «una reanudación vale si algún modelo acepta el historial», pero el código (`fallback.ex:245-252`) se detiene en la primera aceptación o en el primer error terminal.
- **Forma del error de streaming no soportado.** `req_llm.ex:456` devuelve `{:error, {:unsupported, :streaming}}` desnudo cuando no hay perfil, mientras que `req_llm.ex:489` devuelve el mismo motivo dentro de un `RequestError` cuando el perfil no está cualificado.
- **Otros errores desnudos o crudos.**
  - `Model.request` devuelve `:omitted_payload_history` desnudo (`model.ex:219`); ReqLLM devuelve el mismo motivo dentro de un `RequestError`.
  - Test devuelve la excepción cruda (`test.ex:53-54`), y el dispatch del stream también (`model.ex:290`).

## Candidatos 3.0

- **ALTA — Un único criterio de «historial no apto para este candidato».** Hoy hay tres motivos de mismatch y Fallback solo salta uno, de modo que una conversación persistida o con respaldo mixto falla en terminal. La propuesta es `{:continuation_mismatch, :target | :routing | :mode}`, o que Fallback salte las tres variantes.
  - Fijar en el mismo cambio una regla única para respuestas sin continuación: aceptarlas como texto ajeno en todos los perfiles cuando no tengan tool calls ni thinking, o exigir `:portable` en todos.
  - Los motivos son públicos y los tests los comparan, así que el cambio es incompatible y debe entrar antes de congelar.
- **ALTA — `Models.ReqLLM.new/1` con la misma disciplina que `Fallback.new/1`.** Hoy es un simple `struct!` (`req_llm.ex:191`): las claves duplicadas se resuelven sin aviso por el último valor y toda la validación espera a la primera petición o al binding. Mientras tanto, `Fallback.new` y `Model.resolve/2` ya rechazan duplicados.
  - Ya se demostró el daño en Fallback: `max_retries` duplicado causó POST extra (design 2026-11-22).
  - Propuesta mínima: `ExAgent.Options.unique` + validación offline de forma (tipos, enums, credencial presente, combinación de perfil y modo) con ArgumentError, sin tocar los guards pre-IO.
  - Pasar a lanzar ArgumentError en la construcción es incompatible.
- **MEDIA — Forma de error homogénea en la capa Model.** Todo error de adapter o dispatch debería ser un `%RequestError{}`: `{:unsupported, :streaming}`, `:omitted_payload_history`, `:incomplete_stream`, `{:invalid_stream_event, _}`, las excepciones de Test y los `{:invalid_option, f}` de Fallback. Los consumidores comparan `{:model_request_failed, reason}` y hoy deben cubrir cuatro formas. El changelog 3.0 ya anuncia cambios de forma de errores, así que conviene incluirlo ahí.
- **MEDIA — Podar `ModelProfile` y `output_mode`.** Retirar `supports_json_object_output`, `supports_thinking` y `default_output_mode`, y limitar `output_mode` a `:text | :tool | :native`. Son contrato que los modelos custom implementan sin efecto alguno, y quitarlos después exigiría otra major.
- **MEDIA — `reasoning_mode: :disabled` explícito como default.** Sustituye a nil y elimina la doble representación persistida (`nil` frente a `"disabled"`), lo que alinea el binding OpenAI con el de OpenRouter.
- **MEDIA — Mismo default de `total_timeout` en buffered y stream.** Hoy nil significa ∞ en buffered y 60 s en stream: la misma instancia se comporta distinto según la superficie, y cambiar un default más tarde también rompe compatibilidad. En cambio, subir el techo de 4096 `max_tokens` en stream sería aditivo y puede esperar.
- **BAJA — Hardcodes de módulo en `ExAgent.Model`.** `attempt_settings/3` nombra a Fallback y ReqLLM (`model.ex:205-207`) y `validate_for_run/1` a Fallback (`model.ex:309`). Un modelo compuesto de terceros no recibe el mismo trato. Es interno (`@doc false`) y puede esperar.
- **BAJA — Esquema único de continuación y binding (v5/v2).** Hoy la versión codifica el perfil y el modo (v2 tools, v3 none, v4 OpenRouter) y el binding cambia de forma según el perfil. Solo compensa si se añade otro perfil antes de congelar; si no, introduce otro lector legacy sin beneficio.
- **BAJA — Limpiezas pequeñas.**
  - Quitar `:thinking` de la allowlist de `provider_options` (`req_llm.ex:691`): se acepta pero nunca es utilizable.
  - Eliminar el campo `received` de Test.
  - Retirar los atajos `opencode:`/`zai:` de `resolve/2`, que solo sirven para migrar desde 1.x.
- **BAJA, poco valor** (descartar salvo que surja por otro motivo):
  - Renombrar `:chat_tools_v1` a `openai_chat_tools_v1`.
  - Cambiar `RequestError.reason: :model_request_failed`, que repite la etiqueta del RunError.
  - Retirar `ModelRequestParameters.instructions`.
  - Añadir `profile:` configurable o eventos de usage a Test, y conectar `on_thinking`: son aditivos y pueden ir en 3.x.

## Superado

Decisiones de design.md que ya no aplican y no deben reintroducirse:

- **8.4 (5666):** «conservar y consolidar adapters propios». Lo sustituyen 8.13 y 8.26: hay un único backend ReqLLM y se retiraron los wrappers y los módulos wire.
- **8.15 (6070):** `req_llm ~> 1.24.0`. Hoy es `~> 1.31.0`, pasando por 1.26 y 1.28. El criterio de presencia fiel de uso lo sustituye 8.22.
- **8.17 (6169, 6184):**
  - «uso desconocido, nunca cero» lo sustituye 8.25: `normalized` con cobertura.
  - El rechazo específico de tools en Google/Vertex lo sustituye la cualificación por perfil: solo openai y openrouter.
  - «Streaming se rechaza hasta R1.4» y «native permanece R2.3» están superados.
- **8.18 (6201-6225):**
  - «todas las tools … se rechazan» lo sustituye el sobre de 8.23.
  - «`request_stream` sigue unsupported» lo sustituye 8.24.
  - «thinking solo OpenAI» lo amplía 8.55 con `:enabled`.
- **8.19 (6238):** el receive timeout fijo de 60 s se corrigió: hay precedencia y se acota por el plazo restante.
- **8.23:** «`chat_tools_v1` exige reasoning disabled» lo amplían 8.36 (`:none`) y 8.53/8.55 (OpenRouter).
- **8.24:** «R1.5 continúa unknown» lo sustituye 8.25.
- **8.26 (6721):** «Native JSON sigue R2.3» lo resuelve 8.29.
- **8.36:** «None requires the existing qualified OpenAIChat» lo amplía 8.53 a OpenRouter, con `max_tokens` canónico.
- **3922-3970 (2026-10-12):**
  - «una reanudación vale si algún modelo acepta el historial» lo sustituye la selección ordenada, que se detiene en la primera aceptación o en el primer error terminal (2026-10-23, 2026-11-21).
  - «se fuerza tool_choice en el último paso» deja de aplicar con `reasoning_mode: :enabled`, que usa `auto` (8.55).
- **8.35:** la idea de que los flags de fragmento `invalid_arguments`/`unparseable_arguments` del primer delta vetan una llamada queda descartada. Se admite el JSON final y cualquier `:error` explícito rechaza.
