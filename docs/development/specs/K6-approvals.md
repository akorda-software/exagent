# K6 — Aprobación e interrupciones v2 (propuesta de diseño)

Base: `main` tras K0 (quedan Frame3, Frame10, Frame11 y abort2). Depende de K1 (helper de
opciones), K2 (errores), K3 (`Tool.result()` cerrado y aprobación síncrona antes de la tarea) y
K5 (payload de eventos y contenido).

## 1. Problema y objetivo

`decide/4` tiene dos retornos (`%{status, continuation, replayed}` vs `%{record, receipt,
replayed}`, `continuation.ex:158-188`) y `Server.decide/3` solo acepta ID (`server.ex:366-367`).
Solo hay approve/deny (`approval.ex:57-63`) y deny lleva el registro entero a `denied`
(`transition.ex:2206-2210`): sin rechazo por llamada, edición, mensaje ni resultado externo, y
`{:defer, x}` contaría como éxito (`exagent.ex:3629-3657`). Frame10/11 rechazan deny/cancel/expire
(`transition.ex:148-151`, `:872-877`) y no tienen `cancelled` (`record.ex:692`). `get/2` expone
JSON crudo (`continuation.ex:123-133`, guía `:195`); `start` conserva todos los recibos hasta 1024
(`transition.ex:120-121,326-341`) y Server reutiliza el lifetime (`writer.ex:705-709`); `:approved`
es mera presencia (`continuation.ex:505-506`); `ApprovalRequest` no lleva `run_id`/`call_id`.
**Objetivo:** un vocabulario común a callback síncrono y bandeja persistida, interrupciones por
llamada (aprobar, editar, denegar con mensaje, aportar resultado), administración uniforme en los
tres frames y proyección tipada que congele la 3.0 sin congelar el JSON, sin debilitar guards.

## 2. Diseño propuesto

### 2.1 API pública

```elixir
# ExAgent.Permissions — callback :approve síncrono y bandeja
@type decision :: :approve | {:approve, args: map()} | :deny | {:deny, message: String.t()}
# ExAgent.Continuation
@type supplied :: {:succeeded | :failed | :denied | :not_executed, json :: term()}
@type admin_reply :: %{status: run_status(), revision: pos_integer() | nil, replayed: boolean(),
        continuation: reference() | nil, pending: non_neg_integer()} # + record/receipt con diagnostics
@spec pending(Scope.t(), id) :: {:ok, [ApprovalRequest.t() | DeferredCall.t()]} | {:error, term()}
@spec decide(Scope.t(), ApprovalRequest.t(), Permissions.decision() | :cancel, keyword()) :: {:ok, admin_reply()} | {:error, term()}
@spec decide(Scope.t(), id, :cancel | :expire, keyword()) :: {:ok, admin_reply()} | {:error, term()}
@spec supply_result(Scope.t(), DeferredCall.t(), supplied(), keyword()) :: {:ok, admin_reply()} | {:error, term()}
```

**Bandeja.** `pending/2` sustituye a `pending_approvals/2` (no publicado: llegó con la 2.4
integrada en main). Lee aprobaciones y diferidas de una sola revisión, porque un lote puede
mezclarlas y el registro solo vuelve a `ready` cuando todas se resuelven. Cada elemento trae un
`operation_id` nuevo. `%ApprovalRequest{}` añade `run_id`, `call_id`, `definition`
(`%{"id","version"}`) y `decisions :: [:approve | :edit | :deny]`. `%DeferredCall{}` es nuevo:
`id namespace record_id revision operation_id deferral_id run_id call_id tool_name args kind
meta deferred_hash definition`, con `kind :: :external | :input`. `Inspect` oculta args y meta.

**Opciones.** Con solicitud: `actor authorize tool diagnostics` (`tool` solo para editar). Por ID
(`:cancel | :expire`): `record_id revision operation_id actor authorize diagnostics`.
`supply_result`: `actor authorize tool` (obligatoria) `diagnostics`. Clave desconocida o
duplicada → `ArgumentError` (K1); valor de UI inválido (mensaje, args, resultado) → `{:error, _}`.

**Retorno único.** `admin_reply` lo devuelven `decide`, `supply_result`, `recover`, `reconcile`,
`reconcile_model`, `retry_effect` y `acknowledge_history`. `continuation` solo aparece si esta
transición deja vigente `ready`/`approved`; un replay nunca apunta a una revisión posterior.

**Autorización.** `authorize.(actor, op, target)` con `op ∈ :approve | :edit | :deny | :cancel |
:expire | :supply_result | :recover | …`; `:edit` separado permite aprobar sin autorizar
edición. `target` tipado (`id revision operation_id run_id call_id tool_name definition policy
original_args args message result`), con `record` solo como diagnóstico.

### 2.2 Semántica de las decisiones

**Editar, `{:approve, args: a}`.** Exige `tool.name` correcto y `Frame.fingerprint(tool) ==
schema_hash` (`:tool_mismatch`), `Tool.validate_args(tool, a)` (`{:invalid_args, errors}`),
normalización JSON y `max_payload_bytes`; `a === request.args` equivale a `:approve`. Persiste
`decision{action:"approve", actor_id, at, args, args_hash}`; `payload_hash` sigue ligando los
args del modelo. Al reanudar, el loop revalida antes de `begin_effect`, el writer compara bytes
canónicos con `decision.args` y el intent registra los args editados; si la revalidación falla,
la llamada queda `:not_executed`. El `ToolCall` del historial no se reescribe (pregunta 1).

**Denegar, `:deny | {:deny, message: m}`, por llamada y no terminal.** Persiste
`decision{action:"deny", actor_id, at, message}` (UTF-8, 1–4096 bytes; por defecto «The reviewer
denied this tool call.»). El registro pasa a `ready` cuando no queda nada abierto; al reanudar,
la llamada produce `ToolReturn{status: :denied, content: m}` sin intent; en Frame10/11 se cierra
con `call_reject`, razón `"reviewer_denied"`. Para parar el run: `:cancel` (también con solicitud).
El callback síncrono sin `:continuation` acepta el mismo `Permissions.decision()`; K3 lo ejecuta
antes de la tarea y K1 rechaza `:approve` junto a `:continuation`.

```elixir
{:ok, [email, wipe]} = Continuation.pending(store, id)   # mismo lote, misma revisión
auth = [actor: user, authorize: &MyApp.Auth.continuation/3]
{:ok, %{pending: 1}} = Continuation.decide(store, email,
  {:approve, args: %{email.args | "to" => "qa@acme.test"}}, auth ++ [tool: MyTools.send_email()])
{:ok, %{status: :approved, continuation: ref, pending: 0}} =
  Continuation.decide(store, wipe, {:deny, message: "Usa la cuenta de pruebas."}, auth)
```

### 2.3 Tools diferidas externas

**Contrato.** `Tool.result()` (K3) añade `{:defer, meta}` y `{:defer, meta, kind: :external |
:input}`; `meta` es un objeto JSON ≤ 64 KiB que ve el host, nunca el modelo. `:external` (por
defecto): el trabajo sigue fuera y puede tener efecto. `:input`: solo espera un dato; AskUser es
`fn %{"question" => q} -> {:defer, %{"question" => q}, kind: :input} end`.

**Sin replay.** El callable corre tras el ACK de `begin_effect` y su retorno se confirma como
outcome `status: "deferred"` (data `{phase:"deferred", deferral_version:1, kind, meta,
raw_hash}`); el lote se pausa en `batch` como con una aprobación y el callable no vuelve a
invocarse. Si el proceso muere entre ACK y outcome, queda `uncertain` como hoy y `reconcile`
acepta el final o `not_executed`.

**`supply_result/4`** solo escribe datos; es idempotente por `operation_id` con CAS por
revisión, `record_id` y `deferred_hash`; valida `:succeeded` con `Tool.validate_result`; escribe
la fase `raw` ligada a `deferred_hash`. Al reanudar, `after_tool_execute` corre una vez y
`finalize_call` la cierra en `final` con la retención de `tool_return_bytes`, igual que un
callable. Un webhook es un actor más; verificar su firma es cosa del host.

**Cancelar/expirar** con una `:input` abierta termina limpio (`cancelled`/`expired`); con una
`:external` abierta deja `uncertain`, y `supply_result` o `reconcile` registran lo ocurrido.
Sin `:continuation`, o en Composition/Flow (fuera de 3.0), `{:defer, _}` deja la llamada
`:unknown` (el callable sí corrió) con `RunError {:deferral_unsupported, name}`.

```elixir
render = Tool.new(name: "render_video", parameters_json_schema: schema,
  call: fn %{"script" => s} -> {:ok, job} = Renderer.submit(s); {:defer, %{"job_id" => job.id}} end)
# webhook firmado, en otro nodo y tras reiniciar la VM:
{:ok, items} = Continuation.pending(store, run_key)
call = Enum.find(items, &match?(%DeferredCall{meta: %{"job_id" => ^job_id}}, &1))
{:ok, reply} = Continuation.supply_result(store, call, {:succeeded, %{"url" => url}}, auth ++ [tool: render])
if reply.continuation, do: Oban.insert!(ResumeWorker.new(%{id: run_key}))
```

### 2.4 Administración uniforme, `get/2`, `:approved` y recibos

**Frame10/11:** deny por llamada; `:cancel` desde `ready|claimed|pending` → `cancelled`, o
`uncertain` si queda algo sin confirmar; `:expire` desde `ready|pending`; poda de
`cancelled|expired`. `reconcile`, `reconcile_model` y `retry_effect` siguen sin existir en
raíces estructurales (`:unsupported_operation`). Sin edición en 10/11: `decisions` declara
`[:approve, :deny]`.

**`get/2`** devuelve `%{status, kind: :agent|:composition|:flow, revision, record_id, run_id,
pending, effects, retryable_effects, historical_uncertainty, record}`; `record` queda como
diagnóstico sin compatibilidad de campos. Cada efecto, sin args: `%{effect_id, kind:
:tool|:model, run_id, call_id, tool_name, phase: :intent|:raw|:deferred|:final, state:
:running|:uncertain|:confirmed|:retired, status, args_source: :model|:reviewer|nil}`.
`list_runs/2` renombra `pending_approvals` a `pending`.

**`:approved`** exige `ready` almacenado y que el recibo con `revision == record.revision` sea de
`decide` o `supply_result`; tras `recover` o `reconcile` el estado es `:ready`.

**Compactación en `start`** (solo agente; Composition y Flow tienen un run). Quedan el recibo de
`start` y el último de cada uno de los 64 runs anteriores más recientes, con su forma intacta.
`start` queda exento del pre-check de 1024 y `commit` mide el mapa compactado. El anti-reuso de
`run_id`/`continuation_id` se comprueba contra el conjunto previo (cubre 64 runs; IDs
aleatorios de 128 bits y un comando viejo falla por CAS). El 1024 pasa a contar por run.

### 2.5 Server, eventos y errores

**Server.** `Server.decide(server, %ApprovalRequest{} | :run, decision, opts)` pasa de `/3` a `/4`,
simétrica con Continuation; se añaden `Server.pending/1` y `Server.supply_result/4`. Las tres
comprueban `id` y namespace antes de cualquier IO (`:stale_request`), devuelven `admin_reply` y
responden `:result_unconfirmed` si no llega respuesta.

**Eventos.** `:approval_requested` añade `pending: [%{kind, id, run_id, call_id, tool_name}]`;
`:approval_decided` lleva `%{action: :approve|:edit|:deny|:cancel|:expire, approval_id, call_id,
tool_name, continuation}`; nuevo `:deferred_result_supplied` (`deferral_id call_id tool_name
status continuation`); `:tool_call_finished` admite `status: :deferred` y `:tool_call_started`
añade `args_source`. Args, mensaje, meta y resultado no se emiten por defecto (política K5). Sin
telemetría nueva en 3.0.

**Errores (con K2):** `:invalid_decision`, `{:invalid_args, errors}`, `:tool_mismatch`,
`{:invalid_result, reason}`, `:unsupported_decision` (fuera de `decisions`), `:stale_request`
(sustituye al `:invalid_decision` de `continuation.ex:221-235`), `:approval_mismatch`,
`:decision_conflict` (ya decidida/aportada), `:unsupported_operation` (sustituye a
`:unsupported_structural_operation` e `:invalid_frame10_transition`) y `RunError
{:deferral_unsupported, name}`. Cada `rescue` devuelve el error de su operación
(`continuation.ex:353-354`), no `:invalid_reconciliation`.

### 2.6 Formatos persistidos

No cambian las versiones de record, execution ni frame. Cada dato nuevo vive en una estructura
que los lectores 2.x validan de forma exacta y por tanto rechazan (compatibilidad direccional):
decisión con `args`/`args_hash`/`message` (`approval.ex:59-63`); `ready|claimed|completed` con un
deny (`record.ex:985-1005` exige todo aprobado); outcome `status: "deferred"`
(`record.ex:801-806`); en 10/11, `cancelled` y `"reviewer_denied"` (`record.ex:692`,
`tool_evidence.ex:561-564`).

Invariantes y payloads: `pending` exige una aprobación sin decidir o una diferida abierta;
`receipt_reserve` suma una por diferida abierta; `pause` admite un lote solo de diferidas; la op
nueva `supply_result` tiene payload exacto (`effect_id deferred_hash outcome snapshot
progress`); `decide` mantiene el payload de 3 claves en approve/deny simples (digest estable
entre versiones) y solo las decisiones ricas añaden `args`/`message`.

**Registros 2.0–2.3:** todos legibles, sin migración. Un `pending` 2.3 admite el vocabulario
completo y se reanuda con semántica 3.0; `denied` sigue legible (admite `start` y poda) pero no
se escribe (retirada en 4.0); un lifetime atascado en 1024 recibos se libera en su próximo
`start`. Fixtures 2.3: Frame3 `pending`, Flow `pending`, Server con 1024 recibos.

### 2.7 Alternativas descartadas

`approval_version` 2 o Frame12/13/14: duplica validadores de tres frames y el rechazo exacto de
2.x ya basta. Reescribir el `ToolCall` editado (LangGraph): rompe snapshot ligado, hashes del
lote y continuación del proveedor. `decide` por ID para approve/deny: obliga a leer
`approval_id`/`payload_hash` del JSON. `resolve/4` con `resume: EctoSchema` (orchestration 2):
`decide` + `supply_result` ya cubren approve/edit/reject/respond; un esquema por interrupción
cabe en 3.x. Dos bandejas: leen revisiones distintas. Anti-reuso ilimitado: sin cota.

## 3. Migración de lo existente

**Módulos:** `continuation.ex`, `approval.ex`, `approval_request.ex`, nuevo `deferred_call.ex`,
`transition.ex` (deny no terminal, `supply_result`, pausa de diferidas, admin 10/11,
compactación), `record.ex`, `writer.ex`, `frame.ex`/`tool_evidence.ex` (intent ligado a
`decision.args`), `exagent.ex`, `server.ex`, `permissions.ex`; guía, demo, diseño §8, changelog.

**Rupturas para un consumidor 2.x:** (1) `decide(store, id, :approve | :deny, …)` → `pending/2`
+ forma con solicitud; (2) deny ya no termina el run, tampoco en registros 2.x pendientes (para
parar, `:cancel`); (3) mutaciones → `admin_reply`: leer `reply.status`/`reply.continuation` en
vez de `reply.record["execution"]["state"]`, o `diagnostics: true`; (4) `Server.decide/3` → `/4`;
(5) evidencia en `get/2.effects`; (6) clave inválida → `ArgumentError`; (7) un ACK perdido de un
run anterior da `:conflict` y se resuelve con `get/2`. `pending_approvals/2` y `list_runs/2`
solo existen en main: cambiarlos no rompe nada publicado.

## 4. Plan de implementación por cortes

Orden C1 → C2 → C5 → C3 → C4 → C6; C1, C2 y C5 no dependen de K3 ni K5.

- **C1. Bandeja y retorno.** (a) `decide` con solicitud y por ID (`:cancel`) y `reconcile`
  devuelven exactamente las claves de `admin_reply`, `record` solo con `diagnostics`. (b) Tras
  aprobar, `recover` y `reconcile`, `get/2` da `:ready` (hoy `:approved`). (c) `Server.decide/4`
  emite `:approval_decided` con `approval_id`; con otro `id`, `:stale_request` sin IO.
- **C2. Frame10/11.** (a) Flow pausado y cancelado → `:cancelled`, y `prune_page` lo borra. (b)
  Composition con callback `preparing` sin confirmar → `:uncertain`. (c) `reconcile` sobre Flow
  → `:unsupported_operation`; la fixture Flow 2.3 se cancela.
- **C5. Proyección y compactación.** (a) Server duradero (TestModel + ETS) hace 2.000 turnos sin
  `:receipt_limit`. (b) `start` con `run_id` de un run reciente → `:invalid_start`. (c) La
  fixture con 1024 recibos arranca turno. (d) Intent incierto → `state: :uncertain, phase:
  :intent` con el `effect_id` de `retryable_effects`.
- **C3. Decisiones ricas** (test de manipulación primero). (a) Alterar `decision.args` en el JSON
  hace fallar la restauración antes de IO. (b) Lote [A ask, B ask, C allow], A editada y B
  denegada con mensaje, reanudado con procesos y Store nuevos: A recibe los args editados una
  vez, la petición siguiente lleva el `:denied` de B y el resultado de C, C no se repite. (c)
  Args inválidos → `{:invalid_args, _}` sin cambiar revisión; `:edit` denegado con `:approve`
  permitido → `:unauthorized`. (d) Fixture Frame3 2.3 con `{:deny, message:}` → `completed`.
- **C4. Diferidas.** (a) `{:defer, meta}` pausa; con procesos nuevos, `pending/2` da un
  `DeferredCall`; tras `supply_result` + `resume` el modelo ve el resultado y el callable corrió
  una vez. (b) Otro `supply_result` distinto → `:decision_conflict`; mismo `operation_id` →
  `replayed: true`. (c) Cancelar con `:external` abierta → `:uncertain`; con `:input` →
  `:cancelled`. (d) Sin `:continuation` → `{:deferral_unsupported, _}` y la llamada `:unknown`.
- **C6. Cierre.** `approval_demo` edita, deniega con mensaje y aporta un resultado tras reiniciar.

## 5. Riesgos y preguntas abiertas

**Riesgo principal:** la validación del grafo (`tool_evidence.ex`, `frame.ex`) debe aceptar un
intent con args distintos del `ToolCall` solo con una decisión de edición exacta (test C3a).

1. **¿Se entera el modelo de la edición?** Recomiendo que no en 3.0 (como `override_args` en
   Pydantic AI): queda en la decisión, los eventos y `effects`; en 3.x, `notify_model: true`
   puede añadir `executed_args` al ToolReturn.
2. **¿Deny deja de ser terminal, también en registros 2.x pendientes?** Recomiendo que sí (como
   LangGraph, Pydantic AI y LangChain); `:cancel` cubre la parada.
3. **Ventana anti-reuso de 64 runs** (y pérdida del replay de ACKs de runs anteriores).
   Recomiendo aceptarla y documentarla: la alternativa exacta no tiene cota.
4. **Alcance de las diferidas.** Recomiendo solo Frame3 con `{:defer, …}` en 3.0; en 3.x, aditivo
   y sin cambio de formato: `Tool.new(kind: :external)` sin callable (`tool.ex:48`),
   `Tools.ask_user/1`, diferidas en Composition/Flow, `expires_at`, `decide_many`, decisiones
   permitidas por regla de `Permissions` y elicitation MCP.
5. **¿`tool:` o `agent:` para editar y aportar?** Recomiendo `tool:`: mínimo de confianza, no
   depende del inventario de K4 y sirve en ramas de Flow.

**Imprescindible para congelar la 3.0:** C1, C2, C3 (Frame3 completo; en 10/11 al menos deny con
mensaje), C4 en Frame3 y C5, porque fijan retornos, vocabulario y datos persistidos. **Puede ir
en 3.x:** lo de la pregunta 4, edición en 10/11 (declarada en `decisions`), `reconcile`/`retry`
en raíces estructurales, span de telemetría administrativa y `notify_model`.

## Decisiones del coordinador (2026-11-23)

- Se aceptan las cinco recomendaciones:
  - el modelo no se entera de una edición en 3.0 (`notify_model` va a 3.x);
  - deny deja de ser terminal también en los registros 2.x pendientes;
  - la ventana anti-reuso de 64 runs se acepta y se documenta;
  - las diferidas solo van en Frame3 en 3.0;
  - editar y aportar un resultado exigen `tool:`.
- **Motivo de que deny no sea terminal:** alinea la bandeja persistida con el `:denied` síncrono, con el que el run sigue y el modelo se adapta. Para parar se usa `:cancel`.
- **Cortes de 3.0:** C1–C5, con C4 solo en Frame3.
- **Orden:** K6 se implementa después de K3, que fija `:tool_error` y el contrato de retornos en el que se apoya `{:defer, …}`.
