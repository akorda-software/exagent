### Persistencia y continuaciones (C7: aprobación y continuación persistidas)

**Responsabilidad.** Persistir snapshots de conversación (Server/Session) y, de forma
opcional, un registro atómico por ejecución que permite pausar ante una aprobación humana,
sobrevivir a la muerte del proceso o de la VM y reanudar el cursor confirmado sin repetir
efectos. ExAgent no posee la base de datos ni autoriza a nadie: el host aporta Store, plantillas,
códecs y autorización; el registro solo contiene datos y evidencia.

**Módulos.**
- `ExAgent.Store`: behaviour y dispatcher. Callbacks de snapshot (`save/load/list/delete_agent_snapshot`, `*_session_snapshot`) y callbacks atómicos opcionales `capabilities/1`, `load_record/2`, `transition/4`, `scan_records/3`. Además `normalize/1`, `scoped/2`, `require_continuation/2` y la validación de acuses.
- `ExAgent.Store.ETS`: un GenServer propietario de una tabla `ordered_set` serializa las mutaciones. Es efímero (`durability: :ephemeral`). Un tid sin propietario solo admite snapshots mediante un CAS limitado.
- `ExAgent.Store.Postgres`: una tabla (`key text PK, data text, updated_at`) que crea `migrate/2`. Transacción con `FOR UPDATE` y el reloj de SQL. `durability: :durable`.
- `Store.Scope` (interno): namespace confiable. La clave canónica de `RuntimeIdentity` es un prefijo reservado seguido de base64url(JSON `[ns, kind, id]`).
- `ExAgent.Continuation`: API administrativa pública (bandeja, consulta, decisiones, recuperación y poda).
- `Continuation.ApprovalRequest`: struct público de una solicitud pendiente (`Inspect` oculta `:args`).
- `Continuation.Record` (público, «experimental»): envelope, validación, límites, JSON canónico v1 y digest.
- `Continuation.Transition` (interno): reducer cerrado de 48 operaciones con recibos e idempotencia por `operation_id`.
- `Continuation.Writer` (interno): writer efímero por run, enlazado a la raíz. Serializa las transiciones y proyecta las reservas antes de cada IO.
- `Continuation.Checkpoint` (público, «experimental», solo lo usa el Writer): comando CAS exacto pendiente de reintento.
- `Continuation.Frame` (interno): captura, validación y restauración del cursor (agente Frame3, Composition Frame10, Flow Frame11, más los lectores antiguos).
- `Authority`, `Budget`, `ScopeLedger` (internos): autoridad capturada (límites, políticas, concurrencia y deadline) e intersección con la actual; presupuesto activo; ledger2 por ancestro.
- `ToolEvidence`, `Outcome`, `OutputResolution`, `ModelRecovery`, `Retry`, `Delegation`, `CompositionRestore` (internos): evidencia raw/final, reconciliación, reintentos y restauración de árboles y composiciones.
- `ExAgent.Retention` (interno): cotas de bytes y marcador de omisión `version: 1`.
- `ExAgent.CheckpointError`: snapshot no confirmado (`operation`, `reason`, `result`, `revision`).

**Contrato público.**

*Configuración (`:continuation` en `run/3`, `resume/3`, `resume_stream/3` y `Composition/Flow.run`).*
Agente: `store` (resultado de `Store.scoped/2`), `id`, `durability: :ephemeral | :durable`,
las referencias `definition`, `policy` y `model_ref` (`%{"id", "version"}`),
`model_codec: %{dump/1, load/2}`, `expires_at` (clave obligatoria; admite nil) y `lease_ms > 0`.
Son opcionales `deadline_at`, `active_time_limit_ms`, `max_checkpoint_bytes` (1..8 MiB, por
defecto 8 MiB) y `rehydrate_tools`. Composition/Flow añaden `kind: :composition`, `composition`
y `on_writer`, y rechazan claves desconocidas. `require_continuation` exige la capacidad
`:atomic` y exactamente la durabilidad pedida. Si no, devuelve `:unsupported_store_capability`
antes de cualquier efecto.

*Resultado del run.* `status: :paused` no es final. `continuation` es la referencia
`%{version: 1, id, record_id, revision, run_id, attempt_id}`; `attempt_id` cambia en cada claim.
Si la persistencia falló, el resultado lleva además `continuation_checkpoint` (token),
`max_checkpoint_bytes`, `continuation_retention` y `effect_attempts`, y también
`historical_uncertainty` cuando existe. `run!/3` lanza `:run_paused`. `resume*` exige una
referencia completa; si falta algún campo devuelve `:continuation_conflict` antes de cualquier IO.

*API administrativa (`ExAgent.Continuation`, siempre sobre un `Store.Scope`).*
| Función | Efecto | Retorno |
|---|---|---|
| `list_runs(store, %{status, limit 1..100 (50), after})` | Lee una página física con el mismo estado que `get/2` | `{:ok, %{runs: [%{id, status, revision, updated_at, pending_approvals}], cursor}}` |
| `pending_approvals(store, id)` | Solicitudes sin decidir, ordenadas por `approval_id`, cada una con un `operation_id` nuevo | `{:ok, [%ApprovalRequest{}]}`; `[]` si el registro no está en `pending` |
| `get(store, id)` | Consulta de datos; no autoriza nada | `{:ok, %{status, record, retryable_effects, historical_uncertainty}}` |
| `decide(store, %ApprovalRequest{}, :approve \| :deny, actor:, authorize:)` | Decisión de la bandeja; antes de autorizar comprueba nombre y args frente a la revisión vigente | `{:ok, %{status, continuation \| nil, replayed}}` |
| `decide(store, id, :approve \| :deny \| :cancel \| :expire, opts)` | Forma de bajo nivel: `record_id`, `revision`, `operation_id`, `actor`, `authorize` (+ `approval_id`, `payload_hash`) | `{:ok, %{record, receipt, replayed}}` |
| `retry_checkpoint(store, token)` | Reaplica exactamente la transición de datos fallida | igual que `Store.transition` |
| `recover(store, id, opts)` | Revoca un claim con el lease vencido | intents sin resolver → `uncertain`; si no → `ready` o `expired` |
| `reconcile(store, id, effect_id, %{"status","data"}, opts)` | Resultado de tool confirmado por el host (`succeeded`, `validation_error`, `denied`, `failed`, `not_executed`) | `{:ok, %{record, receipt, replayed}}` |
| `reconcile_model(store, id, effect_id, %{response, model_data}, opts + agent/continuation)` | Respuesta efectiva tras los hooks y estado portable; sin IO de modelo | ídem |
| `retry_effect(store, id, binding, opts + accept_duplicate_risk: true, idempotency_key)` | Autoriza un intento nuevo enlazado; no ejecuta | ídem |
| `acknowledge_history(store, id, opts + evidence_hash, allow_evidence_deletion: true)` | Permite borrar más tarde la incertidumbre histórica; no la resuelve | ídem |
| `prune_page(store, before_ms, actor_id, query)` | Borra los terminales elegibles de una página | `{:ok, %{results: [{key, result}], cursor}}` |

`authorize.(actor, operación, target)` debe devolver `{:ok, actor_id}` (texto de 1 a 512 bytes).
Cualquier otro valor, excepción o throw se traduce en `:unauthorized`. Solo se persiste el `actor_id`.
Las opciones se validan como keyword con claves conocidas y únicas antes de leer el registro.

*Estados.* Almacenados: `ready`, `claimed`, `pending`, `uncertain`, `completed`, `denied`,
`expired` y `cancelled`; `failed` solo existe en Frame10/11. La consulta deriva dos más:
`:executing` (claimed con un intent o callback sin confirmar; puede sobrevivir al worker) y
`:approved` (ready con aprobaciones). El claim solo parte de `ready`. Una aprobación parcial
mantiene `pending`, la última aprobación pasa a `ready` y un deny termina en `denied` sin
inventar ToolReturns. `cancel`/`expire` cierran `ready`, `claimed` o `pending`; si hay un intent
en vuelo, el resultado es `uncertain`.

*Errores frecuentes.* `:conflict` (revisión), `:operation_conflict` (mismo `operation_id`
con otro digest), `:record_mismatch` (otro lifetime), `:not_found`, `:invalid_command`,
`:invalid_time`, `:clock_regressed`, `:record_limit`, `:receipt_limit`, `:active_or_retained`,
`:invalid_store_return`, `:unsupported_store_capability`, `:invalid_decision`,
`:invalid_reconciliation`, `:invalid_model_reconciliation`, `:invalid_effect_retry`,
`:invalid_checkpoint_token`, `:invalid_scan`, `:invalid_retention`,
`:model_state_not_persistable` y `:model_state_not_restorable`. En registros estructurales:
`:unsupported_structural_operation` e `:invalid_frame10_transition`.

*Eventos y telemetría.* Server emite `:approval_requested`, `:run_paused` y `:approval_decided`
con la referencia proyectada. La pausa confirmada cierra el intento con `:stop` (Telemetry y
span OTel) y el estado del resultado. Cada reanudación abre un intento nuevo correlacionado.

*Formato persistido (contrato).* Cada clave física `agent:<id canónico>` (o `session:`) guarda
un único JSON: un snapshot clásico **o** un envelope, nunca dos copias autoritativas.
- Envelope: `record_version` 1 (agente, `execution_version` 1) o 2 (Composition/Flow,
  `execution_version` 2, `kind: "composition"`). Campos exactos: `record_version`,
  `record_id`, `key`, `revision`, `snapshot`, `execution`, `receipts`, `created_at` y
  `updated_at`. `execution` contiene `continuation_id`, `run_id`, `request_id`,
  `definition`/`policy`/`model_ref`, `state`, `owner_id`, `attempt_id`, `fence`,
  `lease_until`, `deadline_at`, `expires_at`, `progress` y `effects`.
- Comando: `record_id`, `operation`, `operation_id`, `actor_id` y `payload`. El digest es
  SHA-256 del JSON canónico v1 (claves ordenadas; 1 ≠ 1.0) de `{key, expected, command}`.
  El recibo guarda `digest`, `revision`, `operation`, `actor_id`, `attempt_id`,
  `continuation_id`, `run_id` y `state`.
- Approval v1: `id`, `run_id`, `call_id`, `tool_name`, los args efectivos tras los hooks,
  `schema_hash`, `definition`, `policy`, `requested_revision`, `payload_hash` y
  `decision{action, actor_id, at}`.
- Token v1: `token_version`, `namespace`, `id`, `expected_revision` y `command`.
  Binding de reintento v1: `version`, `record_id`, `revision`, `run_id`, `node_id`, `effect_id`
  e `intent_hash`.
- Frames vigentes: Frame3 para el agente (con `model_binding`, `children` y el ledger
  `scope_version` 2 en la raíz), Frame10 para Composition, Frame11 para Flow y `abort_frame_version` 2.
- Límites: 8 MiB de JSON (menos la reserva de limpieza), ≤256 effects, ≤1024 recibos por lifetime,
  1 a 256 aprobaciones, IDs UTF-8 de 1 a 512 bytes, clave de idempotencia ASCII visible de 1 a 512
  bytes, binding de modelo ≤4096 B y tiempos en ms UTC dentro de 0..2^63-1. El token EFT (formato
  externo de Erlang) no supera `max_checkpoint_bytes`.

*Lectura de formatos 2.x.* Los lectores aceptan record 1/2, Frame 1–11, abort 1/2 y scope 1/2.
Un lifetime nuevo se escribe en 3/10/11. Un lifetime abierto en 7/8/9 sigue escribiéndose en su
versión (`writer.ex:214-229`). Frame1/2 (raíz y árbol) solo se leen con binding nil. No hay
migración automática. La compatibilidad es direccional: los lectores antiguos rechazan los
formatos nuevos.

*Store atómico propio.* `transition/4` debe aplicar el comando dentro de su transacción y
devolver el recibo nuevo junto con el registro de esa misma transacción (revisión `expected+1`,
o 1 desde `:absent`). En un replay devuelve el recibo original y el registro actual. Un delete
confirmado devuelve `%{record: nil, receipt: nil, replayed: false}`. Cualquier otra respuesta
produce `:invalid_store_return`.

**Invariantes y guards.**
- **El acuse prueba el commit, no da permiso.** Un recibo repetido nunca sustituye un claim ni un `begin_effect` frescos. Motivo: un ACK perdido no puede abrir una vía de replay.
- **`begin_effect` se confirma antes de cada IO de modelo o tool, y el outcome después.** Tras el ACK, el loop revalida Scope y deadline justo antes del despacho. Motivo: la espera de persistencia no amplía el permiso de IO.
- **Sin replay.** Un lease vencido solo permite `recover` → `uncertain`. Un intent sin outcome no se repite jamás de forma automática; solo `retry_effect` con riesgo aceptado y una clave de idempotencia. Motivo: no existe garantía exactly-once frente a APIs externas.
- **La incertidumbre se conserva.** El intento original queda literalmente incierto incluso si el reintento tiene éxito. `start` y la poda se bloquean hasta `acknowledge_history`. Motivo: no se borra evidencia por accidente.
- **CAS por revisión, lifetime (`record_id`) y fence.** Los claims cambian owner, attempt y fence sin reiniciar el progreso. Motivo: dos owners nunca confirman la misma revisión.
- **Validación del acuse en el Store** (`store.ex:215-245`): el digest y la revisión del recibo deben ser `expected+1`, y en un commit nuevo también la del registro. Motivo: un adaptador que relee tras el commit podría mezclar revisiones.
- **La autoridad es del host.** `authorize` se ejecuta antes de mutar. El texto del modelo no aprueba nada. Los bytes almacenados nunca resuelven módulos, secretos ni callables.
- **Bindings exactos.** Una aprobación se liga al digest canónico completo (no a la igualdad numérica). Los fingerprints cubren tools, output, `Model.continuation_binding/1` (destino efectivo, modo y capacidades) y `Tool.execution_binding` (endpoint y principal de MCP). Un cambio se rechaza antes de IO. Motivo: una aprobación no puede acabar ejecutando otro destino.
- **Restauración sin plantilla implícita.** Requiere el callback `Model.validate_resume/4` (preflight sin IO), el códec del host y la intersección de la autoridad original con la actual. Restaurar no vuelve a debitar reservas ni recalcula precios. Motivo: un códec no puede ocultar un cambio de destino.
- **Fronteras raw y final del resultado de una tool, ligadas por hashes en ambos sentidos.** Tras un raw confirmado no se repiten ni el efecto ni el after-hook. Motivo: un frame corrupto no puede fabricar un resultado.
- **Validación del grafo en ambas direcciones** (journal/approvals ↔ nodo/request/ledger). Motivo: sin ella se reprodujo el replay de la primera petición de un hijo.
- **Reserva de limpieza.** Se reservan bytes y recibos para recover, reconciliación y cierre (`n = pendientes + 1 + claimed`). Al alcanzar un límite se rechaza la escritura; nunca se expulsa evidencia.
- **Presupuesto activo conservador.** Cada intento debita el saldo antes de IO y solo un checkpoint confirmado devuelve el remanente. La espera humana no consume tiempo activo, pero el plazo UTC y el TTL sí corren.
- **Exclusión mutua de formatos.** Las mutaciones clásicas rechazan un envelope (`:atomic_record_required`) y los listados clásicos lo omiten. Motivo: un runtime no integrado no puede ejecutar el snapshot embebido.
- **Validación antes de escribir.** Los adaptadores del paquete validan los bytes candidatos con su propio lector antes de sustituir la revisión. Motivo: no perder la revisión anterior.
- **Respuesta duradera JSON-portable con claves únicas.** En caso contrario se devuelve `:invalid_checkpoint_response` y el intento queda abierto.

**Decisiones vigentes.**
- Una fila CAS por ejecución con un reducer cerrado, solo datos, sin callbacks — descartados event sourcing, una tabla por frame y un motor de workflows.
- Writer efímero enlazado a la raíz que desaparece mientras espera al humano — el callback `ask` bloqueado no sobrevive a una VM nueva.
- `decide` solo persiste datos; reanudar es otro paso (`resume` o un job) — permite encolar en la misma transacción SQL que la decisión.
- Bandeja `pending_approvals/2` + `decide(request)`, que compara la presentación con la revisión vigente — evita que cada consumidor reconstruya la identidad desde el JSON persistido.
- `list_runs/2` filtra después de una página física, sin índice secundario — no hay que mantener consistencia al restaurar; un ámbito poco frecuente puede exigir muchas páginas.
- `:executing` y `:claimed` comparten el predicado con `recover` — un solo cálculo de estado para la consulta y el listado.
- Las raíces Composition/Flow exponen `retryable_effects: []` — sus transiciones no admiten retry ni reconcile, y se evita ofrecer una acción inviable.
- La clave de idempotencia se entrega en `RunContext.idempotency_key`/`ModelRequestParameters.idempotency_key` (cabecera `Idempotency-Key` en el perfil Chat de ReqLLM) — la deduplicación depende del proveedor.
- `prune_page` busca el primer `delete-N` libre a partir de la revisión leída — un recibo del host podía ocupar `delete-<rev>`.
- `reset_snapshot` mantiene la ejecución y los recibos; un terminal con historia abierta exige reset (`:reset_required`) — no se cierra un batch inventando outcomes.
- `create_cancelled` y `fence_admission` actúan como barrera del abort de Server — matar al writer no cancela un create que ya se envió.
- El cursor de paginación es la clave física completa, aunque supere 4 KiB — truncarla perdería la posición.
- La reconciliación de modelo autoriza la propuesta portable y después ejecuta el códec y el preflight — una política que deniega no ejecuta código del host.
- `max_checkpoint_bytes` (J) mide el token completo; la cota pública es 2H+P+J+64 KiB — el comando del checkpoint contiene historia y frame.
- El fallo de un códec (`raise`/`throw`/`exit`) se captura en `Frame` y se informa como `:model_state_not_persistable`/`:model_state_not_restorable` — el writer no cae y el registro sigue íntegro.

**Límites conocidos.**
- No hay exactly-once ni rollback de efectos externos. Entre el ACK de `begin_effect` y la API externa puede perderse el fence: ese caso queda incierto.
- Los recibos solo se acumulan durante todo el lifetime (también entre `start` sucesivos) hasta 1024. Una conversación duradera larga acaba en `:receipt_limit`.
- Las raíces Composition y Flow no admiten `reconcile`, `reconcile_model` ni `retry_effect`. Además, Frame10/11 rechazan deny, cancel y expire administrativos, y solo se pueden borrar en `completed` o `failed`.
- Tras borrar un registro ya no se garantiza la deduplicación: un job que encuentra `:not_found` arranca un run nuevo.
- `list_runs` no es un snapshot consistente. Las claves de otros namespaces cuentan para el límite de página.
- Postgres usa `statement_timeout` y un timeout de transacción de 5 s fijos (`postgres.ex:406,413`). La DDL, los backups y la disponibilidad son responsabilidad de la aplicación.
- Las copias en memoria y la serialización son posteriores a la materialización; no hay una cota dura de RAM antes de decodificar.
- Los callbacks del host que ya han empezado no se interrumpen. Tampoco hay CAS global entre la fila de Session y la del agente.

## Discrepancias

- **Etiqueta «experimental» obsoleta.** `store.ex:10-13`, `store/postgres.ex:11-14`, `continuation/record.ex:2-3` y `continuation/checkpoint.ex:2-3` dicen «experimental». C7 se publicó en 2.0.0 y la roadmap da R4/R5/G3 por aceptados (`roadmap.md:5790-5791,5839`).
- **Texto anterior a Store.Postgres.** `store/ets.ex:15-17` habla de «a future Postgres store».
- **Deny, cancel y expire no funcionan en Frame10/11.** `transition.ex:141-160` (deny → `:unsupported_structural_operation`) y `transition.ex:772-875` (cancel/expire caen en `nil` → `:invalid_frame10_transition`). `durability-and-approvals.md:221-225` solo menciona que las raíces inciertas no se pueden reconciliar. `pending_approvals/2` lista solicitudes de Flow que después no se pueden denegar. Además, `transition.ex:742-751` impide podar un Flow que esté pendiente, listo o incierto. Ninguna guía lo documenta.
- **Error de `retry_effect` distinto del documentado.** Si el binding no trae `record_id`, devuelve `:invalid_decision` (`continuation.ex:330-350`), aunque `continuation.ex:411-412` documenta `:invalid_effect_retry`.
- **Rescates con el error de otra operación.** Cualquier excepción en `recover`, `retry_effect` o `acknowledge_history` devuelve `:invalid_reconciliation` (`continuation.ex:353-354`).
- **El tipo del resultado omite campos de continuación.** `@type result` (`exagent.ex:58-76`) no incluye `:continuation`, `:attempt_id`, `:continuation_checkpoint`, `:max_checkpoint_bytes`, `:continuation_retention`, `:effect_attempts` ni `:historical_uncertainty`, que se añaden en `exagent.ex:4093-4120`.
- **`:continuation` sin documentar.** `run/3` no documenta la opción (`exagent.ex:288-323`, aunque figura en `@run_options`, `exagent.ex:88`). Ninguna guía lista las claves de configuración del agente; solo aparecen en `examples/continuation_job.exs:106-121`.
- **El agente acepta claves de configuración desconocidas** (`writer.ex:52-72`), mientras que Composition las rechaza (`writer.ex:26-30`). Va contra la política «known, unique keys» de las demás opciones.
- **`:approved` es probablemente engañoso.** Se deriva de que exista la clave `approvals` (`continuation.ex:505-506`), y esas aprobaciones son evidencia inmutable de todo el lifetime (`transition.ex:2218-2229`). Por tanto, un `ready` posterior (tras `recover` o `reconcile`) de un run que tuvo aprobaciones aparece como `:approved`.
- **`Server.decide/3` solo admite la forma por ID** (`server.ex:366-367`) y responde con `%{record, receipt}`. La guía presenta la bandeja con `ApprovalRequest` como la vía principal.
- **Sin guía de migración 2.3 → 3.0 para registros.** `migration.md` cubre 1.x → 2.0 y la guía no explica qué formatos persistidos se leen.
- **Límites sin documentar.** Las guías no mencionan los 8 MiB, 256 effects ni 1024 recibos, ni los errores `:record_limit`/`:receipt_limit`.

## Candidatos 3.0

- **ALTA — Retirar los formatos de prototipo nunca publicados.** `git show v2.0.0` ya escribe solo Frame3, Frame10 y Frame11 (y abort2). Frame1/2, abort1 y Frame4–9, junto con su escritura continuada (`writer.ex:214-229`), solo sirven a datos anteriores a 2.0. Son unas 60 ramas repartidas entre `frame`, `writer`, `transition`, `record` y `tool_evidence`. Mantener los lectores de los formatos escritos por 2.0–2.3. Condición previa: confirmar que ningún consumidor persistió registros con los TAR candidatos de septiembre.
- **ALTA — Semántica uniforme de las decisiones administrativas en todos los tipos de registro.** Habilitar deny, cancel y expire en Frame10/11, y la poda de terminales cancelados o denegados. Si no se hace, que `get`/`pending_approvals` declaren las acciones disponibles. La bandeja es nueva en 3.0 y hoy ofrece solicitudes que no se pueden denegar.
- **ALTA — Un único retorno para `decide/4` y una bandeja también en Server.** Hoy la forma con solicitud devuelve `%{status, continuation, replayed}` y la forma por ID `%{record, receipt, replayed}`. Propuesta: devolver siempre `status` y `continuation`, con `record`/`receipt` opcionales, y que `Server.decide/3` acepte `ApprovalRequest`. Son APIs sin publicar todavía, así que cambiarlas ahora es barato.
- **ALTA — Proyección tipada de la evidencia en lugar de obligar a leer `record` crudo.** La guía indica leer `execution.effects`, el `kind` del intent y `state == "ready"`. Si no se cambia, la 3.0 congela como API el JSON interno. Propuesta: `get/2` devuelve `effects: [%{effect_id, kind, tool_name, call_id, phase, state}]` y `record` pasa a ser solo para diagnóstico.
- **ALTA — Recibos ilimitados por lifetime.** `start` conserva todos los recibos (`transition.ex:326-336`) y Server reutiliza el lifetime en cada turno (`writer.ex:705-709`), así que una conversación duradera agota los 1024 recibos. Opciones: compactarlos al hacer `start` (conservar el conjunto anti-reuso de `run_id`/`continuation_id` y los recibos del run actual), o documentar y ofrecer una rotación de lifetime. Decidirlo antes de congelar la semántica de idempotencia.
- **MEDIA — Errores administrativos coherentes.** Un error de opciones o de rescate propio de cada operación, en lugar de `:invalid_decision`/`:invalid_reconciliation` compartidos, y un solo motivo estructural en vez de los dos actuales (`:unsupported_structural_operation` y `:invalid_frame10_transition`).
- **MEDIA — Configuración de continuación estricta y documentada.** Validar claves conocidas también para el agente (o un struct `%Continuation.Config{}`) y documentarlas en `run/3` y en la guía.
- **MEDIA — Superficie pública.** Ocultar `Continuation.Record` y `Continuation.Checkpoint` (solo los usa el Writer; ningún ejemplo ni guía los cita) y quitar «experimental» de Store y Postgres, o bien declararlos estables.
- **MEDIA — Store atómico propio.** `transition/4` necesita el reducer interno `Continuation.Transition.apply/5`. Exponer un helper público (`Store.apply_transition/5` con `{current_bytes, key, expected, command, now_ms}`) o declarar que los callbacks atómicos solo se soportan en los adaptadores incluidos.
- **MEDIA/BAJA — `prune_page/4`** recibe un `actor_id` posicional ya autorizado, a diferencia del resto de operaciones (`actor`/`authorize`). Unificar en opciones.
- **BAJA — `:approved`.** Derivarlo del último recibo (`decide`) en vez de la presencia de aprobaciones, o retirarlo y dejar `:ready`.
- **BAJA — Tipo `:session` en registros atómicos.** No tiene productor en el runtime (solo tests del Store). Retirarlo de `record_key`, de `prune_page` y de los scans.
- **BAJA — Despacho codificado por módulo** en `Store.list_agent_snapshots` (`store.ex:309-318`) y `Scope.list` (`scope.ex:37-47`). Sustituirlo por un callback opcional con prefijo de namespace. Además, el callback `list_agent_snapshots/1` devuelve una lista sin error.
- **BAJA — `ApprovalRequest`** podría incluir `run_id`/`call_id` para distinguir las ramas de Flow, y `@type result` debería listar los campos de continuación.
- **Poco valor; no hacerlo:** separar `cancel`/`expire` de `decide`, renombrar el token `continuation_checkpoint` o cambiar `token_version`/`retry_version`. Son cambios cosméticos.

## Superado

- 8.33 «API experimental aditiva para v2», «G3 real permanece bloqueado» y «R5 integra…»: C7 se publicó en 2.0.0 y G3 está aceptado.
- 8.34, primer párrafo («dirección aprobada… implementación en curso, no aceptación C7»), y «Vertical root bajo revisión»: la raíz root-only está superada por el árbol y Frame3. Sigue vigente que `run_child` sin descriptor se rechaza (`exagent.ex:561`).
- 8.34, «Continuación del árbol: dirección aprobada, implementación no aceptada»: está implementada (R55, frame2 y después Frame3). frame1/scope1 y tree2 ya no se escriben.
- Abort1 (8.34, «Follow-up… abort de Server»): sustituido por abort2 con binding (8.36).
- 8.38 «No… C7 composiciones…»: superado por 8.41/8.44 y por Frame10/11 vigentes.
- 8.41, «Uso host»: leer `record["execution"]["progress"]["approvals"]` para obtener IDs y `payload_hash` queda sustituido por `pending_approvals/2` + `decide(request)` (3.0). Record2/Frame9 ya no es el formato que se escribe.
- 8.41/8.42, aceptaciones de Frame9 «todo-pending»: son historia; el escritor actual de Composition es Frame10.
- Las etiquetas «pendiente de review/aceptación» de 8.34–8.48 y los recibos de suites y SHA no son contrato.
