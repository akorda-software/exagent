### Runtime con estado, eventos y observabilidad

**Responsabilidad.** Dar dueño supervisado a una conversación (`Server`) y a una
coordinación entre participantes (`Session`), con admisión acotada, checkpoint
opcional y avisos versionados por PubSub. La observabilidad técnica (`:telemetry` y
OpenTelemetry opt-in) va en paralelo a los eventos y no los sustituye.

**Módulos.**
- `ExAgent.Server`: GenServer dueño de historia, modelo, uso acumulado y cola volátil. Los runs se ejecutan en tareas propias.
- `ExAgent.Server.Snapshot`: checkpoint JSON v4 de la conversación, con lectores v1–v3.
- `ExAgent.Session`: único escritor de `shared_state` y del roster. El orden de turnos lo delega en un `TurnPolicy`.
- `Session.Participant`, `Session.TurnPolicy` (+ RoundRobin, Initiative, SupervisorPolicy), `Session.SharedState`
  (handle en `deps` para proponer cambios), `Session.StateCodec`, `Session.Snapshot` (v2; v3 con bindings).
- Internos: `Session.Continuations`, `Session.PolicyCodec`, `RuntimeCheckpoint`, `RuntimeIdentity`, `RunEvent`.
- `ExAgent.AgentSupervisor`: DynamicSupervisor global de Servers (`max_restarts: 100/5s`).
- `ExAgent.Event` (sobre v1), `ExAgent.PubSub` (behaviour + None/Local/Phoenix), `ExAgent.Telemetry`.
- `Observability.OpenTelemetry`, `BoundedProcessor`, `Observability.ReqLLM` (+ `Maintenance`, `Metrics`).

**Contrato público.**
- *Server: arranque.* Claves `agent agent_id name store pubsub namespace metadata max_pending(8)
  max_input_bytes(1MiB) max_pending_bytes(8MiB) max_history_bytes(8MiB) continuation observability`.
  Si una clave es desconocida o está duplicada, lanza `ArgumentError` antes de crear el proceso.
  Límites de bytes: enteros entre 1 y 64MiB, medidos con `:erlang.external_size`.
  Con Store, `metadata` debe ser un objeto JSON. Solo `not_found` del Store abre una conversación nueva;
  cualquier otro fallo devuelve `{:error, {:restore_failed, r}}`. `child_spec/1` fija `agent_id` en la
  especificación (`restart: :transient`), así que un reinicio OTP conserva la identidad y genera `emitter_id` nuevo.
- *Server: peticiones.* Opciones `deps usage_limits model_settings stream_text estimate_cost deadline
  max_concurrent_requests permissions approve message_history timeout request_id observability trace_context`.
  Una clave desconocida lanza `ArgumentError` en el llamante.
  - `chat/3` espera el turno (`:timeout`, `:infinity` por defecto). Devuelve `{:error, :busy}` si hay un run activo.
  - `send_message/3`, `steer/3` (frente de la cola) y `stream/3` devuelven `{:ok, request_id}` al admitir
    (`stream/3` no encola: `:busy`). Superados `max_pending` o `max_pending_bytes` → `:queue_full`.
  - Rechazos previos a la admisión: `:invalid_prompt`, `{:invalid_prompt_part, i}`, `:invalid_request_id`
    (UTF-8 de 1–512 bytes; `nil` o `false` generan uno), `{:input_too_large | :history_too_large, %{bytes, limit}}`.
  - Al desencolar se revalidan entrada e historia: un fallo produce un terminal `:run_failed` sin request al modelo.
- *Server: controles.* `abort/1` cancela el trabajo actual (con continuación, también la pendiente) y
  `abort_run/2` solo el `run_id` activo (`:run_not_active`). También `set_model/2`, `reset/1`, `checkpoint/1`
  (reintenta solo el guardado), `decide/3` y `resume/2` (requieren `continuation:`;
  `:continuation_not_configured`, `{:continuation_not_ready, state}`).
  Lecturas sin tupla: `history/1`, `usage/1`, `health/1` (`status pending pending_bytes persistence agent_id
  emitter_id namespace continuation …`) y `continuation/1`.
- *Server: estados.* `:idle → :running → :idle | :paused | :blocked`; `:reset_required` solo tras restaurar
  un batch abierto. Con `:paused`, `:blocked` o `:reset_required`, `chat` y `stream` devuelven
  `{:error, :continuation_pending}` y la cola no avanza.
  Si un guardado queda sin confirmar, las mutaciones devuelven `{:error, %CheckpointError{}}` (snapshot)
  o `{:error, :checkpoint_pending}` (registro atómico) hasta `checkpoint/1`.
- *Retornos sin acuse.* Cuando la llamada sale sin respuesta, Server y Session devuelven una tupla en vez de propagar el exit de OTP:
  `:delivery_unconfirmed` (send_message/steer/stream, espera de 5 s) o `:result_unconfirmed` (el resto:
  chat, resume, decide, abort*, set_model, reset, checkpoint y todas las mutaciones de Session).
  `:unavailable` (no se llegó a enviar) solo existe en Jobs, BoundedProcessor y Maintenance. `Tool.unconfirmed_error?/1`
  convierte estas formas en `:unknown` dentro de una tool.
- *Session.* Claves `name policy participants session_id namespace shared_state shared_state_codec
  observability pubsub metadata continuations store`.
  - Políticas: `:round_robin`, `{:initiative, order: …}`, `{:supervisor, …}`, `{mod, opts}`.
  - Mutaciones (`join leave start take_turn update_state end_turn handoff pause resume close`; también
    `complete_turn` y `reconcile_turn` con bindings): cada una calcula una transición completa, la guarda
    una vez y después emite sus eventos.
  - Estados: `:created → :running ⇄ :paused → :done | :closed`. Con `:done` el proceso sigue vivo.
  - Errores: `:not_your_turn`, `:paused`, `{:not_running, s}`, `{:not_paused, s}`, `{:already_started, s}`,
    `:not_found`, `:not_a_participant`, `:invalid_participants`, `:participant_kind_mismatch`,
    `{:policy_exception, mod}`, `{:change_exception, mod}`, `:invalid_policy_return`,
    `{:session_continuation_pending, id, motivo}`, `:continuation_binding_retained`.
  - Con Store, los IDs de participante son enteros o UTF-8; sin Store, cualquier término no nulo.
  - Al restaurar manda el roster guardado: la plantilla del host solo reanexa refs y metadata.
- *Event v1.* Campos `version id seq emitter_id type source occurred_at run_id request_id agent_id session_id
  participant_id namespace payload metadata`. Se entrega como `{:exagent_event, %Event{}}`.
  `seq` es monótono por `emitter_id` y no persiste.
  Catálogo por fuente:
  - `:run`: `run_started run_finished run_failed run_paused run_step_started run_step_finished text_delta
    thinking_delta tool_call_started tool_call_finished approval_requested`.
  - `:server`: `server_request_queued` (`run_id: nil`, `payload.position` `:front`/`:back`),
    `server_request_cancelled` y `approval_decided`.
  - `:session`: `session_started session_paused session_resumed session_done session_closed participant_joined
    participant_left session_turn_changed shared_state_updated`.

  Los terminales llevan `Event.result_payload/1` o `error_payload/1` (proyecciones JSON; si el encoder falla,
  `output` es `%{serialization_error: true}`) y `payload.persistence`.
- *Topics.* Con namespace nil: `"exagent:agent:<id>"` y `"exagent:session:<id>"`. Con namespace:
  `"exagent:<kind>:exagent.scope.v1:" <> b64url(JSON [ns, kind, id])`. Construirlos con `Event.agent_topic/2` y `session_topic/2`.
- *PubSub.* El behaviour exige `broadcast/3` y `subscribe/2`; `unsubscribe/2` es opcional. Un fallo del callback
  devuelve `{:pubsub_broadcast_failed, mod}` o `{:pubsub_subscription_unconfirmed, op, mod}`, sin exit.
- *Telemetry.*
  - `[:exagent, :run, :start|:stop|:exception]` con `telemetry_span_context` opaco por intento.
    `:stop` cubre `:succeeded` y `:paused`; su duración es la del intento, y el uso y los pasos son acumulados.
  - `[:exagent, :tool, :stop]` (`status`, `duration_measured`), `[:exagent, :model, :retry]` (Fallback),
    `[:exagent, :job, :start|:stop]`, `[:exagent, :judge, :verdict]` y `[:exagent, :memory, :command]`.
  - `[:exagent, :observability, :processor|:failure|:content_dropped]`.
  - `system_time` es Unix nativo; `duration` es monotónica nativa.
- *OpenTelemetry (opt-in).* `OpenTelemetry.new(content:, redact:, max_content_bytes: 4096,
  max_content_input_bytes: 65536, tracer:)` en la definición, el run, el Server o la Session (`false` lo desactiva).
  - Spans `exagent.{run,model,tool,delegation,compaction,checkpoint}`; `model` es de tipo client.
  - Atributos `exagent.<id>` (etiquetas de 256 bytes como máximo), `exagent.status` (incluye `paused`) y `exagent.continuation.*`.
  - Perfil `exagent.gen_ai.v1`, fijado a la revisión GenAI `b5d8440`. `gen_ai.usage.*` va solo en el span de
    request; `exagent.usage.*` en el run es inclusivo del árbol.
  - `capture_context/0` y `with_context/2` sirven para fronteras de proceso de la aplicación.
- *BoundedProcessor.* Processor del SDK, propiedad de la aplicación. Opciones `name exporter max_queue_size(≤65536)
  max_export_batch_size scheduled_delay_ms exporting_timeout_ms shutdown_timeout_ms(≤4000)
  max_exporter_restarts(:infinity) resource`.
  - `stats/1` da contadores numéricos; `force_flush/1` no es ACK; `shutdown/2` descarta lo pendiente.
- *ReqLLM bridge.* `Observability.ReqLLM.attach(content:, langfuse:, metrics: [models: […≤32]])`.
  - Si ya hay otro bridge activo, devuelve `{:error, :conflicting_req_llm_bridge}`. En la petición, el error es
    `{:observability_conflict, :req_llm_bridge}` y llega antes del IO.
  - `Maintenance` es un hijo opcional (`ttl_ms`, `interval_ms`) que poda el ETS del bridge.

**Invariantes y guards.**
- La admisión no es ejecución: `{:ok, request_id}` reconoce una entrada en una cola volátil. Un reinicio pierde la cola sin emitir eventos; así se evita prometer durabilidad que no hay.
- Ante un exit, Server y Session devuelven una tupla, nunca el exit de OTP. El exit llevaba el prompt, las deps o el modelo al llamante y daba una señal falsa cuando el turno ya se había completado.
- No hay replay: restaurar recupera datos confirmados y nunca repite tools, cola ni callbacks. `checkpoint/1` reintenta solo el guardado. Un efecto externo no se deshace.
- Un éxito con Store sigue a un checkpoint confirmado. Si el guardado falla, el estado nuevo se queda en memoria y las mutaciones se bloquean; no se vuelve a ejecutar la función de cambio.
- `abort_run/2` compara el `run_id` dentro del mismo callback del GenServer. Leer el estado y llamar después a `abort/1` deja tiempo para que empiece otro turno.
- El abort con continuación espera a que el writer esté quieto antes de tocar el Store y usa la barrera `create_cancelled`/`fence_admission` sobre la misma fila. Matar al writer no cancela un commit ya enviado.
- Las tareas de Server usan `brutal_kill` y un guardián que mata al worker si muere el dueño, incluso por `:kill`. Así una tarea que atrapa `:shutdown` no bloquea el supervisor compartido.
- La identidad lógica viene de la especificación y la autoridad del namespace la aporta el host; nunca se toma de metadata, del LLM ni del snapshot. Los IDs con el prefijo `exagent.scope.v1:` quedan reservados cuando no hay namespace.
- Los bytes guardados nunca eligen módulos: la política, el códec y la plantilla los suministra el host, y `decode` se ejecuta después de validar la estructura, el roster y los bindings.
- Un terminal sintetizado tras un abort o la pérdida del worker usa el último progreso marcado como `usage_status: :partial`, con coste desconocido. Así el retorno, el Event y la traza expresan la misma incertidumbre.
- PubSub es de mejor esfuerzo: un fallo del bus se registra como warning y nunca interrumpe una transición ya confirmada. Una suscripción sin confirmar no se repite sola, para no duplicar entregas.
- OTel no persiste contexto ni crea spans por token o por toda la vida del Server. El contenido está desactivado por defecto: activarlo exige un redactor y no deja salir prefijos sin redactar. El bootstrap del processor no debe llevar secretos, porque OTP guarda sus argumentos.
- BoundedProcessor descarta sin reintentar y acota spans (no bytes). `exported` solo significa que el callback del exporter tuvo éxito, no que el destino los recibiera.

**Decisiones vigentes.**
- Event y `:telemetry` son contratos distintos: el primero sirve a la UI y es serializable; el segundo, a métricas y trazas. Mezclarlos acoplaba privacidad y latencia.
- La cola acota entradas y bytes (`external_size`) y revalida al desencolar. El historial canónico nunca se trunca, porque contar solo entradas dejaba retener prompts arbitrarios.
- `request_id` del host (1–512 bytes) para correlacionar eventos tras perder un acuse. El mismo formato sirve al registro de continuación.
- Identidad `{namespace, kind, id}` codificada en la clave de Store y en el topic: dos tenants con el mismo ID colisionaban.
- `emitter_id` cambia en cada encarnación y `seq` es local a él; no hay cursor durable de eventos.
- Session persiste un checkpoint por transición completa; un cambio de turno nombra a quien recibe el turno y `shared_state_updated` a quien escribe.
- En Session, las políticas integradas comparan IDs con igualdad exacta (como claves de mapa) y validan los roles al iniciarse con la misma regla que al restaurar.
- La metadata se proyecta a JSON una sola vez al arrancar con Store: así no se confirman snapshots que el reinicio rechazaría.
- `:run_paused` es el terminal del intento, no un éxito. El span se cierra con `paused` y la reanudación abre otro intento con el mismo `run_id`.
- Un único productor de spans para la generación (`Observability.ReqLLM.attach/1`); activar dos bridges duplicaba tokens.
- BoundedProcessor propio por los huecos del BSP del SDK 1.7 (sin cota dura ni contadores). Se retira si upstream ofrece equivalentes.
- El tracer por defecto se resuelve en vivo en cada span: un tracer en caché sobrevivía al reinicio del SDK.
- `max_exporter_restarts` acota la recreación de exporters y `Maintenance` poda el bridge de forma explícita; nada se instala oculto.

**Límites conocidos.**
- No hay replay de eventos ni de la cola, ni una API para listar o cancelar una petición encolada concreta.
- Las lecturas (`history`, `health`, `read_state`…) propagan exits (5 s).
- Un Store síncrono puede agotar la espera de 5 s de los controles mientras la operación termina.
- Las cotas de bytes se miden tras materializar el término del llamante; no protegen el buzón.
- `seq` y `emitter_id` no autentican ni ordenan entre reinicios.
- Telemetry y OTel no exportan `namespace`; la telemetría tampoco lleva `run_id`.
- El HTTP nativo del exporter retiene perfiles y sockets (hay receta de VM aislada); `partial_success` se ignora.
- El tracking ETS de ReqLLM necesita poda explícita.
- Las métricas dependen de la API experimental 0.6.

## Discrepancias

- **Grave.** Si `agent_id` no es binario, `Server.start_link/1` devuelve `{:error, :invalid_max_pending}`
  (lib/exagent/server.ex:275 y :309): el `with true <-` mezcla las dos comprobaciones.
- **Grave (contrato).** Errores de configuración envueltos como `{:restore_failed, …}`: `:invalid_namespace`,
  `:invalid_runtime_id`, `:invalid_payload_limits` e `:invalid_continuation_configuration` en server.ex:275-310,
  y `:invalid_participants` e `:invalid_shared_state_codec` en session.ex:175-223. La guía documenta
  `{:restore_failed, :invalid_participants}` (docs/guides/coordination.md:143), pero durability-and-approvals.md:81
  pide tratar el error de restore como una decisión de recuperación de datos.
- **Grave (privacidad).** `[:exagent, :run, :start]` lleva el `prompt` crudo en la metadata (lib/exagent.ex:488-492).
  El Event `:run_started` lleva `prompt` y `:tool_call_started` lleva `args` (server.ex:1366-1395).
  Ni Event (event.ex) ni la guía de privacidad (observability.md:217) lo advierten, aunque la doctrina es «contenido off por defecto».
- `BoundedProcessor.shutdown/2` convierte en `:unavailable` un exit ocurrido después de enviar la petición
  (bounded_processor.ex:185-196), cuando la regla de la casa para ese caso es `:result_unconfirmed`.
  `force_flush/1` devuelve `:no_export_buffer` y `stats/1` devuelve `:unavailable` para la misma ausencia (:157-160 y :172-177).
- `health.persistence` y `payload.persistence` tienen dos formas según el modo: `%{status, revision, error}`
  (runtime_checkpoint.ex:23-41) frente a `%{mode: :atomic, dirty, record_revision, execution_status}` (server.ex:1042-1050).
  En modo continuación, `Server.checkpoint/1` devuelve `{:ok, %{record: …}}` y en modo snapshot `:ok` (server.ex:431-462).
- En Server se aceptan `:timeout` (server.ex:31-36) y `:request_id` en `resume/2`, pero `timeout` solo lo usa `chat/3`
  y `resume/2` sobrescribe el `request_id` (server.ex:418). Es justo el «aceptado e ignorado» que §2.2 quiere eliminar.
- `stream/3` devuelve `:busy` en vez de encolar (server.ex:562); la guía de runtime no lo dice.
  `send_message(stream_text: true)` ya emite `:text_delta` por la cola (server.ex:842-858 y :711-720).
- Las guías no documentan los estados de Server `:paused`, `:blocked` ni `:reset_required`, ni los errores
  `:continuation_pending` y `:checkpoint_pending` (server.ex:521-541). `health` expone el interno `continuation_abort_run_id`.
- `Session.child_spec/1` usa `super`: id `ExAgent.Session` para todas las sesiones y `restart: :permanent`
  (session.ex:92-94). Server usa un id por `agent_id` y `:transient` (server.ex:108-116).
- Session: las mutaciones esperan 5 s fijos (session.ex:164) aunque ejecutan la función del host y el Store, y
  `complete_turn`, `reconcile_turn` y `checkpoint` usan `:infinity`. `start/1` con un roster vacío confirma `:done`, emite
  eventos y devuelve `{:error, :no_participants}` (session.ex:404-410).
- En el abort con continuación, la espera de quietud del writer (5 s, server.ex:1124-1135) coincide con la del
  llamante (5 s, server.ex:169), y la sigue el IO del Store. En la práctica `:continuation_owner_not_quiescent` no llega al llamante.
- design.md:5207-5221 (§6) lista `:message_created`, `:usage_updated` y `:compaction_started/finished`, que no se emiten.
  `Event.source` declara `:coordination` sin emisor (event.ex:103).
- design.md:5287 dice que custom implementa `subscribe/2` «si aplica», pero es callback obligatorio (pubsub.ex:27 y :31).
- El catálogo de `ExAgent.Telemetry` (telemetry.ex:9-37) omite `[:exagent, :observability, *]`, que solo
  documentan open_telemetry.ex:70-73 y bounded_processor.ex:61.
- `Session.Snapshot` guarda un `seq` que la restauración ignora (session/snapshot.ex:53, session.ex:633-640).
  `Server.Snapshot.provider_state` no lo escribe nadie (server.ex:1032-1040).
- framework-integrations.md:95 recomienda `Server.abort/1` para cancelar desde la UI. runtime-and-events.md
  recomienda `abort_run/2`, porque `abort/1` puede cancelar el turno siguiente.
- `Event.result_payload/1` duplica `run_step` y `steps` (event.ex:185-186).
- `ExAgent.run/3` acepta `:on_event` y `:run_id` (exagent.ex:86-87) sin documentarlos, y entrega un `RunEvent` `@moduledoc false`.

## Candidatos 3.0

- **ALTA. Un solo vocabulario para las llamadas sin acuse.** `:unavailable` = no enviado (noproc local o nombre
  no registrado); `{:delivery_unconfirmed, request_id}` = admisión, con el ID generado en el llamante como ya
  hace Jobs; `:result_unconfirmed` = efecto posible. Hoy Server y Session nunca dicen `:unavailable`, Server
  devuelve el átomo desnudo (obliga a pasar `request_id` antes de llamar), BoundedProcessor confunde los dos casos y Maintenance
  responde `:unavailable` ante cualquier exit. Cambiar después rompe los `case` de todos los hosts.
- **ALTA. Separar la configuración inválida de `{:restore_failed, _}` en `start_link`** de Server y Session.
  Validar los valores antes de arrancar (`ArgumentError`, como ya se hace con las claves) o devolver
  `{:invalid_option, key}`, y reservar `restore_failed` para Store y snapshot. Corrige también `:invalid_max_pending`.
  Motivo: el host decide una recuperación de datos a partir de ese error.
- **ALTA. Unificar persistencia y bloqueo.** Una forma de `persistence`
  (`%{mode: :disabled|:snapshot|:atomic, status: :confirmed|:unconfirmed, revision, error}`) en `health` y en los eventos,
  un solo error de «guardado pendiente» (hoy `%CheckpointError{}` frente a `:checkpoint_pending`) y `checkpoint/1 :: :ok | {:error, _}`.
  Las UIs leen estos campos en eventos serializados.
- **MEDIA. Decidir el contenido en Event y en Telemetry.** Quitar `prompt` de la metadata de `[:run, :start]` (o
  declararlo contenido) y fijar por escrito el payload de cada tipo de Event, en particular si `prompt` (hasta 1 MiB) y `args` deben difundirse.
- **MEDIA. Opciones y plazos por entrada.** Rechazar en cada función las opciones que no aplican (`timeout` fuera de
  `chat`, `request_id` en `resume`). Añadir `:timeout` a los controles que hacen IO (abort/reset/set_model) y a las mutaciones de Session.
- **MEDIA. Retirar `Server.stream/3`** o convertirlo en un alias de `send_message(stream_text: true)`: hoy son dos modos de
  deltas, y uno no encola.
- **MEDIA. `Session.child_spec/1` con id por `session_id`** y la misma estrategia de restart que Server.
- **MEDIA. Errores de Session coherentes.** Un miembro inexistente da `:not_found`, `:not_a_participant` o `:not_your_turn` según la función.
  El bloqueo usa `{:session_continuation_pending, id, "string"}` frente a `:continuation_pending` en Server.
  `start/1` vacío devuelve un error tras confirmar `:done`.
- **BAJA. Documentar la máquina de estados de Server** y sacar `continuation_abort_run_id` de `health`.
- **BAJA.** Ocultar `:on_event` y `:run_id` de `run/3` (solo los usa Server) o documentarlos.
- **BAJA.** Quitar `steps` de `result_payload` y `:coordination` de `Event.source`.
- **BAJA.** Retirar `agent_topic/1` y `session_topic/1` (equivalen a `/2` con nil) y llamar «unscoped» al namespace nil en vez de «legacy».
- **BAJA, aditivo.** `run_id`, `attempt_id` y `namespace` en la metadata de telemetry; `exagent.namespace` en OTel. Puede esperar a después de la 3.0.
- **Poco valor.** Eliminar `seq` del snapshot de Session y `provider_state` del de Server exige subir la versión del
  snapshot. Los lectores v1–v3 cuestan poco: mantenerlos. Renombrar `steer/3` no compensa.

## Superado

- §4 (design.md:5109-5149), «Mapa de módulos»: «Layer 1/2 — NUEVO», `AgentState`, `steer/2 · abort/1` y
  `Permissions (futuro)`. Hoy existen `steer/3`, `abort_run/2` y `Permissions`.
- §6 (design.md:5207-5221): la lista inicial de eventos (sin `run_paused`, `approval_decided` ni `session_paused/resumed/done`).
  Manda el catálogo de `ExAgent.Event`. El ejemplo del sobre no tiene `namespace` ni `emitter_id`.
- §6 (design.md:5287): `subscribe/2` «si aplica».
- 8.28 (design.md:6860-6897), «Pausa futura: diseñada, no implementada» y «No firmas nuevas resume/approve». Ya están
  implementados `run_paused`, `Server.resume/2` y `decide/3`. Lo mismo con «ampliaciones R3–R5 pendientes» de su tabla.
- 8.31: «R3.4 permanece parcial». Lo cierra 8.32 (`max_payload_bytes` y `max_history_bytes` en el loop; Server pasa el mínimo).
- 8.6: «Verificación prevista»; la comparación Langfuse/Opik la resolvió 8.46 (receta de la aplicación, no core).
- 8.51: «recomendar no activar el bridge ReqLLM». Lo sustituye `Observability.ReqLLM.attach/1` (8.52).
- 8.54: la caché de `get_tracer` queda sustituida por la consulta en vivo al provider en cada span.
- «Follow-up de review Session y abort de Server (en verificación)» (design.md:7621): el contenido está implementado;
  la etiqueta de estado está obsoleta.
- 8.8 (N01–N03) y 8.9 (N06): son evidencia de cualificación. Solo queda vigente la selección del SDK en compilación
  y que `exported` no significa recepción.
