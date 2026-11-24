### Coordinación multiagente, trabajos en segundo plano y evaluaciones

**Responsabilidad.** Componer agentes sin un motor de grafos: delegar un subagente
como tool dentro del ámbito del padre, ejecutar secuencias, routers y fan-out/fan-in
durables definidos por el host (`Composition`, `Flow`), lanzar trabajo volátil fuera
del run (`Jobs`) y medir la calidad de un agente sobre casos repetibles (`Eval`).

**Módulos.**
- `ExAgent.Coordination`: `delegation_tool/2` (agente como tool) y `handoff/2` (alias de `Session.handoff/2`).
- `ExAgent.Coordination.Composition`: secuencia durable fail-fast (`new/1`, `binding/1`, `validate_binding/2`, `run/3`, `resume/3`).
- `ExAgent.Coordination.Flow`: router (`kind: :router`) o paralelo plano (`kind: :parallel`) durable (`new/1`, `binding/1`, `run/3`, `resume/3`).
- `ExAgent.Jobs` (+ `Jobs.Job`): almacén GenServer volátil con su propio `Task.Supervisor`.
- `ExAgent.Eval` con `Eval.Case`, `Eval.Evaluator`, `Eval.Result` y `Eval.Report`.
- Internos relacionados: `Continuation.Delegation` (descriptor durable y catálogo), `Continuation.Writer/CompositionRestore/Worker`, `ExAgent.Judge` (veredicto del revisor), `Message.Transcript`.

**Contrato público.**

*Delegación.* `delegation_tool(delegate, opts)`; `delegate` es `%ExAgent{}` o un builder
`(ctx, args -> %ExAgent{})`. Opciones: `:name` (`"delegate"`), `:description`, `:max_retries`
(1), `:prompt_arg` (`"prompt"`), restricciones del hijo (`:permissions`, `:approve`,
`:estimate_cost`, `:deadline`, `:max_concurrent_requests`) y `:continuation` (descriptor
durable: `definition`/`policy`/`model_ref` + `model_codec`). Una clave desconocida o
repetida produce `ArgumentError` al construir. El hijo se ejecuta con `ExAgent.run_child/4`;
la tool devuelve solo la salida. Si el hijo falla, el padre recibe
`{:tool_execution_failed, name, causa_del_hijo}`, sin el parcial del hijo. Un retorno
`:unknown` en el historial nuevo del hijo vuelve `:unknown` el resultado del padre. En un
run durable, `run_child` sin descriptor devuelve `{:error, :continuation_child_descriptor_required}`
antes de cualquier IO.

*Composition.* `new(id:, version:, steps:, kind: :sequence, failure_policy: :fail_fast)` → `{:ok, t}`
o `{:error, :invalid_composition_definition | :composition_definition_too_large}`. Cada paso:
`:id`, `:agent`, `:model_codec` (`dump/1`, `load/2`), referencias `%{id, version}` en
`:definition`, `:policy`, `:model_ref` y `:output_ref`, y un mapper opcional `:input` (aridad 2:
input inicial y salidas confirmadas por ID; debe devolver `{:ok, json}`) con
`:input_version`. Sin mapper, el primer paso recibe el input inicial y los siguientes la
salida anterior. Admite de 1 a 255 pasos, con IDs y versiones de 1 a 512 bytes.
`run/3` y `resume(definition, reference, opts)` exigen `:continuation` (configuración del
Writer). Opciones: `:root_options` (restricciones del ámbito compartido), `:step_options`
(`%{step_id => opciones de hoja}`), `:delegate_definitions` (catálogo de hasta 255 entradas
`%{definition, policy, model_ref, load/2}`), `:observability` y `:trace_context` (efímeras).
Los `usage_limits` de cada paso se configuran en su agente, no en `:step_options`.

*Flow.* `new(id:, version:, kind:, branches:, ...)`. Cada rama usa el descriptor de paso de
Composition sin mapper: todas reciben el input raíz. El router necesita `select/1` (devuelve
un ID declarado) y `select_version`. `merge/1` es opcional (recibe los outcomes portables en
orden de definición) y requiere `merge_version`; sin él, el resultado es esa lista.
`failure_policy: :fail_fast | :collect`, `max_concurrency` 1..32 (por defecto 4), 1..32 ramas,
y `max_result_bytes` y `max_branch_result_bytes` en 1..65 536 (por defecto 64 KiB).
Cualquier error devuelve `{:error, :invalid_flow_definition}`. Las opciones de `run`/`resume`
son las de Composition.

*Resultado de un workflow.* `{:ok, map}` con `status: :completed | :paused`, o `{:error, %RunError{partial: map}}`
con `:failed`/`:cancelled`. El mapa contiene `output` (la del último paso o la del merge),
`steps` (por orden declarado: `id`, `index`, `run_id`, `status` en
`:not_started|:running|:paused|:completed|:failed|:cancelled`, `input`, `output`,
`output_omitted` y `messages` retenidos), `usage`, `usage_status`, `request_count`, `tool_calls`,
`cost_cents`, `cost_status`, `continuation` (referencia v1: `id`, `record_id`, `revision`,
`run_id`, `attempt_id`), `continuation_checkpoint` (token de reintento), `attempt_id`, `error_step_id`
y `error_phase`. La raíz tiene `model: nil` y `messages`/`new_messages` vacíos. Flow añade
`branches` (mapas JSON `id/status/output/output_omitted/error`) y `output_omitted`. Valores de
`error_phase`: en Composition, `:open | :prepare | :mapping | :execute | :checkpoint`; en Flow,
`:select | :merge | nil`. Un `resume/3` sobre un registro terminal solo lee datos: devuelve el
resultado o el error portable guardado.

*Formatos persistidos.* Identidad portable `composition_definition_version: 1` (`kind: "sequence"`,
pasos con `input_kind` `initial|previous_output|host`) o `flow_definition_version: 1`. Ambas
llevan un `fingerprint` SHA-256 canónico y no pueden superar 65 536 bytes JSON. Se guardan en
Record2 con `execution.kind = composition` (sin `request_id` ni `model_ref`). El productor de
secuencias es Frame10 y el de Flow es Frame11. Frame4, 7, 8 y 9 solo tienen lectores. Las hojas
conservan Frame3. El journal admite como máximo 8 MiB.

*Jobs.* `start_link(name:, max_running: 8, max_finished: 256, max_result_bytes: 65_536 (≥256), timeout: 900_000)`.
`start(jobs, name, fun/0, notify: fn job -> _ end, timeout:)` devuelve `{:ok, Job}` o
`{:error, :busy | :unavailable | {:delivery_unconfirmed, id}}`. `status/2` y `wait/3` devuelven
`{:ok, Job}` o `{:error, :not_found}`, y `wait/3` acepta hasta 4 294 962 295 ms. `cancel/2` devuelve
`{:ok, Job}` o `{:error, :not_found | :unavailable | :result_unconfirmed}`. Existen `list/1` y
`list(jobs, status:, limit:)`. Tools: `background(tool, jobs:, notify: fn job, ctx -> _ end, timeout:)`,
`agent_tool(jobs:, name:, description:, agent:, run_opts:, notify:, timeout:)` y `tools(jobs, max_wait: 60)`,
que añade `job_status`, `wait_job` y `cancel_job`. Las tools de envío devuelven
`"running" | "not_started" | "unknown"` (los dos extremos con `job_id`). `notify_server(server, job)`
devuelve `:ok`, `{:error, :job_running}`, un error de admisión del Server o
`{:error, :delivery_unconfirmed}`. `notification/1` produce el texto del aviso. Los estados de
`Job` son `:running | :succeeded | :failed | :timeout | :cancelled`. Telemetría:
`[:exagent, :job, :start]` (`system_time`) y `[:exagent, :job, :stop]` (`duration`, `status`),
con `job_id` y `name` en los metadatos.

*Eval.* `run(target, cases, evaluators:, concurrency: 4, timeout: 120_000, evaluator_timeout: 120_000, repeat: 1, run_opts:)`
devuelve un `Report`; una configuración inválida lanza `ArgumentError` antes de ejecutar nada.
El target es `%ExAgent{}` o `fn input, run_opts -> {:ok, result} | {:error, reason} end`.
`Case.new(name, input, expected:, metadata:, run_opts:)`. `evaluator(name, fun/1, threshold: 1.0)`
recibe `outcome = %{case, output, result, error}` y devuelve `true | false | 0..1 | :skip`,
`{valor, razón}` o `{:error, texto}`. Evaluadores incluidos: `equals/1`, `contains/1`,
`matches/2`, `tool_called/2` (`:times`, `:args`, `:status`, `:step`) y `judge/1` (`:model`,
`:criteria`, `:model_settings`, `:max_transcript_bytes` ≥1024 con 16 000 por defecto, `:step`,
`:name`). `Result` tiene `case`, `attempt`, `run_status`, `continuation_id`, `output`, `error`,
`scores` (`%{name, score, passed, reason}` y `error: true` opcional), `passed`, `duration_ms`,
`input_tokens`, `output_tokens`, `token_coverage`, `requests`, `tool_calls`, `cost_cents` y
`known_cost_cents`. `Report.summary` incluye `runs`, `passed`, `pass_rate`, `errors`,
`grading_error_runs`, `all_skipped_runs`, `paused_runs`, `evaluators` (`scored`, `errors`,
`mean`, `pass_rate`), `cases`, `duration_ms` (p50/p95/max), los tokens y su cobertura,
`requests`/`request_coverage`, `tool_calls`/`tool_call_coverage`, `cost_cents` y
`known_cost_cents`. `Report.compare/2` devuelve `regressed`, `improved`, `added`, `removed`,
`pass_rate_delta`, `common_case_count` y `common_case_pass_rate_delta`. `Report.format/1` produce
el texto de consola o CI.

**Invariantes y guards.**
- El uso del hijo se registra una sola vez, en el ledger de los ancestros. La tool delegada no devuelve uso. Motivo: evitar la doble suma.
- Las opciones del hijo solo pueden restringir. `run_child` fija la ascendencia después de aplicar las opciones y un builder no puede sustituir el ámbito. Motivo: un delegado no puede ampliar la autoridad de sus ancestros.
- Las definiciones de Composition y Flow son código del host. La identidad portable no reconstruye una definición, no concede autoridad y no demuestra que una función no haya cambiado: el host debe subir la versión cuando cambia su significado. No se ejecuta ningún callback al construir ni al validar la identidad.
- La admisión termina antes de abrir o reclamar en el Store. Comprueba opciones, ámbito de cada `:step_options`, `usage_limits` de todos los agentes declarados (incluidos los completados y los no seleccionados), retención efectiva por paso (1 B..64 MiB) y el tipo de definición: un Flow pasado a `Composition.run` se rechaza. Motivo: no consumir efectos ni claims con una configuración inválida.
- La raíz estructural no tiene Model ni intents o requests ficticios. Las hojas usan el loop ordinario. Motivo: el journal no contiene datos inventados.
- La salida de A se confirma antes de mapear B, y el input mapeado antes de la primera petición de B. Al reanudar, los pasos y ramas terminados son solo datos: no se repite ningún Model, tool, mapper, selector ni merge ya confirmados.
- Si se pierde un ACK, solo se puede reintentar el mismo comando (`retry_checkpoint`), sin ejecutar callbacks. La recuperación de un claim vencido es explícita (`Continuation.recover/3`). La IO incierta bloquea la continuación con cualquier política, sin refund ni replay.
- El selector y el merge tienen un ACK de admisión previo al callback y otro de resultado. Una caída entre ambos deja el estado incierto y nunca vuelve a ejecutar el callback.
- Al reanudar, la autoridad es la intersección de la original y la actual. Los plazos y presupuestos no se amplían, y un presupuesto finito abandonado sigue agotado.
- La pausa solo se publica tras el ACK y el DOWN de todos los workers. Una aprobación abre un drenaje común: no arranca ramas en cola y termina las ya admitidas.
- Los outcomes de Flow siguen el orden de la definición. Cada rama envía una confirmación de tamaño fijo etiquetada con el PID del Writer. Motivo: no copiar resultados grandes ni consumir mensajes ajenos del buzón del llamante.
- `fail_fast` deja de admitir ramas tras el primer fatal confirmado y drena las admitidas. No deshace los efectos de las hermanas. `:collect` puede terminar en `:completed` con ramas fallidas.
- Un workflow completado con scope v2 calcula sus totales sumando las vistas por operación del ancestro raíz. En otro estado, la proyección parcial es conservadora.
- Jobs asigna el ID en el cliente antes de enviar. `not_started` solo indica un rechazo confirmado o una ausencia local observada antes del envío. Si no hay confirmación, la respuesta es `unknown` con el ID. Motivo: un alta tardía no se repite a ciegas.
- Un job vive fuera del run: no hereda su plazo, sus límites ni su cancelación, y su uso no se suma. Permisos y continuaciones solo ven el alta.
- El callback de aviso captura una copia del contexto con `messages: []` antes de guardarse. Las plazas de aviso se reservan al admitir el job y están limitadas por `max_running`.
- Un vigilante por job mata el task al vencer el plazo. El worker vuelve a comprobar el plazo después de preparar el resultado y descarta las respuestas tardías.
- El resultado se convierte en texto acotado dentro del proceso del job. JSON inválido, claves duplicadas o un fallo del codificador producen texto `inspect` y mantienen el éxito. Los errores se limitan a 2 048 bytes y los bytes UTF-8 inválidos se sustituyen por `?`. Los binarios que son trozos de otro se copian. El nombre del job debe ser UTF-8 válido.
- `notify_server` rechaza un snapshot `:running` y usa `job.id` como `request_id`. Una espera viva cuando termina el job suprime el aviso, y cancelar nunca avisa.
- Eval separa la fase de runs y la de puntuación, cada una con su propio plazo, en tasks sin enlace bajo su propio supervisor. Motivo: un evaluador lento no descarta un run terminado y un target que cae no tumba al llamante.
- Un run fallido no se puntúa, pero conserva el uso de su parcial. Un error de calificación puntúa 0, lleva `error: true` y falla con cualquier umbral; una abstención es `nil`. Un par anidado también es un error.
- En `tool_called`, si se omitieron partes de la respuesta, la cuenta es una cota inferior y un resultado indecidible es un error de calificación. `:status` empareja las llamadas por ID dentro del lote y cada parte de usuario cierra el lote.
- Una cobertura desconocida no equivale a cero. Tokens, peticiones y llamadas a herramientas llevan cobertura propia.

**Decisiones vigentes.**
- No hay DSL de grafos, Flow anidado, scheduler distribuido ni Model supervisor ficticio. Motivo: bastan tres formas acotadas y verificables.
- Flow tiene formato propio (`flow_definition_version`, Frame11) separado de la secuencia. Motivo: un lector de secuencias no debe aceptar semántica paralela por accidente.
- No se redirige un Flow pasado a `Composition.run`. Motivo: una sola forma de iniciar cada flujo.
- El selector, el merge y el mapper son funciones puras y versionadas, y los efectos van en tools. Motivo: los efectos de tools quedan registrados con su intención, su resultado y la aprobación (C7).
- La entrada de cada rama es siempre el input raíz. Motivo: sin aristas de salida previa no hace falta mapear entradas de grafo.
- `error_phase` se proyecta desde el `host_error` confirmado, con mensajes fijos. Motivo: diagnosticar sin persistir excepciones ni argumentos.
- Delegar es una composición válida y la mensajería OTP entre Servers es su complemento. No hay cadena fija de investigador, trabajador y revisor.
- Jobs es volátil y está separado del loop y del Server. Motivo: persistirlo exigiría un contrato de reanudación de efectos que no existe.
- Un agente en segundo plano que pausa termina el job como `:failed` y remite a su continuación. Motivo: un estado `:paused` sugeriría que Jobs puede reanudarlo.
- Las opciones de `agent_tool` usan la validación de `ExAgent.run/3`: las estáticas al construir y las dinámicas antes del alta.
- El aviso es un mensaje de usuario marcado como del runtime, con la salida entre `<job_output>` escapados. Sigue siendo contenido no confiable.
- La selección de historial por paso (`:step`) pertenece a cada criterio, no al target. Motivo: no alterar la evidencia de los demás criterios.
- Eval conserva `cost_cents` como total y `known_cost_cents` como subtotal tasado, sin volver a estimar.
- `compare/2` recupera los aciertos enteros para que dos medias iguales den exactamente 0.
- Un run pausado se cuenta en `paused_runs` y la política de aprobación decide si pasa; Eval guarda su `continuation_id`.

**Límites conocidos.**
- Composition y Flow son experimentales y solo aceptan combinaciones acotadas: 32 ramas, un único nivel, 255 nodos, profundidad 16 y 256 efectos. Las cotas por rama no garantizan que todo quepa en el journal de 8 MiB.
- Un mapper cuyo input no se confirmó puede volver a ejecutarse. No hay exactly-once para callbacks arbitrarios del host.
- Jobs pierde todo al reiniciarse, y un registro ausente no dice si el trabajo llegó a ejecutarse. Los IDs no sirven como clave de idempotencia. Entre nodos, la entrega y las consultas pueden competir.
- Un `:tool_timeout` del agente más corto puede cortar la tool antes de que devuelva el ID, aunque el job se ejecute después.
- Eval llama a modelos reales y el uso del revisor de `judge` no entra en el informe. `repeat` con una misma clave de continuación produce conflictos; para evitarlos, usa un target función con una clave por intento.
- `tool_called` y `judge` sin `:step` ven en un workflow un historial raíz vacío (ver Candidatos).

## Discrepancias

1. `lib/exagent/coordination/flow.ex:59,117,211,244`: `new/1`, `binding/1`, `run/3` y `resume/3` no tienen `@doc` ni `@spec`. `docs/guides/coordination.md:285-287` remite a la «module reference» para las definiciones y opciones exactas, pero `:id`, `:version`, `:kind` (obligatorio), `:branches`, `:select_version` y `:merge_version` no aparecen en ella. Que `:continuation` sea obligatorio solo se deduce del código.
2. `lib/exagent/coordination/composition.ex:713-715`: dice que el mapper «will receive … when execution is integrated», cuando la ejecución ya está integrada. Tampoco documenta que el mapper debe devolver `{:ok, json}`, que está en `continuation/writer.ex:1783-1789,1809-1820`; cualquier otro valor da `:invalid_composition_input` en la fase `:mapping`. Solo lo menciona `docs/development/coordination-recipes.md`.
3. **Grave**, Eval sobre un workflow. `judge` sin `:step` recibe `messages: []` desde `composition.ex:639` y lo pasa como transcripción vacía (`eval.ex:878-883`), sin la nota «[The target did not provide a transcript.]» que promete `eval.ex:800-801`. `tool_called(times: 0)` sin `:step` aprueba siempre en la raíz: está documentado en `eval.ex:628-629`, pero es un aprobado falso silencioso.
4. Estabilidad. `coordination.md:23-24` y `composition.ex:5` dicen «Experimental». `docs/guides/support.md:3,33` («describes ExAgent 3.0.0») presenta Composition y Flow sin ninguna etiqueta. El mapa de estabilidad de `design.md:6826-6841` no clasifica Coordination, Composition, Flow, Jobs ni Eval.
5. `design.md` 8.38 (≈8675-8680) describe `resume/2(definition, opts)`, pero el código tiene `resume(definition, reference, opts)` con referencia v1 exacta (`composition.ex:111`).
6. `design.md` 8.44 (≈9263) describe `.branches` como `{id,status,output,output_omitted,error}`. El código devuelve mapas con claves y estados de texto (`flow.ex:575-579`), mientras que `.steps` usa claves y estados átomo (`composition.ex:577-592`).
7. `design.md:5139` anuncia «(futuro) race/all/some», ya cubierto por Flow `:parallel`.
8. `design.md` 8.59 (≈9988) dice que un subagente fallido «reporta sólo la razón». `jobs.ex:32-35` añade la categoría de diagnóstico, el proveedor y el estado HTTP.
9. `design.md` «Confirmación del alta» (≈3605) dice que la API directa «conserva su firma y sus salidas». Desde el 2026-11-21, `start/4` devuelve `:unavailable` o `{:delivery_unconfirmed, id}` (`jobs.ex:186-188`).
10. Las specs de `status/2`, `wait/3` y `list/1,2` (`jobs.ex:197,211,243,255`) solo declaran `{:error, :not_found}`, pero las tres salen con exit si el almacén no existe. Solo lo menciona de pasada la doc de `cancel/2` (`jobs.ex:234-235`).
11. La moduledoc de `coordination.ex:13-17` presenta la delegación como «parity» secundaria, mientras que la guía (`coordination.md:19-24`) la pone como primer patrón. Es un matiz de tono, de valor bajo.
12. `delegation_tool` valida al construir las claves, pero no el contenido de `:continuation` (`coordination.ex:86-93`, `continuation/delegation.ex:13-31`). Un descriptor inválido solo falla al ejecutar, y la doc no lo dice.
13. `docs/guides/known-limits.md` no tiene filas para Jobs (volátil) ni para Eval (uso del revisor), que sí aparecen en `support.md:18,22`.

## Candidatos 3.0

- **ALTA. Unificar el estado de éxito.** `ExAgent.run` y Jobs usan `:succeeded`; Composition y Flow, `:completed` (`composition.ex:633`), sus pasos `:completed` y sus ramas `"completed"`. Eval tuvo que aceptar ambos (`eval.ex:399-400`, `result.ex:17-20`). Propuesta: `:succeeded` en todas las proyecciones públicas de workflow (resultado, `steps`, `branches`), manteniendo `"completed"` en el registro interno. Motivo: cualquier consumidor genérico (Eval, UI, colas) necesita hoy ramas especiales, y 3.0 es la ventana. Hay que coordinarlo con el subsistema del core; Composition y Flow son la superficie experimental, así que el cambio cae ahí.
- **ALTA. Quitar los campos de run vacíos de la raíz de un workflow.** Son `model: nil`, `messages: []` y `new_messages: []` (`composition.ex:638-640`). Hoy producen aprobados falsos en `tool_called` y transcripciones vacías en `judge` (Discrepancia 3). Propuesta: omitirlos, o ponerlos a `nil` y que `tool_called`/`judge` exijan `:step` en un resultado con `:steps`, registrando un error de calificación si falta. Motivo: Eval ha luchado repetidamente contra los aprobados silenciosos.
- **ALTA. Decidir la estabilidad de Composition y Flow antes de congelar la versión y completar su referencia.** Hay dos opciones: declararlos estables con SemVer, o marcarlos como experimentales fuera del congelado en `support.md`, el mapa de estabilidad y la moduledoc. En ambos casos hay que documentar `Flow.new/1`, `run/3`, `resume/3` y `binding/1` con `@doc`/`@spec` y añadir `@spec` a `Composition.run/resume`. Motivo: hoy la guía remite a una referencia que no existe.
- **MEDIA. Un vocabulario común de definición y error entre Composition y Flow.** Hoy hay `:steps` frente a `:branches` en `new/1` (y el campo del struct es `steps`); Flow devuelve siempre `:invalid_flow_definition`, sin equivalente de `:composition_definition_too_large`; `Flow.validate_stored` devuelve `:invalid_composition_binding` (`flow.ex:200`); y los valores de `error_phase` son disjuntos, con `nil` y sin `error_step_id` ante el fallo de una rama de Flow. Propuesta: misma clave (`:steps`), errores simétricos, y en Flow, `error_step_id` más una fase `:execute` en las ramas. No se fusionan los puntos de entrada (decisión vigente).
- **MEDIA. Convención común para los callbacks del host.** El mapper devuelve `{:ok, v}`, `select` devuelve un ID a secas y `merge` un valor a secas; fallan lanzando una excepción. Propuesta: todos `{:ok, v} | {:error, reason}`, para que un host pueda fallar a propósito sin lanzar.
- **MEDIA. `result.steps` y `result.branches` duplican información con tipos distintos** (átomos frente a texto JSON) y `steps` no incluye `error`. Propuesta: añadir `error` a `steps` y reservar los outcomes JSON para la entrada de `merge`.
- **MEDIA. Retirar la compatibilidad de Jobs con versiones mezcladas o con actualización en caliente.** El design ya la daba por retirable en una versión mayor que actualice almacén y clientes a la vez. Son el alta en 5-tupla (`jobs.ex:726-728`), `{:wait, id, timeout}` sin plazo (`jobs.ex:223,763-764`), las esperas de 2 y 3 elementos (`jobs.ex:1033-1040`), `{:job_timeout, ref}` (`jobs.ex:829-834`), el temporizador heredado (`jobs.ex:717`, `is_reference(timer)`), `Map.get(state, :notices, %{})` (`jobs.ex:864`) y el filtrado en el cliente de `list/2` remoto (`jobs.ex:252,281-283`).
- **MEDIA. Mismo contrato de disponibilidad para lecturas y mutaciones de Jobs.** Si el almacén no está, `status/2`, `wait/3` y `list` salen con exit, mientras que `start/4` y `cancel/2` devuelven `{:error, :unavailable}`. Propuesta: que las lecturas también devuelvan `{:error, :unavailable}`. La distinción `delivery_unconfirmed`/`result_unconfirmed` es semántica y puede quedarse.
- **MEDIA. Eval: rechazar nombres de evaluador duplicados con `ArgumentError`** en lugar de avisar y agrupar (`eval.ex:222-232`). El design lo aplazó expresamente a la siguiente versión mayor (`design.md` «Identidad de las métricas de evaluación»).
- **BAJA. `scores` con `error: boolean` siempre presente y sin las ramas de lectura de informes anteriores a 3.0** (`report.ex:126-129,177-178,274-276,340-349,385`, `result.ex:6-7,28-29`). Solo limpia código: los Report rara vez se persisten.
- **BAJA. Alinear `delegation_tool` con `Jobs.agent_tool`:** `additionalProperties: false` en el esquema y validación de `:continuation` al construir.
- **BAJA, poco valor. Cambios que no compensan la incompatibilidad:** `Coordination.handoff/2` (alias puro de `Session.handoff/2`); `:threshold` solo en `evaluator/3` y `contains/1`; `equals` distingue mayúsculas por defecto y `contains` no; la aridad distinta de `notify` en `start/4` y en las tools (justificada porque `start/4` no tiene `ctx`). Mantenerlos y documentarlos.
- **Aditivos, no bloquean 3.0:** el uso del revisor en el informe de Eval, una opción propia para las plazas de aviso de Jobs (hoy `max_running`) y tipos para `Report.summary` y `Result`.
- **Fuera de este subsistema (a verificar por el de continuación):** si ningún release publicado escribió las composiciones en Frame4, 7, 8 o 9 (v2.0.0 ya contiene Frame10 y Frame11), sus lectores y `structural_lifetime_frame` (`continuation/writer.ex:215-229`) podrían retirarse.

## Superado

- 8.38, «Decisión propuesta»: `resume/2(definition, opts)` y la afirmación «ninguna garantía de ejecución/pausa/restart… implementada» quedan sustituidas por `resume/3` con referencia v1 y por Frame10.
- 8.38, «Apertura estructural vacía» y «Formato propuesto» (Frame4 solo vacío; enlaces, outputs y aprobaciones reservados y rechazados), y «Aceptación vigente 2026-09-29» («No… C7 composiciones, delegación, router/paralelo»): los sustituyen «Delegación ejecutable y cierre causal Frame10» (2026-10-01) y 8.44.
- Entradas CAS10 y «Incremento interno Frame10» (2026-09-29, «formato10 no publicado», «revisión pendiente»): eran hitos internos; Frame10 ya es el productor integrado.
- «Recuperación entre pasos» (2026-11-21): ya no se aplica la restricción de que Frame10 rechazaba reanudar entre pasos.
- 8.44, «extensión para la major pendiente»: Flow se publicó, experimental, en v2.0.0. Sección 4, «(futuro) race/all/some»: lo cubre Flow `:parallel`.
- 8.59: «un sub-agente fallido reporta sólo la razón» pasa a categoría más proveedor y estado HTTP, y «límites: `max_running`…» incluye ahora las plazas de aviso (2026-11-21).
- «Confirmación del alta» (2026-11-18), «La API directa conserva su firma y sus salidas»: ahora `start/4` y `cancel/2` acotan los exit en `:unavailable` y en `*_unconfirmed` (2026-11-21).
- 8.66: «coste solo si todos los runs lo conocen» se complementa con `known_cost_cents`, y «un evaluador que lanza puntúa 0» con la marca `error: true` y `errors` por evaluador.
- Superados si se aceptan los candidatos: «Identidad de las métricas de evaluación» (aviso en 2.x), «Estado de un workflow en Eval» (conservar `:completed`) y la compatibilidad de protocolo de «Esperas abandonadas», «Consultar trabajos por estado» y «Confirmación del alta».
- Los recuentos de pruebas, sondas y recibos de 8.38, 8.44, 8.48, 8.49, 8.59 y 8.66 son evidencia fechada, no contrato.
