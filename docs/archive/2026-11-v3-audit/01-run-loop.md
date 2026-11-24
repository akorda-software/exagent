### Núcleo del run loop

**Responsabilidad.** Ejecutar una definición de agente contra un prompt: pasos
modelo ⇄ tools hasta un output validado, una pausa confirmada o un error con
progreso. Es la única ruta para `run/3`, `stream_text`, `run_stream/3`, Server y
delegados; aplica límites de árbol, permisos, retención y contabilidad.

**Módulos.**
- `ExAgent` — `new/1`, `run/3`, `run!/3`, `run_stream/3`, `resume/3`, `resume_stream/3`, `run_child/4`; loop y estado interno `ExAgent.Run`.
- `ExAgent.RunError` — fallo operacional `%{reason, partial}`; `ExAgent.RequestError`, `ExAgent.ModelRetry`, `ExAgent.UnexpectedModelBehavior` (exceptions.ex).
- `ExAgent.Message` (+ `Part.*`, `Usage`, `to_json/1`, `from_json/1`) — historia canónica y codec; `Message.Transcript` (interno) — transcripción acotada para revisores.
- `ExAgent.UsageLimits` + `ExAgent.CostGuard` — umbrales puros y estimador de coste plano.
- `ExAgent.ExecutionScope` — ledger/admisión del árbol (GenServer efímero, opaco).
- `ExAgent.Permissions` — reglas glob allow/ask/deny, última coincidencia gana.
- `ExAgent.ModelSettings` (settings.ex) — settings por petición; merge de no-nil.
- Internos: `RunStream` (puente lazy), `RunEvent` (sink `:on_event`), `Options`, `CallTimeout`, `SnapshotData`.

**Contrato público.**
- `new/1`: keyword con claves conocidas y únicas (`ArgumentError` si no); valida
  `max_steps ≥ 1`, `output_retries ≥ 0`, `tool_timeout ≥ 1` (ms, default 30 000),
  `on_max_steps ∈ [:error, :final]`, validadores aridad 2. `:permissions` no es de
  la definición; `usage_limits` sí (y solo ahí). Defaults: `max_steps: 50`,
  `max_payload_bytes: 1 MiB`, `max_history_bytes: 8 MiB`, `output_mode: :tool`.
- `run/3`: prompt binario UTF-8 o lista no vacía de partes (`text`, `image_url`,
  `image`, `file`), normalizadas a claves string. Opciones únicas y conocidas
  (`ArgumentError` en la frontera, también al construir un stream); historia
  malformada → `ArgumentError`. Opciones documentadas: `deps`, `message_history`,
  `max_payload_bytes`, `max_history_bytes`, `model_settings`, `stream_text`,
  `permissions` (nil | `Permissions`), `approve`, `estimate_cost` (aridad 1 ó 2),
  `deadline` (ms monotónicos absolutos), `max_concurrent_requests`, `on_progress`,
  `observability`, `trace_context`, `continuation`. `usage_limits` no nil →
  `{:unsupported, {:run_option, :usage_limits}}`.
- Retornos: `{:ok, %{status: :succeeded, output: …}}`; `{:ok, %{status: :paused,
  output: nil, continuation: ref}}` (pausa confirmada en Store, no éxito final);
  `{:error, %RunError{reason: r, partial: %{status: :failed | :cancelled}}}`.
  `:running` solo aparece en snapshots de `on_progress`. `run!/3` devuelve el
  output o levanta `UnexpectedModelBehavior` (también para `:run_paused`).
- Mapa resultado: `output, messages, new_messages` (sufijo real), `usage,
  usage_status (:complete|:partial), cost_cents, cost_status (:known|:unknown),
  request_count, tool_calls, run_step, model` (vivo; el host lo reinyecta en la
  siguiente definición), `run_id, root_run_id, parent_run_id, model_request_id,
  pending_response, retention` (medidas EFT v1) y, con continuación, `continuation,
  attempt_id, continuation_checkpoint, max_checkpoint_bytes, effect_attempts,
  historical_uncertainty`. Totales incluyen descendientes.
- `RunError.partial` = mismo mapa con `output: nil`; la salida incompleta va en
  `pending_response`, nunca en `messages`; `partial.model` es el modelo vivo y
  `RequestError.model` queda nil. Reintentar el prompt es otra ejecución.
- Razones principales: `{:max_steps_exceeded, n}`, `{:usage_limit_exceeded, which, v}`
  (`:request_limit|:total_tokens|:input_tokens|:output_tokens|:budget_cents|:tool_calls`),
  `:cost_unknown`, `{:accounting_unavailable, dim, :unreported|:missing}`,
  `:deadline_exceeded`, `{:concurrency_limit_exceeded, n}`, `:cancelled`,
  `{:model_request_failed, %RequestError{} | term}`, `{:max_tokens_exceeded, m}`,
  `{:content_filter, m}`, `{:incomplete_model_response, finish}`,
  `{:unexpected_model_behavior, {:output_retries_exhausted | :tool_retries_exhausted, …}}`,
  `{:output_validation_failed, r}`, `{:tool_execution_failed, name, r}`,
  `{:tool_approval_failed, name, cause}`, `{:tool_hook_failed, name, r}`,
  `{:invalid_tool_result, name, r}`, `{:retention_limit_exceeded, %{boundary, bytes, limit}}`,
  `:omitted_payload_history`, `{:execution_failed, e}` y errores de configuración.
  La razón se acota a 4 KiB (`Retention.reason/1`).
- Stream: `{:delta, text}` provisionales (todas las peticiones) y un único terminal
  `{:result, result}` (succeeded o paused) o `{:error, %RunError{}}`; caída del
  worker tras progreso → `{:worker_exit, r}`. Cada enumeración es un run nuevo;
  continuar/parar una continuación suspendida desde otro proceso → `ArgumentError`.
  El terminal se entrega tras cerrar worker y guardián.
- Outcomes de tool (`ToolReturn.status`): `:succeeded`, `:validation_error`
  (args/schema inválidos, tool desconocida, `ModelRetry`: retry correctivo contra
  `Tool.max_retries`, se reinicia al tener éxito), `:denied` (permiso; el run sigue
  y el modelo se adapta), `:failed` (`{:error, r}` explícito), `:unknown` (timeout,
  excepción/throw/exit, `{:unknown, r}`, `CheckpointError`, resultados
  `*_unconfirmed`, resultado que no pasa su schema), `:not_executed` (rechazo
  previo: hook, aprobación fallida, límite, paso final, hermana de la llamada de
  output). `failed/unknown/not_executed` con causa terminan el run tras recoger
  el lote; `:pending` es interno (pausa), nunca historia.
- Telemetría: `[:exagent, :run, :start]` `%{system_time}` / `%{agent, prompt,
  telemetry_span_context}`; `:stop` `%{duration}` / `%{agent, status
  (:succeeded|:paused), usage, steps, …}`; `:exception` `%{duration}` /
  `%{agent, reason proyectada, …}`; `[:exagent, :tool, :stop]` con `status,
  success, duration_measured`. Un contexto por intento; al reanudar se renueva.
- RunEvents (`:on_event`, puente interno de Server/stream): `run_started`,
  `run_step_started`, `text_delta`, `thinking_delta`, `tool_call_started`,
  `tool_call_finished`, `approval_requested` (solo raíz), `run_paused`,
  `run_finished`, `run_failed`, `run_step_finished` (solo al tener éxito).
- Historia persistida: `Message.to_json/1` con `__type__`; `from_json/1` valida
  roles/partes; `ToolReturn` nil ↔ JSON null; status ausente (legado) → `:succeeded`.

**Invariantes y guards.**
- Sin replay de efectos inciertos: timeout/excepción → `:unknown`, nunca retry
  automático — la app es dueña de la idempotencia.
- Cada llamada de una respuesta completa recibe exactamente un `ToolReturn`
  (stubs `:not_executed`) — pareo call/result que exigen los proveedores.
- Un terminal incompleto (`length`, `content_filter`, `unknown`) no ejecuta tools
  ni entra en historia ejecutable; los hooks no pueden borrar esa señal ni el uso.
- Autorización positiva: solo `:allow` o `:ask` aprobado (`:approve` exacto)
  ejecutan; políticas del árbol se intersectan (deny > ask > allow; cada ask exige
  su callback; sin callback → deny). Fallo del callback → `:not_executed`.
- Identidad inmutable: `before_tool_execute` solo cambia args; schema y permisos
  se aplican a la llamada efectiva; prefijo canónico intacto tras hooks.
- Evidencia del efecto confirmada (ACK al dueño) antes de `after_tool_execute`:
  un hook que falla no borra el outcome.
- Slot de modelo liberado antes de hooks/tools; concurrencia fail-fast sin cola.
- Uso reconciliado por identidad de operación (snapshot acumulado por petición,
  sin doble suma de hijos); cero explícito ≠ ausente; coste desconocido ≠ 0.
- Límites retrospectivos: se comprueban al admitir, otra vez antes del despacho y
  por llamada tras autorizar; lo ya en vuelo puede rebasarlos.
- Lote de tools todo-o-nada frente a `tool_calls_limit`; reserva de bytes por
  llamada antes de admitir tools; la historia confirmada nunca se borra para
  hacer sitio; historia con `payload_omitted` no es ejecutable.
- Guard de paso final derivado del número de paso (vale tras crash/resume).
- Callbacks de evento/progreso nunca rompen el run (salvo cancelación de stream).

**Decisiones vigentes.**
- Un solo loop para sync, `stream_text`, `run_stream`, Server y delegados — evita divergencias de validación/límites.
- Pausa = `{:ok, status: :paused}` en el mapa común, no struct ni excepción aparte — consumidores discriminan `status`.
- Error con progreso (`RunError.partial`) en vez de pseudo-éxito — conserva historia, uso y modelo confirmados.
- `{:error, r}` de una tool es fatal; corrección solo vía `ModelRetry`/validación — no reintentar efectos.
- `max_steps` local por run (1 paso = 1 petición, incluidos reintentos de output); límites de uso abarcan el árbol.
- `on_max_steps: :final` — tools siguen declaradas (proveedores lo exigen), instrucción solo en la proyección, llamadas no ejecutadas.
- `usage_limits` solo en la definición — es autoridad persistida; combinarlo con otro por run no está definido.
- `accounting: :strict` por defecto; `:estimated` exige `request_limit` finito en el ámbito o ancestro.
- Estimador explícito tiene precedencia sobre el coste público de ReqLLM; `unknown`/error no cae a otro.
- Retención en bytes EFT post-decode (no tokens/JSON/RAM): P por payload, H por historia, 1 B..64 MiB.
- Stream acotado: fragmento ≤ 64 KiB, acumulado ≤ min(P, 1 MiB), ≤ 4 096 fragmentos por petición.
- Deadline absoluto monotónico; descendientes solo lo acortan; no interrumpe callbacks del host.
- Instrucciones se anteponen a la historia canónica solo en el primer turno; `params.instructions` es metadata.
- `timeout`/`concurrency` por tool fuera de fingerprints; grupos paralelos/exclusivos conservan el orden.
- Pausa confirmada cierra el intento con `:stop`/`:paused`; contar runs filtrando `:succeeded`.

**Límites conocidos.**
- El callback `:approve` corre dentro de la tarea de la tool y consume su timeout:
  matarla deja `:unknown` aunque la tool no llegara a ejecutarse.
- Con `on_max_steps: :error` las tools del último paso se ejecutan y luego el run falla.
- Con `:continuation`, `:ask` siempre pausa: el `:approve` síncrono se ignora.
- Retención mide el término materializado; no protege mailbox ni buffers del adapter.
- `{:ok, value, %Usage{}}` aporta uso fuera del ámbito (Advisor); se cuenta una vez, sin precio del modelo.
- Cambiar `instructions` no afecta a conversaciones que continúan con `message_history`.
- El core ramifica por `continuation_version in [10, 11]` (frames de Composition/Flow).
- `:cancelled` solo surge al parar un stream; Server usa razón `:aborted` con el mismo status.

## Discrepancias

- `lib/exagent.ex:58-76` — `@type result` omite claves que `result/3` añade (`lib/exagent.ex:4061-4123`): `retention`, `continuation`, `attempt_id`, `continuation_checkpoint`, `max_checkpoint_bytes`, `effect_attempts`, `historical_uncertainty`; además mezcla status terminales y `:running`.
- `lib/exagent.ex:272-326` (doc de `run/3`) no documenta opciones aceptadas en `@run_options` (`lib/exagent.ex:85-89`): `:approve`, `:on_event`, `:run_id`, `:continuation`, `:prepend_instructions`, `:parent_context`, `:observability_operation`.
- `lib/exagent.ex:2374-2378` lee `deps.on_text_delta` y `deps.on_tool_call_delta`; ninguna guía actual lo documenta (solo changelog 2.x y design.md:4153).
- `lib/exagent/continuation/writer.ex:1243` usa `ExecutionScope.decision/2` (sin callbacks): con `:continuation` el `:approve` se ignora; `permissions.ex:17-20` y `docs/guides/durability-and-approvals.md` no lo dicen.
- `lib/exagent/event.ex:36-37` y design.md:5212 anuncian `:run_step_started · :run_step_finished`, pero `:run_step_finished` solo se emite una vez al tener éxito (`lib/exagent.ex:3975`).
- `lib/exagent/exceptions.ex:52-55`: `UnexpectedModelBehavior` dice "retries exhausted, no progress, usage limits", pero `run!/3` la levanta para cualquier error y para la pausa (`lib/exagent.ex:1337-1343`).
- `ExAgent.new/1` acepta `output_type: :text, output_mode: :native` (u otro modo) y el run falla con `{:execution_failed, %ArgumentError{}}` (`lib/exagent.ex:267`, dentro de `protect`); el doc de `new/1` no lo advierte.
- `docs/guides/agents.md:83` y `observability.md:219` ("content off by default") frente a `[:exagent, :run, :start]` con `prompt` en claro (`lib/exagent/telemetry.ex:18`, `lib/exagent.ex:487-491`).
- `lib/exagent/run_context.ex:53` tipa `prompt: String.t() | nil` (puede ser lista de partes) y omite `continuation` en el `@type`.
- `docs/guides/tools-and-output.md:114-115` lista tres formas de retorno; el código acepta además `{:ok, v, %Usage{}}`, `{:retry, msg}`, `{:unknown, r}`, `%ModelRetry{}` y `{:error, %ModelRetry{}}` (`lib/exagent.ex:3629-3661`).
- `lib/exagent/execution_scope.ex:129,189`: `record_usage/4` y `contribute/3` tienen `@doc` público pese a que el módulo y design §8.28 (design.md:6838) declaran opacas las operaciones del ámbito.
- `run_child/4` devuelve `{:error, :continuation_child_descriptor_required}` sin `RunError` (`lib/exagent.ex:561-562`), contra el contrato de error de `run/3`.
- design.md:5115 (`run!/2`) y 5147 (`Permissions (futuro)`) contradicen el código (`run!/3`, `Permissions` implementado).

## Candidatos 3.0

- **ALTA — Una sola frontera de configuración.** Validar en `new/1` todos los campos
  de la definición (combinación `output`/`output_mode`, `max_*_bytes`, `usage_limits`,
  forma de `capabilities`/`observability`) y en `run/3` los valores estáticos
  (`permissions`, `deadline`, `max_concurrent_requests`, `estimate_cost`, overrides de
  retención) con `ArgumentError`. `RunError` queda para fallos operacionales y para
  lo que solo se sabe en runtime (perfil del modelo, tools elegidas por hooks). Hoy
  una clave mala es `ArgumentError` pero un valor malo es `RunError`
  (`:invalid_execution_scope_options`, `{:invalid_usage_limit, f}`,
  `:invalid_retention_limits`) o incluso `{:execution_failed, %ArgumentError{}}`. Es
  el catálogo de razones que los hosts van a matchear: hay que fijarlo antes de congelar.
- **ALTA — Un único terminal incompleto.** Con ReqLLM (backend soportado) llega
  `{:model_request_failed, %RequestError{reason: {:incomplete_response, finish}}}`;
  con Test/custom, el core da `{:max_tokens_exceeded, m}`, `{:content_filter, m}` o
  `{:incomplete_model_response, f}` (`lib/exagent.ex:2395-2403`). Misma condición,
  dos formas; nadie puede escribir un solo match. Unificar en
  `{:incomplete_response, finish}` con la respuesta en `pending_response`.
- **ALTA — Callbacks de streaming fuera de `deps`.** `deps` es DI opaco de la app;
  el loop busca claves mágicas `:on_text_delta`/`:on_tool_call_delta`. Pasarlas a
  opciones explícitas (o a un único callback de eventos público) y decidir si
  `:on_event`/`RunEvent` es público; si no, sacarlo de la lista pública.
- **ALTA — Sacar opciones internas de `run/3`.** `:parent_context`,
  `:observability_operation` y `:prepend_instructions` son plumbing de
  run_child/Server/Composition. `run(agent, p, parent_context: ctx)` se salta el
  guard de `run_child/4` (`:continuation_child_descriptor_required`), porque
  `ExecutionScope.join` no lo comprueba (`execution_scope.ex:362`): un hijo sin
  descriptor durable dentro de un run durable. Exponer solo puntos de entrada internos.
- **MEDIA — Contrato del resultado.** Completar el tipo (claves condicionales),
  separar los status terminales de `:running` y valorar `%ExAgent.Result{}`
  (el acceso por punto y el match siguen funcionando; deja de servir `Jason.encode`,
  que ya se desaconseja).
- **MEDIA — `run!/3` y la familia de excepciones.** Hacer de `RunError` una excepción
  y que `run!` la levante (con un caso distinto para la pausa); retirar
  `UnexpectedModelBehavior` como cajón de sastre y aplanar
  `{:unexpected_model_behavior, {:output_retries_exhausted | :tool_retries_exhausted, …}}`.
- **MEDIA — `:approve` con `:continuation`.** Rechazar la combinación en la frontera
  (o documentar que se ignora). Hoy no hay riesgo porque falla cerrado, pero
  ignorar sin avisar contradice el principio de no degradar en silencio.
- **MEDIA — `:run_step_finished`.** Emitirlo en cada paso (también en fallo y pausa)
  o quitarlo del catálogo; hoy rompe el emparejamiento started/finished.
- **MEDIA — Prompt en telemetría.** Quitar `prompt` de `[:run, :start]` o activarlo
  solo con la captura de contenido, igual que en OTel. Añadir `run_id`/`root_run_id`/
  `attempt_id` es aditivo y puede ir en 3.x.
- **MEDIA — Alias `:output`/`:output_type`.** Si se pasan ambos, gana `:output` sin
  avisar (`lib/exagent.ex:173`); es el mismo tipo de ambigüedad que 2.x eliminó con
  las claves únicas. Dejar solo uno.
- **MEDIA — Retornos de tool sin etiqueta.** Un valor suelto cuenta como éxito, así que
  `{:error, a, b}` o `{:ok, a, b}` sin `Usage` se registran como `:succeeded`
  (`lib/exagent.ex:3654-3655`). Exigir formas etiquetadas o tratar las tuplas desconocidas
  como resultado inválido. Coordinarlo con el subsistema de tools.
- **MEDIA — Aprobación síncrona fuera del timeout de la tool.** Resolver `:approve`
  antes de lanzar la tarea del efecto, para que una espera humana larga quede
  `:not_executed` y no `:unknown`. Cambia la clasificación; puede ir en 3.x.
- **BAJA — Quitar `usage_limits` de `@run_options`.** Solo existe para devolver un
  `RunError` cuando no es nil; tras el primer candidato bastaría con el `ArgumentError`
  de clave desconocida.
- **BAJA — Una sola razón de cancelación.** El core usa `:cancelled` y Server
  `:aborted`, ambos con status `:cancelled`.
- **BAJA — Un plazo vencido en una tool** da `{:tool_execution_failed, n, {:exit, :timeout}}`;
  en una petición de modelo da `:deadline_exceeded`.
- **BAJA — Campos persistidos que nadie usa:** `Request.conversation_id`,
  `Part.System.dynamic_ref`, `ToolCall.kind :unapproved`. Solo vale la pena si el
  codec cambia de todos modos.
- **BAJA — `on_max_steps` por defecto.** `:error` ejecuta las tools del último paso y
  luego falla. Es lo habitual en otros frameworks; solo cambiarlo si hay evidencia.
- **Poco valor, no hacer:** renombrar el `:approve` del callback a `:allow`; cambiar el
  deadline absoluto por uno relativo; unificar las cinco formas de `ModelRetry`;
  `@doc false` en `record_usage/contribute` y los typespecs de `RunContext` (son
  arreglos de documentación, no de contrato).

## Superado

- design.md:5109-5149 (§4 Mapa de módulos): `run!/2`, `Permissions (futuro)`,
  "UsageLimits: temperature; límites tokens/requests/tool_calls" (ya hay coste y
  `accounting`). El código vigente manda.
- design.md:5210-5222 (§6): `:message_created`, `:usage_updated` y
  `:compaction_started/finished` no se emiten; el catálogo vigente está en
  `ExAgent.Event` (`lib/exagent/event.ex:32-50`).
- design.md:6860-6893 (§8.28, "Pausa futura: diseñada, no implementada", "No firmas
  nuevas resume/approve…", "hoy no reciben ese estado"): sustituido por la pausa C7
  implementada (`resume/3`, `resume_stream/3`, `pause_run`, `Continuation.decide/4`).
- design.md:7050-7058 (§8.31, "no acota la respuesta/tool result… No nuevo
  ContextLimits ni alteración del core"): sustituido por §8.32 (P/H en el core).
- design.md:7060 y 7336: estados "bajo verificación"/"implementación en curso" de
  §8.32 y §8.34, ya implementados; design.md:7381 ("run! actualmente extrae output")
  ya está resuelto: `run!` levanta `:run_paused`.
- `usage_limits` como opción de run (aceptado antes de 2026-11-19): ahora solo en la
  definición (design.md:2776-2790).
- `tool_timeout: :infinity`/nil, y `permissions: false` o `usage_limits: false` como
  "ausente": ya no se aceptan (§8.57, design.md:4967-4978, design.md:199-205).
- Telemetría de run con el origen monotónico como fecha Unix y sin
  `telemetry_span_context`: ya no aplica (design.md:1813-1860).
- Los párrafos de design.md:4948-5028, dentro de §2.2 (claves únicas de `new/1`,
  `run/3`, Server, Session, Continuation y Jobs), son decisiones de subsistema y no
  principios. Hay que trasladarlos y no reintroducirlos en §2.
