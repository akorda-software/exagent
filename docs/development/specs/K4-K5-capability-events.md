# K4 + K5 — Capability v2, Event v2, stream tipado y telemetría

Propuesta conjunta: hooks y eventos comparten los mismos nombres de etapa (`run`, `step`,
`model_request`, `tool_call`). Base: `main` en 829d87a, con N2 y K1–K3 ya aplicados.

## 1. Problema y objetivo

- **Los hooks reciben el estado interno.** `before/after_model_request` reciben `%ExAgent.Run{}`
  (`exagent.ex:1719`, `:2069`), lo que obliga a restaurar seis contadores tras cada hook
  (`capability.ex:118-131`). Un hook puede meter en `function_tools` un `%Tool{}` ajeno al
  inventario (`exagent.ex:1782-1806`), que una continuación ya no podrá restaurar.
- **No hay paquete.** `Tool.Search` se cablea dos veces (`search.ex:13-17`, `:159`) y Skills
  reescribe las opciones (`skills.ex:240-270`). Los `after_*` corren en el orden de la lista
  (`capability.ex:139-143`) y no hay hooks de error.
- **La compactación es muda.** Traga sus errores (`compaction.ex:406-415`) y el plazo solo llega a
  `Summary`, por una vía privada (`:420-424`).
- **El stream y los eventos se quedan cortos.** `run_stream/3` solo reenvía texto
  (`run_stream.ex:86-93`) y `:run_step_finished` solo se emite al tener éxito (`exagent.ex:3975`).
  `seq` vive en memoria y no hay backlog (`server.ex:1337-1363`); los hijos no emiten
  (`exagent.ex:560-575`) y los deltas de tool siguen en `deps` (`exagent.ex:2188`).
- **La telemetría filtra contenido.** `[:run, :start]` lleva el `prompt` (`exagent.ex:487-491`).
  OTel usa `exagent.*`/`exagent.content.*` (`open_telemetry.ex:211`, `:519`), así que Langfuse y
  Opik no ven la entrada ni la salida.

**Objetivo:** un único punto de extensión con la política fuera de la cadena, y un único
vocabulario de eventos para el stream, PubSub, `:telemetry` y OTel, con el contenido desactivado
en las trazas.

## 2. Diseño propuesto

### 2.1 Capability v2: paquete y hooks por fases

```elixir
defmodule ExAgent.Capability do   # todos opcionales; `use` = @behaviour + guard 2.x
  @callback tools(cap) :: [Tool.t()]                          # resuelto en new/1
  @callback settings(cap) :: keyword()                        # opciones de ModelSettings.new/1
  @callback instructions(cap, ctx) :: nil | String.t() | [String.t()]   # una vez por intento
  @callback before_model_request(cap, ModelRequest.t(), ctx) ::
              {:ok, ModelRequest.t()} | {:skip, Response.t()} | {:error, term()}
  @callback after_model_request(cap, Response.t(), ModelRequest.t(), ctx) ::
              {:ok, Response.t()} | {:error, term()}
  @callback on_model_request_error(cap, term(), ModelRequest.t(), ctx) ::
              {:error, term()} | {:recover, Response.t()}
  @callback before_tool_call(cap, Part.ToolCall.t(), ctx) ::            # en la tarea de la tool
              {:ok, Part.ToolCall.t()} | {:skip, {:deny, String.t()}} | {:error, term()}
  @callback after_tool_call(cap, Part.ToolReturn.t(), Part.ToolCall.t(), ctx) ::
              {:ok, Part.ToolReturn.t()} | {:error, term()}
end   # cap :: module() | struct(); ctx :: ExAgent.RunContext.t()
```

**`%ExAgent.ModelRequest{}`** es un struct público nuevo y sustituye a `%Run{}`. Son escribibles
`messages` (la proyección), `tools` (las ofrecidas), `settings` y `model`. Son de lectura
`history` (canónica), `inventory`, `output` (`%{mode, tools, object}`), `step` y `final_step`;
cambiar uno da `{:capability_failed, mod, hook, {:read_only, campo}}`. Los contadores ya no son
visibles, así que `runtime_counters/2` desaparece.

**Orden.** Los `before_*` corren en el orden de la lista. Los `after_*` y `on_*_error` corren en
orden inverso, de modo que la primera capability envuelve a las demás.

**Retornos.**
- **`{:skip, resp}` (modelo):** sin IO; `resp` se valida como respuesta del modelo, con uso cero
  explícito, y no cuenta como petición.
- **`{:recover, resp}`:** solo ante `{:model_request_failed, _}`. Las razones de guard (plazo,
  límites, contabilidad, retención, cancelación) nunca llegan al hook, y la petición fallida
  conserva el uso registrado (sin dato, `:partial`).
- **`{:skip, {:deny, msg}}` (tool):** la call queda `:denied` con `msg` (≤4 KiB), sin consultar la
  autoridad ni ejecutar nada.
- **`after_model_request`** cambia las partes, pero no `usage` ni la señal incompleta
  (`length`/`content_filter`); **`after_tool_call`** solo cambia `content`, revalidado como JSON.

**Errores.** `{:error, r}`, una excepción o un throw producen
`{:capability_failed, mod, hook, r_acotada}`, que sustituye a `{:tool_hook_failed, n, r}` en el
catálogo de K2. El fallo cierra siempre el paso: antes del modelo, sin IO; antes de la tool, con
la call `:not_executed` y el run fallido tras el lote; después de la tool, conservando el efecto
confirmado. El throw de cancelación del stream atraviesa los hooks.

**Política fuera de la cadena.** El runtime la aplica siempre sobre la salida de los hooks:
1. La identidad de la call es inmutable y los argumentos efectivos se revalidan con el esquema.
2. La autoridad corre después de todos los `before_tool_call`: `Permissions` ∩ ancestros ∩
   `permission_floor`, más `:approve` o la continuación. Una capability solo puede añadir un
   `deny`: gana la decisión más restrictiva (deny > ask > allow) y nunca concede `allow`.
3. Límites, plazo, concurrencia y retención se comprueban al admitir y antes del despacho.
4. `ModelRequest.tools ⊆ inventory` (los mismos structs); si no, `{:unknown_tool, n}` antes del
   IO. La historia es append-only y la proyección se valida igual que hoy.

`Permissions` no pasa a ser una capability: es autoridad persistida e intersecada en el árbol, y
dentro de la cadena dependería del orden de la lista.

**Inventario único** (en `new/1`). Se concatenan las `tools:` propias y las `tools/1` de cada
capability, en orden: un struct idéntico se deduplica y el mismo nombre con otro struct lanza
`ArgumentError` (K1). `agent.tools` pasa a ser ese inventario, así que la restauración y
`:rehydrate_tools` lo ven sin cambios, porque las huellas de `definition/1` se conservan. Cada
petición parte del inventario completo; los hooks seleccionan y la selección ya no se arrastra.

**Settings e instrucciones.** Los settings, de menor a mayor precedencia, son: `settings/1` de las
capabilities, el agente, el run y el hook. `instructions/2` se evalúa una vez por intento y entra
como `Part.System` tras las instrucciones canónicas de la primera petición de la proyección, nunca
en la historia. El prefijo es estable dentro del run y se refresca en cada run, lo que corrige
«`preload` queda fijado en el primer turno de un Server».

**Compactación.** `compact(messages, opts, ctx) :: {:ok, msgs} | {:no_change} | {:error, t}` con
`ctx = %{deadline, params, run_id, step}`. `Compaction.capability(compactor, opts)` valida al
construir, y `%Compaction.Capability{}` pasa a ser privado. Un error sigue sin ser fatal, pero se
ve en la telemetría (§2.3).

```elixir
defmodule MyApp.Guard do
  use ExAgent.Capability
  @impl true
  def before_model_request(_cap, req, _ctx), do: {:ok, %{req | messages: redact(req.messages)}}
  @impl true
  def before_tool_call(_cap, %{tool_name: "wire_money"}, %{deps: %{readonly: true}}),
    do: {:skip, {:deny, "Read-only session."}}
  def before_tool_call(_cap, call, _ctx), do: {:ok, call}
end
ExAgent.new(model: m, capabilities: [Tool.Search.new(deferred: mcp_tools), MyApp.Guard,
  Memory.capability(mem, scope: &(&1.deps.user_id), preload: [max_bytes: 8_000])])
```

**Alternativas descartadas.**
- **`wrap_*` con `next` (Plug).** El journal durable corta cada etapa en fases: la proyección
  capturada antes del modelo, `call_prepare` antes de la tool y el resultado bruto confirmado
  antes de `call_wrap` (`exagent.ex:3066-3073`, `:3253-3263`). Una clausura no se reanuda a medias
  tras un crash, un reintento persistido o una pausa; por eso tampoco hay `wrap_run`. Además, un
  `next` invocado dos veces sería un replay.
- **`tools/2` dinámico por run.** Sacaría los duplicados de la frontera de `new/1` y haría
  depender las huellas de `deps`.

### 2.2 Stream tipado y Event v2

El loop emite elementos internos `{type, data}` a un sink que acepta cualquier proceso, también
las tareas de tool y los hijos. `run_stream/3` y `resume_stream/3` los entregan con datos vivos, y
`Server`/`Session` los envuelven en `%Event{version: 2, type: type, payload: Event.payload(type,
data)}`. El terminal se mantiene, `{:result, r}` (éxito o pausa) o `{:error, %RunError{}}`, y en
PubSub corresponde a `:run_finished`, `:run_paused` o `:run_failed`. **Regla de evolución:** un
consumidor ignora los tipos que no conoce, y los tipos nuevos son aditivos en 3.x.

| `type` | `data` en el stream (vivo) | Diferencia en el payload JSON | Contenido |
|---|---|---|---|
| `:run_started` | `run_id root_run_id parent_run_id attempt_id` | + `prompt` | `prompt` |
| `:run_step_started` | `step` | — | — |
| `:text_delta`, `:thinking_delta` | `step text` (provisional) | — | `text` |
| `:tool_call_delta` | `step index name fragment` (opt-in `tool_call_deltas: true`) | — | `fragment` |
| `:model_response` | `step response` (efectiva tras los after; autoritativa) | `Message.to_json` | `response` |
| `:tool_call_started` | `step call` (validada y autorizada) | `tool_name tool_call_id args` | `args` |
| `:tool_call_finished` | `step return duration_ms duration_measured`; una por call | `tool_name tool_call_id status content …` | `content` |
| `:tool_data` | `step tool_call_id tool_name part_id name data transient` | — | `data` |
| `:approval_requested` | `continuation` (referencia validada) | — | — |
| `:run_step_finished` | `step outcome` (`:continued\|:retry\|:succeeded\|:paused\|:failed`) | — | — |
| `{:child, linaje, elemento}` | solo con `child_events: :all` | Event con el linaje en el sobre | según el elemento |

**Terminales en PubSub.** `:run_finished` lleva `result_payload/1` **sin `messages` ni `steps`**:
solo `new_messages`, porque se difundían hasta 8 MiB de historia por turno. `:run_failed` lleva
`error_payload/1` y `:run_paused` la continuación; los tres llevan `persistence`.

**Sobre v2.** Campos `version: 2`, `id`, `seq`, `emitter_id`, `type`, `source` (`:run | :server |
:session`, sin `:coordination`), `occurred_at`, `namespace`, `agent_id`, `session_id`,
`participant_id` y `request_id`, más el **linaje** nuevo (`run_id`, `parent_run_id`,
`root_run_id`), `payload` y `metadata`.

**Contenido.** Los Events son el canal de la UI dentro de la frontera de confianza de la app y
llevan contenido. La tabla lo clasifica, y `Event.strip_content/1` lo anula antes de enviarlo a
logs o buses externos.

**Cursor y backlog (Server).**
- `Event.cursor(e) :: String.t()` vale `"emitter_id:seq"`, y `Event.after?(e, cursor)` deduplica.
  La opción de arranque `event_buffer: [max_events: 1024, max_bytes: 524_288] | false` se mide con
  `external_size`; los `tool_data` transitorios no entran.
- `Server.events_since(server, cursor | nil) :: {:ok, [Event.t()], cursor} |
  {:error, {:cursor_expired, cursor_actual}}`, más el error de lectura de K2.
- **Reconexión:** suscribirse, pedir `events_since(último)` y descartar los eventos en vivo ya
  vistos. Con un cursor caducado (reinicio o buffer rebasado), releer `history/1`: el estado
  persistido nunca se pierde. Session adopta el sobre v2 en 3.0; su buffer y el log durable, con
  el mismo cursor, son 3.x.

**Datos desde tools.** `RunContext.emit(ctx, name, data, opts \\ []) :: :ok | {:error,
:invalid_tool_data | :tool_data_limit | :not_in_tool_call}`, con las opciones `id:` (`part_id` de 1
a 128 B, por el que la UI reconcilia) y `transient:`. `data` es un mapa JSON estricto de ≤64 KiB,
con hasta 256 emisiones por call. La entrega es síncrona (backpressure que consume el timeout de la
tool); sin sink devuelve `:ok`. Nunca entra en la historia ni en los registros, ni altera el
outcome.

**Hijos.** La opción de run y de petición de Server `child_events: :none (por defecto) | :all`
hace que `run_child/4` herede el sink. **Se retiran** `Server.stream/3` (usar `send_message(stream_text: true)`, que encola),
`deps.on_text_delta`/`on_tool_call_delta` (los sustituyen los elementos del stream) y `:on_event`
en `run/3` (K1). `RunEvent` queda interno.

### 2.3 Telemetría y OpenTelemetry

**`:telemetry`.** Invariante: la metadata de `:telemetry` nunca lleva contenido.
- **`[:exagent, :run, *]`** pierde `prompt` y gana `run_id`, `root_run_id`, `parent_run_id` y
  `attempt_id`. **`[:exagent, :tool, :stop]`** añade `run_id` y `tool_call_id`.
- **Nuevo `[:exagent, :model, :request, :start | :stop | :exception]`,** uno por petición admitida
  (también en los reintentos de output, nunca en un `:skip`). Metadata: `agent run_id root_run_id
  model_request_id step model provider stream finish_reason usage_status usage_quality cost_status
  telemetry_span_context`, más `cost_cents` si se conoce. Las medidas de tokens del `stop`
  (`input/output/cache_read/cache_write/reasoning_tokens`) **solo aparecen si se reportaron**, y
  `exception` lleva `reason` como clase proyectada.
- **`[:exagent, :compaction, :stop]`** mide `duration`, `input_messages` y `output_messages`, con
  metadata `agent run_id step compactor status (:compacted | :no_change | :error) error`.

**OTel, perfil `exagent.gen_ai.v2`.** Se fija a un commit de
`open-telemetry/semantic-conventions-genai` con al menos 2 semanas, registrado en
`exagent.gen_ai.revision`, y sin emisión dual (la 3.0 es major).

| Span | Atributos `gen_ai.*` (nombres exactos según la revisión fijada) |
|---|---|
| `invoke_agent {agent.name}` | `operation.name`, `agent.name`, `conversation.id` (agent_id del Server o session_id) |
| `chat {request.model}` | `provider.name`, `request.model`, `response.model`, `response.id`, `response.finish_reasons`, `usage.input_tokens`, `usage.output_tokens`, `usage.cache_read.input_tokens`, `usage.cache_creation.input_tokens`, `usage.reasoning.output_tokens` |
| `execute_tool {tool.name}` | `tool.name`, `tool.call.id`, `tool.type`; en todos los spans, `error.type` si fallan |

`exagent.*` se queda para IDs, `status` (incluido `paused`), la contabilidad inclusiva del run y
`continuation.*`. `exagent.delegation`, `exagent.compaction` y `exagent.checkpoint` siguen siendo
spans internos.

**Contenido opt-in** (igual que hoy: `content: true` más `redact/2`). Los campos del redactor
pasan a ser `:system_instructions`, `:input_messages`, `:output_messages`, `:tool_arguments` y
`:tool_result`, y se exportan en `gen_ai.system_instructions`, `gen_ai.input.messages` y
`gen_ai.output.messages` (en `chat`, la proyección y la respuesta; en `invoke_agent`, el prompt y
la salida final), más `gen_ai.tool.call.arguments|result`. El valor es JSON con el esquema de
mensajes de la semconv (partes `text`, `tool_call` y `tool_call_response`), sin el razonamiento.
Caben 3 campos por span, y un campo que supera el límite se descarta entero. `exagent.content.*`
desaparece.

### 2.4 Persistencia en `health` y en los eventos (A4)

`persistence :: %{mode: :disabled | :snapshot | :atomic, status: :confirmed | :unconfirmed,
revision, error}` tiene la misma forma en `health/1` y en los terminales. Una mutación bloqueada
devuelve `{:error, :checkpoint_pending}` en los dos modos; `%CheckpointError{}` queda solo para la
operación cuyo guardado falló, con su outcome. `checkpoint/1 :: :ok | {:error, r}`.

## 3. Migración

**Módulos de ExAgent.**
- **`Capability`/`Capabilities`:** se reescriben; el runtime de fases va a `ExAgent.Run.*` (tras
  N2) y se añade `ModelRequest`. **Guard 2.x:** `use` lanza `CompileError` si el módulo define
  `before_tool_execute/3`, `after_tool_execute/4` o las aridades 2.x de los hooks de modelo, y
  `new/1` lanza `ArgumentError` si un módulo los exporta. Así un guard 2.x nunca queda inerte.
- **Extensiones:** `Tool.Search` implementa `tools/1` y lee `req.inventory` (se retira
  `Search.tools/1`). `Skills.Gate` aporta `tools/1`, y `new(skills:)` sigue poniendo `Gate`
  primero y `Restore` al final. Memory gana `Memory.capability/2` (la tool más `instructions/2`
  para el `preload`). Compaction pasa a `compact/3` con constructor y telemetría. `OutputLimit` y
  `RepeatGuard` cambian los nombres y los retornos. `Advisor` y `Judge` no usan hooks y no migran;
  hay que corregir el roadmap.
- **`RunStream`:** puente multiproceso con una entrega por demanda. **`Event`, `Server`,
  `Session`, `Telemetry`, `OpenTelemetry` y `RunContext`:** según §2.2–2.4.

**Qué rompe para un consumidor 2.x y cómo migrar.**
1. **Hooks:** renombrar `*_tool_execute` a `*_tool_call`, devolver `{:ok, v}` y usar `req.*`; las
   tools inyectadas en un hook pasan a `tools/1`. Los after van en orden inverso, así que
   `OutputLimit` va **antes** de los hooks que necesitan el resultado completo.
2. **Search y Compaction:** quitar `Search.tools(s)` de `tools:`. `%Compaction.Capability{}` pasa
   a `Compaction.capability(Summary, opts)`, y un compactador propio a `compact/3`.
3. **Stream:** `{:delta, t}` pasa a `{:text_delta, %{text: t}}`, con una cláusula catch-all; los
   callbacks de `deps` pasan a consumir el stream y `Server.stream/3` a `send_message(stream_text:
   true)`.
4. **Events:** `version` 2 con linaje; sin `messages` en `run_finished` (usar `history/1`);
   `run_step_finished` en cada paso.
5. **Observabilidad y persistencia:** reescribir los handlers que leían `prompt`, las consultas
   sobre `exagent.run|model|tool` y `exagent.content.*`, y los redactores por campo; los `case`
   sobre `%CheckpointError{}` en mutaciones bloqueadas, `{:ok, %{record: _}}` o
   `persistence.dirty` pasan a §2.4.

**Formatos persistidos.** No cambian el codec de `Message`, los snapshots de Server v4 y de
Session ni las huellas de las tools: una tool de capability tiene la misma `definition/1`, así que
los registros 2.x con Search restauran igual. Es nuevo el valor de control `"capability_denied"`
en Frame3/10/11, que los lectores 3.0 aceptan (no hay downgrade). Los Events no se persisten.

## 4. Plan por cortes

Del 1 al 9 son **imprescindibles para congelar la 3.0**. El 10 y el 11 son aditivos: 3.0 si caben,
si no 3.1. Cada corte deja la suite verde, y los tests indicados son los que lo falsan.

1. **Forma de Capability v2** (fases, `ModelRequest`, orden, retornos, política, guard 2.x).
   Tests: (a) con `[A, B]`, `before` va A→B y `after` B→A, en modelo y en tool; (b) si un
   `before_tool_call` cambia los args a otros denegados, la call queda `:denied` sin invocarse;
   (c) una tool fuera del inventario da `:capability_failed` sin IO; (d) un
   `before_tool_execute/3` da `ArgumentError`.
2. **Paquete e inventario.** Tests: (a) se pausa ante la aprobación de una tool de capability y se
   reanuda en otro proceso sin `:continuation_tools_changed`; (b) el mismo nombre con otro struct
   da `ArgumentError`, y uno idéntico se deduplica; (c) `instructions/2` se evalúa una vez por
   intento y aparece en la proyección, no en `new_messages`.
3. **Extensiones migradas.** Tests: (a) Search, configurado solo en `capabilities:`, carga y
   reanuda; (b) las suites existentes pasan con el orden nuevo de OutputLimit; (c) xref:
   `lib/exagent/{tool,skills,memory,compaction}` no usa `ExAgent.Run`.
4. **Compaction v2.** Tests: (a) una opción desconocida lanza `ArgumentError`; (b) si el resumidor
   falla, `[:compaction, :stop]` lleva `status: :error` y el run sigue con la proyección
   intacta; (c) un compactador propio recibe `ctx.deadline`.
5. **Sink y stream tipado.** Tests: (a) un run con Test y una tool da la secuencia exacta
   `run_started`, `step_started`, `text_delta`, `model_response`, `tool_call_started`,
   `tool_call_finished`, `step_finished(:continued)` … `{:result, _}`; (b) un fallo emite
   `step_finished(:failed)` antes de `{:error, _}`; (c) sin demanda, el worker y las tareas de
   tool se bloquean tras una entrega.
6. **Event v2 y backlog.** Tests: (a) con el cursor k, `events_since` devuelve k+1..n sin hueco
   frente a los eventos en vivo; (b) otro `emitter_id` da `{:cursor_expired, _}`; (c) en una tabla
   sobre el catálogo, `strip_content/1` anula todo el contenido.
7. **Telemetría.** Tests: (a) un texto canario del prompt nunca aparece en la metadata de ningún
   evento `[:exagent | _]`; (b) hay un `model.request.stop` por petición, también en un reintento
   de output, y con uso desconocido las claves faltan.
8. **OTel `gen_ai.v2`.** Tests: (a) spans y atributos coinciden con el fixture de la revisión
   fijada; (b) sin contenido no hay `gen_ai.*.messages`; con un redactor el JSON cumple el
   esquema, y `:drop` elimina el campo.
9. **Persistencia.** Tests: (a) `health.persistence` tiene las mismas claves en los dos modos;
   (b) `checkpoint/1` devuelve `:ok` en modo atómico; (c) una mutación bloqueada da
   `:checkpoint_pending` en los dos modos.
10. **`skip`, `recover` y `deny`.** Tests: (a) `{:skip, r}` no llama al modelo, no suma peticiones
    y deja el uso en cero explícito; en un run durable da
    `{:unsupported, {:capability_skip, :continuation}}`; (b) `{:recover, _}` ante
    `:deadline_exceeded` se ignora; (c) un `deny` queda `:denied` sin consultar al aprobador y
    registra `"capability_denied"`.
11. **`tool_data` y `child_events`.** Tests: (a) dos `emit` con el mismo `id` salen en orden, y la
    emisión 257 da `:tool_data_limit` sin alterar el outcome; (b) con `:all`, el hijo lleva el
    `parent_run_id` y el `root_run_id` correctos.

**Backlog 3.x:** `{:output_partial, %{step, output}}` con JSON parcial y `cast` sin `required` (sin
tocar el wire de ReqLLM); `skip`/`recover` en runs durables y `ask`/`defer` desde una capability
(K6); un observador `after_run`, `tool.start` y `Telemetry.metrics/0`; el buffer de Session y el
log durable.

## 5. Riesgos y preguntas abiertas

1. **Fases en vez de `wrap_*`.** El roadmap y la investigación piden `wrap_*` con `next`.
   **Recomiendo fases** (§2.1): con clausuras, los cortes del journal no se pueden reanudar y no
   se puede excluir el replay. Hay que corregir el texto de K4.
2. **Inventario estricto.** Los hooks solo eligen y ordenan structs del inventario: ni tools ad hoc
   ni `max_retries` cambiados, que el moduledoc actual sí permite. **Recomiendo sí**, porque es lo
   que hace restaurables las continuaciones y cierra una vía de autoridad.
3. **Contenido en los Events.** **Recomiendo** contenido completo por defecto, clasificado, con
   `strip_content/1`, y quitar `messages` de `run_finished`. La alternativa es una opción
   `event_content: false`, aditiva en 3.x.
4. **Revisión de la semconv.** **Recomiendo** el commit o tag más reciente con al menos 2 semanas,
   sin emisión dual ni `OTEL_SEMCONV_STABILITY_OPT_IN`, porque ExAgent se configura con opciones
   explícitas. **Riesgo:** la semconv sigue en *Development*; la mitigación es el fixture más el
   atributo de revisión.
5. **Backpressure síncrono en las tareas de tool.** Con `emit/4` o `child_events: :all`, un
   consumidor lento consume el timeout de la tool, y una UI parada puede acabar en `:unknown`.
   **Recomiendo** mantenerlo síncrono por la cota de memoria, y documentarlo; la alternativa es
   descartar y contar (`[:exagent, :event, :dropped]`). Coordinar con K1 `tool_call_deltas` y
   `child_events` como opciones explícitas.

## Decisiones del coordinador (2026-11-23)

1. Hooks por fases, no `wrap_*` con `next`. El roadmap ya está corregido.
2. Inventario estricto: un hook solo ofrece tools del inventario resuelto en `new/1`.
3. Los Events llevan el contenido completo y clasificado: son canal interno de la aplicación. `strip_content/1` se ofrece para exportarlos. Trazas y telemetría siguen sin contenido por defecto.
4. Se fija un commit de la semconv GenAI de al menos 2 semanas de antigüedad, sin emisión dual del perfil antiguo.
5. Se mantiene el backpressure síncrono en las tareas de tool y se documenta que consume el timeout de la tool. Hay que coordinarlo con K1 y K3 (P5).
6. Entran en 3.0 los cortes 1–9. Los cortes 10–11 entran si no retrasan la ventana; `output_partial` va a 3.x.
