# Diseño de ExAgent

Contratos vigentes por subsistema tras la publicación de 3.2.0, con el
parche de mantenimiento 3.2.1 preparado en `main`. Es un documento vivo:
describe lo que el código hace hoy, sus invariantes y las decisiones que siguen
en pie. Cuando cambie un contrato, actualiza la sección del subsistema y añade
una entrada breve al [registro de decisiones](#12-registro-de-decisiones).

El historial anterior (unas 300 decisiones fechadas de la etapa 1.x–2.x, con
sus pruebas y alternativas) se conserva literal en
[el archivo de diseño v2](../archive/2026-v2-development/design-history.md).
Es evidencia, no contrato: si discrepa de este documento o del código, manda el
código y después este documento. La auditoría que produjo esta versión y la
investigación del estado del arte están en
[`docs/archive/2026-11-v3-audit/`](../archive/2026-11-v3-audit/README.md).

## 1. Visión

ExAgent es un framework de agentes de propósito general para Elixir: conectar
los proveedores relevantes, crear agentes con poca configuración, llamar tools y
componer desde una llamada sencilla hasta sistemas con estado, streaming,
aprobación humana persistida y coordinación multiagente.

Quiere ser la mejor base para agentes en el BEAM:

- **Ergonómico como Pydantic AI:** tools con schema derivado del tipo, salida
  estructurada con changesets de Ecto, dependencias tipadas, capabilities.
- **Robusto al operar:** supervisión, límites de uso y coste por árbol,
  telemetría y OpenTelemetry con el contenido desactivado por defecto,
  ownership explícito de tareas y conversaciones.
- **Honesto con los efectos:** un fallo nunca repite en silencio un efecto
  externo; lo incierto queda como incierto y se reconcilia de forma explícita.
- **Idiomático del BEAM:** procesos OTP cuando el caso lo pide, con la
  definición del agente separada de cualquier ejecución o proceso concreto.

ExAgent no asume ningún dominio. Las aplicaciones del autor (ChatApp, Dragonex,
WhoamAI…) son bancos de pruebas, no la especificación: una solución específica
se queda en la aplicación salvo que revele una necesidad general.

## 2. Principios

1. **Núcleo y runtime por capas.** `ExAgent.run/3` es one-shot y no exige un
   proceso. Encima, capas opcionales (Server → Session → Store, Jobs,
   Composition/Flow) que el consumidor usa solo si las necesita.
2. **Definición distinta de proceso.** Un agente es configuración reutilizable.
   Runs, conversaciones y coordinadores tienen owners distintos. Reiniciar uno
   no revierte ni deduplica efectos externos.
3. **Contratos pequeños e intercambiables.** Model, Store, PubSub, Compaction,
   TurnPolicy y Memory son behaviours; Tool agrupa schema y callable.
4. **Eventos para tiempo real, telemetría para operar.** Cada capa emite eventos
   tipados que cualquier UI consume; la telemetría y OTel son canales aparte.
5. **Sin dependencias forzadas.** Sin base de datos por defecto. Phoenix, Oban,
   PostgreSQL y OpenTelemetry son integraciones opcionales.
6. **ReqLLM oficial como backend.** Se usa ReqLLM tal cual se publica: sin fork,
   vendor, parche, monkeypatch ni parser propio del wire. Lo que ReqLLM no
   cualifica se rechaza o se declara, nunca se degrada en silencio.

### 2.1. Política de evolución y compatibilidad

Con `3.0.0` publicada en Hex, las APIs marcadas como estables siguen SemVer:
el ciclo `3.1.0` (y el resto de la serie `3.x`) prioriza extensiones aditivas y
deprecaciones planificadas, sin rupturas en contratos estables. Las APIs
marcadas como candidatas pueden evolucionar entre menores cuando compense y con
migración documentada (véase [niveles de estabilidad](#3-mapa-de-módulos-y-estabilidad)).

- **Preservar por defecto.** Preferir cambios internos o aditivos que resuelvan
  bien el problema. No renombrar firmas, opciones o resultados por gusto.
- **Corregir la base cuando compense.** Aceptar rupturas que eliminen
  inconsistencias, riesgos de seguridad, costes operativos o limitaciones
  generales que una solución compatible mantendría o agravaría.
- **Sin deuda de compatibilidad innecesaria.** Un alias o modo anterior necesita
  un consumidor o una migración concretos y un criterio de retirada. No duplicar
  dos semánticas para no reconocer una ruptura.
- **Extensiones previsibles, no hipotéticas.** Nuevos proveedores, tools o
  stores encajan mediante contratos pequeños. No convertir cada diferencia de
  proveedor en una condición del loop ni crear un framework dentro del framework.
- **Todos los contratos observables cuentan:** firmas, defaults, retornos y
  errores, esquemas JSON, eventos y su orden, historial, snapshots, registros
  persistidos y la semántica de cancelación, reintentos y uso.
- **Comunicar y versionar.** Aplica el [nivel de estabilidad](#3-mapa-de-módulos-y-estabilidad)
  de cada contrato. Documenta su impacto y migración en el changelog antes de
  publicar.

### 2.2. Qué justifica un cambio de contrato

Antes de una ruptura, deja una entrada en el
[registro de decisiones](#12-registro-de-decisiones) con:

1. **Problema demostrado:** caso reproducible, inconsistencia o limitación
   concreta; separa lo observado de las hipótesis.
2. **Beneficio general** para ExAgent y sus consumidores, no solo para la
   aplicación que lo motivó.
3. **Alternativas** y por qué una corrección interna o aditiva no basta.
4. **Impacto y migración:** contratos que cambian, datos persistidos y efectos
   externos afectados, qué debe hacer el consumidor.
5. **Evidencia:** regresión del problema y tests de contrato; con un adaptador,
   su backend real cuando haga falta, registrando lo no verificado.
6. **Salida estable:** agrupa las rupturas del mismo concepto en un solo cambio
   en lugar de encadenar rupturas pequeñas.

La profundidad es proporcional al impacto; un bugfix no necesita propuesta.

### 2.3. Base sólida antes de estabilizar

Criterios para congelar la 3.0.0:

- **Contratos coherentes entre capas:** mensajes, salida, llamadas y resultados
  de tools, errores, uso, eventos e historial significan lo mismo en el núcleo,
  en Server, en Session y en los workflows.
- **Una sola frontera de configuración:** las opciones inválidas (clave o valor)
  fallan con `ArgumentError` al construir o en la frontera de la llamada, antes
  de cualquier IO; `RunError` queda para fallos operacionales.
- **Proveedores honestos:** capacidades declaradas por backend; lo no soportado
  se rechaza o se explica.
- **Tools fiables:** argumentos y resultados validados, errores corregibles por
  el modelo separados de los fatales, permisos explícitos, sin repetir efectos.
- **Operación acotada:** ownership de tareas, cleanup, backpressure, límites y
  observabilidad comprobados con medidas, no con promesas.
- **Ergonomía validada:** el camino feliz cabe en diez líneas y los ejemplos se
  ejecutan; hay escenarios con estado en varios dominios.
- **Evolución verificable:** matriz offline y de proveedores reales, formatos
  persistidos versionados y documentación que separa lo probado de lo futuro.
  Al particionar, el gate del paquete compara miembros, cabeceras y metadatos
  de Hex aunque el sistema de archivos enumere las rutas en otro orden.
  Las VMs de la suite comparten el presupuesto de CPUs del host y el recibo
  registra los schedulers efectivos del [gate particionado](../development/verification.md#rutina-local-bincheck).
  El ensayo de tres nodos precarga los módulos de ExAgent y del consumidor
  generado antes de exponer cada VM. Las pendientes se calculan por VM,
  con el coste de esa carga incluido en la memoria total y sin reiniciar
  el calentamiento cuando se sustituye un nodo.
  Los cortes de este ensayo se ordenan con la creación del primer registro
  de cada turno, incluido el job de Oban. Las pruebas de admisión interrumpen
  por separado el intervalo anterior al registro. Una reserva de entrega
  sin checkpoint exige intervención al vencer y todavía carece de revisión.
  G4 comprueba los metadatos de la versión y el inventario del TAR de Hex.
  Las candidatas `-rc.N` pasan por la misma verificación de paquete y tag.

## 3. Mapa de módulos y estabilidad

Los niveles se aplican desde la publicación de 3.0.0. Cada módulo público
declara su nivel en su documentación. ExDoc agrupa las APIs estables y
candidatas. Los módulos internos usan `@moduledoc false` y quedan fuera del
índice de ExDoc.

| Nivel | Compromiso |
|---|---|
| Estable | SemVer estricto. Una ruptura del contrato público requiere una versión mayor. |
| Candidata (experimental) | API pública para adopción. Puede tener rupturas en una versión menor con una migración en el changelog y la guía de actualización. |
| Interna | Implementación sin compromiso de compatibilidad, incluidos los módulos exportados con `@moduledoc false` y las funciones ocultas con `@doc false`. |

El nivel abarca las firmas, opciones, resultados, errores, eventos, tipos y
datos documentados del módulo. Dentro de un módulo estable, una función o un
callback candidato declara `@doc stability: :candidate`. ExDoc muestra ese
nivel junto a su firma. Las aridades generadas por argumentos por defecto
heredan el nivel. Los campos, opciones y variantes candidatas se identifican
en la documentación del contrato. Una integración candidata conserva su nivel
si se usa a través de un módulo estable. Las migraciones de APIs candidatas deben
respetar las reglas de restauración de [§8](#8-persistencia-y-continuaciones-c7-aprobación-y-continuación-persistidas).

`Coordination.Actors.get_or_start/5` es la entrada candidata para una raíz
gestionada por clave y partición. La activación comparte una carga y comprueba
la política ya registrada. Con `attach: pid` el éxito incluye un tercer elemento,
el vínculo opaco que libera `Actors.detach/2`. Cada encarnación mantiene un
monitor por cliente y admite hasta 1.024 clientes. El último cliente que se
desconecta o muere permite armar el plazo de reposo. El reinicio, la elegibilidad
para dormir y el cierre del supervisor se detallan en [R1](#2026-12-05--raíces-gestionadas-y-reposo-por-inactividad-r1).
W2 añade la señal uniforme de recuperación desde checkpoint, la parada desde
un lote, la limpieza acotada y el inventario paginado de la partición.
W4 incorpora procesos OTP con dueño y el relevo ligado a su generación.

`Coordination.Actors.Topology` valida equipos de procesos y planifica oleadas
con dueño y prerrequisitos. `reconcile/4` materializa los nodos eager,
`ensure_node/5` activa una clausura lazy y `status/3` compara la propiedad
esperada con la observada. Cada clave es `{root_id, node.key}` en la partición
([R2](#2026-12-05--topología-y-reconciliación-de-equipos-de-actores-r2)). El
runtime acepta además presupuestos optativos por lote, recursos y bytes de
checkpoint ([R4 y R7](#2026-12-05--reemplazo-seguro-de-fuentes-y-presupuestos-opcionales-del-actor-r4-y-r7)).

Para promover un contrato a estable, registra un ensayo de adopción en una
aplicación y una cualificación del mismo recorrido con el proveedor o backend
real correspondiente. Para una API de tooling, se cualifica el flujo del
consumidor con las herramientas y dependencias que usa. Un fixture de modelo
acredita los checks del host y los backends reales que se ejercitaron. La
cualificación de un proveedor requiere peticiones a ese proveedor. Fija el
perfil, la versión y la evidencia en el roadmap y anuncia la promoción en el
changelog. Los contratos públicos nuevos parten como candidatos.

`priv/api-stability.exs` es el manifiesto versionado de los módulos estables
del checkout con sus dependencias opcionales. Se obtiene del BEAM y recoge
funciones y macros públicas con sus aridades y avisos de deprecación, tipos por nombre y aridad,
campos públicos con defaults y obligatoriedad, y firmas y opcionalidad de
callbacks públicos. Los campos candidatos de mapas y recibos ordenados se
declaran con `candidate_fields` en el tipo o la función que los devuelve.
También recoge las opciones declaradas en los metadatos
`validated_options` con las mismas listas de claves, defaults y requisitos que
usan sus validadores. Los valores calculados durante una operación se
comprueban en las pruebas funcionales. El inventario de Telemetry recoge los
nombres de eventos documentados y los códigos de diagnóstico de sus métricas.
Las partes candidatas que figuran en él conservan su nivel.

La prueba `api_stability_test.exs` detecta cambios en ese inventario y
contrasta los niveles por función con este mapa. Para aceptar un cambio
deliberado, ejecuta `mix exagent.api.manifest` desde el checkout y revisa el
diff junto con el cambio de contrato y su migración. La política de
compatibilidad abarca también la semántica y los formatos documentados.

La sonda de las reglas de uso y las skills comprueba los switches de las
tareas y las claves literales de opciones con esquema publicado. Los
switches comunes de Igniter se leen de su contrato. La comprobación de
opciones abarca las listas keyword visibles al final de la llamada.

Las llamadas que emiten `mix exagent.install`, `mix exagent.gen.live`,
`mix exagent.gen.agent` y `mix exagent.gen.approvals` en 3.0 se mantienen
compatibles en 3.x. Una ruptura requiere un ciclo de
deprecación o una reescritura por `mix exagent.upgrade`. La prueba contrasta
los módulos referenciados por plantillas y goldens con el manifiesto y exige
que todas las llamadas emitidas sean estables, incluido el código de las
pruebas y la suite Eval. `usage_rules_stability_test.exs` comprueba las
referencias a módulos, funciones, macros y tareas de Mix de
`usage-rules.md` y las skills. Las referencias candidatas llevan
`(candidate)` junto a su nombre. Los ejemplos de código que las usan
identifican la extensión con **Candidate API.** encima del bloque.

| Superficie | Estable | Candidata |
|---|---|---|
| Núcleo | `ExAgent`, `Result`, `RunContext`, `RunError`, `RunPaused`, `RequestError`, `ModelRetry`, `UsageLimits`, `CostGuard` | `ExAgent.preview_request/3`, `Result.citations/1` |
| Acciones sin modelo | — | `Tool.execute/3`, `Tool.execute_many/2`, `Tool.chain/3`, `Tool.Receipt`, `Coordination.ToolStep` |
| Mensajes | `Message`, `Message.Request`, `Message.Response`, `Message.Usage`, `Message.Part`, `Message.Part.JobNotice`, `Message.Part.Retry`, `Message.Part.System`, `Message.Part.Text`, `Message.Part.Thinking`, `Message.Part.ToolCall`, `Message.Part.ToolReturn`, `Message.Part.User`. El historial y su códec JSON son portables y versionados. | `Message.Citation`, `Message.Citation.Range`, `Message.Part.User.file_reference/4`, `Message.Response.citations/1`, `Message.Usage.with_estimated_cost/2`, `Message.Usage.service_tier/1`, `Message.Usage.cache_hit_ratio/1` |
| Modelos y cuotas | `Model`, `ModelProfile`, `ModelSettings`, `ModelRequestParameters`, `Models.ReqLLM`, `Models.Fallback`, `Models.Test`, `RateLimiter`, `RateLimiter.Adapter`, `RateLimiter.Postgres`. Los perfiles ReqLLM tienen la cobertura indicada en la [guía de modelos](../guides/models-and-limits.md). | Opciones `:service_tier`, TTL de OpenAI y `:reasoning_summary` de Responses |
| Presupuesto compartido | `UsageLimits.Budget`, `UsageLimits.Budget.Adapter`, `UsageLimits.Budget.ETS`, `UsageLimits.Budget.Postgres` | `UsageLimits.WrapUp` |
| Tools y extensiones | `Tool`, `Tools` (incluido `Tools.deftool/3`), `Toolset`, `Schema`, `Output`, `OutputSchema`, `Permissions`, `Capability`, `ModelRequest`, `Guardrail` | `Judge`, `Judge.Approval`, `OutputSchema.Builder`, `Permissions.decide/3`, `Permissions.match_rule/3`, `Tool.Advisor`, `Tool.CodeMode`, `Tool.Content`, `Tool.OutputLimit`, `Tool.RepeatGuard`, `Tool.Search`, `Tool.ResultStore`, `Tool.ResultStore.ETS`, `Tool.ResultStore.Postgres` |
| Clasificación | — | `Verdict`, `Classifier`, `Classifier.Error`, `Classifier.NxServing`, `Classifier.ReqLLM`, `Classifier.Result` |
| Media | — | `Media`, `Media.Error`, `Media.Images`, `Media.OCR`, `Media.Speech`, `Media.Transcription` |
| Embeddings y rerank | — | `Embeddings`, `Embeddings.Embedding`, `Embeddings.Reranking`, `Embeddings.Error` |
| Runtime y eventos | `Server`, `Server.Snapshot`, `Server.regenerate/2`, `Server.regeneration_target/2`, `AgentSupervisor`, `Conversations`, `Conversations.Registry`, `Runtime`, `PubSub`, `PubSub.Local`, `PubSub.None`, `PubSub.Phoenix`, `Event`, `Telemetry` | `Steering`, `Server.steer_run/3`, `Conversations.fork/3`, `Conversations.discard_fork/2`, eventos `:child_run_stopped` y `:job_started` |
| Chat y transportes | `Chat`, `Chat.Reader`, `Chat.InputForm` | `Chat.SSE`, `Chat.AISDK`, `Chat.AGUI`, `Chat.AGUI.Input` |
| Sesiones y workflows | `Session`, `Session.Snapshot`, `Session.StateCodec`, `Session.Participant`, `Session.SharedState`, `Session.TurnPolicy`, `Session.TurnPolicy.Initiative`, `Session.TurnPolicy.RoundRobin`, `Session.TurnPolicy.SupervisorPolicy`, delegación de `Coordination` | `Handoff`, `Coordination.Composition`, `Coordination.Flow`, `Coordination.Result`, `Coordination.subagent_tool/2`, `Coordination.Actors`, `Coordination.Actor`, `Coordination.Actors.Calendar`, `Coordination.Actors.CheckpointStore`, `Coordination.Actors.Topology`, `Coordination.Router`, `Coordination.Signal`, `Coordination.Bus`, `Coordination.Journal`, `Coordination.Webhook`, `Coordination.Testing` |
| Procesos vivos de actores | — | `{:spawn_process, tag, child_spec}`, `Actors.relay(handle, signal)` y la señal `:process_exit` |
| Persistencia y Jobs | `Store`, `Store.ETS`, `Store.Postgres`, `Store.namespace/1`, `Continuation`, `Continuation.ApprovalRequest`, `CheckpointError`, `Jobs`, `Jobs.Job`, `Jobs.Durable`, `Jobs.Durable.recovery/2`, `Catalog`, `Catalog.cast/1`, `Continuation.DeferredCall`, `Continuation.Recovery`, `Continuation.Recovery.Policy`, `Continuation.adopt/4`, `Continuation.census/2`, `Continuation.reconcile_tool/4`, `Retention`, `Store.Postgres.Maintenance`. Los requisitos de SQL y Oban están en las guías de [persistencia](../guides/durability-and-approvals.md) y [Jobs](../guides/recipes/continuation-jobs.md). | `Store.ContractCase`, `Store.agent_key_in_namespace?/2`, `Store.retention_subject/3`, `Store.load_actor_checkpoint/2`, `Store.cas_actor_checkpoint/5`, `Store.Postgres.check_recovery_schema/1`, `Jobs.Durable.definition/1`, `Jobs.Durable.delivery_queue/2` |
| Contexto | `Memory`, `Memory.ETS`, `Memory.Postgres`, `Skill`, `Skills`, `Skills.Gate`, `Skills.Restore` | `Memory.erase_scope/2`, `Compaction`, `Compaction.Summary`, `Compaction.Memo`, `Compaction.ClearToolResults`, `Plan`, `Workspace`, `Workspace.Backend`, `Workspace.Directory`, `Workspace.Memory`, `Workspace.Results`, `Workspace.Scratch` |
| MCP y Sandbox | `MCP.Client`, `MCP.Protocol`, `MCP.Server`, `MCP.Server.Plug` para los perfiles de la [guía MCP](../guides/mcp.md) | `MCP.Client.Tasks`, `Sandbox`, `Sandbox.Backend`, `Sandbox.Docker`, `Sandbox.Memory`, `MCP.OAuth`, `:mrtr_approval`, `{:input, responses}`, `:mcp_input_required`, `supply_result/4`, `MCP.Client.snapshot/1`, `MCP.Snapshot` de supply_result |
| Pruebas y evaluación | `Case`, `Testing`, `Fixture`, `Eval`, `Eval.Case`, `Eval.Evaluator`, `Eval.Report`, `Eval.Result`, `Eval.Suite`, `Eval.Online` con su cola local | `Case.assert_stable_prefix/3`, `Eval.output_checks/1`, `Eval.tool_sequence/2`, `Eval.budget/1`, `Eval.calibration/3`, `Eval.judge/1`, `Eval.Case.from_run/2`, `Eval.Suite.capture/1`, `Eval.Suite.labels/0`, `Eval.Online.Durable`, `Eval.Scenario`, `Eval.Simulator`, `Eval.Capture`, `Optimize`, `Optimize.Result` |
| Observabilidad | `Observability.BoundedProcessor`, `Observability.OpenTelemetry` | `Observability.ReqLLM`, `Observability.ReqLLM.Maintenance`, `Observability.ReqLLM.Metrics` |
| Tareas de Mix | `mix exagent.doctor`, `mix exagent.install` con `--chat`, `--model`, `--auth`, `--no-auth` y `--scope`, `mix exagent.gen.live`, `mix exagent.gen.agent`, `mix exagent.gen.approvals`, `mix exagent.eval`, `mix exagent.catalog.lock` | `mix exagent.mcp.lock`, `mix exagent.eval.capture`, `mix exagent.qualify`, `mix exagent.gen.actor` |
| Paquetes del checkout | — | `KinoExAgent`, `ExAgentAsh`, `mix exagent_ash.install` |
| Evolución del Store | `Migration` | `Store.format_level/1`, `Store.finalize_format/2`, `mix exagent.upgrade` |
| Seguimientos programados | — | `Tool.FollowUp`, `Jobs.Durable.FollowUps` |

La configuración de efectos estable incluye `:effect` en `Tools.deftool/3`
y `:effect` y `:reconcile` en `Tool.new/1`. El contexto del callable conserva
`:call_ref` y la clave de idempotencia desde el primer despacho. El retorno
incierto conserva el uso disponible y exige reconciliación.

El catálogo de agentes es estable en `Server.start_link/1`,
`Server.decide/4`, `Continuation.decide/4` y `use Jobs.Durable`, y como
primer argumento de `ExAgent.resume/3` y `ExAgent.resume_stream/3`. Las
operaciones resuelven la ligadura exacta de una revisión. La regeneración
del chat cubre ambas aridades de `Server.regeneration_target/2`, la admisión
en la rama y el error `:fork_limit`.

Variantes candidatas dentro de contratos estables:

- **Mantenimiento PostgreSQL.** Las opciones `:interval_ms` y
  `:max_interval_ms` de `Store.Postgres.Maintenance.start_link/1` son candidatas.
- **Retención por sujeto.** El borrado y el inventario son estables. La
  opción `:eval`, el campo `:follow_ups` del recibo, el inventario de
  bifurcaciones, entradas, timers y seguimientos, y el callback de Store
  que recibe la clave con su tipo son candidatos. También lo son las opciones
  de Doctor `:files_api` y `:stored_responses` y sus avisos.

| Contrato | Parte candidata |
|---|---|
| Tool y contexto | Los campos y opciones de `Tool` `reservation_cents` y `max_heap_bytes`, y el campo `mcp_input` del cliente MCP de julio. El `:call_ref` proyectado en solicitudes de aprobación y llamadas diferidas conserva su nivel candidato. |
| Evaluación | El uso de escenarios como entrada, sus campos en resultados e informes, la opción `:step` de los evaluadores de tools y el sustituto `:delegate` de `Testing` para un hijo durable. |
| Modelos y mensajes | `ModelProfile.reasoning_binding`, `file_references` y `forced_tool_choice`, `Message.Response.citations` y `Message.Usage.units`. La continuación de un terminal de solo narración en Responses sigue pendiente de evidencia. |
| Doctor | `--base-url`, `--service-tier` y el aviso `model.service_tier_retirement` para la retirada de niveles de servicio. |
| Límites y gasto | Los overrides `:usage_limits` por llamada en el núcleo y Server. La integración `:spend_budget` en el agente, sus variantes de error de run y los eventos bajo `[:exagent, :usage_limits, :budget]` son candidatos. También lo son `:thresholds` en los adaptadores y la atribución `:labels` en la reserva y el recibo. |
| Permisos | `args:` bajo `:rules`, con globs y comparadores `:command`, `:url` y `:path`. También `permission_rule` en la aprobación y su evento. Las reglas por nombre y `Permissions.decide/2` son estables. |

| Catálogo y C7 | `:catalog` en Judge, conciliación de modelo y retry de efectos, las proyecciones y diagnósticos del binding y las variantes del retry de lectura o preflight de modelo. Las entradas de workflows y referencias de handoff conservan el nivel de esas integraciones. |
| Inspector C7 | Opción `:timeline` y proyección del mismo nombre en `Continuation.get/3`, incluida la ruta de delegación y las filas de pausas de hijos Frame3. |
| Pausas de delegados C7 | `:delegation_path` en solicitudes, autorizaciones y recibos, la extensión `:delegated_continuation_pause` en eventos y la correlación de la interrupción AG-UI con la actividad del hijo. |
| Resultados diferidos C7 | La variante `:supplied_result_retention` de `Continuation.supply_result/4` identifica excesos de retención que dejan la solicitud pendiente. |

| Catálogo MCP fijado | `:pinned`, `:on_drift` y `:connect_on_start` en `MCP.Client`, la comprobación de `reconnect/1`, el diagnóstico `:mcp_catalogue_drift`, su evento y `--check-mcp-lock` de Doctor. |

| Pausas de entrada | `:on_input` en las opciones de run, `deferral_kind` en el evento `:approval_requested` y la variante `:input` de la llamada diferida y su resumen en Chat. |
| Esperas temporizadas | El retorno `{:defer, meta, kind: :timer, wake_at: utc_ms}`, los errores `:timer_due` y `{:invalid_result, :input_not_supported}`, la proyección del plazo en eventos, llamadas diferidas y Chat, la autorización `:wake_timer` y `Jobs.Job.retry_at` para trabajos en espera. |
| Actividad de Chat | La proyección `:activities` de hijos y Jobs y la fila de seguimiento. |
| Seguimientos programados | `JobNotice.follow_up`, `:cancel_follow_ups` en `Server.abort/2`, `:follow_ups` al iniciar Recovery y en el resultado de `sweep/2`, y la autorización `:deliver_follow_up`. |
| OpenTelemetry | `:metrics` nativas, el atributo GenAI provisional `:service_tier` y los spans o atributos de integraciones candidatas como Embeddings, Plan, compactación y el puente de ReqLLM. La opción `:observability` del runtime conserva su nivel propio. |

| Evolución del Store | Los diagnósticos de nivel de escritura y de lector, y las filas `store.migration` y `store.format` de Doctor. |

| Otras extensiones | `RunError.confirmed_program_steps`, guards de Classifier en `Capability`, `:on_steering`, el desafío HTTP `:authorization_required`, `MCP.Server.Plug` con `:protected_resource` y `MCP.Client` con `:tasks`. Incluye los chequeos nuevos de catálogo, ciclo de modelo y recuperación de Doctor, y los metadatos GenAI de intento de modelo en Telemetry. |
| Salida estructurada (F6–F7) | Opciones candidatas de agente `output_repair: :none \| :lenient`, `output_schema_format: :json_schema \| :compact`, `output_checks` y `output_stream: nil \| [stream_text_fields: [...], not_null: [...]]`; uniones estructuradas en `output_mode: :prompted` (envoltorio explícito `{"<rama>": {...}}`); campos candidatos `Result.output_repair` y `Result.output_checks`; convenciones opcionales `exagent_field_descriptions/0` y `exagent_field_aliases/0` en esquemas Ecto y embebidos; eventos `[:exagent, :output, :repaired]` (métrica `exagent.output.repaired.count`) y `[:exagent, :output, :checks]`; `ExAgent.preview_request/2..3`, `ExAgent.OutputSchema.Builder` y `KinoExAgent.playground/2`. |
| Salida estructurada restringida (F8) | Opción `ExAgent.new/1` y campos `ExAgent.output_strict` y `ModelRequestParameters.output_strict`, con valor inicial `false`. `ModelProfile.strict_output_modes` declara los modos elegibles. La preview añade `output.strict` y `output.wire_schema`. |
| Tools de función restringidas (F14) | Opción candidata `strict_tools` en `ExAgent.new/1` y campos candidatos `ExAgent.strict_tools`, `ModelRequestParameters.strict_tools` y `ModelProfile.strict_tools`, con valor inicial `false`. La preview indica `strict_tools: true` cuando se exige la política. |

Son internos, entre otros, `ExAgent.Run` y `ExAgent.Run.*`,
`ExecutionScope`, `RunEvent`, `Options`, `SnapshotData`, el transporte
ReqLLM, `Continuation.Frame`, `Continuation.Writer`,
`Continuation.Transition`, `MCP.StreamableHTTP`, `MCP.Protocol.to_tool/3`,
`Tool.prepare/1` y `Store.Postgres.Segments`.

**Evidencia de 3.0.** Los ensayos de adopción de las olas 9–11, 18, 22 y 24
ejercitan el núcleo, eventos, recibos y chat en hosts consumidores. G3
cualifica los perfiles de modelo y el consumidor ChatApp, incluidas
aprobaciones, memoria, sesiones, delegación y skills. PostgreSQL y Oban
cubren Jobs, Stores y cuotas en los ensayos de las olas 10, 20 y 22 y en sus
gates de backend. El ensayo de la ola 13 y G3 usan el SDK y servidores MCP
oficiales. El ensayo de la ola 15 y el Collector real de G3 respaldan el
procesador acotado de spans y la evaluación muestreada local. La máquina de
estados del modelo de pruebas y los generadores se verifican en el consumidor
Phoenix generado. El drenaje se ensayó durante el despliegue de tres réplicas
con PostgreSQL. El callback `Jobs.Durable.recovery/2` pasó en ese ensayo y
G3-w28 rescató la misma entrega Oban con Lifeline después de enviar la petición
a Luna. Véanse la
[fila G3 del roadmap](../development/roadmap.md#fase-g--puertas-de-publicación-30)
y [la aceptación de ChatApp](../development/real-consumer-e2e.md#alcance).

Composition tiene secuencias aceptadas en G3. Las variantes de recuperación
de workflows y Flow con manifiesto requieren aceptación del flujo completo
en un consumidor con modelo real. Sandbox tiene aislamiento cualificado
con Docker local y un ensayo C7 con TestModel. Falta el recorrido conjunto
con un proveedor real. El ensayo de evaluación durable usa Oban, PostgreSQL y
un receptor de prueba. Falta cualificar la entrega desde el worker durable al
Collector real. El resto de las APIs candidatas espera
evidencia de adopción o cualificación del contrato etiquetado.

```text
%ExAgent{}  (definición reutilizable)
  └─ run / run_stream / resume / run_child
       ├─ Model → ReqLLM stock | Fallback | Test | propio
       ├─ Tool → schema + permiso + ejecución + resultado JSON
       ├─ Capability → paquete (tools, settings, instrucciones) y hooks por fases
       └─ ExecutionScope → autoridad, presupuestos y contabilidad del árbol

Server  → conversación, cola acotada, eventos → Store opcional
Session → participantes, turnos, estado compartido → Store opcional
Jobs    → trabajos en segundo plano con notificación
Composition / Flow → workflows durables sin modelo raíz
Continuation → registro atómico: aprobación, reanudación, reconciliación

Event (PubSub) · :telemetry · OpenTelemetry → canales separados
```

La visión pública de capas y responsabilidades está en
[la arquitectura](overview.md).

## 4. Núcleo del run loop

Cada paso devuelve al driver el estado para la siguiente iteración después de
cerrar su petición y sus protecciones. El ledger conserva por operación cerrada
el recibo de contabilidad y el uso de cada ancestro. Mantiene un acumulado por
ancestro y añade las peticiones aún abiertas al consultar. El índice de
retención incorpora cada respuesta tras comprobar sus límites y reservar espacio para
los retornos de tools. El recibo y los precios conservan porciones de binario con
respaldo propio. Cuando termina un nodo, incluso si muere su dueño, el ledger
liquida sus peticiones abiertas con la evidencia disponible y libera sus callbacks.
El lote proyecta progreso
solo si hay un consumidor. El coste de los recorridos del historial y del ledger
se mide con la [sonda de carga](../guides/observability.md#offline-load-measurements).
En ETS se separan los bytes de documentos y de cabeceras del número total de
filas físicas. La sonda PostgreSQL de conversaciones mide el esquema v2 y
compara la cantidad de recibos indexados con los turnos confirmados. La
fila de control de caducidad se cuenta aparte de esos recibos.

La suite opt-in `stress32` contrasta el núcleo con Anthropic Messages. Para
cada solicitud conserva los contadores de uso recibidos y el tamaño enviado.
Compara el historial JSON antes y después de pasar por Store.ETS y contrasta
las firmas del proveedor con las que viajan en la siguiente petición. Al
interrumpir un stream mide la salida de los procesos y observa el cierre de
la conexión del cliente en un relé local. El coste facturado y la duración
del trabajo remoto tras el cierre quedan desconocidos.
[Casos y reproducción](../../test/support/live_qualification/README.md#agent-core-stress-on-direct-anthropic-haiku-55)

**Responsabilidad.** Ejecutar una definición de agente contra un prompt: pasos
modelo ⇄ tools hasta un output validado, una pausa confirmada o un error con
progreso. Es la única ruta para `run/3`, `stream_text`, `run_stream/3`, Server y
delegados; aplica límites de árbol, permisos, retención y contabilidad.

**Módulos.**
- `ExAgent` — `new/1`, `run/3`, `run!/3`, `run_stream/3`, `resume/3`, `resume_stream/3` y `run_child/4`; delega el loop en módulos internos (`lib/exagent/run*`):
  `Run.Config` (frontera estática: definición y opciones de run, antes de cualquier IO),
  `ExAgent.Run` (estado y transiciones comunes: eventos, historia retenida, fallo con progreso, éxito),
  `Run.Lifecycle` (intento: admisión, span, telemetría de run, scope y writer), `Run.Loop` (pasos, límites,
  hooks de modelo y despacho de la respuesta), `Run.ModelRequest` (admisión, petición observada y aceptación
  acotada), `Run.ModelStream` (puente de `stream_text`), `Run.ToolBatch` (admisión del lote, grupos, progreso
  y pausa), `Run.ToolExecution` y `Run.DurableToolExecution` (una llamada viva o en Frame10/11), `Run.Output`
  (salida, validadores y reintentos), `Run.Result` (struct público `ExAgent.Result`, progreso y contabilidad del scope),
  `Run.Restore` (reanudación de un agente y su árbol) y `Run.Composition` (pasos y restauración de
  Composition/Flow).
- `ExAgent.RunError` — excepción del fallo operacional `%RunError{reason, partial}`; `ExAgent.RequestError`, `ExAgent.ModelRetry` y `ExAgent.RunPaused` (exceptions.ex).
- `ExAgent.Message` (+ `Part.*`, `to_json/1`, `from_json/1`) — historia canónica y codec. `Message.Usage` define la contabilidad en un archivo independiente del codec. Ambos validan el marcador de omisión con `Retention.Marker` (interno). `Message.Transcript` (interno) genera la transcripción acotada para revisores.
- `ExAgent.UsageLimits` + `ExAgent.CostGuard` — umbrales puros y estimador de coste plano.
- `ExAgent.ExecutionScope` — ledger/admisión del árbol (GenServer efímero, opaco).
- `ExAgent.Permissions` — globs por tool y predicados por argumento.
  Comparte las acciones de `Verdict`. Gana la última coincidencia.
- `ExAgent.ModelSettings` (settings.ex) — settings por petición; merge de no-nil.
- Internos: `RunStream` (puente lazy con una entrega por demanda), `RunEvent` (evento vivo del sink `:on_event` y su elemento de stream), `Options` (helper único de opciones), `CallTimeout`, `SnapshotData`;
  `ExAgent.run_internal/3`, `resume_internal/3`, `run_stream_internal/3` y `resume_stream_internal/3` (`@doc false`) son la
  entrada de Server, `run_child/4` y `RunStream`.

**Contrato público.**
- Frontera estática (`ExAgent.Options`): opciones solo como keyword list (un mapa o
  un stream lanza); claves desconocidas, duplicadas u obligatorias ausentes →
  `ArgumentError` con el formato `unknown or duplicate <label> options: [...]`,
  `missing required <label> options: [...]` o `invalid <label> option :k: expected …`.
  Los mensajes nombran claves, nunca valores. Todo valor conocible sin ejecutar se
  comprueba ahí, antes de cualquier IO; `RunError` queda para hechos operacionales
  o que solo se conocen al ejecutar (catálogo en `guides/models-and-limits.md`).
- `new/1`: `:model` obligatoria. Valida `max_steps ≥ 1`, `output_retries ≥ 0`,
  `tool_timeout ≥ 1` (ms, default 30 000), `on_max_steps ∈ [:error, :final]`,
  validadores aridad 2, la combinación `output`/`output_mode` (`:text` solo con
  `:tool`; si no, un módulo Ecto cargado), `max_payload_bytes`/`max_history_bytes`
  (1..64 MiB), `usage_limits` (`UsageLimits.validate/1`), capabilities (módulos
  cargados o structs), `model_settings` y `observability`. `:permissions` no es de
  la definición. `usage_limits` fija sus umbrales. Defaults: `max_steps: 50`,
  `max_payload_bytes: 1 MiB`, `max_history_bytes: 8 MiB`, `output_mode: :tool`.
  `run/3`, `run_stream/3`, `resume/3` y `resume_stream/3` revalidan la definición:
  una actualización de mapa (`%{agent | …}`) no pasa por `new/1`.
- `run/3`: prompt binario UTF-8 o lista no vacía de partes (`text`, `image_url`,
  `image`, `file`), normalizadas a claves string. Opciones únicas y conocidas
  (`ArgumentError` en la frontera, también al construir un stream); historia
  malformada → `ArgumentError`. Opciones documentadas: `deps`, `message_history`,
  `max_payload_bytes`, `max_history_bytes`, `model_settings`, `stream_text`,
  `tool_call_deltas` (previas de argumentos en el stream), `permissions` (nil | `Permissions`), `approve`, `estimate_cost` (aridad 1 ó 2),
  `deadline` (ms monotónicos absolutos), `max_concurrent_requests`,
  `usage_limits`, `on_progress`,
  `observability`, `trace_context`, `continuation`. Se validan `permissions`,
  `approve` (aridad 1), `estimate_cost`, `deadline` (entero), `max_concurrent_requests`
  (≥ 1), `model_settings`, los overrides de retención y `observability`;
  `usage_limits` intersecta la definición con los umbrales de la llamada y
  el frame al reanudar. Gana el menor umbral y prevalece el modo estricto.
  `:approve` con `:continuation` lanza (la continuación persiste el `:ask`).
  `resume/3` exige `:continuation`. El
  contenido del mapa `:continuation` lo valida su writer
  (`:invalid_continuation_configuration`). La fontanería interna (`:on_event`,
  `:run_id`, `:prepend_instructions`, `:parent_context`, `:observability_operation`)
  solo la acepta la entrada interna: en `run/3`, `run_stream/3`, `resume/3`,
  `resume_stream/3` y `run_child/4` es una clave desconocida.
- Retornos: `{:ok, %{status: :succeeded, output: …}}`; `{:ok, %{status: :paused,
  output: nil, continuation: ref}}` (pausa confirmada en Store, no éxito final);
  `{:error, %RunError{reason: r, partial: %{status: :failed | :cancelled}}}`.
  `:running` solo aparece en snapshots de `on_progress`. `run!/3` devuelve el
  output, levanta el mismo `%RunError{}` (es una excepción; su mensaje es la razón
  proyectada) o, ante una pausa, `%ExAgent.RunPaused{result}` con la `continuation`.
- Mapa resultado: `output, messages, new_messages` (sufijo real), `usage,
  usage_status (:complete|:partial|:unknown), cost_cents, cost_status (:known|:unknown),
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
  `{:accounting_unavailable, "cost", :budget_unavailable}`,
  `{:rate_limited, clave, espera}`, `:rate_limiter_unavailable`,
  `{:rate_limiter_migration_required, 1}` (§6),
  `:deadline_exceeded`, `{:concurrency_limit_exceeded, n}`, `:cancelled` (única
  razón de cancelación: stream parado, `Server.abort/1`, `abort_run/2`),
  `{:model_request_failed, %RequestError{}}` (siempre el struct, §6),
  `{:incomplete_response, finish}` (`finish` ∈ `:length|:content_filter|:cancelled|:error|:incomplete|:unknown|nil`,
  de cualquier modelo; la respuesta en `pending_response`),
  `{:output_retries_exhausted, e}`, `{:tool_retries_exhausted, name, e}`,
  `{:output_validation_failed, r}`, `{:tool_execution_failed, name, r}`,
  `{:tool_approval_failed, name, cause}`, `{:tool_admission_timeout, name}`,
  `{:capability_failed, mod, hook, r}`,
  `{:guardrail_tripped, name, stage, info}`,
  `{:invalid_tool_result, name, r}`, `{:retention_limit_exceeded, %{boundary, bytes, limit}}`,
  `:omitted_payload_history`, `{:execution_failed, e}` y los errores de configuración
  que solo se conocen al ejecutar: prompt (`:invalid_prompt`, `{:invalid_prompt_part, i}`),
  tools y salida ofrecidas tras los hooks (§5), perfil del modelo (§6), respuesta del
  modelo (`:duplicate_tool_call_id`, `:invalid_tool_call_id`, `:invalid_model_usage`,
  `:invalid_model_response_transform`), datos persistidos y errores operacionales del workflow. La razón se acota a 4 KiB (`Retention.reason/1`).
- Stream tipado (K5): elementos `{type, data}` con claves explícitas y un único
  terminal `{:result, result}` (succeeded o paused) o `{:error, %RunError{}}`.
  Antes: `run_started` (`run_id root_run_id parent_run_id attempt_id`),
  `run_step_started` (`step`), `text_delta`/`commentary_delta`/`thinking_delta` (`step text`,
  provisionales, de todas las peticiones), `tool_call_delta` (`step index tool
  fragment`, solo con `tool_call_deltas: true`; nunca entra en historia),
  `model_response` (`step response`, la efectiva tras los hooks after),
  `tool_call_started` (`step tool call_ref call`, validada y autorizada), `tool_call_finished`
  (`step tool call_ref return duration_ms duration_measured`, una por llamada ejecutada; la que
  espera aprobación termina en el intento que la ejecuta), `tool_data` (`step
  call_ref tool part_id name data transient`, de `RunContext.emit/4`),
  `approval_requested`
  (`continuation`, solo raíz) y `run_step_finished` (`step outcome`, con outcome
  `:continued|:retry|:succeeded|:paused|:failed`): todo paso iniciado termina una
  vez antes del terminal, también en fallo y pausa. Con `child_events: :all`, los
  elementos de progreso de un hijo de `run_child/4` llegan como `{:child, %{run_id
  parent_run_id root_run_id}, elemento}` con el linaje del hijo (un nieto, una
  sola vez y con el suyo). Solo la raíz cierra la enumeración. Cada
  `run_child/4` entrega su resultado a su llamante y el retorno cierra la
  llamada de tool que lo contiene. Una tool puede llamar a varios hijos.
  Un worker matado no emite
  `run_step_finished`: el guardián sintetiza el terminal `{:error, _}`
  (`{:worker_exit, r}` tras progreso). Entrega síncrona: el guardián es un broker
  de una entrega por demanda; el worker (que arranca bloqueado) y cada tarea de
  tool entregan un elemento y esperan a la siguiente demanda tras su entrega, y el
  progreso espera un ACK correlado, así que el puente retiene a lo sumo una entrega
  por emisor. Sin callback de progreso del host, el guardián recibe el delta
  admitido y conserva el acumulado por fase en iodata. Puede reutilizar la
  base del checkpoint mientras coincida la contabilidad. Proyecta Plan y
  evidencia del writer cuando están activos. Si el worker se pierde antes de
  entregar su terminal, materializa el parcial del último checkpoint. Si el
  terminal ya está en cola, lo conserva aunque otro emisor espere demanda.
  El callback del host recibe
  prefijos completos en binarios. No acota los buffers HTTP propios de un
  adaptador. Cada enumeración es
  un run nuevo; continuar/parar una continuación suspendida desde otro proceso →
  `ArgumentError`. El terminal se entrega tras cerrar worker y guardián.
- Outcomes de tool (`ToolReturn.status`): `:succeeded`, `:validation_error`
  (args/schema inválidos, tool desconocida, `ModelRetry`: retry correctivo contra
  `Tool.max_retries`, se reinicia al tener éxito), `:denied` (permiso; el run sigue
  y el modelo se adapta), `:failed` (`{:error, r}` explícito), `:unknown` (timeout,
  excepción/throw/exit, `{:unknown, r}`, `CheckpointError`, resultados
  `*_unconfirmed`, resultado que no pasa su schema), `:not_executed` (rechazo
  previo: hook, aprobación fallida, límite, paso final, hermana de la llamada de
  output). `failed/unknown/not_executed` con causa terminan el run tras recoger
  el lote; `:pending` es interno (pausa), nunca historia.
- Telemetría (sin contenido): `[:exagent, :run, :start]` `%{system_time}` /
  `%{agent, telemetry_span_context}` más linaje (`run_id root_run_id
  parent_run_id attempt_id`); `:stop` `%{duration}` / `%{agent, status
  (:succeeded|:paused), usage, steps}` más linaje; `:exception` `%{duration}` /
  `%{agent, reason proyectada}` más linaje; `[:exagent, :model, :request,
  :start|:stop|:exception]` una vez por petición admitida (reintentos de output
  incluidos), con `agent run_id root_run_id model_request_id step model provider
  stream`, contabilidad (`usage_status usage_quality cost_status`) y medidas de
  tokens solo para las dimensiones informadas (desconocido = ausente, nunca 0);
  `[:exagent, :tool, :stop]` con `run_id, call_ref, status, success,
  duration_measured`. Un contexto por intento; al reanudar se renueva.
- RunEvents (`:on_event`, puente interno de Server/stream, desde el run y sus
  tareas de tool): un tipo por elemento del stream más los terminales internos
  `run_paused`, `run_finished` y `run_failed`, que el stream sustituye por su
  terminal y el Server publica como Event (§7).
- Petición, intento, run, Job y eventos proyectan la misma cobertura.
  `:complete` exige input y output disponibles y ninguna dimensión parcial.
  `:partial` acredita un subtotal. `:unknown` indica ausencia de medidas.
  El cero acreditado cuenta como medida. Un precio estimado se califica
  aparte y el coste total queda vacío si solo se conoce un subtotal.
  Los informes acumulativos de una petición resuelven los nombres equivalentes
  de caché y razonamiento antes de actualizar la medida. Se conservan los
  metadatos anidados del proveedor. OpenTelemetry y `cache_hit_ratio/1` usan
  la prioridad de claves de la contabilidad. En OpenTelemetry, si la entrada
  excluye la caché, la suma exige conocer lectura y escritura.
- Historia persistida: `Message.to_json/1` con `__type__`; `from_json/1` valida
  roles/partes; `ToolReturn` nil ↔ JSON null; status ausente (legado) → `:succeeded`.

**Invariantes y guards.**
- Sin replay de efectos inciertos: timeout/excepción → `:unknown`, nunca retry
  automático — la app es dueña de la idempotencia.
- Cada llamada de una respuesta completa recibe exactamente un `ToolReturn`
  (stubs `:not_executed`) — pareo call/result que exigen los proveedores.
- La admisión de una respuesta nueva depende de su `finish_reason`.

  | Finish | Resultado |
  |---|---|
  | `:stop`, `:tool_calls` | Admite la respuesta para validar la salida y las tools. |
  | `:length`, `:content_filter`, `:cancelled`, `:error`, `:incomplete`, `:unknown`, `nil` | Falla con `{:incomplete_response, finish}`. |
  | Cualquier otro valor | Falla con `{:incomplete_response, :unknown}`. |

  El fallo precede los hooks de respuesta y recuperación, las tools y el
  historial. El ledger cuenta el uso disponible con su cobertura. El fallo
  tiene prioridad sobre `:deadline_exceeded`.
  Si supera `max_payload_bytes`, conserva la razón y `pending_response` lleva solo
  finish, uso y `payload_omitted`, como el `RequestError` de un adapter. En streaming,
  la cota del texto acumulado actúa antes del terminal: `{:retention_limit_exceeded,
  %{boundary: :stream}}` para cualquier modelo.
- Tras comprobar el tamaño, se copian los fragmentos binarios que aún
  referencian un búfer mayor en respuestas, argumentos, diagnósticos, uso
  y datos emitidos por herramientas. Los índices negativos de una vista
  previa de argumentos se descartan. El límite se aplica a los datos ya
  decodificados que conserva ExAgent. El estado propio del modelo y los
  búferes del transporte siguen a cargo del adaptador.
- Autorización positiva: solo `:allow` o `:ask` aprobado (`:approve` exacto)
  ejecutan; políticas del árbol se intersectan (deny > ask > allow; cada ask exige
  su callback; sin callback → deny). Fallo del callback → `:not_executed`.
- Identidad inmutable: `before_tool_call` solo cambia args; schema y permisos
  se aplican a la llamada efectiva; prefijo canónico intacto tras hooks.
- Evidencia del efecto confirmada (ACK al dueño) antes de `after_tool_call`:
  un hook que falla no borra el outcome.
  Los errores previos a la validación omiten el valor pendiente de esquema
  del progreso y del resultado de Composition y Flow. El diario conserva el acuse.
- Slot de modelo liberado antes de hooks/tools; concurrencia fail-fast sin cola.
- Uso reconciliado por identidad de operación (snapshot acumulado por petición,
  sin doble suma de hijos); cero explícito ≠ ausente; coste desconocido ≠ 0.
- Límites retrospectivos: se comprueban al admitir, otra vez antes del despacho y
  por llamada tras autorizar; lo ya en vuelo puede rebasarlos.
- Lote de tools todo-o-nada frente a `tool_calls_limit`; reserva de bytes por
  llamada antes de admitir tools; la historia confirmada nunca se borra para
  hacer sitio; historia con `payload_omitted` no es ejecutable.
  Tampoco se admite una respuesta marcada como omitida desde el adaptador,
  una respuesta de sustitución de un hook o una grabación de modelo.
- Fecha del mensaje. El historial conserva el instante incluso si un huso
  histórico tiene un desfase en segundos o la precisión visible oculta
  microsegundos. El calendario ISO exige un desfase total menor de un día
  en valor absoluto y un año de hasta cuatro dígitos en origen y en UTC.
- Guard de paso final derivado del número de paso (vale tras crash/resume).
- Callbacks de evento/progreso nunca rompen el run (salvo cancelación de stream).

**Decisiones vigentes.**
- Un solo loop para sync, `stream_text`, `run_stream`, Server y delegados — evita divergencias de validación/límites.
- Pausa = `{:ok, status: :paused}` en el mapa común, no struct ni excepción aparte — consumidores discriminan `status`; solo `run!/3`, que promete un output, levanta `RunPaused`.
- Error con progreso (`RunError.partial`) en vez de pseudo-éxito — conserva historia, uso y modelo confirmados.
- `{:error, r}` de una tool es fatal; corrección solo vía `ModelRetry`/validación — no reintentar efectos.
- `max_steps` local por run (1 paso = 1 petición, incluidos reintentos de output); límites de uso abarcan el árbol.
- `on_max_steps: :final` — tools siguen declaradas (proveedores lo exigen), instrucción solo en la proyección, llamadas no ejecutadas.
- `usage_limits` de la llamada estrecha la definición. La continuación
  conserva los límites efectivos y los aplica al reanudar.
- Configuración estática → `ArgumentError` en la frontera; `RunError` → hechos operacionales o de ejecución — un error de código no se confunde con un fallo reintentable y no deja progreso parcial.
- `accounting: :strict` por defecto; `:estimated` exige `request_limit` finito en el ámbito o ancestro.
- Estimador explícito tiene precedencia sobre el coste público de ReqLLM; `unknown`/error no cae a otro.
- Retención en bytes EFT post-decode (no tokens/JSON/RAM): P por payload, H por historia, 1 B..64 MiB.
  Los adjuntos de entrada forman parte del prompt canónico y consumen H en
  la admisión. El host controla formato y tamaño del archivo antes de crear el prompt.
  Las referencias a archivos de proveedor consumen el tamaño del término
  retenido. El tamaño declarado describe el archivo que conserva el proveedor.
- Stream acotado: fragmento ≤ 64 KiB, acumulado ≤ min(P, 1 MiB), ≤ 4 096 fragmentos por petición.
- Deadline absoluto monotónico; descendientes solo lo acortan; no interrumpe callbacks del host.
- Instrucciones se anteponen a la historia canónica solo en el primer turno; `params.instructions` es metadata.
- `timeout`/`concurrency` por tool fuera de fingerprints; grupos paralelos/exclusivos conservan el orden.
- Pausa confirmada cierra el intento con `:stop`/`:paused`; contar runs filtrando `:succeeded`.

**Límites conocidos.**
- Con `on_max_steps: :error` el último paso admite tools. Si el modelo necesita
  otro paso, el run falla con `{:max_steps_exceeded, max_steps}` y conserva los retornos.
- Con `:continuation`, `:ask` siempre pausa; pasar además `:approve` lanza `ArgumentError`.
- Retención mide el término materializado; no protege mailbox ni buffers del adapter.
- `{:ok, value, %Usage{}}` aporta uso fuera del ámbito (Advisor); se cuenta una vez, sin precio del modelo.
- Cambiar `instructions` no afecta a conversaciones que continúan con `message_history`.
- El core ramifica por `continuation_version in [10, 11]` (frames de Composition/Flow).

## 5. Herramientas, salida estructurada y revisores

Una tool con `result_mode: :multimodal` puede devolver `{:content, parts}`.
El historial conserva su tipo, la reserva acota el resultado antes de confirmar
el efecto y el modelo recibe imágenes en el resultado de la llamada original.
Las proyecciones de eventos, trazas y transcripciones llevan el número de imágenes.
Tras comprobar el tamaño y el base64, se contrasta la firma PNG, JPEG o WebP
con el MIME declarado. MCP separa las cadenas retenidas del cuerpo recibido.
En fixtures estrictas, el nombre de la función de salida resuelve su sustituto
después de los validadores de salida.

El inventario se compone con `ExAgent.Toolset` al construir el agente. Las reglas
casan con los nombres finales. `requires_approval: true` exige al menos una revisión
positiva, incluso sin política o con un glob allow. Un deny sigue vetando el efecto.

`Tool.effect` clasifica la llamada como `:read` o `:write`. El valor por
defecto es `:write`. Una escritura con contexto puede declarar una consulta
`reconcile` por clave. La clase y la presencia de esa consulta entran en la
huella de continuación. En un run, `ctx.call_ref` identifica la llamada
lógica y `ctx.idempotency_key` lleva la misma clave desde el primer despacho.
El protocolo MCP usa `readOnlyHint: true` para clasificar las lecturas. Sus
anotaciones son pistas que requieren la confianza del host. [Especificación MCP](https://modelcontextprotocol.io/specification/2025-06-18/schema#toolannotations)
La macro candidata `deftool/3` declara `:effect` y `:requires_deferral`
con los controles de `Tool.new/1`. Para salida de texto usa `output: :text`
con el modo por defecto. Un `nil` explícito recibe el diagnóstico de salida.

En `Tool.execute/3`, un reintento de lectura rechazado antes de ejecutar
conserva el resultado y el consumo de la llamada anterior. `attempts`
cuenta los runs abiertos. Los argumentos que no puede representar el
decodificador JSON producen `:validation_error`. Las funciones puras de
`Tool.chain/3` y de compensación se ejecutan en tareas vigiladas. El plazo
compartido cubre el cálculo de argumentos y la compensación. Si vence
durante el cálculo, el recibo indica `:not_executed` con `:deadline_exceeded`.

`Tool.CodeMode` encadena llamadas con un programa JSON acotado. Cada
paso selecciona una función JSON de la oferta directa de la petición y la
lista explícita del host. La comprobación previa rechaza la sintaxis
inválida y las tools que requieren un aplazamiento durable antes del
primer efecto. Un binding toma parte o todo el resultado aceptado de
una llamada anterior y lo coloca en un campo libre. El slot efectivo de
retorno acota también los resultados combinados aún referenciados. Cada
valor sale del buffer tras su último uso. La tarea exclusiva acota la
ejecución de toda la secuencia con su plazo y su umbral de heap.

Cada paso conserva el `:effect`, los permisos, la aprobación síncrona,
los guardrails, las reservas y la contabilidad de su tool. Un aplazamiento
que llega al runtime después del despacho deja el efecto incierto.
Los eventos de tool y Telemetry llevan el número de paso, la referencia
de la llamada del programa y la clase de efecto. Los spans anidan cada
paso bajo la tool del programa. El ámbito retiene las confirmaciones
desde el acuse crudo y las adjunta al error cuando falla esa tanda.
El historial del modelo contiene la llamada del programa y su resultado
final. C7 rechaza la capacidad al admitir una definición persistida. Las
rondas ordinarias permiten encadenar tools con aprobaciones y acuses
durables. [Guía del programa](../guides/tools-and-output.md#chain-tools-in-a-program)

`Tool.max_heap_bytes` instala un umbral local en la tarea antes de la
admisión. El BEAM lo evalúa durante el GC e incluye binarios compartidos.
El acuse marca un efecto confirmado aunque muera la tarea durante el
procesamiento del resultado. El plazo mantiene su motivo `:timeout`.
Con o sin límite de heap, una terminación abrupta sin evidencia de
vencimiento conserva `:killed`. El dueño solo concede permiso de despacho
a una tarea viva y dentro de plazo. La concesión y el vencimiento de
admisión compiten por una transición atómica. Un timer de admisión tardío
ya no puede interrumpir la fase de efecto. El temporizador de cada fase
pertenece a un proceso que monitoriza la tarea y sale cuando esta muere,
incluso si la tarea no pudo cancelar el plazo. Una tarea volátil interrumpida
tras la concesión deja incompleto el uso salvo que ya se hubiera confirmado.
Si el intent de una escritura sigue abierto al cerrar el dueño y sus
workers han terminado, el Writer libera el claim como `:uncertain`.
La transición exige el epoch vigente y conserva el intent para conciliar.
Si se pierde también el dueño antes de escribir el acuse, la consulta
devuelve `:executing` hasta que se recupere la reserva vencida. Invocar
`recover/3` sobre una reserva ya liberada devuelve `:invalid_transition`.
El umbral se toma de la definición activa, incluso al reanudar.

`ExAgent.Sandbox` genera tools ordinarias de ejecución y consulta para un
ámbito autenticado. El host fija los montajes de solo lectura, la red
cerrada y las cuotas. `Sandbox.Backend` reserva, ejecuta, lee, captura y
destruye por ámbito e ID. El adaptador aplica el aislamiento. ExAgent
valida permisos, aprobación, esquema de resultado y retención. La captura
usa `Tool.Content` cuando el perfil declara imágenes dentro de resultados.
Las identidades de tools y los bindings C7 excluyen el contenido.

El ID del intento C7 es el de la operación. `sandbox_start` también lo usa
como ID de Jobs y confirma la admisión. El adaptador entrega el acuse de
ejecución y conserva texto o una imagen por separado. Frame 3 exige
conciliar el mismo ID para certificar un efecto incierto. Las operaciones
de ejecución y admisión no ofrecen un segundo intento. El adaptador local
retiene resultados en memoria con caducidad y límite de registros.
La reserva rechaza el mismo ID mientras el adaptador conserve su registro.
El host obtiene un ID nuevo por operación con `Sandbox.new_id/0`.
La fachada distingue `{:operation_exists, id}`, `{:unavailable, id}` en
lecturas y `{:result_unconfirmed, id}`. Las mutaciones generan
`{:unknown, reason}` si existe una reserva o falta su acuse. Las consultas
informan un backend indisponible o una ejecución incierta con un
`:tool_error` de texto fijo. C7 confirma ese resultado de la consulta.
La tarea de consulta tiene hasta 5 s o la mitad del tiempo restante de la
tool si es menor. Al vencer, confirma la consulta como indisponible.
`sandbox_read` y `sandbox_capture` declaran `:read` para el caso en que
el proceso se pierde antes de confirmar ese resultado.
La ejecución consultada queda pendiente de conciliación. Destrucción,
expulsión, caducidad o reinicio pueden liberar el ID local.

El backend recibe la cuota `:cpu_millicores`. La huella v1 de la política
conserva la clave original en su JSON canónico. Los bindings anteriores
validan la misma configuración y el mismo ID de efecto.
Docker agrupa los fallos de arranque en `:docker_unavailable`. El diagnóstico
comprueba por separado el socket, los controladores y la imagen local.
Los montajes se leen con el UID/GID 65534 del invitado.
[Guía de aislamiento](../guides/tools-and-output.md#run-code-in-an-isolated-sandbox)

**Responsabilidad.** Definir las herramientas que el modelo puede invocar (esquema JSON, validación
local de argumentos y resultados, controles de ejecución) y la salida final tipada (Ecto, modos
tool/native, reintentos correctivos y validadores del host). Sobre los hooks de capabilities ofrece
piezas opt-in: recorte de resultados, aviso de repetición, catálogo diferido, asesor y revisor por modelo.

**Módulos.**
- `ExAgent.Tool`: struct de definición y helpers `new/1`, `prepare/1`, `validate_args/2`, `validate_result/2` y `definition/1`.
- `ExAgent.Tools`: `use` más las macros `deftool` (con ctx como primer argumento) y `tool_plain`. Genera `tools/0`, `tool/1` y `__exagent_tool_names__/0`.
- `ExAgent.Schema`: traduce el AST de un typespec a un fragmento JSON Schema. Solo lo usa `Tools`.
- `ExAgent.OutputSchema`: acepta esquemas JSON de objeto con JSV. Con Ecto presente al compilar también deriva el JSON Schema de un módulo, valida con su changeset, castea previews y serializa structs sin encoder propio para MCP y eventos.
- `ExAgent.Capability` (behaviour v2, todos los callbacks opcionales) y `ExAgent.ModelRequest` (struct público de la petición). El runtime de fases es `ExAgent.Run.Capabilities` (privado): inventario, settings, guard 2.x y las cadenas `before_*` en orden de lista y `after_*`/`on_*_error` en orden inverso.
- Capabilities (structs): `Tool.OutputLimit`, `Tool.RepeatGuard` y `Tool.Search`. `Tool.Advisor` es otra cosa: una fábrica de `%Tool{}`. No dependen de `ExAgent.Run` (tampoco Skills, Memory ni Compaction; lo comprueba `capability_v2_test.exs`).
- `ExAgent.Judge`: `output_validator/1` y `approver/1`.
- Módulos privados:
  - `Tool.JSON`: normalización, decodificación con claves únicas y errores con JSON Pointer.
  - `Tool.Validator`, `Tool.SchemaBoundary` y `Tool.ValidationVocabulary`: la envoltura de JSV.
  - `Tool.Selection`: el filtro `:all | [names] | {:except, names}`.
  - `Message.Transcript`: el texto acotado que reciben los revisores.

**Contrato público.**
- *Struct `Tool`.*
  - Campos públicos: `name`, `description`, `parameters_json_schema` (mapa o booleano), `kind` (`:function`; `:output` solo para `final_result`), `takes_ctx`, `call`, `max_retries` (≥0, por defecto 1), `timeout` (ms positivos o nil) y `concurrency` (`:parallel` o `:exclusive`).
  - `result_schema` acepta un mapa JSON Schema, un booleano o nil. Un resultado con imágenes tipadas declara `result_mode: :multimodal` y esquema nil.
  - La delegación, el binding, la proyección MCP heredada y las cachés de validación son datos internos.
  - `new/1` admite los campos públicos y valida el nombre y los controles con `ArgumentError`. `ExAgent.new/1` vuelve a validar los controles y prepara los esquemas válidos; un esquema inválido se queda sin preparar y falla en la petición, porque los hooks pueden cambiar el conjunto ofrecido.
- *Validación.*
  - La preparación interna nombra la tool en `{:invalid_tool_schema, name, errs}`. Admite draft 2020-12 (por defecto) y draft-07, con referencias locales o embebidas. El validador se reutiliza solo para el esquema exacto del que se construyó.
  - `validate_args/2 :: {:ok, args_originales} | {:error, [%{path: pointer, keyword, message}]}`.
  - `validate_result/2` comprueba JSON portable o contenido multimodal declarado. Si hay esquema, JSV comprueba la representación JSON con claves únicas. El helper devuelve el término original.
  - El runtime valida el retorno de negocio tras los hooks y antes de `OutputLimit`. Publica el JSON comprobado o su vista previa. Un rechazo produce `:tool_error` con un aviso fijo y con el uso declarado. El modelo recibe el aviso y el efecto queda confirmado.
  - El retorno interno sin valor portable se distingue del error de dominio
    por el origen del retorno crudo. Un `{:tool_error, msg}` sigue por
    hooks y guardrails aunque el texto coincida con un aviso interno.
  - Frame3 comprueba el valor crudo confirmado que sigue en el diario al
    recuperar y aplica `OutputLimit` y `ResultStore`. La recuperación
    omite los hooks del host, incluido `on_truncate`.
- *Retorno del callback* (`t:Tool.result/0`, cerrado; normaliza `Tool.Result`, compartido con Jobs):
  - `v`, `{:ok, v}` y `{:ok, v, %Usage{}}` dan `:succeeded`, y el usage se suma al run.
  - `{:tool_error, msg}` y `{:tool_error, msg, %Usage{}}` dan `:tool_error`: el modelo ve `msg` como error (`is_error` en ReqLLM), el run sigue, no gasta `max_retries` y reinicia la cuenta. Es un efecto confirmado y no se re-ejecuta al reanudar.
  - `{:retry, msg}` y `raise ModelRetry` dan `:validation_error` y un reintento.
  - `{:error, r}` da `:failed` y el run falla con `{:tool_execution_failed, name, r}`.
  - `{:unknown, r}`, los marcadores no confirmados, una excepción, un throw, un exit o un timeout dan `:unknown`, y el run falla.
  - Fuera de contrato (otra tupla, `:error` suelto, `%ModelRetry{}` devuelto suelto o en `{:error, _}`, `msg` no UTF-8 o no binario) da `:unknown` con `{:invalid_tool_result, name, :unsupported_return}`; un resultado no portable, con `{:invalid_tool_result, name, errs}`.
  - En `:failed` y `:unknown` el historial lleva un aviso fijo ("The tool failed." o "The tool did not return a confirmed result."); la causa solo vive en `RunError`. También en la delegación y en el timeout de lote.
  - Estados posibles: `:succeeded | :tool_error | :validation_error | :denied | :failed | :unknown | :not_executed`.
- *Argumentos inválidos o tool desconocida.*
  - Dan `:validation_error` y un reintento con los errores JSV; la tool desconocida lleva el motivo `{:unknown_tool, name}`. Igual con Test, Models propios y ReqLLM: el adapter solo valida el sobre y el core valida el schema lógico tras `before_tool_call`.
  - `max_retries` cuenta los reintentos consecutivos de cada nombre, y un éxito o un `:tool_error` reinicia la cuenta. Al agotarse: `{:unexpected_model_behavior, {:tool_retries_exhausted, name, err}}`.
  - Una tool desconocida usa el presupuesto por defecto de `Tool` (1), también en composiciones y flujos durables (frame 10/11), que lo persisten en los límites del lote. El run lee el presupuesto persistido, así que un lote abierto por 2.x conserva su 0 al reanudar.
- *Errores del conjunto ofrecido en cada petición* (tras los hooks), `RunError` antes del IO del modelo: `{:invalid_tool_schema, name, errs}`, `{:duplicate_tool_name, n}`, `{:invalid_tool_callable, n}`, `{:invalid_tool_control, n, field}`, `:invalid_tool_definition`, `{:invalid_output_schema, errs}`, `:invalid_output_configuration` y `{:unsupported, :native_output | :tools}`.
- *Salida* (`ExAgent.new/1`).
  - `:output` acepta texto, módulo Ecto o mapa JSON Schema. `:tool` admite especificaciones de rama y uniones, incluida una rama `:text`. `:prompted` admite un solo esquema o una unión estructurada con una clave exterior que identifica la rama. `output_retries` vale 1 por defecto.
  - Un mapa exige raíz `type: "object"`, claves sin colisiones, hasta 65.536 bytes JSON y esquema compilable por JSV al construir. Devuelve mapas con claves de cadena en los tres modos. Las previews validan con JSV omitiendo solo el keyword `required`; la validación terminal conserva el esquema completo.
  - El recuento se detiene antes de normalizar el árbol que rebasa el límite, también en hojas y delegados durables. En draft 2020-12 el aplicador de JSV conserva el número de coincidencias de `contains` en todos los validadores. El JSON textual admite enteros y decimales que conservan el valor en la representación pública.
  - `:text`: si la respuesta llega vacía, reintenta con "Please respond.".
  - Ecto + `:tool`: crea la tool sintética `final_result`, cuyos argumentos valida JSV contra el esquema anunciado y después `OutputSchema.validate/2`. Un fallo produce un `Part.Retry` con `tool_call_id`. Gana la primera llamada de salida; las demás y sus hermanas reciben un stub `:not_executed`.
  - Ecto + `:native`: el esquema viaja en `params.output_object`. Por defecto la respuesta es un objeto JSON estricto con claves únicas. JSV valida el esquema anunciado y después corre el changeset. Exige `supports_json_schema_output: true`. En ReqLLM lo ofrecen los perfiles `:chat_tools_v1`, `:openai_responses_v1` y `:anthropic_messages_v1` si el catálogo declara `json.schema`.
  - Ecto + `:prompted`: el run guarda el modo y el esquema en `params.output_object` y el descriptor C7 los registra. El modelo recibe una petición `:text`, también en el stream, el fixture y el preflight de continuación. Cada intento proyecta un `Part.System` con el esquema tras las instrucciones de función y de capabilities. Por defecto, se acepta el objeto JSON solo o envuelto en un único fence Markdown. JSV y el changeset validan igual que en `:native`. Esta opción sirve en `:gemini_v1`, `:openrouter_chat_tools_v1` y `:text_v1`.
  - `output_repair: :lenient` es candidato. Para las tools de salida prueba primero JSV y Ecto con los argumentos admitidos por R1.2. Puede alinear el mapa tras un fallo o cuando contiene un alias Ecto. Una alineación inválida conserva el dato o diagnóstico estricto. La primera llamada de salida sigue seleccionando la rama. El `ToolCall` original alimenta el historial, los spans y el replay.
  - En `:native` y `:prompted` lenient, el escáner de una respuesta completa puede saltar un bloque `<think>` inicial tras un BOM UTF-8 opcional y espacios ASCII. Procesa el sufijo del primer cierre `</think>`. Un bloque sin cerrar conserva el error estricto. El mismo filtro espera al cierre antes de emitir previews `:prompted`. La reparación de controles crudos se aplica a valores de cadena. Las claves siguen el JSON estricto.
  - Los validadores del host corren después del esquema y del changeset:
    - `:ok` acepta y `{:ok, nuevo}` reemplaza la salida.
    - `{:retry, msg}` y `raise ModelRetry` piden otro intento.
    - `{:error, r}` falla con `{:output_validation_failed, r}`. Una excepción da `{:validator_raised, _}` y cualquier otro valor, incluido un `%ModelRetry{}` devuelto, `{:invalid_validator_result, _}`.
    - Al terminar se vuelven a comprobar el deadline, los límites y la cancelación.
  - Funciones de salida (`Output.function(name, Esquema, fun, description: …)`, solo `:tool`): tras el esquema, el changeset y los validadores, `fun.(salida, ctx)` corre una vez y su `{:ok, v}` es `Result.output`, con `output_name` = `name`. `{:retry, msg}` o `raise ModelRetry` reintentan y cuentan en `output_retries`; `{:error, r}`, una excepción (`{:raised, msg}`) u otro valor (`{:invalid_result, _}`) fallan con `{:output_function_failed, name, r}` y dejan el return de salida `:failed`. Con continuación (C7, frames 10/11 o delegación durable) `v` debe ser JSON exacto (`Tool.JSON.normalize(v) === {:ok, v}`) o falla `{:output_not_persistable, name}`. Debe ser pura o idempotente: un crash antes de persistir la repite. `params.output_functions` lista sus ramas; el descriptor de salida pasa a v2 y marca la rama `"kind" => "function"`. El nombre es libre también con una sola salida.
  - `output_strict: true` exige un perfil elegible para la salida nativa o todas las ramas de salida por tool. OpenAI recibe una copia cerrada del esquema con las propiedades anulables y `embeds_many` en `required`. Los objetos abiertos explícitos, opcionales no anulables y formas fuera del subconjunto se rechazan con la ruta del campo. JSV y Ecto validan contra el esquema local completo y reciben los `null` del modelo. Las tools de función siguen su política de wire previa.
  - Al agotarse los reintentos, `RunError.reason` conserva
    `{:output_retries_exhausted, err}`. `output_failure` incluye esquema,
    número de intentos y hasta cinco rutas. El mensaje da esa información
    y el hint `:inspect_output_schema`. JSV comunica las causas de validación.
  - `OutputSchema.validate/2 :: {:ok, struct} | {:error, [%{field, message, type, path?}]}`. `path` es una lista de nombres e índices desde la raíz, solo para errores dentro de embeds.
- *Capability v2* (`ExAgent.Capability`; `cap` es un módulo o un struct, `ctx` el `RunContext`).
  - Paquete, resuelto en `new/1`: `tools(cap)`, `settings(cap)` (opciones de `ModelSettings.new/1`) e `instructions(cap, ctx)` (`nil`, texto o lista de textos).
  - Inventario: `agent.tools` = `:tools` propias ++ `tools/1` de cada capability, en orden. Un struct idéntico (sin contar `prepared_validator`) se deduplica; el mismo nombre con otro struct lanza `ArgumentError`. En la frontera del run, el inventario debe contener todas las tools de capability (`ArgumentError` si un `%{agent | …}` lo rompió); los nombres repetidos siguen dando `{:duplicate_tool_name, n}`.
  - Settings, de menor a mayor precedencia: capabilities en orden, agente, run y hook. Instrucciones: una vez por intento, como `Part.System` tras las instrucciones de la primera petición, solo en la proyección.
  - `before_model_request(cap, %ModelRequest{}, ctx) :: {:ok, req} | {:skip, response} | {:error, r}`. Escribibles: `messages` (la proyección), `tools` (las ofrecidas), `settings` y `model`; de lectura: `history`, `inventory`, `output` (`%{mode, tools, object}`), `step` y `final_step`. Cada petición parte del inventario completo, de los settings del run y del modelo vigente.
    En modo `:bridge`, el runtime conserva las diferidas de la selección
    final para el despacho y las oculta al proyectar las declaraciones del
    proveedor. El reintento C7 usa la selección y el orden guardados.
    La comparación de inventario y campos de lectura incluye los tipos
    numéricos. Se exigen structs completos y listas propias, también en
    instrucciones y respuestas suministradas por una extensión. Al cambiar
    los mensajes se valida el papel de cada parte. La selección usa los
    validadores preparados del inventario incluso entre dos hooks.
  - `after_model_request(cap, response, req, ctx) :: {:ok, response} | {:error, r}`: solo cambian `parts` (Text, Thinking o ToolCall con binarios); `usage`, `finish_reason` y el resto son de lectura. `req` es la petición enviada.
  - `on_model_request_error(cap, reason, req, ctx) :: {:error, reason} | {:recover, response}`: corre con la petición fallida ya cerrada (span y telemetría registran su propio fallo), solo ante `{:model_request_failed, _}`; devolver otra razón es un fallo del hook. Las razones de guard (plazo, límites, contabilidad, retención, cancelación, finish incompleto) no llegan.
  - `before_tool_call(cap, call, ctx) :: {:ok, call} | {:skip, {:deny, msg}} | {:error, r}`, en la tarea de la tool, con los argumentos originales aunque no cumplan el schema; solo cambia `args`. Un deny deja la call `:denied` con `msg` (`Approval.message?`: 1–4096 bytes UTF-8), sin consultar `Permissions`, el aprobador ni la continuación y sin ejecutar nada; los frames 10/11 lo registran como `call_reject` con razón `"capability_denied"` (fuente host sin preparar, el mensaje como `error` del payload y como contenido del return). En 10/11 los hooks corren una vez, al preparar: `call_prepared` persiste los argumentos efectivos, y una call `prepared` o `approval` reanudada se ejecuta con ellos sin repetir los hooks (una decisión del diario no se recalcula). Un run de agente (frame 3) no persiste los argumentos efectivos y repite los hooks al reanudar. Para detener una call ya preparada se rechaza su aprobación.
  - `skip` y `recover` cortan la cadena de su fase. Exigen una respuesta con
    partes `Text`, `finish_reason: :stop`, `continuation: nil` y
    `model_name` binario o nil. Un finish nil devuelve
    `{:invalid_field, :finish_reason}` en el fallo del hook. Los otros
    campos inválidos devuelven `{:invalid_field, campo}` y un valor
    que no es una respuesta devuelve `:invalid_return`.
    El skip lleva `Usage.sum([])` (cero explícito) y omite la admisión,
    el conteo, la telemetría y el span de petición. El recover lleva
    `usage: nil` y conserva la cobertura acreditada por la petición fallida.
    Ambos pasan por `after_model_request`, historia y validación de salida
    y emiten `:model_response` sin deltas. En un run durable dan
    `{:unsupported, {:capability_skip | :capability_recover, :continuation}}`.
  - `after_tool_call(cap, return, call, ctx) :: {:ok, return} | {:error, r}`, tras confirmar el outcome. Solo cambia `content` de un return `:succeeded`, `:tool_error` o `:validation_error`. Con esquema se valida el resultado de la cadena.
  - Errores: `{:error, r}`, una excepción, un throw, un exit o un retorno inválido dan `{:capability_failed, mod, hook, r}` con `r` ∈ la razón devuelta, la excepción, `{kind, valor}`, `:invalid_return`, `{:read_only, campo}`, `{:invalid_field, campo}` o `{:unknown_tool, n}`. Antes del modelo no hay IO; antes de la tool la call queda `:not_executed` con un aviso fijo y el run falla tras el lote; después de la tool se conserva el efecto. La cancelación del stream atraviesa los hooks.
  - Guard 2.x: `use ExAgent.Capability` lanza `CompileError` si el módulo define `before_tool_execute/3`, `after_tool_execute/4` o las aridades 2 de los hooks de modelo; `new/1` y la frontera del run lanzan `ArgumentError` si un módulo las exporta.
  - Solo los campos escribibles pasan de un hook al siguiente: una clave añadida al struct se descarta.
- *Constructores opt-in.* Todos pasan por `ExAgent.Options`: keyword list, claves conocidas, únicas y obligatorias, y valores comprobados con `ArgumentError`.
  - `OutputLimit.new(max_bytes: 32_768 ≥256, keep: :head_tail|:head|:tail, tools:, on_truncate: fn info -> hint | nil)`.
    Con `offload: {module, handle}` aporta `read_result` y `grep_result`. Tras
    reservar el retorno sin esquema, lo reduce antes del ACK de una callable
    ordinaria. Historia, hooks y recibos comparten la vista previa.
    Con esquema, valida con JSV después de los hooks y antes de proyectar.
    Los hijos y las respuestas ya suministradas tienen fuentes de evidencia
    propias. ETS aísla por run y aplica cuotas FIFO globales y TTL monotónico.
    `ResultStore.Postgres` aísla por ámbito del host, run y referencia. Serializa
    la admisión por ámbito en READ COMMITTED. La cuota clasifica los resultados
    de ese ámbito y selecciona los IDs que se borran por clave primaria. La
    lectura comprueba el vencimiento con el reloj SQL. El host programa la
    limpieza de caducados y puede borrar por lotes los resultados de un run
    confirmado huérfano.
  - `RepeatGuard.new(warn_at: 3 ≥2, tools:)`.
  - `Search.new(deferred:, max_results: 5 (1..50), name: "search_tools", mode: :load | :bridge)`. La búsqueda devuelve `%{"tools" => [%{"name","description"}], "message"}`. En el modo puente se añade `describe_tool` para leer el schema y `call_tool` para invocar por nombre y argumentos. La lista ofrecida se conserva tras una búsqueda.
  - El loop resuelve el puente antes de validar y despachar. Argumentos, políticas, eventos, Chat y journal conservan el nombre real, su huella y el ID de llamada. La proyección al modelo reconstruye la llamada del puente y empareja su respuesta por ID. C7 guarda el orden ofrecido en el intent de modelo y liga por separado los descriptores ejecutables. Una selección fuera del catálogo se deniega antes de autorizar un efecto.
  - `Advisor.new(model:, name: "consult_advisor", description:, instructions:, max_uses: 3, max_transcript_bytes: 32_000, model_settings:, timeout: 120_000)` devuelve un `%Tool{}` con un timeout 5 s mayor.
  - `Judge.output_validator(model:, criteria:, model_settings:, max_transcript_bytes: 24_000, on_error: :accept|:fail)`.
  - `Judge.approver(model:, policy:, model_settings:, escalate: fn call -> :approve|:deny, timeout: 20_000)`.
- *Eventos y telemetría.*
  - En el stream, `:tool_call_started` lleva la `call` validada y autorizada, y `:tool_call_finished` el `return`, `duration_ms` y `duration_measured`. Ambos llevan `tool` y `call_ref`. En el Event, `Event.payload/2` proyecta `args` de la llamada y `status` y `content` del resultado.
  - `[:exagent, :tool, :stop]` mide `duration` en unidades nativas y lleva `agent`, `run_id`, `tool_name`, `call_ref`, `status`, `success` y `duration_measured`.
  - `[:exagent, :judge, :verdict]`: `%{count: 1}`, con `kind` (`:output` o `:approval`) y `verdict`.
  - Vista previa opt-in: `{:tool_call_delta, %{step, index, name, fragment}}` con la opción de run `tool_call_deltas: true`. No entra en el historial.
- *Formatos persistidos.*
  - `ToolReturn` exige la clave `content`. `nil` se guarda como null, los átomos por su nombre y los booleanos como booleanos. También lleva `status` (si falta, vale succeeded, salvo que haya marcador de omisión) y `payload_omitted`.
  - `Retry{content, tool_name, tool_call_id}`.
  - ReqLLM conserva el codec de argumentos en `ToolCall.metadata.arguments_codec` (§6).
  - La huella de una tool incluye `definition/1`, `kind`, `takes_ctx`, `max_retries` y `result_schema` (incluido nil). También incluye `delegation` y `execution_binding` cuando existen. Las huellas anteriores se comprueban con su definición sin ese campo. `timeout` y `concurrency` quedan fuera.

**Invariantes y guards.**
- La validación local con JSV ocurre antes de invocar, sin coerciones, sin defaults y sin casts. Motivo: publicar el schema no valida el efecto local.
- `SchemaBoundary` rechaza los resolvers remotos o de archivo, las refs a módulos y la mezcla de dialectos. Motivo: los schemas MCP no son confiables y validarlos nunca debe ejecutar código.
- Las claves átomo y string se comparan como JSON. Las colisiones, los valores no JSON y las claves repetidas en el JSON crudo (incluidas las escapadas) se rechazan con `uniqueKeys`. Motivo: Jason ya habría elegido uno de los valores.
- El callback recibe el mapa original. Las tools integradas normalizan a claves string con `with_string_keys`. Motivo: compatibilidad con callbacks del host.
- El conjunto ejecutable es el ofrecido en cada petición, ya preparado tras los hooks. El inventario completo no autoriza una tool omitida. Motivo: Search y la selección por capability no deben abrir autoridad.
- `before_tool_call` no puede cambiar la identidad de la call (id, nombre, kind, metadata): intentarlo es `{:capability_failed, mod, :before_tool_call, {:read_only, campo}}`. Los argumentos efectivos se revalidan y la autoridad (Permissions, ancestros, `:approve` o la continuación) decide sobre la call efectiva tras todos los hooks. Si se rechazan, el modelo ve un aviso fijo.
- Las reglas de argumentos comprueban todos los predicados por nombre JSON
  o por ruta de claves de objeto. Los globs conservan la comparación por bytes
  para texto. `:command` compara un prefijo de argv literal y rechaza sintaxis
  de shell. `:url` compara origen HTTP(S), con puerto efectivo e IDNA, y
  prefijo por segmentos normalizados. Si falta IDNA, la construcción de una
  regla con host DNS o IPv4 indica la dependencia `{:idna, "~> 8.0"}`.
  `:path` compara rutas absolutas por
  componentes tras expandir los puntos. La resolución de symlinks pertenece
  a la tool. Un campo ausente deja inaplicable su regla. Un valor presente y
  mal formado para un comparador deniega la llamada. Con listas de URLs o
  rutas, `:allow` y `:ask` exigen todos los elementos y `:deny` casa con
  cualquiera. La admisión y C7 aplican las reglas a los argumentos efectivos.
  Una edición tiene que conservar la regla ganadora en cada política y evitar
  denegaciones. C7 guarda el suelo y la huella de la regla que pidió revisión.
  En nombres y argumentos los globs comparan todos los bytes, incluido LF.
  Agotar el límite del motor de expresiones regulares deniega la llamada.
- Las capabilities aportan reglas con `guardrails/1`. Cada etapa
  mantiene el orden de declaración. El guardrail de entrada precede al modelo,
  el de salida recibe el valor final y los de tool comprueban los argumentos
  efectivos y el retorno confirmado tras los hooks. Se comprueban también las
  ediciones del aprobador vivo. El primer tripwire corta la cadena y produce
  un evento v2 y telemetría con nombre y etapa. El código de diagnóstico solo
  se conserva en el error y, en C7, en el veredicto acotado del diario.
  Las llamadas ya despachadas conservan el acuse de su efecto.

- `Guardrail.stream/3` retiene ventanas de respuesta y narración. Ambas
  comparten la cota de bytes y el plazo desde el primer delta. El run
  comprueba al alcanzar un límite o recibir el terminal. Puede revisar la
  ventana mientras la siguiente lectura espera datos. Corta el enumerable
  y cancela la petición si hay un veto. Los cassettes reciben texto ya
  revisado. La captura de contenido de intentos de modelo queda suprimida
  bajo este guard y se mantienen las métricas y el estado del intento.

  C7 revisa las ventanas buffered de una respuesta conciliada al reanudar.
  El Server y el progreso ocultan la respuesta pendiente. El guard de
  salida conserva el control del valor final. Un veto confirma el cierre
  con la decisión del guard, el desenlace del proveedor y su uso.

  El guard acumula una huella SHA-256 por fase con los bytes aprobados. Las
  ventanas pequeñas comparten actualizaciones y dejan menos de 256 bytes
  pendientes por fase. El cotejo acepta un terminal con las mismas fases y
  otros cortes. Un terminal que difiere vuelve a pasar por el guard.

- `Classifier` devuelve una etiqueta de un conjunto cerrado, confianza
  opcional y uso cualificado. Usa una pregunta de elección de ReqLLM stock
  o un Nx Serving del host. Nx es opcional y su ausencia se indica al
  construir el adaptador. El serving inline se ejecuta en la tarea del
  clasificador. Un proceso registrado puede terminar su lote después del
  plazo del llamante. Si se recibe una decisión válida ya caducada,
  `:deadline_exceeded` conserva su uso. Si la espera termina sin respuesta,
  `:result_unconfirmed` conserva la incertidumbre. El adaptador Nx declara
  uso desconocido.
  El guard y la tool de un run vivo ocupan una
  admisión por inferencia y su uso entra una vez en el árbol. El guard y la tool del clasificador
  reservan y liquidan el presupuesto monetario heredado por inferencia.
  La etapa `:stream` usa las mismas ventanas que `Guardrail.stream/3`.
  Los guards de ventanas y de tools requieren un proyector al construirse.
  Eval lleva el uso al informe del
  evaluador. Flow consume una etiqueta confirmada por el host.
  El chat generado permite clasificar una petición en el host antes de admitirla.
  En C7, `Classifier.tool/2` registra el intento y el resultado como efecto
  de tool. Conciliar una etiqueta no repone las métricas de una inferencia
  que no las informó. La admisión rechaza guards clasificadores inline. Un efecto
  incierto requiere conciliación.

- `Verdict` usa `:allow`, `:deny` y `:ask`. Las etiquetas del clasificador
  se interpretan según la política del consumidor. El guard conserva su
  tripwire y Eval su score. Judge conserva las opciones de revisor de texto
  y admite `classifier:` con las etiquetas `"allow"`, `"deny"` y `"ask"`
  opcional. El validador clasificador ocupa una petición del árbol vivo.
  Un fallo de admisión por cuota o presupuesto detiene la validación incluso
  con `on_error: :accept`. Esa opción cubre fallos ordinarios del revisor.
  `Judge.Approval` decide sobre la bandeja C7 desde el host.

- Una sola proyección del retorno guardado oculta el valor antes del veredicto
  de tool y tras un veto o un veredicto sin confirmar. Mantiene identidad, estado
  y uso disponible en parciales, eventos y trazas. `content_withheld` distingue
  el acuse del valor entregable. El dashboard lee la proyección de Event y la
  siguiente petición del modelo solo lleva valores aprobados. C7 conserva su
  evidencia privada para conciliar.
- Los checks de entrada de tool ven claves JSON string a toda profundidad.
  El owner consulta el cierre atómico al conceder cada despacho. Un Server
  vivo con guardrails solo incorpora al historial los turnos exitosos.
  El error parcial conserva evidencia y el uso sigue acumulándose.
- `after_tool_call` solo puede cambiar `content`, que se revalida como JSON. El outcome bruto se confirma antes del hook. Motivo: un fallo del hook no borra un efecto ya ocurrido.
- Política fuera de la cadena: `ModelRequest.tools ⊆ inventory` (los mismos structs) o `{:unknown_tool, n}` antes del IO; límites, plazo, concurrencia y retención al admitir y antes del despacho. Motivo: un hook no puede abrir autoridad ni presupuesto.
- No hay replay automático: una excepción, timeout o exit da `:unknown` y el run falla. `{:retry, msg}`/`ModelRetry` sirve solo para un rechazo corregible antes del efecto; `{:tool_error, msg}` es un resultado confirmado.
- Una causa fatal (`{:error, r}`, `{:unknown, r}`, excepción) no entra en el historial ni en la petición al proveedor: solo en `RunError`. Motivo: puede llevar datos privados del host.
- Lote: se recogen todos los outcomes antes de decidir, los resultados mantienen el orden del modelo y cada call obtiene una resolución.
- Los contadores (`tool_retries`, `output_retries_used`, `run_step`, `tool_calls`, `max_steps`, `output_retries`) no forman parte de `ModelRequest` ni de la respuesta que ve un hook. Motivo: un hook no puede reponer presupuestos.
- El modo solicitado rige cada intento. JSV y el changeset Ecto validan el valor estricto y cualquier reparación optativa. La salida (`req.output`) es de lectura para los hooks. Un esquema inválido falla con `{:invalid_output_schema, _}` antes del IO.
- Revisores:
  - Reciben un transcript de texto acotado, sin datos de replay del proveedor.
  - Una salida nunca se acepta sin revisar si la revisión se cortó por deadline, límites, concurrencia, contabilidad estricta o cancelación (`judge.ex:283-302`).
  - El aprobador ve los argumentos completos, hasta 8.192 B de JSON. Si no caben, la decisión pasa a `:escalate`, que por defecto deniega.
- Advisor y Judge en un run durable con límites de modelo (peticiones, tokens, coste o concurrencia) no consultan: devuelven el aviso o `:judge_failed` con `:continuation_child_descriptor_required`. Motivo: no pueden reservar la petición en el journal.
- RepeatGuard añade su nota solo a la proyección, en la misma posición en cada petición. Motivo: la caché de prompts y el reasoning firmado dependen de ese prefijo.
- Search deriva las tools cargadas del historial, sin estado propio, y en orden estable. Ocultar una tool no es una frontera de seguridad.
- OutputLimit corta en límites UTF-8. El hint aparece entero o no aparece. La reserva de retención (`max_payload_bytes`) se aplica antes de los hooks.
- JSV cuenta la longitud en codepoints en draft-07 y 2020-12. `ValidationVocabulary` aplica la igualdad numérica de `uniqueItems` hasta que JSV pase las regresiones con enteros, floats y valores anidados.
- JSV aplica las expresiones regulares del esquema. Desde JSV 0.28.2,
  `\d`, `\w` y `\b` en patrones siguen la semántica ASCII de ECMA-262 en OTP 28+.
  Ecto 3.15 cuenta codepoints en `validate_length/3` salvo que el changeset
  indique otro recuento.

**Decisiones vigentes.**
- JSV como validador privado: sus structs y errores no son contrato. Un validador propio dejaría semánticas incompletas.
- El comparador `:command` valida secuencias literales de argv. Las
  cadenas separan palabras con espacio o tabulador ASCII. Los espacios
  Unicode y separadores invisibles U+200B y U+FEFF invalidan el operando.
- Ecto es la única autoridad de salida estructurada. El esquema se refleja de un changeset con atributos vacíos: optional → `anyOf` con null (salvo `embeds_many`), Ecto.Enum → valores de almacenamiento, inclusión y exclusión solo si son representables en JSON, la cota más estricta, los umbrales Decimal quedan en el changeset y fechas → `date`/`date-time`. No se añade un segundo sistema de esquemas.
- `output_mode: :tool` por defecto. `:native` es explícito y usa un esquema sin refs. OpenAI recibe `strict: false` por defecto y `strict: true` con `output_strict` en un perfil cualificado. `:prompted` es explícito y pide el JSON con una instrucción de la petición. El modo solicitado rige todo el run.
- Un único presupuesto `output_retries` por run, sin reinicio, compartido por esquema, validadores, respuesta vacía o sin `final_result` y JSON native o prompted inválido. `max_retries` es por tool.
- `{:error, r}` de una tool es fatal para el run. Vuelven al modelo `{:retry, msg}`/`ModelRetry` (reintento corregible) y `{:tool_error, msg}` (resultado final). MCP `isError`, Memory, Skills, Advisor y Jobs usan `:tool_error`.
- `timeout` y `concurrency` por tool: las calls paralelas consecutivas forman grupo, una exclusiva corre sola y cada tarea se acota por el deadline del run. El timeout cuenta desde el despacho del efecto; la admisión previa (hook before, validación, permisos, `:approve` y reserva) tiene un presupuesto propio del mismo valor. La tarea avisa al owner antes del efecto y espera su acuse; sin acuse no hay efecto. Una tarea parada antes del despacho da `:not_executed` con `{:tool_admission_timeout, name}` (u otra causa en `{:tool_execution_failed, name, {:exit, r}}`); después, `:unknown`. Un resultado aportado de una diferida cuenta como despachado. Frames 10/11 clasifican por su fase persistida y siguen en `:unknown`.
- `:max_concurrent_tools` limita las tareas activas por grupo. El run toma
  precedencia sobre el agente. El valor ausente usa los schedulers activos.
  La espera consume el plazo del run y una plaza tardía no inicia admisión.
  El límite no altera el orden observable de retornos ni el CAS de intent.
  C7 retiene el override del run y permite actualizarlo al reanudar.
- Los temporizadores de herramientas y actores solo se arman para plazos
  alcanzables en el reloj monotónico de esta VM. Se aplica antes cualquier
  plazo efectivo más corto del run. Se arman con el instante absoluto
  comprobado. Para esperas superiores a 4.294.967.295 ms la propia tarea
  instala el temporizador de respaldo al arrancar.
- `deftool`/`tool_plain` derivan el esquema del typespec: todos los parámetros son requeridos, los rangos literales dan `minimum`/`maximum`, `byte()`=0..255, `nonempty_list` da `minItems: 1` y un mapa literal con átomos da propiedades requeridas y `additionalProperties` abiertas. Se conservan las guardas `when`, sin reflejarlas, y el `@doc` se captura al compilar.
- OutputLimit, RepeatGuard y Search son capabilities opt-in: el núcleo no trunca ni bloquea.
- `tools: {:except, names}` evita que una tool añadida después escape a un filtro por lista.
- Search clasifica en local: nombre ×3 más descripción, después nombres de argumentos y después sus descripciones. Acepta nombres exactos separados por comas o espacios y sugiere hasta 200 si no encuentra nada. Si OutputLimit acorta su resultado, recalcula desde la consulta registrada. Sin embeddings.
- Judge usa un veredicto de una línea en texto, válido con cualquier modelo. Un formato inválido recibe un recordatorio con el estado de modelo devuelto. El validador usa `run_child/4`; el aprobador ejecuta un run separado dentro del timeout de la tool.
  La raya que separa la etiqueta de la explicación se reconoce como una
  secuencia UTF-8 completa. Una flecha o un espacio de ancho cero pegados
  a la etiqueta invalidan el veredicto.
  La marca de cierre de Markdown debe respetar ese mismo límite. Para
  conceder permiso, la etiqueta ALLOW y su explicación ocupan una sola línea.
  Lo mismo se aplica a PASS en el formato que empieza con la etiqueta.
  Se comprueba la respuesta completa antes de acortar la explicación.
  Una segunda decisión incompatible consume el reintento de formato.
  Se reconocen signos de puntuación y símbolos entre etiquetas, incluso
  cuando contienen marcas de combinación. La regla se aplica al principio
  de la explicación o tras una indicación explícita de veredicto.
- Ordenación: `[search, compaction]`, RepeatGuard después de compaction y OutputLimit **antes** de las capabilities cuyo `after_tool_call` necesita el resultado completo (los after corren en orden inverso).
- Opciones: un único helper interno, `ExAgent.Options`, sustituye a `Keyword.validate`, `Options.unique`+`struct!` y `struct!` sueltos; la precedencia se expresa con `Keyword.merge/2`.

**Límites conocidos.**
- La reflexión no describe reglas custom o condicionales. Un changeset que lanza con `%{}` produce un esquema sin `required`.
- No hay modo strict ni `additionalProperties: false`. Hay que comprobar contra el backend real el soporte de `anyOf`.
- Native: puede pasar un refusal perdido junto a JSON válido. El output solo puede ser `:text` o un módulo Ecto.
- OutputLimit no rescata un resultado que supera su reserva, que falla antes del hook. Acorta éxitos y `:tool_error`, no fallos ni reintentos.
- Un registro 2.x en vuelo con cursor en la respuesta y un `final_result` que Ecto casteaba pero JSV rechaza se resuelve ahora como reintento, no como éxito.
- Search no indexa propiedades anidadas ni enums. Su plural es mínimo y no es una barrera de seguridad.
- RepeatGuard cuenta por separado `%{id: 7}` y `%{"id" => 7}` en memoria.
- `deftool` no tiene argumentos opcionales ni defaults (se usa `Tool.new/1`).
- El uso de `Judge.approver` nunca se contabiliza. El de Judge en un run durable tampoco. Advisor en un run durable sí aporta su uso mediante el resultado.
- En composiciones durables (frame 10/11) solo la salida por tool admite validadores. El texto y native fallan con `{:unsupported, :output_validators_without_output_tool}`. `:prompted` falla antes, al proyectar su instrucción: `{:unsupported, :composition_request_projection}`.
- Los callbacks locales no están en un sandbox. Un encoder con estado puede variar entre la validación y la serialización.
- Un juez o un asesor puede equivocarse o ser manipulado: los límites duros pertenecen a Permissions y a las tools.

## 6. Capa de modelos

`UsageLimits.WrapUp` consulta el saldo de peticiones y tools, las medidas de
uso y coste y el plazo efectivos. Si un margen configurado se cruza,
proyecta una instrucción al final y quita las tools de función. El cierre
conserva la tool de salida estructurada. La petición y la salida pasan
sus comprobaciones habituales. Un reintento de salida agota el cierre.
Telemetry indica la causa y la respuesta retenida la conserva.

`mix exagent.doctor` usa la resolución del adapter y las capacidades del catálogo
local. El perfil describe la admisión. `model.credentials` nombra la variable
del proveedor cuando ReqLLM la define. `model.r1_2` indica que
`mix exagent.qualify --model <spec>` comprueba el sobre en el endpoint real.
Para el modelo configurado en Doctor, `model.lifecycle` avisa si LLMDB
determina que está retirado o si el catálogo trae una fecha de retirada válida.
También informa de un modelo deprecado sin fecha y de fechas inválidas.
La fila es opcional. Proyecta el ID canónico, el estado, la fecha y el reemplazo
cuando constan, también si el perfil seleccionado falla su resolución.
El resultado general conserva el dictamen de las comprobaciones
obligatorias. El informe de texto termina con ese dictamen y el recuento
de filas `missing` y `unverified`. Un modelo ajeno al catálogo carece de
evidencia de retirada.

`mix exagent.qualify` usa el perfil automático con ReqLLM stock y requiere
consentimiento previo al IO de modelo. Los casos tienen prompts sintéticos,
tools locales y un máximo común de diez peticiones. `--help` y `-h` muestran
la ayuda sin pedir un modelo. La matriz comprueba el
viaje de una tool y de dos llamadas con argumentos idénticos, el stream con
tool, la salida tipada, el rechazo de argumentos truncados antes del efecto,
la cancelación al primer delta y el uso visible. La capacidad declarada
decide qué filas aplican y el uso informado es una comprobación opcional.
Los casos ordinarios de `:chat_tools_v1` admiten hasta 2.048 tokens de
salida por petición para dar espacio al pensamiento. La sonda de truncado
usa 32 tokens y exige cero efectos y evidencia de argumentos inválidos.
Un fin por longitud sin fragmentos de un sobre inválido termina con
`:length_without_tool_evidence`, por ejemplo si el modelo consume el
presupuesto pensando o ya había emitido un sobre válido.
Se cuentan intentos HTTP de Finch y se informa de un techo estimado para el
endpoint por defecto según las tarifas y límites del catálogo. La falta de
evidencia deja el coste y las medidas afectados como desconocidos.
Bedrock y Vertex derivan el host de la cuenta y la región en ReqLLM stock.
La tarea rechaza un override de URL en esos dos proveedores antes del IO.
Con `--base-url`, el aviso identifica el destino de cualquier credencial
configurada. La tarea exige HTTPS fuera de loopback antes del consentimiento.
[Guía](../guides/troubleshooting.md#qualify-a-model-endpoint)

`model.catalogue` muestra la versión instalada de LLMDB y cuándo se generó su
snapshot local. La edad usa días UTC y el aviso es opcional. El umbral por
defecto es 30 días y admite configuración del host y un override en CLI.
`model.provider_redirect` identifica el destino y la fecha de una redirección
documentada por el proveedor. Los datos de admisión siguen siendo los del perfil
seleccionado. Doctor puede avisar de un ID de redirección conocido aunque ya no
aparezca en el catálogo instalado. [Notas de Google AI Studio](https://aistudio.google.com/docs/changelog)

`model.service_tier_retirement` avisa del cierre de `fast` y `priority`
el 11 de enero de 2027 para GPT-5.2, GPT-5.4 y GPT-5.4 mini en el
endpoint directo de OpenAI `eu.api.openai.com`. El host declara el nivel y
Doctor usa la URL configurada o la de ReqLLM. La fila es opcional.
[Deprecaciones de OpenAI](https://developers.openai.com/api/docs/deprecations)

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
- `Models.ReqLLM.HistoryCodec` (privado) proyecta el historial v1–v5 a `ReqLLM.Context` antes del IO. La lectura y la escritura comparten la comprobación de firmas Gemini.
- `Models.ReqLLMEnvelope` (privado): validación del sobre `{"arguments": …}`, subset de schema y codecs de argumentos para el replay.
- `Models.ReqLLMBuffered` y `Models.ReqLLMStream` (privados): guardian+worker que poseen el IO y aplican los plazos y los límites.
- `Models.ReqLLMPromptCache` y `Models.RetryAfter` (privados): `prompt_cache` y el parseo de `Retry-After`.
- `Message.Continuation` (privado): valida los datos de continuación persistidos en `Response.continuation`.
- `ExAgent.Models.Fallback`: reintentos y respaldo expuestos como un único Model.
- `ExAgent.RateLimiter`: admisión FIFO local al nodo, compartida por nombre
  desde la definición. Acepta átomos registrados y nombres via. Una definición
  también puede fijar el PID local. El catálogo C7 vincula esa referencia.
  La cola se indexa por orden de llegada. Los plazos de espera y de permisos
  aún sin despachar comparten el temporizador del próximo vencimiento.
  Reserva, autorización y liquidación usan el plazo
  efectivo del scope. Al vencer la espera, el run devuelve `:deadline_exceeded`.
  Un retraso de cuota conocido que no cabe se rechaza en la admisión.
  La primera hoja obtiene el permiso antes de contar la petición y escribir
  el intent C7. Cada intento posterior de Fallback obtiene su propio permiso.
  Con `:fallback_on_quota_denial`, la hoja prueba disponibilidad local
  inmediata y respeta la cola existente. Devuelve `:unknown` si el retraso
  depende de actividad pendiente y carece de estimación. Un Job guarda ese
  rechazo con el claim retenido y sin un `retry_at` de cuota.
  El despacho comprueba la reserva del scope y el plazo. La caducidad del
  permiso libera cupo si aún no se despachó. El inicio local preserva la
  imputación del intento aunque el limitador procese tarde su aviso. La
  liquidación tardía libera concurrencia y conserva el uso reportado o la
  estimación. Un permiso concedido sigue siendo válido si cae el limitador.
  `reset_cooldown/3` tiene un `:timeout` de control de 5 s por defecto.
  Devuelve `:rate_limiter_unavailable` ante ausencia antes del despacho y
  `:result_unconfirmed` si se pierde el acuse de un reset enviado.
- `ExAgent.RateLimiter.Adapter`: ampliación optativa del limitador nombrado.
  Autoriza un ID nuevo por intento físico con plazo relativo y TTL. Un acuse
  perdido impide el despacho y deja la posible reserva hasta su caducidad.
  El primer acuse precede al contador y al intent C7. El plazo del modelo se
  acota por el permiso. Un terminal idempotente conserva el primer informe y
  su calidad. El uso desconocido mantiene el cargo estimado.
  Un error o timeout de liquidación antes del plazo activa reintentos en
  segundo plano con el mismo ID e informe. La espera crece de 25 ms a 1 s.
  Cada reintento antes del vencimiento respeta el plazo del permiso y
  el timeout del backend.
  Si la liquidación inicial agota el plazo sin acuse, se permite un último
  envío asíncrono acotado por el timeout. La telemetría lleva la clave de
  cuota y la demora programada.
- `ExAgent.RateLimiter.Postgres`: serializa por ámbito y clave en el Repo del
  host. La admisión comprueba en una transacción RPM, TPM, concurrencia y
  cooldown con reloj SQL. El lock adquiere la exclusión en una sentencia.
  La siguiente usa un snapshot READ COMMITTED nuevo y combina ocupación,
  decisión e inserción. El permiso solo se confirma tras el commit.
  Informa el rechazo al momento. Un permiso huérfano
  suelta concurrencia al vencer y conserva su cargo hasta un minuto más.
  El host usa la misma política en todas las réplicas y programa el barrido.

  Antes de admitir o resetear, consulta el catálogo para comprobar las
  tablas, columnas e índices de cuota y `settled NOT NULL DEFAULT false`.
  Doctor usa la misma consulta con `--check-quota`. Si falta un objeto
  y la sentencia falla, vuelve a comprobar el esquema tras el rollback
  con el mismo search path y el plazo restante. Una ausencia confirmada
  devuelve `{:rate_limiter_migration_required, 1}`. Reaplicar la migración

  1 restaura los objetos ausentes y la definición de `settled`. Los valores
  nulos vuelven a ocupar concurrencia mientras el permiso siga vivo.
  Los cargos sin estimación ni uso conocido y los conteos de liquidación
  perdidos retienen TPM hasta su caducidad. Una marca `unknown` con
  estimación disponible conserva esa estimación. Perder la clave del bucket
  impone una espera común hasta que caduquen los cargos o cooldowns sin
  atribución.
- `ExAgent.Models.Test`: modelo guionizado sin red.

**Presupuesto monetario compartido.** El host configura `:spend_budget` en
la definición del agente con un ámbito de tenant autorizado. El scope lo
propaga a sus descendientes y a las tools Media. La API usa céntimos
fraccionarios. El adaptador conserva microcéntimos enteros. Cada intento
físico reserva saldo, incluidos los reintentos y hojas de Fallback. El
primer acuse del modelo precede al contador y a la intención C7. Un replay
de cassette omite la reserva del modelo. Media reserva antes de llamar a
stock y puede estimar céntimos por unidad observada. Las tools con
`:reservation_cents` reservan después de la autorización y antes del
despacho, incluido el intent C7. La liquidación usa el coste cualificado
de cada intento. Una denegación del saldo usa `usage_limit_exceeded`,
dimensión `:budget_cents` y evidencia `{:retry_after_ms, wait}`.
Un subtotal conserva al menos la reserva. El uso desconocido retiene el
saldo hasta una conciliación verificada. Una respuesta sin precio final
puede aportar el subtotal observado en el stream. Solo una reserva sin
despacho probado se libera automáticamente. Un fallo de liquidación
reintenta el mismo recibo con un plazo acotado.

`UsageLimits.Budget.Postgres` valida la política y reserva en una sentencia
preparada por conexión, con un snapshot posterior al lock y reloj SQL. Un
cargo que cabe en la reserva y un subtotal que mantiene la retención
bloquean solo su fila. Un cargo mayor y un subtotal que eleva la retención
comparten el lock de cuenta. Antes del checkout, las escrituras de Budget
usan el plazo de la operación para esperar un turno local. Pueden llegar
dos escritores al lock por cuenta y Repo en cada VM. Budget ocupa hasta
la mitad de cada pool para estas escrituras, con un mínimo de una conexión.
El llamador con checkout previo y los Repos con SQL Sandbox omiten las
colas locales. Sandbox puede conservar el lock hasta el check-in. Una
transacción explícita del host rechaza las escrituras de Budget antes de
crear la tarea de IO, porque el adaptador debe confirmar su propio commit.
Un Repo separado también permite aislar el tráfico del libro de gasto.
Los cargos confirmados corresponden a su
ventana original. Las reservas pendientes cuentan en todas las ventanas.
`Budget.Postgres.update_limits/2` cambia el techo bajo el lock de la
cuenta, conservando las reservas, los cargos y la duración de la ventana.
Un descriptor con otra política falla con `:spend_budget_policy_mismatch`
durante la reserva y puede liquidar recibos anteriores.
Un Job C7 sin efectos puede confirmar `retry_at` si la preparación es
repetible y la renovación tiene demora conocida. Una demora desconocida
o un acuse perdido conserva el claim para recuperación. El ledger
monetario se instala en el Repo del host junto al esquema de cuotas. La
admisión del saldo se basa en la cotización configurada. Una factura real
puede superar esa cifra. [Guía](../guides/models-and-limits.md#reserve-a-shared-spend-budget)

`Budget.balance/2` toma un snapshot confirmado sin el lock de cuenta.
Devuelve inicio de la ventana, techo, cargos de esa ventana y retenciones
de cualquier ventana. Una retención abierta marca cobertura parcial. Si
no hay subtotal confirmado positivo, el cargo parcial es `nil`. ETS lee
una proyección del propietario local y PostgreSQL usa una consulta con
reloj SQL. Un adaptador propio puede implementar la lectura opcional.
ETS limita el número de recibos locales y rechaza admisiones cuando se
llena. Sus datos duran lo que viva el propietario.

`Budget.Postgres.statement/2` devuelve `:items` y `:cursor` para paginar los
recibos de una cuenta por ID. Expone la ventana, retención, cargo y etiquetas
de admisión de cada recibo. Solo conserva
`model`, `tier`, `agent` y `kind` con un máximo de 64 bytes UTF-8 por valor.
El modelo es la hoja física. El nivel es el solicitado cuando se conoce.
La telemetría bajo `[:exagent, :usage_limits, :budget]` incluye céntimos
conocidos y cobertura en las liquidaciones.
Las alertas optativas se calculan sobre cargos confirmados de la ventana
de reserva. PostgreSQL confirma un recibo único por cuenta, ventana y
umbral antes de emitir la alerta. La entrega puede perderse tras un corte.
[Guía](../guides/models-and-limits.md#read-the-spend-ledger)

  1 restaura los objetos ausentes y conserva los datos que sobreviven.
  Los cargos sin estimación ni uso conocido retienen TPM hasta su
  caducidad. Perder la clave del bucket impone una espera común hasta
  que caduquen los cargos o cooldowns sin atribución.

- `ExAgent.Models.Test`: modelo guionizado sin red. El template puede incluir
  un `ModelProfile` completo. Si se omite, conserva las capacidades previas.
  `system:` y `model_name:` permiten probar claves de cuota distintas.

- `ExAgent.Observability.ReqLLM` (+ `.Metrics` y `.Maintenance`): el bridge OTel integrado.

**Contrato público.**

*Behaviour.*
- `request/4 :: {:ok, Response, model} | {:error, term}`. El modelo devuelto es el estado: Test lo avanza y ReqLLM lo devuelve sin cambios.
- El dispatch (`Model.request/4`, `request_stream/4`) y el run devuelven todo fallo como `%RequestError{}`: el del adapter tal cual; una razón suelta, un resultado fuera de contrato (`:invalid_model_result`) y los fallos propios del dispatch se envuelven con `provider: nil` (`provider: :test` en Test, `:fallback` en Fallback). El run y `request_stream/4` envuelven también una excepción o `{kind, r}` del adapter; `Model.request/4` la deja propagarse.
- El run adopta la misma clasificación para una respuesta incompleta y el
  `RequestError{reason: {:incomplete_response, f}}` de un adapter (§4).
  La respuesta entra en replay como un nuevo terminal.
- Se comprueba la estructura del terminal antes de grabarlo o ejecutar sus
  tools. La respuesta y sus partes son structs completos. El texto y los
  nombres son UTF-8 y los metadatos de cada parte son mapas. Las validaciones
  de argumentos, IDs y uso mantienen sus fronteras. Una respuesta parcial
  mal formada en un error conserva la evidencia de respuesta y el uso
  disponible, sin habilitar un reintento de Fallback.
- `request_stream/4` es opcional y devuelve `Enumerable | {:error, _}`. Eventos: `{:text_delta, bin}`, `{:thinking_delta, bin}`, `{:usage, %Usage{}}` (snapshot acumulado que sustituye al anterior, no un delta) y `{:tool_call_delta, %{index, name | nil, fragment}}`, este último solo con `params.tool_call_deltas`. Siempre hay exactamente un terminal: `{:response, resp, model}` o `{:error, r}`.
- El dispatch del stream normaliza los casos anómalos dentro de `RequestError`: un evento ajeno da `:invalid_stream_event`, un final sin terminal da `:incomplete_stream` y la falta de callback da `{:unsupported, :streaming}`. Un halt cierra la fuente.
- `model_name/1` y `system/1` son obligatorias, locales y rápidas. Si fallan al abrir el ámbito, el run devuelve `{:model_request_failed, %RequestError{reason: :invalid_model_identity}}` sin contar ninguna petición.
- Callbacks opcionales:
  - `profile/1`: si falta, se usa `%ModelProfile{}` (todo false, `accounting_quality: :unknown`).
    `supports_audio_input` informa de adjuntos de audio. ReqLLM exige
    `:gemini_v1` de Google y `:audio` de entrada en catálogo. Fallback exige
    soporte de cada hoja. El codec conserva los controles de MIME y bytes.
    El catálogo de traspasos C7 fija los campos históricos de su huella.
  - `validate_resume/4`: preflight sin IO, obligatorio para una continuación persistida (si falta, `:model_continuation_preflight_required`). El run lo llama al reanudar y antes de cada petición; su fallo tiene la forma de una petición, `{:model_request_failed, %RequestError{}}` (también un Fallback con todos los candidatos en mismatch o un grupo inválido). Solo la falta del callback y `:invalid_model_continuation_preflight` (lanzó o salió del contrato) son razones propias. `Continuation.reconcile_model/5` devuelve la razón del callback tal cual.
    El error de run por ausencia incluye `:implement_validate_resume` y
    su mensaje nombra el callback.
  - `continuation_binding/1`: JSON de ≤4096 B sin credenciales; si falta, `{:ok, nil}`. Sus errores se normalizan a `:invalid_model_continuation_binding` o `:model_continuation_binding_too_large`.
- Reglas de la respuesta: los IDs de tool call son strings UTF-8 de 1..512 B, distintos entre sí (con `nil`, ExAgent genera uno). La respuesta debe ser JSON-portable si se persiste. `Model.request` rechaza un historial con payload omitido (`:omitted_payload_history`).
- `Message.new_response/2` indica el campo inválido de `Usage` en un
  `ArgumentError` sin copiar su valor. El ledger traduce la misma validación al
  motivo operativo `:invalid_model_usage`.
- `Part.Text.phase` conserva `:commentary`, `:final_answer` o `nil`. La fase
  ocupa un campo JSON opcional. `Response.text/1` concatena el texto de
  respuesta. La validación, el resultado y las previews de salida consumen
  ese canal. Una respuesta completa de solo narración cierra el paso con
  `:continued`. La siguiente petición usa los mismos límites de uso, tiempo
  y pasos. C7 conserva la fase en la respuesta confirmada de un frame pendiente.
  Los frames 10 y 11 pueden consumir esa respuesta por CAS y abrir el cursor
  de petición sin añadir mensajes ni gastar un reintento de salida.
- `Message.Response.citations/1` devuelve citas tipadas con referencia HTTP(S),
  ID de adjunto o ID/índice de documento. Cada rango de respuesta usa bytes
  UTF-8 sobre el texto concatenado. Los rangos de fuente conservan las
  coordenadas del proveedor. Segmentos de salida reescritos pierden el anclaje.
  El despacho descarta citas inválidas de modelos sin cambiar el terminal ni
  su uso. Responses stock conserva referencias sin rangos de respuesta porque
  pierde la procedencia. Si hay narración identificada, se omiten las
  anotaciones aplanadas. `Result.citations/1` requiere texto idéntico y
  `Result.output_mode == :text` para conservar rangos de respuesta. El códec
  comparte el campo opcional entre historial, snapshots y C7.
  Las proyecciones de eventos clasifican las citas como contenido. Se conservan
  como máximo 32 citas y 16 KiB de JSON por respuesta, con topes de 2048 B por
  referencia, 256 B por título y 1024 B por extracto. Los adjuntos siguen en
  su parte de origen.
  El gate opt-in `citations` prepara HTTP y SSE con una fuente sintética
  para cada perfil directo. Usa los terminales de ReqLLM stock y comprueba
  la proyección, la exportación sin contenido y la reapertura C7 en local.
  La confirmación con los proveedores queda pendiente.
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
  - Un spec que no resuelve en `ExAgent.new/1` → `ArgumentError` sobre `:model`.
  - `ExAgent.new(model: "proveedor:id")` sin credenciales marca la instancia `credentials: :environment`. OpenAI, Anthropic y los demás proveedores con auth genérica leen la clave en cada petición con `ReqLLM.Keys` (config `:req_llm`, después la variable del proveedor). Azure OpenAI toma también sus variables de familia y Vertex delega la autenticación regional a stock. La clave de entorno queda fuera del struct, el binding y el snapshot. Si falta una clave requerida, `:missing_credentials` antes del IO con la variable en `body`. Ollama stock funciona sin clave.
  - `ExAgent.new/1` llama a `Models.ReqLLM.check_definition!/3`: tools en un perfil sin tools u `output_mode: :native` en un perfil sin native → `ArgumentError` con modelo, perfil y alternativa.

*Models.ReqLLM.*
- `new/1` (`:model` obligatoria) valida sin IO claves, tipos y enumeraciones (`api_key`/`auth_token` binarios, `base_url`, `total_timeout` en 1..300 000, `profile`, `reasoning_*`, `prompt_cache`, `foreign_history`, `provider_options` y `http_options` keyword) con `ArgumentError`, resuelve el catálogo en local y guarda `profile` y `reasoning_mode` concretos. Los guards previos al IO siguen activos para structs actualizados y para lo que depende del modelo resuelto o de la petición.
- Campos: `model`, `api_key` o `auth_token` (OAuth bearer para Anthropic y Vertex), `base_url`, `profile` (`:auto` por defecto), `reasoning_mode`, `reasoning_effort`, `total_timeout` (120 000), `prompt_cache`, `foreign_history` (`:reject` por defecto o `:portable`), `provider_options`, `http_options` (`:adapter`, `:receive_timeout`) y `credentials` (`:instance` | `:environment`, interno).
- Perfiles. `:auto` consulta la tabla de proveedor y wire. Azure lee las dos formas de metadato que usa stock y admite la ruta Chat de la familia OpenAI sin wire explícito. Vertex sigue la elección de formato de stock por ID de API y familia del catálogo. Un perfil explícito debe coincidir o ser `:text_v1`.
  - `:chat_tools_v1` admite `:openai` con wire `openai_chat` y `:ollama`, `:lmstudio`, `:vllm`, `:groq`, `:deepseek`, `:mistral` y `:xai` con wire `openai_chat` o ausente. Requiere `tools.enabled` sin strict. Ollama, LM Studio y vLLM también admiten peticiones con tools para IDs locales sin capacidades en el catálogo. Doctor muestra esa admisión y deja el comportamiento del modelo por cualificar. Las instancias usan `provider_options: []`. El perfil admite `reasoning_mode: :disabled`. OpenAI conserva su control `reasoning_effort: none`. DeepSeek usa el control stock `thinking.type: disabled` si el catálogo declara reasoning. Native con `response_format` json_schema `strict: false` se reserva al perfil de Chat del proveedor `:openai`.
  - Para los IDs de Ollama, LM Studio y vLLM, el adaptador primero busca en LLMDB. Guarda el modelo resuelto y conserva las capacidades y demás metadatos de las entradas existentes. Para un ID ausente, usa el spec inline oficial de ReqLLM con proveedor e ID. Doctor y la tarea de cualificación aplican la misma resolución.
  - Las rutas nuevas de Chat vinculan el endpoint efectivo al historial y la continuación. El expediente offline incluye el sobre obligatorio, dos IDs para argumentos idénticos, el terminal SSE y el rechazo del sobre truncado antes de efectos. Stock conserva la primera aparición de una clave duplicada en estas pruebas. Cerebras queda en `:text_v1` porque stock modifica el esquema dentro del sobre. La aceptación se mide por modelo y endpoint.
  - `:openrouter_chat_tools_v1`: `:openrouter` (wire nil u `openai_chat`), más `openrouter_provider` acotado (order/only/ignore con 1..32 ids, allow_fallbacks, require_parameters) y `app_title`/`app_referer`. Sin native. Ambos modos.
  - `:openai_responses_v1`: `:openai` con wire `openai_responses`. Siempre `store: false`, `include: ["reasoning.encrypted_content"]` con reasoning y nunca `previous_response_id`. `max_tokens` viaja como `max_completion_tokens` (≥ 16). Solo `completed` autoriza éxito. Los estados `failed` y `cancelled` se traducen a `:error` y `:cancelled`. Native con `text.format` `strict: false`. Sin sampling (temperature, top_p y penalties rechazan). Ambos modos.
  - `:anthropic_messages_v1`: `:anthropic`. Native si el catálogo declara `json.schema`, con `output_config.format` (`type: "json_schema"`) por la opción stock `output_config`, donde stock suma el `effort`. El schema del cable cierra cada objeto con propiedades (`additionalProperties: false`), pasa `oneOf` a `anyOf` y quita lo que la decodificación restringida no expresa (cotas numéricas y de longitud, `pattern`, `maxItems`, `minItems` > 1, `not`, formatos fuera de su lista); JSV y el changeset siguen comprobando el schema completo. Claves dinámicas u objetos libres, `prefixItems`, `anyOf` junto a `type` y valores sin tipo → `ArgumentError` en `new/1` (o `{:unsupported, {:native_schema, palabra}}` antes del IO). Ambos modos; con thinking, todo tool_choice forzado pasa a `auto` (stock desactivaría el thinking) y un presupuesto fijo que no cabe en `max_tokens` → `{:unsupported, :thinking_budget}`.
  - `:gemini_v1`: `:google` (Gemini API, `generateContent`). Sin native: stock solo envía `responseJsonSchema` en la operación `:object`, cuya decodificación une el texto de los thoughts al JSON y lee como stop un prompt bloqueado sin candidatos, justo lo que este perfil rechaza; Gemini usa `:tool`. Ambos modos. Las firmas de pensamiento de las partes thought, texto y function call se guardan por parte en la continuación (`gemini_signature`, con `content_sha256` del texto firmado en thought y texto, nil en una llamada) y se reenvían byte a byte en su propia parte; una parte cuya firma no coincide, o una perdida, → `:invalid_history` antes del IO. Una parte de texto o thought cuyo contenido ya no da ese hash viaja sin firma (un thought sin firma no se reenvía). Los thoughts salen de los reasoning details de stock: uno por parte en buffered (vacíos incluidos) y, en stream, fragmentos consecutivos unidos hasta el fragmento firmado que los cierra; el texto que stock muestra como thinking debe coincidir. `reasoning_effort` solo admite los niveles que llegan sin remapear: los que el catálogo lista para el modelo (`extra.reasoning_options`, entre `minimal|low|medium|high`) o, sin lista, `low|medium|high`. Con `:enabled`, una respuesta cuya primera llamada no viene firmada se rechaza sin efectos (`{:unsupported, :response_part}`): Gemini exige esa firma de vuelta. Las demás llamadas paralelas y las ajenas portables llevan la firma placeholder documentada de stock; los ids de llamada no se reenvían. Solo `finishReason: STOP` autoriza (stock lee como stop una razón ausente o un prompt bloqueado sin candidatos → `:incomplete`). Un tool_choice con nombre viaja como `ANY` + `allowedFunctionNames` (stock mandaría `AUTO` con otra forma) y las penalties rechazan (stock las descarta). Stock borra `additionalProperties` del schema: el sobre local es la única defensa frente a claves extra. Stock guarda en `message_metadata` una copia cruda del turno (`google_tool_history`) que solo usa con server tools; no se persiste. Las partes thought van delante en la respuesta, como las reenvía stock.
  - Azure OpenAI reutiliza `:chat_tools_v1` y `:openai_responses_v1` con la clave o el bearer que admite stock. El destino persistido comprende URL, ID de API, deployment y versión de API explícita. Vertex Gemini y Claude reutilizan `:gemini_v1` y `:anthropic_messages_v1`, con salida `:tool` o `:prompted`. Stock autentica con ADC, la configuración del host o el token de instancia. La continuación conserva proyecto, región e ID de API en `routing` sin credenciales. El override `base_url` y el reintento con clave se rechazan para tools de Vertex porque el transporte stock deriva el host y el stream omite la cabecera de reintento.
  - `:text_v1`: cualquier otro proveedor u `:openai` sin wire, o explícito sobre cualquiera (la ruta de texto 2.x, Google incluido). Texto buffered, sin tools ni stream; su binding es nil.
  - Bedrock Claude con `tools.enabled` usa `:anthropic_messages_v1` en InvokeModel e InvokeModelWithResponseStream. El perfil fuerza `use_converse: false`. En Bedrock, una instancia con `api_key:` requiere `provider_options: [region: region]` y el constructor valida la región antes del IO. La forma de una línea toma `AWS_REGION` o usa `us-east-1`. La continuación de InvokeModel vincula el endpoint regional y el ID que recibe la API. El transporte deriva su host y pierde cabeceras de retry en stream, por lo que el perfil rechaza `base_url` y las claves de reintento de petición. Ofrece salida `:tool` o `:prompted`. Stock normaliza las claves duplicadas en ambos modos. Converse queda en `:text_v1` porque stock fusiona llamadas y pierde la distinción de propiedad. [InvokeModel](../guides/models-and-limits.md#amazon-bedrock-invokemodel) · [Converse](../guides/models-and-limits.md#amazon-bedrock-converse)
- `reasoning_mode` (`:disabled | :enabled`, nunca nil):
  - Omitido: `:disabled` si el modelo puede apagarlo (`reasoning.enabled != true`, `effort` con `"none"` y `thinking.disable_supported` en Chat/OpenRouter/Responses, `thinking.disable_supported` en Anthropic) y `:enabled` si no. Un `:disabled` no admitido o `:enabled` en un perfil que no reenvía reasoning → `ArgumentError`.
  - `:disabled` envía el control de apagado cuando el perfil lo admite (`reasoning_effort: none` o el tipo de thinking apagado). Con dicho control, OpenAI Chat y OpenRouter exigen temperature nil y limitan max_tokens a 1..4096 (4096 por defecto). En OpenAI va como `max_completion_tokens` y en OpenRouter como `max_tokens`.
  - `:chat_tools_v1` conserva el pensamiento de texto sin firma que expone stock en `Part.Thinking`. SSE emite `:thinking_delta` por separado del texto de respuesta. Las copias de cada fragmento que genera el builder SSE stock se reconocen por su forma exacta y se descartan de la continuación. Los `reasoning_details` enviados por el proveedor y los bloques firmados u opacos se rechazan, igual que un historial nativo que los contenga. La proyección de historial omite el pensamiento de texto tanto en modo nativo como portable.
  - `:enabled` guarda y reenvía el reasoning del proveedor sin transformarlo. `reasoning_effort` es un string de `effort.values` (`minimal`..`max`) y exige `:enabled`.
- Tools en `:openai_responses_v1`: `strict: true` solo si la reescritura strict de stock (todas las propiedades obligatorias, objetos cerrados) no cambia el schema del sobre: cada objeto ya declara todas sus propiedades en `required` y no admite otras, y solo aparecen `type`, `properties`, `required`, `additionalProperties`, `items`, `anyOf`, `enum`, `minItems`/`maxItems`, cotas numéricas, `pattern`, `description` y `title` (`ReqLLMEnvelope.strict?/1`). El resto de tools y perfiles van con `strict: false`. El sobre se valida igual (R1.2).
- Opciones que el adapter fija siempre: `max_retries: 0`, `json_repair: false`, `strict: false` (output native), callbacks noop, `telemetry: [payloads: :none]`, `on_unsupported: :error`, `redirect: false` y `total_timeout: :infinity` interno.
- Timeouts:
  - receive: `ModelSettings.timeout`, si no `http_options[:receive_timeout]`, si no 60 000 ms, siempre acotado por el plazo restante.
  - `total_timeout`: 120 000 ms por defecto en buffered y en stream, 1..300 000; no hereda `config :req_llm`.
  - El guardian aplica `min(deadline del run, plazo de la operación)`.
- Stream: solo con perfil de tools, sin `http_options[:adapter]` y con `max_tokens` de 1..4096 (4096 por defecto). El `on_thinking` stock alimenta `{:thinking_delta, text}` dentro de los mismos límites.
- Entrada: texto o partes `text`/`image_url`/`image`/`file`/`file_reference`. Un `image_url` con URL `data:` base64 de imagen se envía como bytes (fuente base64 en Anthropic); otra URL `data:` falla con `:invalid_image_url` antes de IO. Una imagen exige la modalidad `:image`. Un PDF inline exige la modalidad `:pdf` y un transporte que envíe documentos: provider openrouter, anthropic o google, u openai con perfil `:openai_responses_v1` (`input_file` stock). OpenAI Chat y `:text_v1` sobre openai lo rechazan con `{:unsupported, :modality}`.
  - Solo `:gemini_v1` de Google con `:audio` en la entrada del catálogo
    admite audio. La parte portable `file` lleva Base64 y un MIME exacto
    de la lista `audio/wav`, `audio/mp3`, `audio/aiff`, `audio/aac`,
    `audio/ogg`, `audio/flac`, `audio/mpeg`, `audio/m4a`, `audio/l16`,
    `audio/opus`, `audio/alaw`, `audio/mulaw` y `audio/webm`. Stock envía `inline_data`
    con el MIME y los bytes. La admisión valida Base64 sin decodificarlo.
    El códec acota el tamaño codificado antes de decodificar y verifica
    1 MiB exacto por archivo en buffered, stream y preflight C7. La historia y el
    checkpoint cuentan la parte Base64 completa. El host valida el formato
    del audio y su duración.
  - `file_reference` v1 guarda proveedor, URI o ID, MIME y tamaño declarado.
    `Message.Part.User.file_reference/4` construye la parte con MIME en
    minúsculas. `ModelProfile.file_references` declara pares de proveedor y
    MIME con lista vacía por defecto. `Model.profile/1` devuelve el MIME
    en minúsculas. Fallback publica la intersección.
    ReqLLM declara PDF en Google con `:gemini_v1` y `:pdf` en la entrada
    del catálogo. Anthropic Messages declara PDF, texto plano e imágenes
    GIF, JPEG, PNG y WebP según las modalidades de entrada. Ambos pasan por
    `ReqLLM.Message.ContentPart.owned_file_id/3`. Stock emite `fileData`
    con URI y MIME para Gemini, y bloques `document` o `image` con
    `source.file_id` para Anthropic. Historial y C7 leen y escriben la
    referencia. El host comprueba vigencia y acceso para las credenciales
    efectivas en cada uso y mantiene el archivo disponible en el proveedor.
- `prompt_cache`:
  - OpenRouter: `true` o `[ttl: "5m" | "1h"]` añade `cache_control` al último mensaje system y al último mensaje.
  - OpenAI: `true` (caché automática) o `[key: k]` envía `prompt_cache_key`.
  - Anthropic: `true` o `[ttl: "5m" | "1h"]` activa las opciones stock `anthropic_prompt_cache` y `anthropic_cache_messages` (y `anthropic_prompt_cache_ttl`): `cache_control` en la última tool, el último bloque de system y el último mensaje. Se fusionan con `provider_options`; la caché gana en sus claves.
  - Google cachea de forma implícita: los tokens cacheados se informan como `cache_read` sin configurar nada. `prompt_cache` lo rechaza.
  - `new/1` rechaza con `ArgumentError` el resto de providers y las opciones que el provider no admite; la petición repite la comprobación como guard (`{:unsupported | :invalid_option | :unsupported_options, :prompt_cache}`) para structs cambiados después. No forma parte del binding.
- Errores: siempre `%RequestError{}`.
  - Antes del IO, `provider: :req_llm` con `reason` del vocabulario `{:invalid_option, f}`, `{:unsupported_options, kind}`, `{:unsupported, what}` (`what` incluye `:streaming`, `:profile`, `:request_part`, `:modality` y `:thinking_budget`), `:missing_credentials`, `:invalid_base_url`, `:invalid_tool_arguments`, `{:continuation_mismatch, :target | :routing | :mode}`, `{:stream_limit, :chunks | :chunk_bytes | :response_bytes}` o `{:observability_conflict, :req_llm_bridge}`.
  - Para audio, MIME, perfil o modalidad sin cualificar dan
    `{:unsupported, :modality}`. Un archivo excesivo da
    `{:attachment_limit, :audio}` y los datos vacíos o Base64 inválido
    dan `:invalid_file_data` en el códec del modelo.
  - Una referencia de otro proveedor falla con
    `:file_reference_provider_mismatch`. Un transporte, perfil, MIME o
    modalidad sin soporte da `{:unsupported, :file_reference}`. Una
    referencia mal formada en una proyección da `:invalid_file_reference`.
    La admisión comprueba el modelo efectivo y todas las hojas Fallback.
    El error de proveedor o capacidad incluye `details.provider` y
    `details.leaf_index`. El índice empieza en cero y recorre las hojas
    en orden. El constructor de la referencia nombra el campo inválido.
    El preflight C7 aplica el mismo control antes del claim o del intent.
  - Del proveedor: `reason: :model_request_failed` con `status`, `retry_after_ms` y `transport`, o bien `{:timeout, :total}`.
  - Un finish distinto de stop/tool_calls da `{:incomplete_response, finish}`, con `partial_response` validada o nil.

*Formatos persistidos.*
- `Response.continuation` (JSON con claves cerradas). Solo se escribe v5:
  - v5: `{version, profile, provider, model, endpoint, reasoning_mode, reasoning_effort, routing, arguments_codec, message_metadata, reasoning_details, reasoning}`, con `reasoning: [item]` de `kind` `"anthropic_thinking"` (texto y `signature`), `"anthropic_redacted"` (`data`), `"responses_reasoning"` (`id`, `encrypted_content`, `summary`) o `"gemini_signature"` (`part_index` único y en rango, `thought_signature` no vacía, igual a la de su parte). Cuenta en la retención post-decode.
  - Lectores de 2.x: v1 `{version, provider, model, endpoint, message_metadata, reasoning_details[7 claves]}` (texto), v2 = v1 + `arguments_codec` (Chat), v3 = v2 + `reasoning_mode: "none"` (OpenAI none) y v4 = v2 + `reasoning_mode` + `routing` (OpenRouter). `Continuation.identity/1` los lee en el vocabulario v5: perfil por versión, `none` → `disabled` atado al hecho de catálogo que usó, esfuerzo sin binding.
- Regla única de historia: una respuesta es nativa si su continuación es válida y su identidad coincide (perfil, proveedor, modelo y endpoint → `:target`; routing → `:routing`; modo o esfuerzo → `:mode`). Una respuesta sin continuación con solo texto se acepta (no pierde nada); cualquier otra es ajena: `{:continuation_mismatch, clase}` con `:reject` o texto y tool calls sin reasoning con `:portable`.
- `ToolCall.metadata["arguments_codec"]`. El historial guarda los argumentos lógicos tal como los envió el modelo (aunque no cumplan el schema o nombren una tool no ofrecida) y el sobre se aplica al proyectar; solo exige un objeto JSON.
- Binding ReqLLM v2: `version: 2, adapter: "req_llm"`, provider, model, endpoint efectivo, `profile`, `reasoning_mode` (`"disabled"`|`"enabled"`), `reasoning_effort`, `capabilities` (en los perfiles Chat, los hechos de catálogo de los que depende su wire, como en 2.x) y `routing` en OpenRouter. `:text_v1` no tiene binding (nil). El v1 de 2.x se lee canonicalizado (`Model.binding_match?/2`: `tool_profile` → `profile`, nil o `"none"` → `"disabled"`, sin `output_profile`) y se retira en 4.0.
- Binding Fallback v2: `{"adapter": "exagent.fallback", "version": 2, "models": [...]}`; el v1 se lee canonicalizando cada candidato.
- `Fallback.codec/1` usa ese árbol como plantilla y guarda los estados de hoja
  en orden, incluida la estructura de los grupos anidados. El host conserva
  sus credenciales y políticas en la plantilla. Un error de dump puede nombrar
  el módulo incompatible.
- ReqLLM marca `Usage.accounting` v1 con `source: "req_llm"` y `quality: "normalized"`. El coste en USD del proveedor se convierte una vez a céntimos estimados.
  - Stock rellena con cero los contadores omitidos: una dimensión es `available` solo con evidencia (el flag `usage_reported` de stock: input/output en todos los wires, cache en Anthropic; si no, un conteo de cache positivo). Reasoning exige el detalle del proveedor (Responses `output_tokens_details.reasoning_tokens`, o en Chat un conteo distinto de la completion entera, que stock infiere); en Anthropic nunca. Sin evidencia, `unavailable` y nil.
  - Semántica por perfil: input `inclusive` en Chat, OpenRouter, Responses y Gemini, `exclusive_cache` en Anthropic; el output incluye el reasoning (en Gemini, `candidates + thoughts`). `:text_v1` conserva la de stock (desconocida si falta).
  - Un informe acumulado necesita al menos una medida de entrada o salida
    con cobertura disponible o parcial para invocar de nuevo el estimador
    del host. Un valor numérico sin cobertura conserva el subtotal previo
    para comprobar el presupuesto. Un cero medido sí puede sustituirlo.
  - Al sumar importes se mantiene el orden y la aritmética habituales.
    Solo si la suma desborda la coma flotante se convierte a céntimos
    enteros, redondeando hacia arriba la fracción que no se puede representar.
    Si desborda el cálculo de la tarifa por millar, se conservan los
    céntimos enteros de cada dirección como subtotal parcial hasta el
    máximo representable. El presupuesto estimado sigue comprobándose.
  - Un coste calculado con una dimensión facturable `unavailable` es `partial` (`cents` nil, `subtotal_cents` conservado); sin ninguna dimensión facturable `available` es `unavailable` (stock tasaría a cero lo no informado). La cache no se factura si el input es inclusivo y el catálogo no tiene tarifa de cache. Un cargo informado por el proveedor (OpenRouter `cost`) sigue `available`.

*Models.Fallback.*
- Antes de elegir candidato se exigen las capacidades de todas las hojas para
  la petición. El control incluye la API directa, las imágenes del historial
  y el lote restaurado antes de reclamarlo. Un cambio de perfil puede
  rechazarse incluso si el binding persistido sigue coincidiendo.
- `new/1` (`:models` obligatoria, solo keyword list) valida el árbol y la unicidad de claves, y lanza ArgumentError si falla. Defaults: `max_retries` 2 (0..10), `backoff_ms` 500, `max_backoff_ms` 8000, `retry_statuses` [408, 429, 500, 502, 503, 504, 529] y `retry_transport` false. Un grupo inválido en un run devuelve `{:model_request_failed, %RequestError{provider: :fallback, reason: {:invalid_option, f}}}` con cero peticiones.
- Plan: hasta `max_retries+1` intentos por candidato y después el siguiente.
- Solo reintenta un `RequestError` sin `partial_response` cuyo status esté en `retry_statuses`. Con `retry_transport: true` reintenta también los fallos de transporte y `{:timeout, :total}`.
- Espera: `max(backoff con jitter, Retry-After)`. Si supera `max_backoff_ms` o el plazo, salta al siguiente candidato.
- Cuota: `fallback_on_quota_denial: true` permite saltar un rechazo
  confirmado en el subárbol. El acuse ambiguo termina la selección.
  Antes del primer despacho, al agotar las hojas compatibles, se devuelve
  el menor retraso finito certificado. Sin uno, precede la cola llena a
  `:infinity`. La primera autorización precede al intent C7.
- Preflight: `validate_resume/4` se llama al llegar a cada candidato y tras adoptar un estado nuevo. Solo `{:continuation_mismatch, :target | :routing | :mode}` sin status, transporte ni parcial salta al candidato. Cualquier otro error es terminal, también dentro de un grupo anidado.
- Streaming: la selección puede reintentar si el primer evento del modelo
  es un error elegible. Un reporte acumulado de uso compromete el intento
  aunque el stream público todavía no tenga deltas de texto.
- Estado: adopta el `RequestError.model` válido de cada candidato, y el error del grupo lleva el grupo actualizado o nil. Un éxito malformado da `RequestError{provider: :fallback, reason: :invalid_model_result}`.
- Uso: si falta el reporte de un intento despachado, las medidas acreditadas
  son subtotales. La cobertura es `:unknown` si faltan todas las medidas.
- `profile` es la intersección de los perfiles, y `normalized` contamina al grupo. `model_name/1` y `system/1` informan del primer candidato.
- Emite `[:exagent, :model, :retry]` (`%{attempt, delay_ms}`; `%{model, status, fallback}`) antes de la espera.
- Al agotar los candidatos devuelve el último error despachado (con status y Retry-After) o, si no hubo despacho, el primer mismatch. Si el plazo vence sin despacho: `RequestError{provider: :fallback, reason: {:timeout, :total}}`.

*Models.Test.*
- `%Test{}` responde un texto genérico y `label:` un texto fijo.
- `script:` acepta Response, string, `{:tool_calls, calls}` o una fn de aridad 0/1/2. Un script no vacío y agotado da error en vez de inventar una respuesta.
- El texto simple emite deltas por palabra. Texto y tool calls implícitos
  tienen uso desconocido salvo que el test proporcione un `Usage`.
  `Test.stream(eventos, terminal)`
  define las fronteras exactas de texto, pensamiento, argumentos y uso acumulado.
  Un `:await` sincroniza el consumidor con ese punto de enumeración. El terminal
  aporta una Response o un RequestError tipado y avanza el índice incluso al fallar.
  En modo síncrono solo se entrega el terminal. El último uso se hereda si el terminal
  carece de él. `:unknown` conserva los contadores nil.
- Su `profile` solo declara `supports_tools: true`, sin native. `validate_resume/4` siempre devuelve `:ok` y no tiene binding.

*Observabilidad.*
- `ExAgent.Observability.ReqLLM.attach/1` acepta `content`, `langfuse` y `metrics: [models: ≤32 labels]`. Dentro de un span Model de ExAgent solo añade atributos permitidos; no crea, cierra ni cambia el estado del span. Fuera de ese contexto delega en el OTelAdapter stock.
- Otro bridge ReqLLM produce `{:error, :conflicting_req_llm_bridge}` en el attach y `{:observability_conflict, :req_llm_bridge}` antes del IO.
- `prune_stale_spans/1` y el hijo `Maintenance` (`ttl_ms`, `interval_ms`) limpian el ETS del bridge.
  Las pruebas observan el final de cada pasada de mantenimiento. Mantienen
  abierto el socket buffered hasta confirmar la muerte del worker.

**Invariantes y guards.**
- Sobre obligatorio `{"arguments": obj}` con `additionalProperties: false`. Stock convierte los argumentos que no son un objeto en `{}`, y sin sobre una tool vacía se ejecutaría con datos perdidos.
- R1.2 exige un objeto JSON completo cuya única clave sea `"arguments"`
  y cuyo valor sea otro objeto. Una tool sin parámetros usa `{"arguments": {}}`.
  Si el JSON es incompleto, ilegible, no es un objeto o contiene duplicados
  observables, la petición falla con `:invalid_tool_arguments`. El gate
  también rechaza un `:error` o `"error"` distinto de `nil` y la marca
  `invalid_arguments` en `ToolCall.metadata`.
- Si todas las llamadas contienen objetos completos con claves únicas y
  stock no señala errores, una forma incorrecta invalida el lote entero
  antes de los hooks de respuesta y de tools, permisos, aprobaciones y
  validación lógica. El loop devuelve un `Part.Retry` por llamada e indica
  la forma `{"arguments": {...}}`. Un lote con tool de salida consume un
  `output_retries` siguiendo la precedencia de `ToolBatch`. Un lote de
  funciones consume un `max_retries` por nombre distinto. Con presupuesto
  agotado, o en Frame10/11, se aplica el ciclo de error de petición con
  `:invalid_tool_arguments` en ese intento.
  El core sigue tratando los errores de schema y nombre dentro de un sobre
  válido como errores corregibles de validación.
- El adapter comprueba la unicidad de claves sobre el JSON público que
  entrega ReqLLM. Garantiza detectar duplicados del wire cuando stock
  preserva el string original, hoy en Responses buffered. En las demás
  rutas cualificadas stock normaliza los argumentos antes de exponerlos.
  Las fixtures de ReqLLM 1.31.0 conservan la primera aparición. [Sobre de argumentos](../guides/models-and-limits.md#tool-argument-envelope)
- Subset de schema: raíz object o boolean, sin `$ref`, `$defs`, `$id` ni anchors. Anidar un schema bajo `arguments` cambiaría la resolución de sus refs. En tools, el schema vacío `%{}` equivale a `true` dentro del objeto `arguments`.
- `Response.continuation` v5 conserva `exagent.arguments/1` como codec del
  perfil. Una llamada válida guarda los argumentos internos bajo ese
  mismo codec y el replay los vuelve a envolver. Una llamada rechazada
  por la forma del sobre guarda el objeto recibido bajo
  `exagent.raw_arguments/1` en su metadata. El historial nativo y el
  portable reenvían ese objeto directamente. Las llamadas hermanas válidas
  llevan su propio codec y conservan el sobre. El replay de
  `exagent.raw_arguments/1` hacia Responses strict, Anthropic Messages y
  Gemini se verificó en loopback y queda pendiente de G3 con esos servicios.
  La única verificación en vivo fue `vllm:inkling-2-mini` sobre `llama.cpp`.
- El target, el modo y el routing de la continuación deben coincidir, salvo con `:portable`, que descarta reasoning, firmas y metadatos. Sin esta comprobación se reenviarían firmas a otro destino.
- El binding estático pre-IO de endpoint efectivo, ruta y modo cubre el primer POST incierto, que aún no tiene respuesta que lo identifique.
- `max_retries: 0` en el backend mantiene exactos los contadores host y deja en Fallback la decisión de reintentar.
- Ownership del IO: handshake antes del IO, worker enlazado, guardian que monitoriza al owner, `completed_at < deadline` y cierre del StreamResponse en halt, excepción, timeout o muerte del owner. Si el productor atrapa la salida de 100 ms, el guardian lo suspende, detiene su StreamServer enlazado con `:shutdown` y después fuerza el cierre del productor. El StreamServer que supera su gracia de 100 ms recibe un kill directo. El TimeoutBudget nolink de stock deja sockets huérfanos.
- Una vista y una interacción por enumeración. Los deltas son provisionales: solo el terminal validado autoriza tools u output.
- Límites postdecode del stream: 4096 chunks, 64 KiB por chunk y 1 MiB en total (`external_size`), con una delta sin ACK. No hay cota predecode ni backpressure de extremo a extremo.
- Unos `provider_options` por defecto no vacíos (en la config de la app o en `extra`) rechazan con `{:unsupported_options, :provider_defaults}`: eludirían la allowlist y el binding.
- Anthropic reenvía `thinking` con su `signature` y `redacted_thinking` con su `data` byte a byte desde la continuación, con el mismo `tool_use.input`. `:text_v1` explícito sobre Anthropic conserva el guard 2.x (sin thinking ni historial con Response).
  La continuación v5 excluye las copias nativas de bloques y de la estructura
  de mensaje que ReqLLM puede adjuntar como metadatos de reproducción.
- Los perfiles ReqLLM con `reasoning_binding: :prefix` verifican la proyección
  final de cada intento. La respuesta almacena huellas de instrucciones,
  tools, formato, mensajes y cadena de bloques en `message_metadata` v5. Un
  cambio retira bloques hasta el último incompatible. Se conserva la historia
  autorizada y se publica el recuento y las causas en
  `[:exagent, :model, :reasoning_prefix, :reset]`. Fallback anuncia la
  restricción si alguna hoja la requiere. Summary protege el prefijo por
  defecto para esos perfiles. La proyección de resultados JSON ordena
  las claves por su nombre en el wire. Restaurar las claves como strings
  conserva el mismo texto de tool para un historial fiel. El intento C7
  certifica ese orden cuando el request lo usa.
- Responses: solo un `status: "completed"` autoriza tools u output; stock lee cualquier otro status como stop.
- Responses conserva las fases visibles por las partes o los chunks
  públicos de ReqLLM. El mismo destino las reenvía desde las partes
  efectivas. El historial portable de otro destino omite la narración.
  Si SSE expone la fase solo al terminar, el terminal usa la evidencia
  normalizada que coincide con el texto decodificado. Los deltas
  anteriores sin etiqueta conservan su carácter provisional.
- En native, un refusal expuesto rechaza. No se promete detectar un refusal que stock haya borrado.
- Las medidas de ReqLLM tienen calidad `"normalized"` porque la API pública
  de stock pierde parte de la evidencia por dimensión. Un run con una sola
  respuesta OpenAI Chat buffered sin `usage` proyecta `:unknown`, con
  `accounting["quality"]` y `accounting["provider_presence"]` en `"unknown"`
  y contadores en `nil`. Sin evidencia de precio, el coste queda en `nil`.
  Los límites strict rechazan el accounting de ReqLLM antes del IO. Con
  `:estimated` se compara el subtotal conocido y se exige un `request_limit`
  finito.
- `Retry-After` es un mínimo y no se recorta al techo de backoff (RFC 9110). El plazo se comprueba antes de cada preflight y antes de despachar.

**Decisiones vigentes.**
- ReqLLM oficial stock como backend general único, sin fork, vendor, parche, parser wire propio ni runtime Jido. Así se retira responsabilidad duplicada; lo que stock pierde queda cerrado antes del IO.
- El perfil sale del proveedor y del wire que declara el catálogo, nunca del nombre: una spec válida no certifica que el endpoint cumpla.
- Credenciales por instancia, sin lectura del entorno, para que el ownership sea explícito. La única excepción es la forma de una línea de `ExAgent.new/1`, que lee la clave por petición y no la guarda.
- Las instrucciones salen solo de los mensajes. Así no se duplican ni reaparece contenido que un hook retiró.
- Con tools se añade una única guía system sobre el sobre: mejora el cumplimiento sin reparar ni relajar.
- `strict_tools: true` exige que las tools de función se proyecten en el subconjunto estricto de Responses. ReqLLM lo admite en Responses de OpenAI o Azure con soporte de tools. Test usa la misma proyección para la admisión, con el perfil personalizado si se configura. Fallback comprueba todas sus hojas. La proyección solo afecta al wire, y la validación local aplica el esquema original a los argumentos admitidos por R1.2.
- El output native es opt-in (`output_mode: :native`) y propiedad del perfil. Chat de OpenAI envía `response_format`, Responses lo traduce a `text.format` y Anthropic Messages envía `output_config.format` con el catálogo `json.schema` habilitado. `ModelProfile.strict_output_modes` anuncia `:native` y `:tool` en Responses según sus capacidades, `:native` en Chat de OpenAI y Anthropic Messages cualificados, y `[]` en el resto. Fallback verifica la intersección de perfiles y la proyección de cada hoja antes de despachar. `:prompted` llega a todos los perfiles como texto.
- `reasoning_mode` siempre está resuelto y guardado: `:disabled` con evidencia de capacidad y `:enabled` con replay intacto y tool_choice `auto` en OpenRouter y en Anthropic con thinking.
- La continuación es versionada y existe un binding estático por instancia: un codec de app no puede ocultar un cambio de destino.
- Un terminal incompleto tiene prioridad sobre un fallo de proyección. Si el
  contenido queda fuera, se conserva el uso stock disponible. Un cierre SSE
  requiere evidencia de finish en un chunk público para aceptar éxito.
- Una marca de tiempo explícita requiere un `DateTime` completo con campos
  válidos. Una cita opcional mal formada se descarta sin perder otras
  citas válidas que quepan en los límites.
- El uso es normalizado con cobertura y el coste es una estimación en céntimos. El modo `estimated` es opt-in y exige un `request_limit` finito.
- Fallback es un Model y cuenta una admisión por petición. Solo reintenta fallos sin salida; los de transporte son opt-in porque el proveedor puede haberlos cobrado.
- Cambiar de modelo a mitad de conversación exige `foreign_history: :portable` explícito.
- `tool_call_deltas` es opt-in y solo una vista previa, fuera del historial y de la retención.
- ExAgent es el único productor del span de generación; un bridge en conflicto rechaza antes del IO.
- `prompt_cache` y `service_tier` quedan fuera del binding. Seleccionan
  política de caché y procesamiento de una petición.

**Límites conocidos.**
- Solo OpenAI Chat y OpenRouter Chat ofrecen tools, stream y native. Anthropic queda en texto de un turno (un historial con Response rechaza); Responses, Google y el resto, en texto buffered.
- El texto sin perfil no admite stream. El stream de ReqLLM no emite `thinking_delta` ni `usage` intermedio; el razonamiento llega en el terminal.
- `max_tokens` en stream ≤4096, razonamiento incluido, lo que se queda corto con effort alto.
- No hay cota de RAM predecode: `process_stream` es O(respuesta) y las colas upstream pueden adelantarse.
- Los siblings de tool call que stock borra no se pueden detectar. Un refusal perdido junto a JSON válido puede producir un output válido.
- En OpenAI Chat buffered, un `Retry-After` válido llega a `RequestError.retry_after_ms` desde ReqLLM 1.32.
- Fallback:
  - `estimate_cost` recibe el grupo y `model_name`/`system` informan del primer candidato.
  - Los reintentos anidados se multiplican.
  - `:portable` no adopta tool calls de un historial sin codec (custom o Test).
- El binding comprueba las URLs configuradas, no DNS, proxies ni transportes custom. El texto sin perfil no tiene binding.
- Con `:enabled`, la compactación puede invalidar firmas. ReqLLM nunca alcanza la calidad `reported`.
- Test simula usage, thinking y deltas de tools con eventos normalizados. Un
  snapshot de uso totalmente desconocido conserva el error sin parcial si el
  guion no trae otra evidencia. El transporte y la decodificación se prueban en el adaptador.

### Nivel de servicio y caché en el precio

OpenAI Chat Completions y Responses reciben `service_tier:` por el
codificador de stock. Flex exige la correspondencia del campo de petición
y la API en LLMDB 2026.11.6. En construcción se usa `ArgumentError`. Si
la selección llega a preflight, retorna `%RequestError{reason: {:invalid_option, :service_tier}}`.
Dos adaptadores del mismo modelo y endpoint con Flex y Standard comparten
el binding C7. Tras un 429 de capacidad de Flex, se factura la petición
Standard que llega a procesarse. La cobertura de uso puede quedar parcial
si el intento fallido no devuelve mediciones.
Los modelos compatibles admiten `"30m"` en
`prompt_cache:`. Responses también admite `"12h"`. El TTL explícito
entra en el contexto de precios de stock.

Stock selecciona la tarifa con los datos del endpoint y el nivel devuelto.
`Usage.service_tier/1` lee el nivel devuelto por OpenAI o Anthropic
de la etiqueta acotada `accounting["service_tier"]`. Los agregados
conservan el dato cuando todos los informes coinciden. Un nivel
indeterminado con tarifas diferentes o un nivel de OpenAI que carece de
tarifa específica deja el coste parcial.
Una escritura a `"12h"` con tarifa ausente también deja coste parcial.
Cuando falta evidencia para valorar el subtotal, ambos importes quedan
en `nil` y el presupuesto conserva la reserva.

El perfil Anthropic admite la versión cualificada `"2023-06-01"`.
La versión `"2026-10-21"` rechaza los parámetros de muestreo con 400
y ExAgent la rechaza en configuración.
[Migración de Anthropic](https://platform.claude.com/docs/en/api/migration-2026-10-21#sampling-parameters-are-removed)

### Operaciones multimedia y unidades de uso

`ExAgent.Media` es API pública candidata. Ofrece cuatro llamadas buffered
a ReqLLM stock. El host selecciona modelo y opciones. Transcripción y OCR leen bytes etiquetados
con MIME. Voz e imagen reciben texto. El plazo incluye admisión de cuota
y despacho. Un bucket TPM requiere una reserva explícita de tokens. Al
liquidar se conserva la reserva de cuota sin convertirla en uso observado.
Los límites de salida se aplican tras el decodificador stock.
Voz finaliza longitudes abiertas de un WAV RIFF reconocible antes de
entregar los bytes o guardarlos por referencia. Una duración de cero del
resultado público de stock se conserva como medida normalizada.
Las imágenes son mapas con bytes o URL dentro de `Media.Images`.

`Usage.units` contiene hasta seis claves fijas. Los tiempos se guardan
como milisegundos enteros. Cada entrada lleva valor, cobertura y
calificación. Una unidad aplicable sin evidencia lleva valor nulo. Una
clave ausente es neutra en la agregación. Una ausencia explícita convierte
un subtotal conocido en parcial. Se mantienen separadas las medidas del
host, los tokens y el coste estimado. El códec omite el mapa vacío y lee
registros previos sin la clave. C7 conserva el uso aportado por el callback
de la tool. Los estimadores del modelo de chat conservan su propio ámbito.
La proyección marca `:partial` cuando existen unidades medidas y falta
cobertura completa de tokens. El precio conserva su estado independiente.

`Media.tools/1` activa operaciones por nombre y usa las fronteras comunes
de tools. El host autoriza el acceso a la entrada por referencia. Un
resultado queda en `Tool.ResultStore` con el ID del run. El historial
recibe un puntero y el ledger recibe el uso. Un desenlace incierto abre la
reconciliación normal de C7 y aporta las unidades desconocidas al run.
Media y Embeddings comparten admisión y guardia de petición.
ReqLLM recibe `total_timeout: :infinity` para ejecutar
en el worker que controla ExAgent. El transporte local termina cuando
el dueño cancela. Un fallo de transporte tras iniciar el despacho y un 5xx
conservan la incertidumbre sobre el efecto. Un 429 activa el cooldown del
bucket que admitió la petición. Se usa el mayor hint positivo disponible,
con un segundo de valor por defecto. El paso de respuesta de Req conserva
solo la duración cuando stock omite las cabeceras del error público.

Las peticiones admitidas de Media tienen Telemetry y un span cliente
con metadatos acotados, unidades y coste cualificados. La tool hereda
la configuración de cuota y trazas del run. `Media.preprocess_audio/4`
transforma las partes de audio en texto de usuario antes de que el host despache el turno.
Con un modelo que admite audio conserva las partes.

G3 cualificó Whisper, TTS-1, GPT-Image-2 y los archivos alojados de
Anthropic en la ola 26. TTS conserva los bytes del proveedor. En WAV
con longitudes RIFF abiertas, el host completa las longitudes si su
decodificador las exige. Vertex Mistral OCR tiene evidencia de loopback.
[Cualificación](../guides/models-and-limits.md#qualify-media-providers)

### Embeddings y rerank

`ExAgent.Embeddings` llama a `ReqLLM.embed/3` o `ReqLLM.rerank/2` de stock.
Una llamada admite una sola petición con plazo, cuota y presupuesto.
Rerank envía todos los documentos de la llamada en un lote. Los límites
de bytes y elementos acotan la entrada y la retención tras el decodificador.
El host conserva sus documentos y puede identificar los resultados por índice.

Los tokens se proyectan desde los campos públicos de stock. Una ausencia
queda sin valor. La unidad `rerank_search_units` registra la cantidad
normalizada cuando aparece en los metadatos públicos. El host puede dar una
tarifa para esta unidad o `:price_per_token_cents` para embeddings. El precio
de embeddings usa los tokens de entrada proyectados, incluidos ceros
explícitos. Un coste stock de embeddings redondeado a cero conserva el hold
salvo que haya un cargo cero explícito. Un coste parcial puede tener un
subtotal. La reserva TPM conserva la estimación del host en su propia ventana.

Las tools heredan cuota y presupuesto del run y retornan referencias de
`Tool.ResultStore`. La ejecución sigue el contrato de una tool de escritura
por su posible cargo. C7 conserva el resultado confirmado y su uso. Un
desenlace ambiguo conserva el uso desconocido y requiere conciliación.
Un 429 aplica el cooldown de la admisión compartida con Media.
La cuenta de peticiones del run
sigue la semántica de inferencia del agente. El despacho interno tiene
su propia pareja Telemetry y un span OTel cliente. Embeddings usa GenAI
v0.1.0. Rerank usa el nombre `exagent.rerank` y atributos sin contenido.
[Guía](../guides/models-and-limits.md#embed-text-and-rerank-documents)

## 7. Runtime con estado, eventos y observabilidad

El sobre Event v2 valida tipos, correlación y posición al construir. Un evento sin emisor tiene cursor `nil`. El exportador selecciona los campos del tipo tanto en memoria como tras decodificar JSON. En diagnósticos, persistencia y resultados parciales aplica el esquema anidado. El uso exportado por Event y Runtime.info conserva las dimensiones numéricas conocidas y su disponibilidad.

El nombre `tool` en eventos sale de la declaración de la petición o del
binding admitido en C7. Una llamada sin declaración se observa como
`"unknown_tool"` y un fragmento sin nombre como `nil`. `call_ref` se deriva
del run, la petición al modelo y el ID de llamada del proveedor. Eventos,
revisiones, traspasos, Runtime, telemetría, OTel, Eval y dashboard comparten
esa referencia. Cada petición tiene su propia identidad de invocación.
El exportador de eventos antiguos descarta las claves de Tool sin procedencia.
El proveedor, los mensajes y los registros de C7 conservan los IDs originales.

`Server.steer_run/3` dirige una corrección al run raíz observado. El buzón
volátil acepta hasta ocho textos de 16 KiB, incluidos los que están en
aplicación. El dueño toma un lote FIFO al comenzar un paso nuevo, tras cerrar
la tanda de tools y antes de proyectar la petición. Comprueba cada guardrail
de entrada y el tamaño del historial antes de confirmar el lote. El request
contiene una parte de usuario por corrección. El evento `:steering_applied`
y el llamante reciben `step` y `correction_id`. Un run que termina libera a
los pendientes con `:run_not_active`. Si se interrumpe la confirmación del
lote en curso, el resultado puede ser `:result_unconfirmed`.

La integración Phoenix recomendada es el chat generado, propiedad del host.
El instalador y el generador buscan `Agents` por módulo con Igniter.
El generador localiza el router del mismo modo. Los nuevos archivos siguen
los directorios de esos módulos. El instalador usa el del módulo de aplicación
al crear `Agents`. Los archivos regenerados se buscan por módulo para conservar
las rutas del host. Cada task conserva el
diagnóstico de Igniter y falla en la CLI ante un issue o un rechazo. Con
Models.Test, el binding guarda el índice del guion y restaura el modelo
que aporta el host. Un codec configurado por el host tiene prioridad.
La instalación inicial compila antes de generar el chat y deja en
`:exagent_doctor` los descriptores del Store y Conversations.
Su migración inicial vuelve al nivel 0 con el esquema vacío. La migración
de actualización fija la versión literal más alta de las subidas unificadas
que ya figuran en las migraciones del Repo. Un host 2.x vuelve a 0.
`gen-live` verifica la app y PostgreSQL con Models.Test en una app cuyo
nombre difiere de la forma snake del módulo. Para runs sin Server se
conserva la receta `job_dispatch.ex`.

La opción candidata `--chat` compone `oban.install` cuando el host carece de
su configuración y `exagent.gen.live Chat` con el Repo PostgreSQL del host.
Igniter aplica el árbol antes de ejecutar `exagent.catalog.lock`. Recovery
usa el Store instalado y entrega revisiones exactas al worker generado.
El arranque supervisa Recovery después de Conversations, Oban y PubSub.
Los tres generadores pueden cargar Igniter temporalmente con el archivo
`igniter_new` después de `igniter.install --chat`. Si el proyecto ya
declara Igniter, usan esa dependencia.

El host recibe una prueba de envío y streaming, restauración y aprobación
tras reiniciar al dueño, y diagnóstico con Doctor. El perfil `gen-live`
ejecuta esa suite en ambas variantes y añade las regresiones del framework
desde el checkout. La garantía 3.x cubre las llamadas presentes en las
plantillas verificadas contra las goldens.

El generador candidato `mix exagent.gen.agent Name` crea una definición
con salida tipada, un módulo de tools, prueba local y Eval con cassette
estricta. La variante durable reutiliza la instalación PostgreSQL y Oban,
añade la tabla de ejemplo del host y ejecuta el worker con `Jobs.Durable`.
Recovery comprueba la referencia y el ámbito del run. Ante la caída
después de una escritura, consulta su recibo por la clave del efecto.
Si falta evidencia, conserva el estado incierto. El lock conserva la
referencia primaria existente y protege las activas de todos los workers.

El candidato `mix exagent.gen.approvals` añade al host un LiveView en la
sesión autenticada del chat. El host concede ámbitos explícitos a cada
revisor. `authorize/3` exige un revisor distinto del solicitante y devuelve
el actor que guarda C7. Al instalar la bandeja, el chat delega las
decisiones humanas en ella. El generador exige el guard del instalador en
`Agents.authorize/3` y los hooks del notificador antes de escribir la bandeja.
Las páginas avanzan por lotes de cabeceras hasta presentar pendientes
admitidos o llegar al fin del ámbito. Cada formulario conserva el ítem leído y su
revisión. El autorizador coteja esa revisión dentro de la mutación C7 y
el Store arbitra por CAS. Solo la decisión que deja el run listo encola
la reanudación en la misma transacción PostgreSQL. El chat entrega la
referencia exacta a su worker. Los jobs usan `Jobs.Durable.wake/2` en la
instancia Oban de su concesión, con su Repo como frontera de la transacción.

Los enlaces con `Phoenix.Token` ligan el ámbito, la vida del registro, el
run, la revisión y el ítem. El GET comprueba vigencia y permisos de lectura.
La bandeja muestra la referencia de la regla de permisos, la ruta Frame3
y el saldo de retenciones de la cuenta aplicable. Cuando el saldo no se
puede leer, la cifra queda sin determinar. El notificador del host observa
pausas persistidas y llama de forma asíncrona a `notify_reviewers/2`.
La deduplicación reciente vive en memoria local.

El chat generado se adjunta al dueño con `delivery: :demand`. Lee
`history_page/2` al montar, ante un hueco o un terminal, y al pedir filas
anteriores. Historial, replay y borrador desacoplan las porciones binarias.
LiveView usa `ExAgent.Chat` para reducir eventos y emitir operaciones de
filas. `Chat.Reader` lee páginas y resuelve acuses. Respuesta y narración
tienen cada una un borrador acotado de 1 MiB. Ambos exigen el ámbito,
emisor y run raíz de la vista. La protección de salida se toma de la página
y de la marca del delta publicada por el Server. El
valor estructurado aceptado usa la proyección JSON de los terminales, con el
límite de payload del run y de la caché del dueño. Si falla, la fila queda oculta.
La revisión local cambia al reemplazar el prefijo, reiniciar, resetear o
publicar una fila al confirmar un snapshot antes fallido. Toda salida
estructurada, un guardrail de stream o de salida final, o un validador activa
`output_guarded?`. La vista permite deltas marcados `stream_checked?` y
restaura el borrador revisado desde la página del dueño. Presenta progreso
hasta que hay texto revisado o un valor final aceptado. La cancelación del run raíz limpia el borrador,
el progreso y refresca la vista. El chat consulta `turns/2` y cancela cada
turno por su ID reservado. El hook guarda una referencia cifrada del último
intento de cancelación en la pestaña. Al remontar lee el recibo, los eventos
retenidos o el run C7 coincidente. El hook también guarda nonce y caducidad
en `sessionStorage` antes de despachar. La vista también refleja en la URL
la entrega que el servidor declara incierta. Al remontar, bloquea Send hasta
comprobar la admisión pendiente. El recibo identifica la admisión. Un terminal
raíz retenido del mismo emisor, ámbito y solicitud también la confirma.
Durante una pausa, la vista deshabilita Send e indica el plazo UTC de cada
temporizador pendiente. Las solicitudes ya en cola muestran qué espera las
retrasa. El envío normal durante un turno activo conserva la cola.
Ante una caducidad al reconstruir o remontar,
el chat busca ese terminal en el buffer del dueño. Abre
el dueño desde el ámbito y el ID canónico de la fila autorizada. Denegar sin
motivo registra el mensaje por defecto. El instalador arranca
Conversations justo después del Repo, antes de Oban, y rechaza un módulo
`Agents` ajeno sin `server_options/1`. El chat confirma la decisión y encola
su referencia C7 v1 en la misma transacción. El worker resuelve el ámbito
desde la fila autorizada y pasa la referencia a `Server.resume/3`. Descarta
entregas sin referencia y revisiones obsoletas. Oban reintenta con backoff
hasta 20 veces si falta el registro de Conversations o falla el arranque o
la restauración del dueño. Runtime.pending lee la
caducidad del registro que aporta cada item. Cada item lleva el ID de la
conversación, el `call_ref` estable y un `operation_id` nuevo por lectura.
`Continuation.pending/2` entrega el objetivo de decisión con su ID original.

Una bifurcación selecciona un ID de run raíz en el historial confirmado
del Store. Conserva el prefijo hasta la frontera cerrada, las filas de
presentación aceptadas y los resultados de tools. Un lote abierto o
evidencia C7 abierta dentro del prefijo impide la copia. Una pausa
posterior al corte permanece con su dueño. Sin C7, los retornos
`:unknown` de turnos anteriores a uno asentado se conservan como
historial. En el turno seleccionado siguen impidiendo bifurcar.
La clasificación de Summary
identifica el razonamiento que podría depender del contexto. La copia
retira esos bloques y sus huellas, y conserva el sobre de tool calls y
las firmas por parte que Gemini necesita para intercambios cerrados.

Regenerar conserva el prefijo anterior al turno de usuario seleccionado.
El dueño nuevo recibe el prompt original o la edición y lo admite con
`send_message/3`. La consulta `Server.regeneration_target/1,2` lee el
historial confirmado y aplica los mismos checks de origen que la regeneración
del último turno. Devuelve `:checkpoint_pending` si la persistencia está
pendiente y `:busy` si hay un run activo. La falta de un turno devuelve
`:turn_not_found` y un turno almacenado sin terminal asentado devuelve
`:turn_not_closed`. Una aprobación en el turno seleccionado mantiene
`:open_effects`. El ID de un turno anterior asentado permite regenerar ese
turno mientras la pausa posterior sigue con su dueño. La escritura vuelve
a comprobar el historial dentro de la operación de retención del Store.
La aplicación autoriza la operación, conserva el ID
de destino y puede reconciliar su nuevo recibo de admisión. LiveView
ofrece regenerar y editar el último mensaje de texto y muestra
el aviso de `:fork_limit`. `Chat.AISDK`
acepta la petición `regenerate-message` y codifica el nuevo run desde
el dueño de la rama.

Chat, Reader e InputForm forman la API estable que usa el chat generado.
Un recibo de admisión confirma la solicitud que lleva su `request_id`.
Chat proyecta las diferidas con `id`, `call_ref`, `tool` y `kind`.
Una revisión autorizada vuelve a leer la bandeja para obtener la petición
completa. `Chat.InputForm` proyecta formularios MCP planos después de pasarlos
por el guardrail de salida de tool de la definición registrada. El chat
generado muestra texto escapado y campos primitivos, valida con el esquema
del peer y confirma el envío y su entrega por Oban en una transacción. Una
diferida externa muestra su estado de espera.

El Plug opcional `Chat.SSE` ofrece el protocolo candidato de conversación.
El GET entrega el historial aceptado y los borradores elegibles, las
aprobaciones, las diferidas y la actividad observada. `Last-Event-ID`
reanuda el replay retenido por el dueño. Un hueco o un cambio de emisor
reconstruye la vista. Los acuses de demanda siguen a la escritura de las
páginas. El POST usa la clave de admisión serializada y las dependencias,
permisos y visibilidad de hijos que el host resuelve por turno. El DELETE
cancela por ID de turno. El host autoriza cada petición y gestiona los
controles C7.

`Chat.AISDK` codifica un run raíz hasta una pausa o un terminal en UI Message
Stream v1 de AI SDK 7. En una reanudación, `:resume_after` indica la pausa
confirmada anterior al intento seleccionado. La lectura empieza en el
primer intento del mismo dueño y conserva las partes de tools de intentos
anteriores. Si el prefijo expiró, el host recupera la página de chat.
El texto provisional ocupa el paso que se puede resetear. Los resultados
de tools y los resúmenes revisados permanecen en el mensaje. Las tools
usan su `call_ref` y publican argumentos admitidos. Las aprobaciones y
decisiones confirmadas usan partes nativas donde cabe el contrato del SDK.
Las esperas del host llevan su estado. El terminal publica el resultado
aceptado y sus metadatos cualificados. El host conecta el encoder a su
transporte.
[Receta HTTP](../guides/recipes/framework-integrations.md#serve-a-conversation-over-http-and-sse)

`Chat.AGUI` codifica un intento raíz en AG-UI 1.0. Distingue el
ID de run del Server del ID de cada intento en el protocolo. Cada encoder
genera un ID nuevo salvo que el host aporte `:run_id`. Los deltas
elegibles forman mensajes por paso. El terminal confirmado lleva la salida
aceptada. El snapshot y los parches exponen el número de paso. Una
llamada se publica al admitirse, con argumentos validados, y conserva
su `call_ref` hasta el resultado. Un resultado vetado conserva el estado
de la llamada y lleva contenido vacío. Una pausa confirmada cierra el
intento con un interrupt nativo. Una petición de entrada lleva
`input_required` y el evento `exagent.input` con identificadores. Los eventos
`exagent.approval` proyectan la solicitud y la decisión confirmada.
`Chat.AGUI.headers/0` y `sse/1` preparan la respuesta de transporte.
`Chat.AGUI.Input` verifica el hilo y el intento contra datos del host,
recoge el último mensaje de usuario o vincula cada respuesta de `resume`
a una petición de la misma bandeja C7. Exige una respuesta por aprobación,
entrada o tool de frontend declarada. Los timers y las otras diferidas
externas se resuelven por el host o Recovery. El host verifica la identidad
y aplica las operaciones de la revisión autorizada. Las tools de frontend
se aparcan como diferidas externas. El host decide
qué datos de aplicación del cliente recibe mediante una lista explícita.
[Receta Phoenix](../guides/recipes/framework-integrations.md#serve-ag-ui-from-phoenix)

`Chat.activities`, SSE y AG-UI proyectan hasta 256 actividades del intento
observado. `child_events: :all` aporta la identidad de los hijos de
`run_child/4` y el ciclo de vida de los delegados Frame3. El Server añade
su estado terminal si lo observó. Frame3 publica el inicio y cierre de
cada intento ejecutado con el linaje del diario. Un hijo abierto al
terminar la raíz queda `unknown`. Los Jobs aportan el acuse de
envío de las tools volátiles y el `JobNotice` terminal del host. AG-UI aplica
snapshots y parches por ID de actividad. Un aviso posterior reemplaza la
actividad del mismo Job. El snapshot de un hijo reanudado reemplaza su
actividad pausada usando el ID del hijo que conserva el diario.
En AG-UI y AI SDK, la opción `:reasoning` exige un redactor explícito y proyecta resúmenes
identificados del proveedor en turnos sin guardrail de salida, con
límites de entrada y de salida como en trazas.
Una página `projection: :chat` incluye el ID del run activo y la vista
acotada de actividades del dueño en el cursor de la página. Esta vista
se conserva durante la vida del emisor aunque se purgue el buffer.
Los borradores de respuesta y narración elegibles se restauran con
`include_draft: true`.

El constructor de Conversations valida el nombre registrado local y la
factoría `:server` en el llamante mediante `ArgumentError`.
Conversations busca primero un dueño inicializado. Cada gestor del nodo
comparte una activación en frío por clave. `:max_activations` limita las
claves activándose a la vez (16 por defecto, en `1..1024`). Una clave
nueva al llegar al cupo recibe `{:error, {:start_failed, :activation_capacity}}`.
Un gestor ausente devuelve `{:error, :unavailable}`. `:max_activation_waiters`
limita los llamantes retenidos por clave contando el primero (128 por
defecto, en `1..1024`). El exceso recibe
`{:error, {:start_failed, :activation_queue_full}}`. El vencimiento o la
muerte del llamante libera su monitor. Tras un miss de restauración, solo
los llamantes vigentes con `create: true` pasan a crear con las mismas opciones.

`ensure/3` fija un plazo monotónico antes de consultar el dueño. Los
registros propios con plazo finito se consultan en un worker cancelable.
La comprobación de un dueño remoto y la espera de activación reciben el
tiempo restante. `call/4` usa el mismo plazo al esperar a un dueño
superado y al buscar o activar su reemplazo. El callback se ejecuta en
el llamante con el plazo de su operación Server.

`:factory_timeout` (5.000 ms por defecto, en `1..4294967295`) acota la
preparación de las opciones del Server. Al vencer termina el worker y
responde `{:error, {:start_failed, :factory_timeout}}` a las esperas vigentes.
El arranque OTP queda ligado al PID de la partición. Tras perder el acuse se
invalida atómicamente una solicitud aún sin ejecutar. Si el supervisor ya
está inicializando el Server, conserva la plaza hasta que el arranque termine
o esa partición muera. La siguiente admisión consulta el registro y puede
adoptar un dueño registrado que siga restaurando. La telemetría agrega
estados fijos sin claves de conversación.

Conversations activa un Server temporal por clave local. Por defecto hiberna
tras 15 segundos y para tras 15 minutos de inactividad confirmada en idle o
paused. Trabajo actual o en cola, checkpoints pendientes y pids adjuntos
impiden la parada. Las lecturas no cuentan como actividad. Una petición que ya
está en el buzón cuando vence el temporizador se lee antes de decidir. Las
paradas propias (`:idle`, `:superseded`) y la del host (`:stopped`) responden
con incertidumbre al turno activo y con un acuse explícito a cada petición
todavía sin leer. Sin acuse, la muerte tras el despacho deja el resultado incierto. La parada del host emite la cancelación de
la petición activa y de la cola, y `:server_stopped` con `:stopped`. Runtime v1
expone el tiempo monotónico transcurrido en milisegundos y el número de adjuntos.
Stop acepta `:reason` y `:timeout` como opciones. Stop, attach/detach, ACK
de demanda, cancel de Jobs local y close de MCP comparten un plazo relativo
de espera de 5 s por defecto. El plazo cubre la resolución y el envío al
PID fijado. Si vence durante la resolución, el control sale `:unavailable`
y la búsqueda acotada se limpia. Perder el acuse tras enviar da
`:result_unconfirmed`. El presupuesto de ejecución y el diario C7 conservan
sus propios plazos y transiciones.

`Conversations.drain/2` cierra la admisión local de forma compartida
entre el gestor, la activación y los Servers. La partición comprueba la
valla antes de iniciar un dueño. Los dueños esperan la frontera del turno,
confirman la cancelación de la cola y salen. El gestor devuelve `:ok` tras
recibir los acuses y observar las salidas. Si se agota la espera del
llamante, el drenaje continúa. Un checkpoint sin acuse o un claim aún
abierto queda para la recuperación de C7.

Con `registry: :global`, o un adaptador `{módulo, opts}` de
`ExAgent.Conversations.Registry`, el nombre del dueño vale en todo el clúster
conectado y `ensure/3` arranca el dueño en el nodo que llama. El registro es
best effort y el Store arbitra: un registro de ámbito `:cluster` exige una
continuación durable sobre un Store atómico y durable, así que en una partición
cada lado puede activar la conversación, pero cada turno lo confirma como mucho
un dueño y el otro recibe `:superseded` antes de cualquier IO de modelo o tool.
Al sanar, la resolución de `:global` conserva el dueño del nodo de nombre menor,
sin IO de Store, y avisa al otro con `{:exagent_conversation_superseded, kept}`
en lugar de matarlo: termina el run en curso, cuyos efectos pueden haber
ocurrido, cancela su cola sin arrancarla y para con `{:shutdown, :superseded}`.

Runtime v1 enumera Server, Session y Jobs por nodo, kind y namespace. El detalle
consulta memoria y proyecta antes del salto de nodo. Solo `pending/2` consulta
el Store. El host autoriza al operador y controla cualquier MFA de redacción.
Los estados de Server, Session y Jobs derivan `Inspect` solo con ids y estado:
los informes de caída de OTP 27+ imprimen los argumentos del stacktrace, que
`format_status/1` no filtra. Una llamada desconocida responde
`{:error, :unsupported_request}` (Session: `{:error, :invalid_command}`).
El estado interno de ExecutionScope también limita `Inspect`. Los
resúmenes de OTP omiten las claves de metadatos de Server y Session, y
los workers que manejan contenido omiten estado privado, mensaje, log y
motivo en su proyección. La inspección directa del proceso, las trazas
de callbacks del host y los diagnósticos de dependencias requieren los
controles de acceso del operador.
Las páginas de eventos reutilizan el buffer acotado; Session lo activa bajo demanda
en el arranque. Las claves nuevas de los mapas v1 son aditivas.

La página de LiveDashboard usa la exportación tipada sin contenido para los
eventos y reserva el redactor del host para los argumentos de pendientes.
La sesión firmada lleva el nombre con el que la LiveView resuelve sus opciones
en el servidor. El inventario de procesos vivos usa `Runtime.list/1` y las
pestañas de Store revalidan la autorización antes de cada lectura. Al revocar
un namespace se limpian sus filas y cursores. Cada cursor queda ligado al
Store resuelto y al namespace. Conversaciones guardadas lee solo el ID lógico,
la revisión y la fecha con `Store.list_agent_headers/2`. Continuaciones muestra
los estados `:executing` y `:uncertain` del Store. El refresco comparte un
plazo monotónico de un segundo y marca los resúmenes pendientes como
desconocidos. Los totales de tokens conservan la calidad por fuente.

El inspector candidato puede bifurcar un turno guardado mediante
`Conversations.fork/3` y capturar un run C7 asentado con
`Eval.Capture.from_run/3`. El host habilita y autoriza cada acción. El
servidor conserva la selección ligada al Store, la revisión y el turno.
La captura lee el diagnóstico autorizado y requiere su propio redactor.
El inspector ofrece la captura para ejecuciones C7 raíz sin hijos con los
efectos confirmados. La bifurcación comprueba el corte dentro del Store,
incluidos los efectos de los hijos.
La vista del historial sigue apagada por defecto.

**Responsabilidad.** Dar dueño supervisado a una conversación (`Server`) y a una
coordinación entre participantes (`Session`), con admisión acotada, checkpoint
opcional y avisos versionados por PubSub. La observabilidad técnica (`:telemetry` y
OpenTelemetry opt-in) va en paralelo a los eventos y no los sustituye.

**Módulos.**
- `ExAgent.Server`: GenServer dueño de historia, modelo, uso acumulado y cola volátil. Los runs se ejecutan en tareas propias.
- La API y los callbacks de `Server` conservan un solo punto de entrada.
  Bajo `Server`, `Lifecycle` gestiona al dueño, `Request` valida y prepara
  peticiones, `Queue` admite y despacha turnos y `Turn` asienta el resultado
  del worker. `EventStream` publica los eventos y mantiene el replay,
  el borrador y los lectores. `Persistence` gestiona snapshots y
  coordina con `ContinuationOps` y `Cancellation` para las operaciones C7.
- `ExAgent.Server.Snapshot`: checkpoint JSON v4 de la conversación, con lectores v1–v3.
  `output_guarded` guarda la política de presentación. Restaurar un historial
  protegido o sin política registrada mantiene oculta la respuesta bruta
  incluso si cambia la definición. `accepted_rows` guarda opcionalmente pares
  ordenados de posición y texto aceptado en el mismo checkpoint. Un C7 raíz
  directo deriva la protección de su definición y confirma el valor en `finish`.
  Reset limpia la política anterior y sus filas. Una política explícitamente abierta
  conserva la vista de texto cuando la definición activa también es abierta.
- `ExAgent.Session`: único escritor de `shared_state` y del roster. El orden de turnos lo delega en un `TurnPolicy`.
- `Session.Participant`, `Session.TurnPolicy` (+ RoundRobin, Initiative, SupervisorPolicy), `Session.SharedState`
  (handle en `deps` para proponer cambios), `Session.StateCodec`, `Session.Snapshot` (v2; v3 con bindings).
- Los Stores propios implementan los callbacks de snapshot y codifican con
  `Server.Snapshot` o `Session.Snapshot`. Usan `serialize/1`,
  `deserialize/1` y `validate/2`. La construcción y restauración del estado
  del dueño de Session son internas.
- Internos: `Session.Continuations`, `Session.PolicyCodec`, `RuntimeCheckpoint`, `RuntimeIdentity`, `RunEvent`.
- `ExAgent.AgentSupervisor`: DynamicSupervisor global de Servers (`max_restarts: 100/5s`).
- `ExAgent.Event` (sobre v2), `ExAgent.PubSub` (behaviour + None/Local/Phoenix), `ExAgent.Telemetry`.
- `Observability.OpenTelemetry`, `BoundedProcessor`, `Observability.ReqLLM` (+ `Maintenance`, `Metrics`).

**Contrato público.**
- *Server: arranque.* Claves `agent agent_id name store pubsub namespace metadata max_pending(8)
  max_input_bytes(1MiB) max_pending_bytes(8MiB) max_history_bytes(8MiB) continuation observability
  event_buffer([max_events: 1024, max_bytes: 512KiB] | false)`.
  Una clave desconocida o duplicada, o un valor inválido, lanza `ArgumentError` en el llamante antes de crear
  el proceso; el mensaje nombra la clave y nunca el valor.
  Límites de bytes: enteros entre 1 y 64MiB, medidos con `:erlang.external_size`.
  El run recibe el menor límite de historia entre Server y agente. La historia
  inicial con el prompt usa la frontera `:input`. La retención de nuevos
  mensajes usa `:history` en `:retention_limit_exceeded`.
  Con Store, `metadata` debe ser un objeto JSON. Solo `not_found` del Store abre una conversación nueva;
  `{:error, {:restore_failed, r}}` queda para fallos al cargar, decodificar o validar lo guardado.
  `continuation` es la configuración de agente sin `:store` ni `:id` (los pone el Server).
  `child_spec/1` fija `agent_id` en la
  especificación (`restart: :transient`), así que un reinicio OTP conserva la identidad y genera `emitter_id` nuevo.
- *Server: peticiones.* Base `deps model_settings stream_text tool_call_deltas child_events estimate_cost deadline
  max_concurrent_requests max_concurrent_tools permissions approve observability trace_context usage_limits`. `chat/3` añade
  `message_history timeout request_id`. `send_message/3` y `steer/3` añaden
  `message_history timeout request_id idempotency_key`. Solo `send_message/3` admite `queue: false`.
  `resume(server, reference, opts)` acepta la base y `timeout`.
  El límite por turno se cruza con el de la definición y el del frame al
  reanudar. El host puede reservar el saldo del tenant antes de admitir.
  C7 usa `decide/4` para la aprobación. Una opción ajena a la función lanza `ArgumentError` en el llamante.
  - `chat/3` espera el resultado (`:timeout`, `:infinity` por defecto).
    Devuelve `{:error, :busy}` si hay un run activo.
  - `send_message/3` y `steer/3` (frente de la cola) devuelven
    `{:ok, %{status: :admitted, run_id: run_id, request_id: request_id}}`.
    Su `:timeout` (5 s por defecto) sale antes de admitir y queda fuera de
    la huella. El `:deadline` sigue gobernando la ejecución.
    Con `queue: false`, `send_message/3` exige el mismo estado que `chat/3`.
    En la cola, los límites `max_pending` o `max_pending_bytes` dan `:queue_full`.
    El texto provisional llega como `:text_delta` con `stream_text: true`.
  - Rechazos previos a la admisión: `:invalid_prompt`, `{:invalid_prompt_part, i}`, `:invalid_request_id`
    (UTF-8 de 1–512 bytes; `nil` o `false` generan uno), `{:input_too_large | :history_too_large, %{bytes, limit}}`.
  - Al desencolar se revalidan entrada e historia: un fallo produce un terminal `:run_failed` sin request al modelo.
  - `idempotency_key: {caducidad_utc_ms, id_cliente}` conserva la admisión
    asíncrona para `Server.receipt/2` y los reintentos de la misma entrada y modo.
    `Server.encode_admission_key/1` y `decode_admission_key/1` dan una forma
    URL-safe para clientes HTTP con la caducidad intacta.
    El host guarda la clave y la entrada. Conserva el `request_id` si lo aporta.
    Tras un acuse perdido correlaciona el turno con los IDs del recibo.
    C7 reclama el recibo en el Store del ámbito. Solo el ganador del alta
    puede encolar o iniciar el run. Si el dueño cae tras confirmar el
    recibo y antes de crear el registro C7, el nuevo dueño conserva
    el recibo y no inicia la petición al leerlo. Una lectura sin registro
    C7 también es compatible con un alta en curso. Los eventos de cola y cancelación
    incluyen el ID reservado en `run_id` y `root_run_id`.
  - `Server.turns/2` proyecta el turno activo o pausado y la cola con sus
    IDs, clave de admisión si se conoce y estado. El dueño lee hasta
    `:max_pending` más un turno sin abrir el Store. La cola es local.
    `:cancellation_unconfirmed` identifica el turno en cola cercado.
  - Un Store de snapshots restaura la historia. El dueño anterior conserva
    sus propios recibos hasta que termina. Una consulta sin recibo local
    devuelve `:receipt_not_durable`. Conciliar la entrega antes de reenviar
    tras la pérdida del dueño. C7 con el Store atómico conservado sí ofrece
    deduplicación tras el reinicio y devuelve `:not_found` si falta la clave.
  - La conversación comparte hasta 256 recibos vigentes entre chat y avisos
    de Jobs. El host puede reducir `:max_admission_receipts`. Las claves nuevas
    de chat duran 15 minutos por defecto. `Server.new_admission_key/1` recibe un
    TTL entero en milisegundos. Jobs conserva sus vencimientos.
    `:receipt_limit` rechaza altas nuevas. El reenvío comprueba `:max_input_bytes`
    antes de consultar el recibo. Las opciones y el ID cuentan en ese límite.
    `Server.receipt/3` lee el acuse sin reenviar la entrada y acepta
    `timeout:` (5 s por defecto). Una consulta sin respuesta devuelve
    `:unavailable`.
  - Un alta nueva admite caducidades hasta 4.381.367.295 ms por delante del
    reloj de admisión (el del Store si hay C7). Una caducidad posterior devuelve
    `:idempotency_expiry_out_of_range`. El máximo cubre el día adicional al
    vencimiento del ID durable que usa el aviso de Jobs. Los recibos vigentes ya
    escritos se leen con su caducidad original. Un alta y una observación de
    `:idempotency_expired` avanzan la marca de reloj y podan recibos expirados
    de forma atómica. Un retroceso del reloj conserva el vencimiento observado.

- *Server: controles.* `abort/2` cancela el trabajo actual (con continuación, también la pendiente).
  `abort_run/3` apunta al `run_id` de un turno en cola, activo o pausado en C7.
  Sin un turno cancelable para ese ID, devuelve `:run_not_active`.
  También `set_model/3`, `reset/2`, `checkpoint/2`
  (reintenta solo el guardado: `:ok | {:error, %CheckpointError{}} | {:error, :busy}`), `pending/1`,
  `decide/4`, `supply_result/4` y

  `resume/2` con referencia v1 de la decisión. Requieren `continuation:` y pueden
  devolver `:continuation_not_configured`, `:continuation_conflict` o
  `{:continuation_not_ready, state}`.
  Los controles de IO aceptan solo `:timeout` (5 s; `:infinity` en `checkpoint/2`); `resume/2` nunca
  sobrescribe el `request_id` del run.

  `resume/3` (requieren `continuation:`; `:continuation_not_configured`, `{:continuation_not_ready, state}`).
  Los controles de IO aceptan solo `:timeout` (5 s, `:infinity` en `checkpoint/2`).
  `resume/3` conserva el `request_id` del run.

  Las lecturas de Server y Session devuelven `{:ok, valor}` y aceptan `timeout:`
  (5 s). Ausencia, caída o plazo devuelven `{:error, :unavailable}`. Las consultas
  de continuación y cursor mantienen los errores de dominio.
- *Server: estados.* `:idle → :running → :idle | :paused | :blocked`; `:reset_required` solo tras restaurar
  un batch abierto. Con `:paused`, `:blocked` o `:reset_required`, `chat` y `set_model` devuelven
  `{:error, :continuation_pending}` y la cola no avanza; `reset` también en `:paused` y `:blocked`.
  Un turno pausado o reanudado que se cancela pasa a `:idle` si sus efectos están resueltos o
  a `:blocked` mientras necesitan conciliación. `:reset_required` exige
  `reset/2`. La tabla está en el moduledoc y en la guía de runtime.
- *Chat.* Una vista o un snapshot de SSE conserva el run y el diagnóstico
  público del último turno fallido durante la vida del dueño. La vista usa
  `:failed` si el dueño está ocioso y limpia ese estado al iniciar otro turno.
  Las filas del prompt proceden del historial que confirma el dueño.
  AI SDK 7 aísla su borrador en un step para reemplazarlo con `reset-step`
  y asigna el cursor de evento a cada parte transitoria de narración.
  Las dos respuestas SSE deshabilitan buffering en nginx.
- *Persistencia.* `health.persistence` y `payload.persistence` tienen una sola forma en Server y Session:
  `%{mode: :disabled | :snapshot | :atomic, status: :confirmed | :unconfirmed, revision, error}`. La operación
  cuyo guardado falla devuelve `{:error, %CheckpointError{}}`. `:checkpoint_pending`
  bloquea mutaciones hasta que `checkpoint/2` confirma. Se puede retirar un turno de la cola local por recibo.
  Al reanudar C7, el dueño puede adoptar una revisión posterior `:ready`
  del mismo run si el diario acredita que el intento del Writer pendiente
  perdió su fence. Esta excepción usa la referencia exacta y el snapshot
  confirmado. `reset` y `abort` conservan su reintento de checkpoint.
- *Retornos sin acuse.* Cuando la llamada sale sin respuesta, Server, Session, Jobs, `BoundedProcessor.shutdown/2`
  y `Maintenance.stats/0` devuelven una tupla en vez de propagar el exit de OTP:
  `:unavailable` (no había proceso con ese pid o nombre: no se envió), `{:delivery_unconfirmed, request_id}`
  (admisión sin acuse de send_message/steer, incluido el Store, o `Jobs.submit`) o
  `:result_unconfirmed` (el efecto pudo ocurrir: chat, resume, decide, controles, mutaciones de Session,
  `Jobs.cancel` y `shutdown/2`). Las lecturas de Jobs devuelven `:unavailable` para cualquier exit.
  `attach/2` y `detach/2` siguen la misma regla. La pérdida de acuse tras resolver un propietario vivo
  incluye una salida posterior `:noproc`. Solo el Server de conversación garantiza que las paradas
  ordenadas han respondido a todas las solicitudes leídas. Una activación expirada en `ensure/3`
  puede completarse más tarde. Con `call/4`, el callback aún sin invocar recibe `:unavailable`.
  `Tool.unconfirmed_error?/1` convierte estas formas en `:unknown` dentro de una tool.
- *Session.* Claves `name policy participants session_id namespace shared_state shared_state_codec
  observability pubsub metadata continuations store`.
  - Políticas: `:round_robin`, `{:initiative, order: …}`, `{:supervisor, …}`, `{mod, opts}`.
  - Mutaciones (`join leave start take_turn update_state end_turn handoff pause resume close`; también
    `complete_turn` y `reconcile_turn` con bindings): cada una calcula una transición completa, la guarda
    una vez y después emite sus eventos. Todas aceptan `opts` final con solo `:timeout` (5 s; `:infinity`
    en `checkpoint`, `complete_turn` y `reconcile_turn`).
  - Estados: `:created → :running ⇄ :paused → :done | :closed`. Con `:done` el proceso sigue vivo.
    `start/2` con roster vacío devuelve `:no_participants` sin transición; si la política no da turno, `{:ok, :done}`.
  - Errores, cada uno con un significado: `:not_a_participant` (ID fuera del roster), `:not_your_turn`
    (miembro sin turno), `:continuation_pending` (binding pendiente; `health.continuation_blocked` da
    participante y motivo), `:checkpoint_pending`, `:paused`, `{:not_running, s}`, `{:not_paused, s}`,
    `{:already_started, s}`, `:no_participants`, `:invalid_participants`, `:participant_kind_mismatch`,
    `{:policy_exception, mod}`, `{:change_exception, mod}`, `:invalid_policy_return`,
    `:continuation_binding_retained`.
  - `child_spec/1` usa `{:exagent_session, session_id}` (genera el ID una vez) y `restart: :transient`.
  - Con Store, los IDs de participante son enteros o UTF-8; sin Store, cualquier término no nulo.
  - Al restaurar manda el roster guardado: la plantilla del host solo reanexa refs y metadata.
- *Event v2 (K5).* Campos `version(2) id seq emitter_id type source occurred_at run_id parent_run_id
  root_run_id request_id agent_id session_id participant_id namespace payload metadata`. El linaje es el
  del run al que pertenece el evento (un run de Server es raíz; `nil` fuera de un run). Se entrega como
  `{:exagent_event, %Event{}}`. `seq` es monótono por `emitter_id` y no persiste; Session usa el mismo sobre.
  Catálogo por fuente:
  - `:run`: los elementos del stream tipado (§4) con `Event.payload/2`, una cláusula por tipo (`run_started`
    añade el `prompt` del run que arranca el Server; `model_response` es `Message.to_json/1` de la respuesta
    efectiva; `tool_call_finished` sin `success`; `tool_data` con `data` como contenido y, si es
    `transient`, fuera del buffer de `events_since/2`), y los terminales `run_finished run_paused run_failed`.
    Un elemento `{:child, linaje, elemento}` se publica como un Event del tipo del elemento con el linaje
    del hijo en el sobre.
  - `:server`: `server_request_queued` (run reservado, `payload.position` `:front`/`:back`),
    `server_request_cancelled` y `approval_decided`.
  - `:session`: `session_started session_paused session_resumed session_done session_closed participant_joined
    participant_left session_turn_changed shared_state_updated`.

  Los terminales llevan `Event.result_payload/1` o `error_payload/1` y `payload.persistence`.
  La proyección estructurada respeta los encoders Jason declarados, incluidos los
  de los embeds. Cuando falta un encoder Ecto, usa los campos y tipos del dump
  embebido. Acota los bytes JSON de ambas vías antes de convertir la salida.
  Un fallo deja `%{serialization_error: true}` en `output`. El terminal exitoso
  publica la vía efectiva en `output_mode`. Si eligió una tool de salida,
  `output_name` lleva el nombre validado de la rama, también en
  `strip_content/1`. `result_payload/1` conserva `new_messages`.
  La historia completa se lee con `history/1`.
  - Contenido: los Events viven dentro de la frontera de confianza de la aplicación y llevan contenido
    completo (prompt, deltas, respuestas, args, resultados y outputs). `Event.strip_content/1` lo pone a
    `nil` según la columna de contenido del catálogo, una cláusula por tipo; un tipo desconocido pierde
    todo el payload. `error_payload/1` lleva `reason` (proyección de UI, conserva strings) y `diagnostic`
    (`ErrorProjection.diagnostic/1`); `strip_content/1` sustituye cada `reason` de error (raíz, outcome
    anidado y `persistence.error`) por su `diagnostic`. La proyección vacía la metadata libre
    del sobre en todos los tipos. `metadata_keys:` permite seleccionar claves exactas de primer
    nivel (átomos o strings) e incluye el valor entero de cada clave. `Runtime.info/2` aplica
    esa proyección por defecto y ofrece un redactor explícito propio.
  - Backlog. `Event.cursor/1` (`"emitter_id:seq"`) y `Event.after?/2`. El Server guarda los últimos eventos
    en `event_buffer` con límites de cuenta y `external_size`. Un evento mayor que
    `max_bytes` vacía el buffer y avanza el piso. La lectura busca el siguiente
    número de secuencia incluso si hay huecos por eventos transitorios.
    `events_since/3` devuelve `{:ok, %{items: events, cursor: cursor}}`, o
    `{:error, {:cursor_expired, actual}}` si el cursor es de otro emisor, adelantado o más viejo que el
    buffer. La entrega al buffer y a PubSub es síncrona dentro del callback del Server.
  - Demanda. `Server.attach/3` admite `delivery: :demand` con buffer activo.
    El dueño monitoriza al lector y envía un solo `{:exagent_events_ready, pid, ref}`
    pendiente. El lector lee con `notice: ref` y acusa tras aplicar el cursor
    con `ack_events/4`. Puede repetir ese acuse. Una lectura expirada deja
    pendiente el mismo aviso. `limit:` y `max_bytes:` acotan el lote de demanda.
    Por defecto son 64 eventos y 256 KiB ETF. Un evento demasiado grande
    informa su tamaño. El hueco se recupera con `history_page/2`, `pending/1`
    y el recibo de admisión si corresponde. La página incluye
    un borrador raíz optativo en curso de hasta 1 MiB, mientras vive el dueño
    y permite texto provisional. Las partes `JobNotice` se leen en `:chat`.
    El transcript y el estado del dueño no restituyen un terminal expulsado.
    Para consultar cada solicitud, el host guarda el resultado observado por
    ámbito, conversación y `request_id`.
- *Topics.* Con namespace nil: `"exagent:agent:<id>"` y `"exagent:session:<id>"`. Con namespace:
  `"exagent:<kind>:exagent.scope.v1:" <> b64url(JSON [ns, kind, id])`. Construirlos con `Event.agent_topic/2` y `session_topic/2`.
- *PubSub.* El behaviour exige `broadcast/3` y `subscribe/2`; `unsubscribe/2` es opcional. Un fallo del callback
  devuelve `{:pubsub_broadcast_failed, mod}` o `{:pubsub_subscription_unconfirmed, op, mod}`, sin exit.
- *Telemetry* (nunca lleva contenido; tabla en el moduledoc de `ExAgent.Telemetry`).
  - `metrics/0` existe al compilar con `Telemetry.Metrics`: duraciones por intento,
    petición y tool, peticiones, errores por categoría y sumas por dimensión de tokens,
    calidad y cobertura. Los eventos `output.partial` cuentan previews por modo.
    El Event v2 `output_partial` clasifica `output` como contenido. Ecto castea
    los campos y JSV comprueba los mapas parciales sin `required`, con límites por petición. `Capability.after_run/2` observa una vez
    el terminal de cada intento cerrado, en orden inverso, también al pausar.
    Cada observador dispone de un proceso monitorizado y 250 ms. El guardián
    del stream recibe el parcial admitido antes de la telemetría de inicio.
    El límite de la preview cubre el struct y el payload JSON ya proyectado.
  - `[:exagent, :run, :start|:stop|:exception]` con `telemetry_span_context` opaco por intento y linaje
    `run_id root_run_id parent_run_id attempt_id`, sin `prompt`.
    `:stop` cubre `:succeeded` y `:paused`; su duración es la del intento, y el uso y los pasos son acumulados.
    `metadata.usage.details` exporta los contadores numéricos conocidos con claves de cadena,
    como `"cached_tokens"`. Una clave ausente indica un valor desconocido.
    El `reason` de `:exception` es el diagnóstico acotado.
    Los contadores etiquetan tipos públicos de Store, cuota y traspaso por
    separado. Motivos propios del host comparten `"other"`.
    `Telemetry.execute/3` es interno.
  - `[:exagent, :model, :request, :start|:stop|:exception]`, uno por petición admitida (§4); las medidas de
    tokens solo aparecen si el proveedor las informó. Un terminal incompleto del proveedor
    (`{:incomplete_response, f}`) es `:stop` con `finish_reason` y sus tokens, con cualquier modelo.

  - `[:exagent, :model, :attempt, :start|:stop]`, uno por despacho de hoja
    o reintento. Comparte la frontera del atributo `exagent.attempt.dispatched`.
    El ID de petición agrupa los despachos y `telemetry_span_context` liga
    el par de cada intento con `exagent.attempt.id` del span. La operación,
    el modelo y el proveedor nombran la hoja elegida. `conversation_compacted`
    es true si se acreditó una proyección compactada. El stop lleva resultado,
    duración y uso cualificado.
    Los subtotales llevan cobertura parcial. Un intento sin evidencia omite
    las dimensiones de uso. El replay queda en la petición lógica.
    El TestModel y la grabación tienen procedencia explícita.
    El intento prepara su mapa de metadata antes de admitir el despacho.
    El span de una hoja de Fallback es propio del intento. Una petición
    directa instrumenta el despacho en su span y cierra el span al completar
    la petición lógica. Los atributos de traza se preparan al configurar OTel.
    Las series fijas de intento usan sus propios eventos con etiquetas cerradas.

  - Run y petición lógica incluyen el `:namespace` del host, hasta 512 bytes
    UTF-8. La dimensión queda fuera de las etiquetas de métricas de serie fija.

  - `[:exagent, :compaction, :stop]` (`agent run_id step compactor status error`).
  - `[:exagent, :tool, :stop]` (`run_id call_ref status success duration_measured`), `[:exagent, :model, :retry]` (Fallback),
  - `[:exagent, :rate_limiter, :wait | :reject | :cooldown]` (clave configurada y espera conocida en milisegundos),
    `[:exagent, :job, :start|:stop]`, `[:exagent, :judge, :verdict]` y `[:exagent, :memory, :command]`.
  - `[:exagent, :observability, :processor|:failure|:content_dropped]`.
  - `system_time` es Unix nativo; `duration` es monotónica nativa.
- *OpenTelemetry (adaptador estable, opt-in).* `OpenTelemetry.new(content:, redact:, max_content_bytes: 4096,
  max_content_input_bytes: 65536, tracer:, metrics: false)` en la definición, el run,
  el Server o la Session (`false` lo desactiva).
  - Perfil `exagent.gen_ai.v3`, fijado a la etiqueta v0.1.0. Publica
    `d0e74ba6c48bcc4ded473b1828a8212f06b23753` en `exagent.gen_ai.revision`.
    Flow y Composition usan `invoke_workflow {id}` y `gen_ai.agent.name`.
    Una hoja usa `invoke_agent {agent}`. El tool usa `execute_tool {tool}`
    y une la ejecución con Event mediante `exagent.call_ref`.
    `chat {model}` lleva `gen_ai.conversation.compacted=true` al despachar
    una proyección con compactación acreditada. `exagent.compaction` mide el
    compactor. Delegación y checkpoint mantienen su span de diagnóstico.
    Memory traza las operaciones de tool y preload y su conteo disponible.
    Plan traza la actualización explícita del checklist debajo de su tool.
  - Atributos `exagent.<id>` (etiquetas de 256 bytes como máximo), `exagent.status` (incluye `paused`) y `exagent.continuation.*`.
  - `gen_ai.usage.*` (incluido `usage.reasoning.output_tokens`) va solo en el span de request y solo para
    dimensiones informadas; `exagent.usage.*` en el run es inclusivo del árbol. `gen_ai.usage.input_tokens`
    exige semántica de input conocida (en Anthropic suma la cache leída y escrita informadas);
    `gen_ai.response.id` solo lo pone el bridge de ReqLLM.
  - `service_tier: true` habilita `gen_ai.response.service_tier` en el span
    cliente cuando el proveedor devuelve el nivel. El atributo de la
    convención en desarrollo es optativo mientras el perfil use v0.1.0.
  - En Fallback y replay, `exagent.model_request` conserva los totales lógicos.
    La hoja observada tiene un `chat {model}` hijo. El booleano
    `exagent.attempt.dispatched` pasa a true justo antes del callback.
    Se comprueba el plazo tras el redactor. El conteo usa los hijos con
    true. Sus atributos recogen la identidad, el uso y la calidad propios.
    El bridge enriquece el span de la hoja.
  - Contenido opt-in con `content: true` y `redact`. El SDK de Erlang no
    admite los atributos anidados que exige v0.1.0. Los campos conservan su
    forma de entrada al redactor y se exportan como JSON bajo
    `exagent.content.*`. Un campo fuera del esquema o límite se descarta
    entero. Un retorno vetado conserva `exagent.tool.content_withheld` y el
    estado del efecto. Su contenido queda fuera del redactor.
  - `metrics: [models: ..., agents: ..., tools: ...]` activa histogramas
    nativos con listas de hasta 32 nombres. La duración por intento observa
    el intervalo de Telemetry. Los histogramas de input y output contienen
    solo totales disponibles. Agentes y workflows comparten
    `gen_ai.invoke_agent.duration`. Los tools usan `gen_ai.execute_tool.duration`.
  - `capture_context/0` y `with_context/2` sirven para fronteras de proceso de la aplicación.
- *BoundedProcessor.* Processor del SDK, propiedad de la aplicación. Opciones `name exporter max_queue_size(≤65536)
  max_export_batch_size scheduled_delay_ms exporting_timeout_ms shutdown_timeout_ms(≤4000)
  max_exporter_restarts(:infinity) resource`.
  - El host dimensiona los slots según los spans terminados durante una
    ráfaga y los ya retenidos. Cada intento físico de Fallback suma un span cliente.
  - `stats/1` da contadores numéricos; `force_flush/1` no es ACK; `shutdown/2` descarta lo pendiente.
- *ReqLLM bridge.* `Observability.ReqLLM.attach(content:, langfuse:, metrics: [models: […≤32]])`.

  - El meter `:exagent_req_llm` publica los histogramas `gen_ai.client.*`
    desde ReqLLM. Las series `exagent.model.request.*` y `exagent.model.attempt.*`
    miden sus propias fronteras. Cada total se consulta por separado.
    Ambas acotan `model` a 256 bytes y usan `"other"` para valores inválidos.

  - El meter `:exagent_req_llm` traduce histogramas stock de inferencia y
    embeddings. Los tiempos de stream complementan los intentos con métricas
    nativas. Cada intento tiene un productor de duración y tokens.
    Solo el histograma de tiempo al primer chunk tiene equivalente directo
    en la etiqueta. El promedio por token usa un nombre propio.

  - Si ya hay otro bridge activo, devuelve `{:error, :conflicting_req_llm_bridge}`. En la petición, el error es
    `{:observability_conflict, :req_llm_bridge}` y llega antes del IO.
  - `Maintenance` es un hijo opcional que poda el ETS del bridge. Requiere
    `:ttl_ms` y `:interval_ms` y admite `:name` como átomo local. El proceso
    usa el nombre del módulo por defecto. La configuración inválida lanza
    `ArgumentError` antes del arranque.

**Invariantes y guards.**
- Un recibo reconoce la admisión de un run o acredita su cancelación en cola.
  La cola es volátil. Tras un reinicio, un recibo C7 todavía admitido puede
  requerir conciliación.
- Ante un exit, Server y Session devuelven una tupla, nunca el exit de OTP. El exit llevaba el prompt, las deps o el modelo al llamante y daba una señal falsa cuando el turno ya se había completado.
- No hay replay: restaurar recupera datos confirmados y nunca repite tools, cola ni callbacks. `checkpoint/2` reintenta solo el guardado. Un efecto externo no se deshace.
- Un éxito con Store sigue a un checkpoint confirmado. Si el guardado falla, el estado nuevo se queda en memoria y las mutaciones se bloquean; no se vuelve a ejecutar la función de cambio.
- `abort_run/3` compara el `run_id` dentro del callback del GenServer.
  Si el turno sigue en cola y su clave está vigente, confirma el recibo
  por CAS antes de liberar sus bytes y emitir `:server_request_cancelled`
  con `:cancelled_before_start`. Si la escritura queda incierta, coteja el
  recibo y retiene el turno fuera del despacho. El drenaje puede avanzar
  otros turnos. Si el arranque ya ganó, el comando apunta al mismo run.
- Los eventos raíz de cancelación comparten `payload.status` y conservan
  los IDs del run y de la petición. Para una cancelación confirmada, el
  dueño original y el restaurado proyectan los contadores y la cobertura
  del frame del mismo run en `payload.partial`. C7 publica estado y revisión
  confirmados antes de drenar. El estado `:uncertain` requiere conciliación.
  Eval Online requiere estado terminal y persistencia confirmada.
- La parada ordenada confirma tanto la salida del dueño como sus
  cancelaciones en cola con claves vigentes. Un CAS sin confirmar emite
  una cancelación local con persistencia incierta. La consulta por clave
  sigue disponible al reabrir.
- El abort con continuación espera a que el writer esté quieto antes de tocar el Store y usa la barrera `create_cancelled`/`fence_admission` sobre la misma fila. Matar al writer no cancela un commit ya enviado.
- Las tareas de Server usan `brutal_kill` y un guardián que mata al worker si muere el dueño, incluso por `:kill`. Así una tarea que atrapa `:shutdown` no bloquea el supervisor compartido.
- La identidad lógica viene de la especificación y la autoridad del namespace la aporta el host; nunca se toma de metadata, del LLM ni del snapshot. Los IDs con el prefijo `exagent.scope.v1:` quedan reservados cuando no hay namespace.
- Los bytes guardados nunca eligen módulos: la política, el códec y la plantilla los suministra el host, y `decode` se ejecuta después de validar la estructura, el roster y los bindings.
- Un terminal sintetizado tras un abort o la pérdida del worker usa el último progreso marcado como `usage_status: :partial`, con coste desconocido. Así el retorno, el Event y la traza expresan la misma incertidumbre.
- PubSub es de mejor esfuerzo: un fallo del bus se registra como warning y nunca interrumpe una transición ya confirmada. Una suscripción sin confirmar no se repite sola, para no duplicar entregas.
- El contexto OTel se mantiene en memoria. Con `link_continuations: true`,
  C7 guarda solo los dos IDs del span de la pausa. La reanudación conserva
  su propio contexto padre y crea el enlace al abrir el span. Se registra
  un span por intento. El contenido exige un redactor para activarse.
  El bootstrap del processor debe excluir secretos porque OTP guarda sus argumentos.
- BoundedProcessor descarta sin reintentar y acota spans (no bytes). `exported` solo significa que el callback del exporter tuvo éxito, no que el destino los recibiera.

**Decisiones vigentes.**
- Event y `:telemetry` son contratos distintos: el primero sirve a la UI y es serializable; el segundo, a métricas y trazas. Mezclarlos acoplaba privacidad y latencia.
- La cola acota entradas y bytes (`external_size`) y revalida al desencolar. El historial canónico nunca se trunca, porque contar solo entradas dejaba retener prompts arbitrarios.
- `request_id` del host (1–512 bytes) para correlacionar eventos tras perder un acuse. El mismo formato sirve al registro de continuación.
- Identidad `{namespace, kind, id}` codificada en la clave de Store y en el topic: dos tenants con el mismo ID colisionaban.
- `emitter_id` cambia en cada encarnación y `seq` es local a él; el cursor de `events_since/2` solo cubre el buffer de esa encarnación, no es un log durable.
- El stream one-shot y la publicación del Server son síncronos (K5). La
  entrega por demanda del Server deja un aviso por lector y comparte el mismo buffer.
- Server y Session guardan los primeros 32 eventos retenidos en una lista
  por secuencia descendente. Conservan el tamaño ETF y un binario propio
  por evento. Al superar el umbral tras la expulsión, construyen el árbol
  ordenado. La búsqueda salta al primer evento posterior al cursor aunque
  haya huecos.
- Session persiste un checkpoint por transición completa; un cambio de turno nombra a quien recibe el turno y `shared_state_updated` a quien escribe.
- En Session, las políticas integradas comparan IDs con igualdad exacta (como claves de mapa) y validan los roles al iniciarse con la misma regla que al restaurar.
- La metadata se proyecta a JSON una sola vez al arrancar con Store: así no se confirman snapshots que el reinicio rechazaría.
- `:run_paused` es el terminal del intento, no un éxito. El span se cierra con `paused` y la reanudación abre otro intento con el mismo `run_id`.
- Un único productor de spans para la generación (`Observability.ReqLLM.attach/1`); activar dos bridges duplicaba tokens.
- BoundedProcessor propio por los huecos del BSP del SDK 1.7 (sin cota dura ni contadores). Se retira si upstream ofrece equivalentes.
- El tracer por defecto se resuelve en vivo en cada span: un tracer en caché sobrevivía al reinicio del SDK.
- `max_exporter_restarts` acota la recreación de exporters y `Maintenance` poda el bridge de forma explícita; nada se instala oculto.

**Límites conocidos.**
- El replay de eventos se limita al buffer acotado de la encarnación del Server (`events_since/2`); Session no tiene buffer ni log durable (3.x). No hay replay de la cola ni una API para listar o cancelar una petición encolada concreta.
- La evidencia de aceptación se acota a `max_history_bytes` de texto UTF-8.
  Al alcanzar el límite se descartan primero las filas más antiguas. Una
  expulsión o confirmación tardía que cambia una fila previa caduca el cursor.
  La vista protegida oculta las respuestas importadas o sin evidencia.
- Un Store síncrono puede agotar la espera de los controles (`:timeout`, 5 s por defecto) mientras la operación termina.
- Las cotas de bytes se miden tras materializar el término del llamante.
  La cota de avisos de demanda cubre ese canal. PubSub directo puede acumular
  eventos completos en el buzón de sus lectores.
- `seq` y `emitter_id` no autentican ni ordenan entre reinicios.
- OTel no exporta `namespace`.
- El HTTP nativo del exporter retiene perfiles y sockets (hay receta de VM aislada); `partial_success` se ignora.
- El tracking ETS de ReqLLM necesita poda explícita.
- Las métricas dependen de la API experimental 0.6.

## 8. Persistencia y continuaciones (C7: aprobación y continuación persistidas)

El Server conserva la identidad del registro, la revisión y el digest del
snapshot confirmado. El Writer los comprueba antes de abrir o reanudar y el
CAS protege la ventana hasta la escritura. La administración que solo cambia
la revisión del registro conserva la valla. Si el snapshot solo avanzó por el
intento propio del Server (mismo registro, run y `attempt_id`, porque el worker
murió sin informar), el Server adopta el registro en lugar de declararse
superado. Un Server en espera (paused, blocked o reset_required) con turnos en
cola relee la valla cada `idle_timeout`; sin temporizador la lee al admitir un
turno, de modo que nunca acepta un turno que no podrá arrancar. En modo
snapshot, ETS y Postgres comprueban la revisión al guardar tanto Server como
Session.

La admisión C7 tiene una fila acotada por conversación. Un CAS serializado
con las altas por `turn_admission/4` compara clave, caducidad, huella
y los IDs reservados para cancelar un turno aún en cola. El terminal
conserva el vencimiento original y tiene revisión propia. La admisión
confirma el terminal sobre la fila del recibo. PostgreSQL bloquea la raíz
con `FOR UPDATE` y ETS serializa con su propietario.

Frame 3 vincula `output_strict: true` en `output_descriptor.policy`, con la
misma huella para el run, el catálogo y su lock. Una definición de `3.0.0`
rechaza la reanudación de esa pausa con `:continuation_output_changed` antes
de mutar el registro. Composition y Flow durables devuelven
`{:unsupported, :continuation_strict_output}` en su admisión.

Frame 3 admite `strict_tools: true` en la raíz y sus delegados. La huella del
inventario usa el esquema lógico, de modo que una pausa de aprobación puede
reanudarse con el otro valor de la opción. Composition y Flow durables la
rechazan con `{:unsupported, :continuation_strict_tools}`.

**Responsabilidad.** Persistir snapshots de conversación (Server/Session) y, de forma
opcional, un registro atómico por ejecución que permite pausar ante una aprobación humana,
sobrevivir a la muerte del proceso o de la VM y reanudar el cursor confirmado sin repetir
efectos. ExAgent no posee la base de datos ni autoriza a nadie: el host aporta Store, plantillas,
códecs y autorización; el registro solo contiene datos y evidencia.

El cuaderno de aprobación mata al propietario del Server tras guardar la
decisión. Mantiene el Store ETS, el Budget ETS y el registro del efecto en
procesos de la misma VM. La nueva instancia carga la revisión aprobada y
reanuda el mismo run. El cuaderno prueba el rechazo de la referencia ya
consumida y compara el saldo del Budget con el uso y el coste estimado.
[Recorrido en Livebook](../guides/durability-and-approvals.md#choose-what-must-survive)

**Módulos.**
- `ExAgent.Store`: behaviour y dispatcher. Callbacks de snapshot (`save/load/list/delete_agent_snapshot`, `*_session_snapshot`) y callbacks atómicos opcionales `capabilities/1`, `load_record/2`, `transition/4`, `scan_records/3`, que solo implementan los adaptadores incluidos. Además `normalize/1`, `scoped/2`, `require_continuation/2` y la validación de acuses.
- `ExAgent.Store.ContractCase`: suite ExUnit para el contrato público de
  snapshots. Cada test recibe un descriptor vacío y sin ámbito. La suite
  comprueba aislamiento, borrado, CAS anunciado y las operaciones opcionales
  de Session y cabeceras. Prueba revisiones divergentes en agentes y Session.
  El setup rechaza `:atomic` sin los callbacks requeridos. Las suites de los
  Stores integrados verifican C7.
- `ExAgent.Store.ETS`: un GenServer propietario de una tabla `ordered_set` serializa las mutaciones. Es efímero (`durability: :ephemeral`). Un tid sin propietario solo admite snapshots mediante un CAS limitado.
- `ExAgent.Store.Postgres`: tabla de journaling (`key text PK, data text, updated_at`) que instala `ExAgent.Migration`. Transacción con `FOR UPDATE` y el reloj de SQL. `durability: :durable`.
- `ExAgent.Migration`: el host fija las versiones de `up/1` y `down/1`
  en su migración Ecto transaccional. El ledger del primer esquema del
  search path registra la versión unificada. La versión 1 agrupa SQL 1–7,
  Jobs, Budget con etiquetas y avisos por umbral, RateLimiter, Memory,
  ResultStore y `exagent_follow_ups` con sus índices. Cada versión
  publicada conserva su DDL de subida y bajada. El rollback a 0 comprueba
  que no haya timers abiertos ni seguimientos pendientes. Quita el alta,
  los objetos propios vacíos y el índice de timers. Conserva los datos y
  las demás reparaciones de las tablas adoptadas de 2.x.
- `Store.Scope` (interno): namespace confiable. La clave canónica de `RuntimeIdentity` es un prefijo reservado seguido de base64url(JSON `[ns, kind, id]`).
  Un adaptador valida el namespace de un ID físico con `Store.agent_key_in_namespace?/2`.

- `Store.list_agent_headers/2` proyecta ID lógico, revisión y hora de actualización del Store. El cursor liga posición, almacén, namespace y consulta. ETS serializa las cabeceras con las escrituras del propietario. La migración SQL v2 deriva la revisión en la misma fila e indexa las claves candidatas. La página sin ámbito recorre dos rangos de ese índice a los lados del prefijo reservado. Cada lectura trae como máximo el límite más una cabecera.
  La consulta toma opciones keyword `:limit` y `:after`. Las opciones inválidas
  lanzan `ArgumentError` antes del acceso. Un cursor inválido devuelve
  `{:error, :invalid_scan}`. El esquema SQL v1 devuelve
  `:undefined_column` para `snapshot_revision`. La misma consulta, tras el DDL v2,
  devuelve `{:ok, %{items: items, cursor: cursor}}`.
  La página cubre snapshots independientes. El host mantiene el inventario de
  chats con C7 por ámbito, como hace el generador Phoenix con su tabla de chats.
- Doctor carga las rutas de módulos compilados del host. Para `--check-store`
  y `--check-recovery`, la CLI puede arrancar el Repo PostgreSQL configurado
  con una conexión temporal. `--check-store` comprueba lectura de las
  columnas de snapshots y cabeceras en una consulta que devuelve cero filas.
  Con `segments: true` verifica en `pg_attribute` las tres columnas y sus
  tipos. Exige la referencia validada al padre con borrado en cascada. La
  comprobación cubre el esquema que exige el descriptor consultado.
- SQL 5 reserva una fila de watermark por conversación y una fila por
  recibo, con índice de vencimiento. El escritor bloquea el watermark y
  lee el recibo en una sentencia posterior. Confirma la escritura y la
  poda en la misma transacción. Una consulta sin expiración usa una sola
  sentencia y lee el watermark y el recibo en la misma vista MVCC.
  ETS indexa las filas por clave y los vencimientos bajo su propietario.
  PostgreSQL guarda la marca de expiración en formato v1. Doctor verifica
  las columnas, el índice y el vínculo de SQL 5.
- El nivel de formato del Store limita las **escrituras** en toda la tabla,
  incluidos sus namespaces. Los codecs leen los formatos que su binario
  entiende. El nivel 1 cubre todo lo que escribe 3.0.0, incluidas
  cabeceras v1 y aprobaciones v2, cuerpos inline y segmentados, suelos de
  permisos por argumento, adopción y lápidas con generación y TTL.
  Incluye las rondas MCP con formularios, las revisiones HTTP admitidas,
  los recibos MRTR por principal y los niveles de servicio en el uso
  guardado. Los lectores conservan las aprobaciones v1 publicadas en 2.x.
  La versión de cada codec es independiente del nivel del Store.
  `Store.finalize_format/2` compara el nivel esperado y guarda el avance y
  su recibo con actor y reloj del Store en una misma mutación. La versión
  del esquema y el nivel de formato se comprueban por separado. Doctor
  publica ambos diagnósticos con `--check-store`.
- El borrado de snapshots en PostgreSQL valida el cuerpo de texto bajo bloqueo
  y condiciona el DELETE a ese mismo cuerpo. Las consultas que leen, comparan
  o borran el cuerpo se ejecutan sin log ni telemetría de Ecto.

- El inventario de snapshots devuelve `{:ok, snapshots} | {:error, motivo}`. ETS
  y PostgreSQL seleccionan el ámbito antes de leer los datos y comprueban el ID
  físico antes de devolver el lógico. Un registro de continuación válido se
  excluye. Un fallo de lectura impide confirmar el inventario.
- `Store.ETS` y `Memory.ETS` aceptan `:name` para proceso y tabla local. El ID
  de supervisión es `{módulo, nombre}` y el nombre por defecto es el módulo.
- `ExAgent.Continuation`: API administrativa pública (bandeja, consulta, decisiones, recuperación y poda).
- `Continuation.ApprovalRequest` y `Continuation.DeferredCall`: structs públicos de la bandeja, una aprobación pendiente o una llamada diferida abierta (`Inspect` oculta `:args` y `:meta`).
  C7 reconstruye `call_ref` desde el intent o el vínculo del ID persistido con
  la petición. Si falta ese vínculo, proyecta la referencia heredada `call_…`.
- `Continuation.Approval` y `Continuation.Deferral` (internos): binding y decisión v1 de una aprobación; llamadas diferidas abiertas o sin confirmar de un Frame3.
- `Judge.Approval` revisa los argumentos de la solicitud pendiente con
  autoridad del host. El CAS v1 liga el actor del revisor, versión, etiqueta
  y confianza al contenido de la solicitud. Un acuse perdido se recupera
  con el mismo comando. La inferencia es externa al run pausado y una
  inferencia incierta queda en la bandeja para resolución explícita.
  La espera del reloj del Store consume el tiempo de revisión restante.
  Un plazo vencido durante esa espera impide revelar la solicitud.
  El modelo de aprobación y su recordatorio comparten una tarea supervisada
  y un plazo absoluto. Al vencer se conserva la solicitud pendiente. El
  clasificador hereda el mismo límite absoluto antes de admitir la petición.
- `Continuation.Record` (interno, `@moduledoc false`): envelope, validación, límites, JSON canónico v1 y digest.
- `Continuation.Transition` (interno): valida el comando, comprueba los recibos
  antes del CAS y certifica el registro resultante. `Lifecycle`, `Checkpoints`,
  `Inbox` y `Effects` reúnen las transiciones de Frame3 y las comprobaciones
  de propiedad que comparte con Frame10/11. `Workflow` valida la época y la
  frontera antes de ejecutar transiciones de nodos, modelo, tools y Flow.
- `Continuation.Writer` (interno): writer efímero por run, enlazado a la raíz. Serializa las transiciones y exige el recibo nuevo del intent antes del efecto.
  Al reanudar un Frame3 recibe el diario validado, la referencia, el scope
  y los nodos delegados. Conserva el diario del claim y devuelve al run el
  ID confirmado del intento. El run consulta el plazo antes de seguir.
  Server y worker conservan las proyecciones que necesita el intento y
  recogen el heap temporal tras comprobar la admisión y abrir el claim,
  respectivamente. La restauración reutiliza el historial que validó el
  lector del snapshot.
  Los callbacks del Writer enrutan a módulos internos en el mismo proceso.
  `Config` valida la configuración, `Claims` abre y renueva los claims y
  `Checkpoints` prepara el snapshot y confirma el CAS. `Effects`,
  `Settlement` y `Delegation` registran efectos, resuelven el turno y
  actualizan los hijos de Frame3. `Structural` procesa las operaciones de
  nodos Frame10/11, `Workflow` gestiona pasos y ramas, `Owner` vigila los
  workers y `FollowUps` asienta la admisión de los seguimientos.
- `Continuation.OutcomeReservation` (interno): proyecta el intent y su
  resultado con el reductor y comprueba el espacio para los efectos
  pendientes. El Writer hiberna al salir de la admisión de intents Frame3
  de modelo y tool. La pila de la llamada y las asignaciones temporales de
  la proyección y de la escritura quedan disponibles para el recolector.
- `Continuation.Checkpoint` (interno): conserva el comando CAS exacto pendiente de reintento del Writer y forma el token v1 que también usa Server.
- `Continuation.Frame` (interno): captura, validación y restauración del cursor (agente Frame3, Composition Frame10, Flow Frame11 y abort frame 2).
  `Node` captura y restaura los nodos de agente. `Delegation` comprueba los
  enlaces del hijo Frame3 con la llamada del padre y `Position` verifica el
  cursor con su historial y outcomes. `Tree` comprueba los vínculos entre
  nodos, efectos y ledger. `Workflow` valida la gramática estructural y
  `WorkflowEvidence` certifica Frame10/11 contra el diario.
- `Continuation.Capabilities` (interno): matriz de admisión y diagnósticos
  de Frame3 raíz, Frame3 delegado, Frame10 y Frame11. La comprueba un test
  contra la [tabla publicada](../guides/support.md#persistent-execution-by-frame).
  Cada runtime conserva el orden de admisión y comprueba su propia evidencia
  del diario. El presupuesto y las tools de clasificación usan la admisión
  común del scope y de las tools.
- `Continuation.HandoffCatalog` y `HandoffJournal` ligan la definición,
  la frontera entre agentes y los resultados confirmados del lote en Frame3.
- `Authority`, `Budget`, `ScopeLedger` (internos): autoridad capturada (límites, políticas, concurrencia y deadline) e intersección con la actual; presupuesto activo; ledger2 por ancestro.
- `ToolEvidence`, `Outcome`, `OutputResolution`, `ModelRecovery`, `Retry`, `Delegation`, `CompositionRestore` (internos): evidencia raw/final, reconciliación, reintentos y restauración de árboles y composiciones.
- `ExAgent.Retention` (candidata): borrado por sujeto. Conserva internamente
  las cotas de bytes y el marcador de omisión `version: 1`.
- `ExAgent.CheckpointError`: snapshot no confirmado (`operation`, `reason`, `result`, `revision`).

**Contrato público.**

*Configuración (`:continuation` en `run/3`, `resume/3`, `resume_stream/3` y `Composition/Flow.run`).*
Agente: `store` (resultado de `Store.scoped/2`), `id`, `durability: :ephemeral | :durable`,
las referencias `definition`, `policy` y `model_ref` (`%{"id", "version"}`),
`model_codec: %{dump/1, load/2}`, `expires_at` (clave obligatoria; admite nil) y `lease_ms > 0`.
Son opcionales `deadline_at`, `active_time_limit_ms`, `max_checkpoint_bytes` (1..8 MiB, por
defecto 8 MiB) y `rehydrate_tools` (función de aridad 1). El códec tiene exactamente `dump` y `load`.
Cualquier otra clave o valor devuelve `:invalid_continuation_configuration`; las claves que el Server
añade a sus propios runs (`on_writer request_id snapshot_base_usage snapshot_metadata snapshot_output_guarded`) quedan
reservadas y el `:continuation` del Server rechaza además `store` e `id`. Composition/Flow añaden
`kind: :composition`, `composition` y `on_writer`, y también rechazan claves desconocidas. `require_continuation` exige la capacidad
`:atomic` y exactamente la durabilidad pedida. Si no, devuelve `:unsupported_store_capability`
antes de cualquier efecto.
Al configurar Server, el `ArgumentError` de `:continuation` identifica `:dump`
o `:load` si falta en el mapa `:model_codec`. El diagnóstico usa solo los nombres de las claves.

*Lease del claim.* El writer solicita `lease_ms` en el claim y en cada
latido. El Store suma la duración a su reloj bajo el CAS y acota el
horizonte por `deadline_at` y `expires_at`. PostgreSQL lee
`clock_timestamp()` tras bloquear la raíz. En el latido caliente, la
lectura de la proyección, del reloj y del esquema usa una sentencia nueva.
Así ve el horizonte que haya escrito el dueño del bloqueo anterior.
La espera del bloqueo se acota antes con el reloj de PostgreSQL. ETS lee la
hora del nodo propietario dentro de su GenServer. La renovación compara `record_id`,
dueño, intento, fence y horizonte anterior. El acuse nuevo trae el horizonte
UTC y los milisegundos de vigencia. El writer los proyecta desde el envío
en su reloj monotónico, con un milisegundo de margen de redondeo. La
espera de escritura o entrega consume esa vigencia. El tiempo activo y
los plazos de ejecución se controlan aparte. El writer distribuye el
primer latido hasta un octavo de ventana antes del punto medio según el
registro y el intento. Tras el primer acuse renueva a mitad de ventana.
El ámbito comprueba el último lease confirmado antes del despacho. Si vence, da
`:continuation_lease_expired`. Los rechazos sin commit se reintentan
solo dentro del horizonte confirmado. Si se pierde el acuse del latido, da
`:continuation_lease_unconfirmed` y cesan los latidos. Los dos usan
`:recover_continuation_lease`. Los Jobs mantienen el cierre certificado de
una negativa inicial sin efectos al llegar al plazo. El CAS de cierre no
amplía el lease.

Si la época cambió, una renovación rechazada por comparación de dueño
devuelve `:stale_owner`; la época vigente vencida devuelve `:lease_expired`.
PostgreSQL conserva una espera de bloqueo mínima si el horizonte solicitado
ya venció para poder comparar la época vigente.

Si un operador gana el CAS de cancelación, el writer adopta el cierre solo
con un recibo del mismo registro y run. El agente devuelve `:cancelled`
con el historial aceptado y las admisiones confirmadas. Composition y Flow
usan la misma proyección que la lectura terminal.

El latido conserva la revisión y los recibos. PostgreSQL crea una fila
pequeña al confirmar el claim y la borra al liberarlo. Lecturas y
mutaciones ven ese horizonte junto al diario bajo MVCC o el bloqueo de la
raíz. El cuerpo inline, sus fragmentos y las cabeceras conservan sus bytes
durante el latido. Las filas anteriores siguen exponiendo su horizonte
original hasta el primer latido autorizado.

*Recuperación supervisada.* `Continuation.Recovery` recorre una página
de candidatos por intervalo. Puede rotar entre ámbitos confiables con
cursores independientes. SQL 6 indexa el horizonte efectivo de los claims
y las cabeceras inciertas o listas. El dueño ETS mantiene
el rango ordenado equivalente. El Store toma su reloj al buscar la página.
PostgreSQL puede reutilizar la sentencia de búsqueda en una sola entrada de
caché por conexión y toma una muestra nueva del reloj en cada ejecución.
Para revocar un claim, el worker coteja el diario candidato con la revisión,
el estado y el horizonte de la página. Usa ese mismo diario al autorizar el
comando. El CAS comprueba el horizonte y la revisión bajo bloqueo y
devuelve el recibo exacto si el comando ya se confirmó.
El host aporta el actor, el autorizador y la política versionada.
El ID de operación liga la política, la revisión y el efecto.
La política incluida `Recovery.Policy` v1 cierra incertidumbre solo de
modelo, con opciones para dejarla en bandeja o crear un intento vinculado.
Reintenta lecturas una vez por efecto original y concilia la escritura
solo por la consulta ligada a su intent. Los callbacks y las deferrals
sin evidencia quedan en bandeja. Una política del host también puede
aportar evidencia de modelo. Su referencia y función se construyen juntas
con `Recovery.Policy.new/2`. Las mutaciones usan los comandos y recibos C7.

*Esperas temporizadas.* Una tool Frame3 raíz declarada con
`requires_deferral: true` puede confirmar un retorno
`{:defer, meta, kind: :timer, wake_at: utc_ms}`. Las opciones aceptan ambos
órdenes. El plazo forma parte de la huella de la diferida. El índice ETS y
el índice parcial de PostgreSQL
proyectan la primera fecha de cada bandeja. El Store lee la hora y compara
el plazo dentro del CAS de suministro y de vencimiento. `supply_result/4`
acepta un resultado nuevo antes del plazo. El CAS rechaza el valor si el
slot de retorno lo omitiría, si supera el límite del diario o si no cabe
en la proyección del siguiente checkpoint de modelo. La pausa Frame3
conserva el límite del escritor. La proyección usa la reserva de uso y
delegaciones del escritor sobre los retornos ya disponibles. Los hooks,
las decisiones siguientes y las respuestas futuras pueden cambiar el
presupuesto. Los acuses confirmados conservan su replay. El comando autorizado
`:wake_timer` confirma un resultado local `:not_executed` desde el plazo
en adelante. El run queda listo cuando se cierra el último elemento.
La revisión y la identidad del diario cercan a réplicas concurrentes.
El acuse nuevo que deja listo el run permite intentar el aviso `:on_ready`.
Los barridos posteriores pueden volver a autorizar `:resume` y entregar
esa misma revisión lista desde el recibo, sin aplicar otro vencimiento.
El host deduplica entregas por referencia.
El barrido registra el vencimiento confirmado en `:applied` y el resultado
de la entrega por separado. Sus eventos identifican `:wake_timer` y `:resume`.
Jobs conserva la entrega Oban y la programa para el próximo plazo o
caducidad. El borrado de un sujeto elimina las esperas locales y su entrada
del índice. El inventario muestra ID, tipo y plazo.
PostgreSQL comprueba SQL 7 antes de abrir la ejecución con tools diferibles
y vuelve a comprobarlo antes de su despacho. La instalación y el upgrade
usan la migración unificada 1. Los helpers por adaptador permiten reproducir
las migraciones 2.x antes de enrolar la base. Doctor verifica los índices
SQL 6 y 7 en la tabla configurada, incluso vacía. La bajada unificada de v3
cerca las tablas y se rechaza mientras exista un timer pendiente. Si falta el
índice con esperas abiertas, Recovery informa del esquema pendiente en la
página y sigue visitando los otros candidatos.

*Despliegue con continuaciones abiertas.* `Catalog.resolve/2` liga cada
referencia de definición a un agente, su binding y sus tools de consulta.
Composition y Flow también pueden registrar sus raíces versionadas. Resume
resuelve el registro y la revisión exactos. Approval, Recovery y las operaciones
administrativas usan las referencias guardadas de la hoja, incluida la
política de traspaso en la raíz. La verificación de frames, fingerprints y
CAS se aplica a cada versión. Un binding ausente aplaza la entrega. Una
incompatibilidad deja diagnóstico duradero en Jobs. El catálogo convive
con las funciones de resolución del host. Las colas pueden servir versiones
distintas usando la definición guardada para encaminar cada entrega.

El host pasa `:catalog` al configurar el Server, decidir, revisar con Judge,
conciliar una respuesta de modelo o autorizar un reintento. Un Server con
catálogo resuelve la tool guardada de una aprobación editada. El worker de
Jobs acepta `:catalog` para generar su callback `definition/1`.

`Catalog.fingerprint/1` deriva una referencia de definición de agente
con un descriptor v2, JSON canónico y SHA-256. Reutiliza el inventario de tools y los
descriptores de salida, traspasos, política de permisos y modelo de C7.
Incluye el nombre y los ajustes raíz con los mismos campos que los destinos
de traspaso, además de tools de capabilities, validadores, instrucciones y códec. Una
función aporta el módulo, nombre y aridad. El host versiona los cambios
de comportamiento bajo el mismo nombre y los valores capturados.

Un chat nuevo genera una única definición activa. En una actualización,
el host conserva las tools, modelos y códecs de las referencias desplegadas.
Al subir desde 2.3, el host conserva las referencias explícitas de sus
continuaciones. `mix exagent.catalog.lock` guarda la
referencia activa derivada y las referencias ya protegidas en
`priv/exagent/catalog.lock`. Cada entrada vincula el agente y el
binding que sirve el catálogo mediante el descriptor v2. El test generado
y Doctor requieren que
el lock esté al día y que cada definición protegida siga disponible.
Doctor ejecuta esta comprobación local con `--check-catalog-lock`.
El diagnóstico distingue la falta de configuración de un fallo del callback.
El fallo identifica el tipo de excepción. Los mensajes acotados de
`ArgumentError` y `RuntimeError` redactan cadenas anidadas de los argumentos.
Se puede reemplazar un lock de borrador antes del primer despliegue si no
protege registros durables que deban conservarse.
El censo sigue siendo la evidencia de retirada para cada ámbito.

Si falta la definición de una entrega del chat, Oban aplaza hasta 15 s
por entrega durante un máximo de 900 s desde la inserción del Job.
`:chat_definition_wait_seconds` configura ese plazo. Los aplazamientos
mantienen el presupuesto de intentos. Al vencer, Oban registra
`{:definition_unavailable, ref}` al cancelar la entrega y el worker
emite `[:exagent, :catalog, :definition_wait_expired]`. La decisión y
revisión de C7 quedan disponibles para reencolar la entrega exacta
cuando se reponga su definición.

`Continuation.census/2` agrega las cabeceras por ámbito y cuádrupla de tipo,
definición, política y modelo, con desglose por estado. Incluye hojas y pasos
guardados de workflows y permite incluir terminales en varios ámbitos.
La cabecera v1 se escribe en el CAS vigente y conserva la posición SQL
del estado. La proyección se reconstruye para registros de 2.x. Doctor compara las
referencias con el catálogo configurado. La consulta usa el índice por ámbito
y recorre páginas de cabeceras. El resultado refleja las escrituras entre
páginas. El inventario de Jobs pendientes de su primera escritura se consulta en Oban.

`Continuation.adopt/4` escribe un recibo autorizado para una conversación
de agente cerrada, sin efectos sin resolver ni lotes sin respuesta. Conserva
la instantánea y el diario originales, y el censo usa la referencia adoptada.
El CAS de inicio comprueba ese binding. Un nuevo dueño carga el historial
aceptado y usa el modelo de la versión adoptada para el siguiente turno.
La lápida bloquea la adopción desde el inicio del borrado.

Para conversaciones, `:on_ready` solicita al host que despache la
referencia de una revisión lista que tenga recibo de recuperación o el
recibo inicial Frame3 de `create` o `start` en un diario sin efectos y
sin claim.
El host autoriza `:resume`; el CAS del nuevo claim verifica la referencia.
Un worker Oban con
`Jobs.Durable.recovery/2` aplica la política durante la entrega. Comprueba
la definición y el cursor Frame3 y conserva las retenciones de cuota y
preparación sin evidencia. El CAS revoca solo un lease vencido en SQL.
En cada decisión confirmada, el worker aplaza la misma entrega de Oban
para releer C7 antes de reanudar o publicar el aviso. Lifeline rescata la
entrega tras perder un nodo, con el límite de intentos de Oban.
Un rechazo inicial de gasto con espera desconocida y preparación
certificada libera el claim y aplaza cinco segundos la comprobación.

*Traspaso de agente.* El CAS `handoff` exige el lote cerrado y la valla del
dueño. Verifica el terminal del modelo y los resultados de las llamadas.
Conserva la instantánea canónica y anota destino, huella, argumentos
autorizados, política y frontera del historial. La huella y el intent de
la tool ligan los permisos de audio y de referencias a archivos. El CAS
comprueba que los clips y las referencias sean
una subsecuencia de la entrada de la fase. Guarda el hash de la vista y
la decisión de entrada ligada a esa vista, si hay guardrail. Un veto cierra en
`finish` sin petición al sucesor. Tras perder un acuse, la reanudación usa
la vista y la decisión confirmadas. La lectura coteja los adjuntos concedidos con la
entrada canónica y los permisos de la ruta. El modelo del origen queda
en el mismo registro.
La reanudación compara el catálogo y sus políticas antes del códec y del
claim. Las aprobaciones, la autoridad y el ledger mantienen los
identificadores del run.

*Corrección del sobre R1.2.* Frame3 raíz y delegado confirman en un solo
CAS el recibo del modelo, el historial con un retorno correctivo por llamada
y los contadores de retry. El cursor queda en `request`. El intento
no abre un lote de tools ni registra intents o aprobaciones de tools. Al
recuperar la revisión se hace la siguiente petición con ese historial y
el presupuesto consumido. Frame10 y Frame11 rechazan la petición que
contiene un sobre mal formado porque su diario exige certificar la
resolución de cada llamada admitida.

*Guardrails del agente.* Frame3 conserva el binding de origen y liga las
reglas de cada destino a su referencia `:policy`. Por defecto usa la
referencia de la continuación raíz incluso en destinos anidados.
El host versiona el código y los datos de
los checks. La ruta del destino identifica su política en el catálogo.
El binding de una fase combina sus reglas con las de stream, tool y salida de
las fases previas. Cada certificado se valida contra la fase de su
petición. Los destinos sin reglas conservan el binding anterior.
El catálogo activo con una política distinta devuelve
`:continuation_guardrail_policy_changed`.

La tool comprueba los argumentos aprobados antes del intent. El certificado
liga la huella de la política al digest de los argumentos JSON exactos.
El outcome raw mantiene el acuse del efecto. La finalización de la call
confirma el veredicto y el hash del retorno entregado. Una denegación de
salida conserva el acuse y sustituye el contenido por un aviso fijo.
Recuperar un raw vuelve a comprobar una política pura si puede reconstruir
el valor sin hooks. Si no, el retorno queda vetado con control no confirmado.

El CAS `finish` liga la decisión de salida a la respuesta confirmada del
modelo y al valor que vio el guardrail. Un veto con los efectos asentados
cierra como `:failed`. El snapshot recorta la historia al prefijo aceptado y
retiene sus filas. La aceptación puede añadir la fila del resultado en el
mismo CAS. El lector mantiene los Frame3 existentes sin los campos nuevos.
Un Server que abre un registro terminal usa el modelo guardado del
origen. Las políticas de los destinos se sellan en el siguiente run.

La regla de stream liga también los dos límites a la política. Si la
ventana veta, el CAS `finish` confirma la parada del intent de modelo y
guarda un certificado con digest, el uso cualificado y el prefijo
aceptado. Valida el dueño, cursor, petición y política. La falta de un
terminal del proveedor deja el coste desconocido. La pérdida del dueño
antes del CAS sigue el camino de incertidumbre y conciliación de modelo.

*Precarga de memoria.* Los nuevos Frame3 de agente guardan `memory_preload`
con versión y huella, incluso con la política vacía. La huella liga el origen y
sus destinos. El CAS conserva el descriptor durante el run. Al restaurar,
la deriva devuelve `:continuation_definition_changed` antes del claim.
Los frames sin el campo conservan sus comprobaciones originales y pueden
reanudar con Memory añadida si las superan. El retry autorizado usa el
intent capturado y las peticiones nuevas cargan el ámbito vigente.

*Resultado del run.* `status: :paused` no es final. `continuation` es la referencia
`%{version: 1, id, record_id, revision, run_id, attempt_id}`. `attempt_id` cambia en cada claim.
Si la persistencia falló, el resultado lleva además `continuation_checkpoint` (token),
`max_checkpoint_bytes`, `continuation_retention` y `effect_attempts`, y también
`historical_uncertainty` cuando existe. `run!/3` lanza `ExAgent.RunPaused` con el resultado.
Agente, Server, Flow y Composition exigen la referencia v1. La decisión
o el suministro sustituye la referencia de pausa. La admisión coteja ID
lógico, vida del registro, run y revisión. `attempt_id` es metadato opcional.
Un desacuerdo devuelve `:continuation_conflict`. Una revisión vigente en un
estado que bloquea la reanudación devuelve `{:continuation_not_ready, state}`.
El claim del agente comprueba vida, revisión y `run_id` bajo el CAS. El dueño
del Server conserva la valla `:superseded`.

*API administrativa (`ExAgent.Continuation`, siempre sobre un `Store.Scope`).*
| Función | Efecto | Retorno |
|---|---|---|
| `list_runs(store, status:, limit: 1..100 (50), after:)` | Lee una página del ámbito con el mismo estado que `get/2`. Las opciones inválidas lanzan `ArgumentError` | `{:ok, %{items: [run_summary], cursor}}` |
| `pending(store, id)` | Bandeja de un run leída de una sola revisión: aprobaciones sin decidir (orden de `approval_id`) y diferidas abiertas (orden de `effect_id`), cada una con un `operation_id` nuevo | `{:ok, [%ApprovalRequest{} \| %DeferredCall{}]}`; `[]` si no hay nada que resolver |
| `get(store, id, diagnostics: false)` | Lee metadatos, efectos y referencias `:definition`, `:policy` y `:handoff_policies` de una revisión. `diagnostics: true` incluye el cuerpo en `:record` | `{:ok, run_details}` |
| `decide(store, %ApprovalRequest{}, decisión, actor:, authorize:, tool:)` | `:approve`, `{:approve, args: map}` (edición; exige `tool:`), `:deny`, `{:deny, message: texto}` o `:cancel` (solo si su aprobación sigue en el run vigente); antes de autorizar comprueba la solicitud frente al registro vigente | `admin_reply` |
| `decide(store, id, :cancel \| :expire, opts)` | Forma por ID: `record_id`, `revision`, `operation_id`, `actor`, `authorize` | `admin_reply` |
| `supply_result(store, %DeferredCall{}, {estado, contenido}, actor:, authorize:, tool:)` | Resultado de una diferida (`succeeded`, `failed`, `denied`, `not_executed`); no ejecuta el callable; tras la fecha límite, `:expired`; un exceso de retención devuelve `{:invalid_result, motivo}` | `admin_reply` |
| `supply_result(store, %DeferredCall{}, {:input, responses}, actor:, authorize:, tool:)` | Respuestas de formulario MCP validadas por ID y schema. Guarda el recibo bajo CAS y deja lista la siguiente ronda. Vencida la diferida devuelve `:expired` | `admin_reply` |
| `retry_checkpoint(store, token)` | Reaplica exactamente la transición de datos fallida | igual que `Store.transition` |
| `recover(store, id, opts)` | Revoca un claim con el lease vencido. Exige `record_id` y `revision` de `get/2`, `operation_id` de la escritura, `actor` y `authorize`. Vencido el plazo cierra las diferidas como `expire` | intents sin resolver → `uncertain`; si no → `expired`, `pending` (diferida abierta) o `ready` |
| `reconcile(store, id, effect_id, %{"status","data"}, opts)` | Resultado de tool confirmado por el host (`succeeded`, `tool_error`, `validation_error`, `denied`, `failed`, `not_executed`) | `admin_reply` |
| `reconcile_tool(store, id, effect_id, opts + tool:)` | Autoriza la consulta de una escritura por la clave original. Confirma el resultado bajo CAS en Frame3/10/11 | `admin_reply` o `{:error, :execution_uncertain}` |
| `reconcile_model(store, id, effect_id, %{response, model_data}, opts + agent/continuation)` | Confirma la respuesta efectiva y el estado portable de la hoja en Frame3/10/11. Exige una terminal completa | ídem |
| `retry_effect(store, id, binding, opts)` | Autoriza un intento nuevo enlazado. Las lecturas usan la clave original. El retry manual de una escritura de agente o de un modelo exige `accept_duplicate_risk: true`. Un intento de modelo requiere `agent` y `continuation` de la hoja, o un `%Catalog{}` como `:agent` sin `:continuation` | ídem |
| `acknowledge_history(store, id, opts + evidence_hash, allow_evidence_deletion: true)` | Permite borrar más tarde la incertidumbre histórica; no la resuelve | ídem |
| `prune_page(store, before_ms, actor_id, limit:, after:)` | Borra los terminales elegibles de una página. Usa opciones keyword como `list_runs` | `{:ok, %{items: [%{id, outcome}], cursor}}` |

Los cursores públicos ligan Store, namespace y consulta. La lista mantiene
el filtro de estado. La poda mantiene el corte y actor. El tamaño de página
puede variar. El adaptador recibe la posición física en su mapa interno.

`get/2` proyecta `:leaf` con la ruta declarada, las referencias de
definición, política y modelo y la referencia de salida cuando existe.
El autorizador recibe la misma proyección al decidir sobre un efecto.

Los detalles incluyen `:lease_until` en ms UTC. El Store arbitra la
caducidad del claim con su propio reloj.

`:effects` incluye la clase y la clave del primer despacho de una tool.
Los registros sin clase se leen como `:write`. Los intentos históricos
pueden carecer de clave. La conciliación por callback requiere que el
despacho ya llevara esa clave y el binding coincida con la tool actual.

La certeza de una escritura no se extiende a la petición de modelo que la
sigue. Si cae el nodo después de confirmar la escritura y antes de recibir
esa respuesta, el trabajo puede necesitar recuperación aunque el efecto
externo ya conste en el diario. El ensayo de tres nodos comprueba juntos
el estado C7 `:uncertain`, el estado del trabajo `:recovery_required` y la
identidad de la escritura. La respuesta inicial solo acredita su propia
petición.

Los terminales de Composition y Flow ofrecen la referencia pública
`:continuation` para leer el resultado con `resume/3`.

El listado y el dashboard leen cabeceras C7 v1. Cada cabecera liga la clave
por ámbito, la vida del registro y la revisión. Proyecta estado, pendientes
y hora del diario. ETS escribe ambas partes en una tupla bajo el dueño.
La página lee la tabla ETS sin esperar al escritor. Omite claves borradas
durante la lectura y conserva `:run_header_missing` para filas legadas presentes.
PostgreSQL escribe la cabecera en la fila raíz junto al cuerpo inline o las
referencias v3. La página usa el rango de claves y el cursor de la ola 14.
La migración SQL 4 añade la columna y el índice del rango. La reconstrucción
valida el diario y repara la cabecera con la raíz bloqueada. PostgreSQL
comprueba ambos objetos en el catálogo para la tabla configurada. Si falta
la columna o el índice utilizable, escrituras C7, páginas y mantenimiento
devuelven `{:store_migration_required, 4}`. En una transición se comprueba
al tomar el reloj después del bloqueo de la raíz. La página sigue acotando
la proyección al rango de claves. Doctor con `--check-store` comprueba SQL 4
en una consulta de catálogo. Con `--check-run-headers` también compara las
cabeceras y los diarios en una pasada de solo lectura.
Si un diario carece de cabecera, `verify_run_headers/1` incluye su namespace
e ID lógico validados en `{:run_header_missing, %{namespace, id}}`.
La página de runs y el censo devuelven `:run_header_missing`. El panel y
Server indican la acción según el diagnóstico. `get`, las decisiones, la
poda y la restauración leen el diario. El censo conserva `:unclassified`
para resúmenes de un Store propio que omite referencias de versión.

Al enrolar un Store PostgreSQL de 2.x con diarios C7, reconstruir y verificar
cabeceras en cada tabla afectada después de confirmar la migración y antes
de arrancar escritores y Recovery. La reconstrucción también repone las
proyecciones de lease que falten. El índice de Recovery puede omitir
diarios sin ambas proyecciones aunque el diagnóstico de esquema pase.

La transición, la lectura y el escaneo de mapas internos de Store quedan
fuera de la API en HexDocs. La lectura pública es `Continuation.get/3`.
Con `diagnostics: true` incluye el cuerpo del diario para operadores.
La opción candidata `timeline: true` lee de esa misma revisión los pasos,
intentos de modelo, tools, hijos, aprobaciones y recibos de reconciliación.
Conserva los actores y la procedencia de uso, y representa por separado el
estado del efecto y la evidencia de reconciliación. Los pasos dan el orden
dentro de cada run. Los recibos conservados se ordenan por revisión.
Las filas Frame3 de hijos incluyen `:delegation_path` con el `:call_ref`
opaco de cada salto. La aprobación conserva su decisión. Las diferidas,
los timers y las rondas de formulario MCP se proyectan por separado con el
estado de la pausa. Un recibo con efecto ligado conserva el tipo, el actor
y la revisión cuando el resultado sustituye el dato intermedio. El
historial de contenido sigue la política de redacción y los formularios
solo proyectan metadatos.
`timeline: {:redact, mfa}` incluye una ventana redactada del turno raíz
retenido. Para una respuesta protegida usa el texto aceptado. Las tools de
un turno completado pueden ofrecer previews con redacción.

Cada mutación devuelve el mismo `admin_reply`: `%{status, revision, replayed, continuation, pending}`,
con `record` y `receipt` solo si `diagnostics: true`. `continuation` es la referencia para reanudar
solo cuando esta transición dejó la revisión vigente `ready` o `approved`; un replay nunca apunta a
una revisión posterior.

`authorize.(actor, operación, target)` debe devolver `{:ok, actor_id}` (texto de 1 a 512 bytes).
Cualquier otro valor, excepción o throw se traduce en `:unauthorized`. Solo se persiste el `actor_id`.
La operación distingue `:approve`, `:edit`, `:deny`, `:cancel`, `:expire`, `:supply_result` y las de
recuperación, y el target lleva `original_args`, `args`, `message` y `result`. Las opciones se
validan como keyword con claves conocidas, únicas y obligatorias antes de leer el registro; si no,
`ArgumentError`. Un valor inválido del revisor (decisión, args, mensaje o resultado) devuelve un error.
El target describe el registro y el item almacenado (`run_id`, `call_id`, `tool_name`, `definition`,
`policy`, `original_args`), nunca campos copiados de la solicitud.
Para una pausa delegada de Frame3, la ruta candidata `delegation_path`
deriva de los enlaces padre-hijo del diario. Contiene el run padre, su
llamada de delegación y el run hijo por arista hasta el nodo que pide la
decisión. El host autoriza esa ruta en la revisión que consume el CAS.
El despertar `:wake_timer` usa la definición y la política del nodo que
programó la espera. La reanudación comprueba los permisos vigentes, la
aprobación y los argumentos y schema de la delegación ya ligada. Los
argumentos preparados se recuperan del diario y una edición se vuelve a
contrastar con el enlace del hijo. Si se revoca la delegación con el nodo
incompleto, el intento falla con `:execution_uncertain` y conserva los
efectos ya registrados.
En `decide/4` la operación es el segundo argumento del autorizador. El target de decisión
elimina `:payload`. La identidad de aprobación y su hash se conservan en la solicitud de `pending/2`.
Las operaciones administrativas de
recuperación que documentan `:payload` también reciben la propuesta en ese campo.
En `reconcile/5` reciben el hash de la propuesta normalizada y el resultado
proyectado. El Store calcula el frame en el CAS. Un reintento exacto conserva
su recibo mientras el efecto siga retenido. Una propuesta distinta con el
mismo ID devuelve `:operation_conflict`, que carece de datos de la propuesta.

*Bandeja.* Las solicitudes de una misma lectura de `pending/2` se deciden en cualquier orden: cada
una liga `record_id`, `approval_id` y `payload_hash` (o la diferida y su `deferred_hash`), no la
revisión entera; la escritura compara la revisión que lee y un reintento con el mismo item
reproduce su recibo. Una solicitud que ya no coincide da `:stale_request` (también un `:cancel`
con una solicitud de un run anterior), otro lifetime `:record_mismatch` y un item ya decidido
`:decision_conflict`; tras la fecha límite, `:expired`, y sobre un run que ya no está pendiente,
`:invalid_transition`. `decisions` declara las decisiones por llamada que acepta el registro:
`[:approve, :edit, :deny]` en el agente y en una aprobación de Plan estructural sin guardrail de entrada de tool; el resto de llamadas de Composition/Flow ofrece `[:approve, :deny]`. Para decisiones fuera de la lista,
`:unsupported_decision`, diga lo que diga la solicitud. `:cancel` es del run y no figura ahí. Una edición exige la tool con el nombre y el fingerprint de
schema de la solicitud (`:tool_mismatch`) y args que pasan su validación, la normalización JSON y
`max_payload_bytes` (`{:invalid_args, errores}`); args iguales a los del modelo son una aprobación
simple. Un cambio de regla ganadora o una denegación devuelve
`{:permission_rule_changed, %{permission_rule: referencia}}` y conserva la
solicitud pendiente. La referencia es `nil` si el operando del comparador es
inválido. Los predicados tipados solo introducen la versión 3 del suelo de
permisos. Los frames y las aprobaciones conservan sus propios formatos.
Un deny lleva un mensaje de 1 a 4096 bytes (por defecto "The reviewer denied this tool
call."). `Server.pending/1`, `Server.decide/4` (item o `:run`) y `Server.supply_result/4` delegan
aquí; un item de otro agente o namespace da `:stale_request` sin IO.

*Diferidas.* Una tool que devuelve `{:defer, meta}` o `{:defer, meta, kind: :external | :input}`
pausa una ejecución Frame3 desde la raíz o un hijo. El outcome confirmado
`deferred` guarda `kind` y `meta` (objeto JSON ≤ 64 KiB, sujeto a la retención). `supply_result`
liga el resultado a esa diferida; al reanudar, el after-hook corre una vez sobre el resultado y el
callable no se vuelve a invocar. El comando lleva solo la diferida, su `deferred_hash`, el outcome y
los bytes del `ToolReturn`; el reductor lo coloca en el frame, así que un reintento con el mismo
item reproduce su recibo aunque después se decidieran otros items de la bandeja. Una diferida de un
lote cuya otra llamada quedó incierta vuelve a la bandeja al reconciliarla y el run
queda `pending`. Sin continuación la llamada queda `:unknown` y el run
falla con `{:deferral_unsupported, name}`. Composition y Flow no las admiten.
Con `requires_deferral: true`, la admisión de la llamada exige Frame3
con writer, incluido Server. Un rechazo produce `:not_executed` y
`{:tool_requires_deferral, name}` antes del intent de despacho. Frame10/11
guardan el rechazo con fuente `host`.

El hijo confirma su cursor antes de que la raíz libere el claim y publique
la pausa. Si se pierde el dueño antes de que confirme la pausa raíz,
Recovery encuentra el outcome diferido y vuelve a abrir su bandeja tras
vencer el lease. El enlace del padre mantiene la llamada en curso y
reanuda el nodo ligado, incluso si el nodo terminó antes del acuse del
padre. Un intent de efecto sin confirmar sigue requiriendo conciliación.
La confirmación diferida conserva el ledger compartido. Una tool con
reserva monetaria y uso desconocido mantiene la reserva y aporta cobertura
desconocida a los totales de sus ancestros.

*Rondas de entrada MCP.* Un `input_required` válido de una tool MCP ligada
pausa la raíz Frame3 como `:input`. La ronda queda confirmada en el nodo que
invocó la tool y su
metadato retiene las peticiones y, si existe, el `requestState` opaco. El CAS
de `supply_input` liga las respuestas al hash de la diferida y al callable.
Guarda un plan v2 para un intent nuevo vinculado al anterior. La ejecución
reenvía el mismo nombre y argumentos con un ID JSON-RPC nuevo, respuestas
por ID y el estado intacto. La ronda previamente confirmada conserva su estado
al presentar la nueva. Si se pierde el acuse después de despachar, la ronda
nueva requiere conciliación. El plan v1 de otros reintentos se sigue leyendo.
Un run sin Store puede optar por `:on_input`. El worker de la tool revisa
el formulario con el guardrail de salida y solicita una respuesta al host
dentro del mismo plazo. Solo envía la siguiente ronda con una respuesta
válida a una ronda confirmada. Un resultado incierto termina la llamada.
[Guía de MCP](../guides/mcp.md#answer-a-form-in-an-mcp-continuation)

La restauración acepta respuestas históricas con `finish_reason: nil`,
incluido un lote ya confirmado por el journal. El mismo registro sigue
ligando sus efectos y outcomes. La reconciliación de una respuesta nueva
exige `:stop` o `:tool_calls` antes de actualizar el registro.

*Estados.* Almacenados: `ready`, `claimed`, `pending`, `uncertain`, `completed`, `denied`,
`expired` y `cancelled`; `failed` solo existe en Frame10/11. La consulta deriva dos más:
`:executing` (claimed con un intent o callback sin confirmar; puede sobrevivir al worker) y
`:approved` (ready cuyo último recibo es `decide` o `supply_result`; tras `recover` o
`reconcile` es `:ready`). El claim solo parte de `ready`. Una decisión parcial mantiene `pending`
y la última pasa a `ready`. Un deny es por llamada y no termina el run, tampoco en registros 2.x
pendientes: la llamada reanudada devuelve `:denied` con el mensaje y el modelo continúa; `denied`
solo se lee de registros 2.x. `cancel` puede cerrar `ready`, `claimed`,
`pending` o `uncertain` cuando solo faltan respuestas de modelo. `expire`
requiere una fecha límite vencida y parte de `ready` o `pending`. Frame10/11
también admite expirar con incertidumbre solo de modelo tras recuperar el
claim. Una tool, un callback o una diferida `:external` sin confirmar
deja el registro incierto. El cierre conserva los intents de modelo y su
uso desconocido. El CAS del Server recorta el turno provisional y preserva
las filas aceptadas, incluso si el outcome de modelo confirma antes del
cierre. En Frame3, una diferida
`:external` cancelada o caducada aún admite `supply_result`, que la
confirma. Ese cierre es definitivo para el run: el último recibo `cancel`/`expire` del run vigente
sin un `claim` posterior (`Record.closing/1`) hace que `reconcile`, `reconcile_model` y
`supply_result` resuelvan la incertidumbre en `cancelled` o `expired`, nunca en `ready`, y que
`retry_effect` devuelva `:invalid_transition` sin bindings. Resolver la incertidumbre con una
diferida abierta deja el run `pending` (pasada la fecha límite, `expire` la cierra); sin nada
abierto y pasada la fecha límite, `expired`, como `recover`.

En Flow, `retry_effect` liga la revisión, el nodo y el hash del intent al
acuse de autorización. Para un modelo de agente, Job o Flow, tras autorizar
se proyecta el mismo comando de CAS en memoria. Con ese plan y acuse se
restaura la hoja con el agente y códec confiables y se valida la petición
capturada con la clave aprobada. El rechazo deja disponible el intent para
conciliación. La nueva admisión reutiliza el request efectivo
guardado, con otro ID y la clave aprobada. El intento retirado conserva
su asiento de uso desconocido. Los pasos confirmados se leen del diario.
La poda exige reconocer la evidencia histórica del reintento.

El preflight de un reintento de modelo comprueba el límite de peticiones
persistido de la hoja y sus ancestros. Si un límite está agotado, conserva
el intent y devuelve `{:usage_limit_exceeded, :requests, count}`. Una
petición final de WrapUp puede consumir el último slot.

Frame3 comprueba los guards de los delegados estáticos en la admisión.
Para un builder que produce un delegado con un guard incompatible, la
resolución registra `:not_executed` antes de adjuntar el nodo. La tool
devuelve el diagnóstico de la matriz y el padre puede continuar.
Dentro de una hija ya adjunta, el Writer comprueba el recibo `resolve_call`
del rechazo fatal antes de propagar su causa acotada al padre. Vincula la
prueba a la llamada y la petición, una vez recogidos los resultados del
lote. Un efecto incierto o un aplazamiento abierto en el subárbol conserva
`:execution_uncertain` y el diario para conciliar el efecto o entregar el
resultado pendiente.

Al guardar el estado de un Fallback, cada selector debe devolver `dump/1`
y `load/2`. El códec conserva el estado v1 en orden de hojas.

*Errores frecuentes.* `:conflict` (revisión), `:operation_conflict` (mismo `operation_id`
con otro digest), `:record_mismatch` (otro lifetime), `:not_found`, `:invalid_command`,
`:invalid_time`, `:clock_regressed`, `:record_limit`, `:receipt_limit`, `:active_or_retained`,
`:invalid_store_return`, `:unsupported_store_capability`, `:invalid_decision`,
`:invalid_transition` (operación no válida en el estado vigente), `:expired` (fecha límite
vencida), `:invalid_reconciliation`, `:invalid_model_reconciliation`, `:invalid_effect_retry`,
`:invalid_checkpoint_token`, `:invalid_scan`, `{:store_migration_required, 4}`,
`:run_header_missing`, `:invalid_retention`,
`:model_state_not_persistable`, `:model_state_not_restorable`, `:invalid_start` (IDs de un run
reciente) y, en la bandeja, `:stale_request`, `:decision_conflict`, `:unsupported_decision`,
`:tool_mismatch`, `{:invalid_args, _}` e `{:invalid_result, _}`. En registros estructurales,
`:unsupported_operation` para una operación pública que no existe (`reconcile`,
`reconcile_model`, `retry_effect`, `reset_snapshot`) e `:invalid_frame10_transition` para una
transición del worker inválida.

*Eventos y telemetría.* Server emite `:approval_requested` (con los items `pending` sin args),
`:run_paused`, `:approval_decided` (`action`, `approval_id`, `call_id`, `tool_name`) y
`:deferred_result_supplied` (`deferral_id`, `call_id`, `tool_name`, `status`) con la referencia
proyectada; ninguno lleva args, mensajes, meta ni resultados. La pausa confirmada cierra el intento con `:stop` (Telemetry y
span OTel) y el estado del resultado. Cada reanudación abre un intento nuevo correlacionado.

*Formato persistido (contrato).* Cada clave física `agent:<id canónico>` guarda un único JSON:
un snapshot clásico **o** un envelope, nunca dos copias autoritativas. Las claves `session:`
solo guardan snapshots de Session; el envelope atómico no admite la clase `:session`
(`:invalid_record_key`).
- Envelope: `record_version` 1 (agente, `execution_version` 1) o 2 (Composition/Flow,
  `execution_version` 2, `kind: "composition"`). Campos exactos: `record_version`,
  `record_id`, `key`, `revision`, `snapshot`, `execution`, `receipts`, `created_at` y
  `updated_at`. `execution` contiene `continuation_id`, `run_id`, `request_id`,
  `definition`/`policy`/`model_ref`, `state`, `owner_id`, `attempt_id`, `fence`,
  `lease_until`, `deadline_at`, `expires_at`, `progress` y `effects`.
- `execution.pause_trace` admite solo `trace_id` y `span_id` hexadecimales
  minúsculos de 32 y 16 caracteres con valor distinto de cero. Solo el
  CAS de pausa puede añadir el par. Persiste en estados `pending` y `ready`.
  Un reclamo, cancelación o expiración lo retira. Si excedería el presupuesto
  del checkpoint, el Writer lo omite antes de enviar el CAS.
- Comando: `record_id`, `operation`, `operation_id`, `actor_id` y `payload`. El digest es
  SHA-256 del JSON canónico v1 (claves ordenadas; 1 ≠ 1.0) de `{key, expected, command}`.
  Para comprobar el límite de 8 MiB se valida UTF-8, se normalizan las
  claves y se miden directamente los bytes del JSON estricto con sus
  escapes. Ordenar las claves conserva la longitud. El digest sigue
  usando la representación canónica.
  El recibo guarda `digest`, `revision`, `operation`, `actor_id`, `attempt_id`,
  `continuation_id`, `run_id` y `state`.
- Approval v1: `id`, `run_id`, `call_id`, `tool_name`, los args efectivos tras los hooks,
  `schema_hash`, `definition`, `policy`, `requested_revision`, `payload_hash` y
  `decision{action, actor_id, at}`; desde 3.0 una edición añade `args` y `args_hash` (digest
  canónico) y un deny `message`. El intent de la tool se liga a los args aprobados.
- Diferida: outcome confirmado con estado `deferred` y datos `{phase: "deferred",
  deferral_version: 1, kind, meta}`; el resultado aportado es un raw con `deferred_hash` (digest de
  esos datos), que la finalización descarta. Los resultados nuevos ligan la
  revisión del suministro al after-hook con el campo opcional
  `supplied_revision` ya admitido en nivel 1. Los lectores 2.x rechazan estos campos.
- Token v1: `token_version`, `namespace`, `id`, `expected_revision` y `command`.
  Binding de reintento v1: `version`, `record_id`, `revision`, `run_id`, `node_id`, `effect_id`
  e `intent_hash`.
- Frames vigentes: Frame3 para el agente (con `model_binding`, `children` y el ledger
  `scope_version` 2 en la raíz), Frame10 para Composition, Frame11 para Flow y `abort_frame_version` 2.
- Límites: 8 MiB de JSON (menos la reserva de limpieza), ≤256 effects, ≤1024 recibos por run (un
  `start` de agente conserva solo el último recibo de cada uno de los 64 runs anteriores más
  recientes y rechaza sus IDs),
  1 a 256 aprobaciones, IDs UTF-8 de 1 a 512 bytes, clave de idempotencia ASCII visible de 1 a 512
  bytes, binding de modelo ≤4096 B y tiempos en ms UTC dentro de 0..2^63-1. El token EFT (formato
  externo de Erlang) no supera `max_checkpoint_bytes`.

*Lectura de formatos 2.x.* Los lectores aceptan exactamente lo que escriben las versiones
publicadas 2.0–2.3: record 1/2, Frame3 (raíz con scope 2; nodo hijo con scope 1), Frame10,
Frame11 y abort 2, que son también los únicos formatos que se escriben. Los formatos de
prototipo que ninguna versión publicada llegó a escribir (Frame 1/2 y 4–9, abort 1, lifetimes
abiertos en 7/8/9) se rechazan antes de cualquier IO: `:invalid_continuation_frame` en el agente e
`:invalid_record` en una composición. Los bytes escritos por 2.3.0 en
`test/fixtures/published-2.3.0` prueban la restauración. No hay migración automática. La
compatibilidad es direccional: los lectores antiguos rechazan los formatos nuevos.

*Store atómico propio.* No es un contrato público: el reducer, los recibos y las reglas CAS son
internos y pueden cambiar entre versiones. Un Store propio implementa solo los callbacks de
snapshot; sin `capabilities/1` informa `continuation: :none` y las continuaciones lo rechazan con
`:unsupported_store_capability`. El dispatcher sigue validando cada respuesta de los adaptadores:
`transition/4` devuelve el recibo nuevo con el registro de su transacción (revisión `expected+1`,
o 1 desde `:absent`), un replay el recibo original con el registro actual y un delete confirmado
`%{record: nil, receipt: nil, replayed: false}`; cualquier otra respuesta produce `:invalid_store_return`.

**Invariantes y guards.**
- **El acuse prueba el commit, no da permiso.** Un recibo repetido nunca sustituye un claim ni un `begin_effect` frescos. Motivo: un ACK perdido no puede abrir una vía de replay.
- **`begin_effect` se confirma antes de cada IO de modelo o tool, y el outcome después.** Tras el ACK, el loop revalida Scope y deadline justo antes del despacho. Motivo: la espera de persistencia no amplía el permiso de IO.
- **Recuperación autorizada.** `recover` revoca el lease vencido. Un retry de
  lectura necesita autorización, una época nueva y otro intent confirmado.
  El intento anterior conserva uso desconocido. Una escritura con consulta
  se confirma por su clave. El retry manual de una escritura ordinaria
  conserva la aceptación expresa del riesgo de duplicado.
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

El [perfil de caos](../development/verification.md#caos-de-clúster) conserva
un historial por semilla de llamadas, acuses y commits de PostgreSQL, con
diarios inline y segmentados. Comprueba claves de efecto, revisiones por
`record_id`, épocas de escritura, lápidas selladas y uso desconocido. Una
partición real de `:global` admite vistas distintas del registro de procesos.
Dos réplicas prueban la autoridad sobre la misma revisión del Store y solo
la vigente obtiene el permiso de escritura.
- ETS y PostgreSQL pasan al reducer el diario validado bajo el bloqueo.
  La proyección SQL del lease comprueba su época y carga el cambio de
  anchura del timestamp contra la capacidad restante. El Store coteja
  el acuse y el candidato se valida en el mismo CAS.
- **Respuesta duradera JSON-portable con claves únicas.** En caso contrario se devuelve `:invalid_checkpoint_response` y el intento queda abierto.

**Decisiones vigentes.**
- Una fila CAS por ejecución con un reducer cerrado, solo datos, sin callbacks — descartados event sourcing, una tabla por frame y un motor de workflows.
- En Server, Frame 3 confirma la salida aceptada en el snapshot del
  `finish`. La misma valla y el mismo acuse cubren historia y proyección.
  Las transiciones siguientes conservan las posiciones del prefijo
  confirmado. El Writer puede omitir las filas si falta espacio para el
  checkpoint. Un reintento usa el mismo comando despachado.
- El CAS de cancelación dirigida de Frame 3 recorta el turno con la historia
  decodificada durante la validación del registro. Conserva las filas
  aceptadas del prefijo y el diario de efectos. Valida el snapshot candidato
  antes de confirmar la revisión y su recibo.
- PostgreSQL puede activar el esquema v3 y `segments: true`. La fila CAS
  conserva un manifiesto ordenado con SHA-256 del JSON completo. Cada
  referencia pertenece a la clave física del padre. El mismo commit escribe
  los segmentos nuevos, la revisión con su recibo y retira los segmentos
  sin referencias. Al podar un registro elegible, PostgreSQL borra sus
  segmentos en cascada. Una lectura normal resuelve todo en una sentencia.
  Un escritor resuelve los segmentos después de bloquear el padre, con la
  revisión ganadora ya visible. El reducer recibe el mismo JSON y comprueba
  el ledger, el coste cualificado y los recibos con los códecs vigentes.
  PostgreSQL escribe el JSON que validó el reducer dentro del CAS. Al crear
  una fila, el escritor obtiene esos bytes de la validación posterior al
  `INSERT` y a su nueva muestra de reloj. Los cortes reinician en el primer
  objeto de un array JSON serializado. Así se reutiliza su primer segmento
  cuando cambia el objeto contenedor. Los manifiestos v3 existentes se
  comprueban con sus referencias y digest almacenados.
  La migración v3 comprueba los tipos de columnas preexistentes bajo
  bloqueo de tabla. Para snapshots inline y segmentados, el mismo lector
  JSON coteja la revisión bajo bloqueo de fila y admite NUL escapado.
  El descriptor inline detecta el manifiesto y repite la lectura con la
  proyección segmentada en una sola vista MVCC. Bajo bloqueo, un escritor
  inline puede reemplazar el cuerpo y retirar sus fragmentos en un commit.
  Server, Session y Jobs validan el descriptor antes de iniciar el runtime.
  Doctor comprueba el DDL para el descriptor configurado. El ensayo de
  despliegue escribe un documento segmentado y lo lee por réplica.
- Writer efímero enlazado a la raíz que desaparece mientras espera al humano — el callback `ask` bloqueado no sobrevive a una VM nueva.
- `decide` solo persiste datos; reanudar es otro paso (`resume` o un job) — permite encolar en la misma transacción SQL que la decisión.
- Bandeja `pending/2` + `decide(request)`/`supply_result(call)`, con binding por item y no por revisión — evita que cada consumidor reconstruya la identidad desde el JSON persistido y permite decidir un lote leído una vez.
- Un único `admin_reply` para toda mutación, con `record`/`receipt` solo en diagnóstico — el consumidor lee `status` y `continuation` sin depender del formato almacenado.
- Deny por llamada que no termina el run; para parar, `:cancel` — el modelo puede adaptarse, como con un deny de política.
- La decisión persistida liga la llamada aunque cambie la política vigente; la edición se revalida al reanudar — un registro alterado no puede ejecutar args sin digest ni saltarse la validación.
- Compactación de recibos en `start` con ventana anti-reuso de 64 runs — una conversación duradera no tiene fin por recibos y la deduplicación sigue cubriendo los runs recientes.
- `list_runs/2` filtra el estado después de leer candidatos del ámbito.
  PostgreSQL acota el rango de claves por namespace antes del límite.
- `:executing` y `:claimed` comparten el predicado con `recover` — un solo cálculo de estado para la consulta y el listado.
- `Continuation.get/2` y `Server.continuation/2` devuelven
  `:continuation` desde la misma revisión que las referencias de catálogo.
  Es la referencia del acuse administrativo en `:ready` y `:approved`.
  En otros estados vale `nil`. El claim comprueba el CAS y los bindings.
- Las raíces Composition/Flow exponen `retryable_effects: []` — sus transiciones no admiten retry ni reconcile, y se evita ofrecer una acción inviable.
- La clave de idempotencia se entrega en `RunContext.idempotency_key`/`ModelRequestParameters.idempotency_key` (cabecera `Idempotency-Key` en el perfil Chat de ReqLLM) — la deduplicación depende del proveedor.
- `prune_page` busca el primer `delete-N` libre a partir de la revisión leída — un recibo del host podía ocupar `delete-<rev>`.
- `reset_snapshot` mantiene la ejecución y los recibos. Un terminal
  con historia abierta exige `reset/2` (`:reset_required`).
- `create_cancelled` y `fence_admission` actúan como barrera del abort de Server — matar al writer no cancela un create que ya se envió.
- En un C7 pausado, `abort_run/3` usa un `cancel` con el ID de run y
  compara el lifetime y la revisión observada en `pending` o `ready`.
  Si el turno ya se reanudó, Server usa esa revisión inicial o un
  recibo del intento propio. El CAS compite
  con cualquier intento o efecto cuyo guardado ya se haya enviado.
  Si `finish` ganó, el abort devuelve `:run_not_active` y el trabajador
  sigue hasta entregar su terminal. Si el cancel gana, el Server detiene
  al trabajador antes de publicarlo. El parcial usa el contador del ledger.
  Un dueño restaurado lista el turno bloqueado con su ID. El cancel por ID
  verifica el lifetime y el intento observado, incluso con el lease vigente.
  La admisión rechaza turnos nuevos en `:blocked` con `:continuation_pending`.
  Los recibos existentes siguen disponibles.
  El mismo CAS corta el snapshot en el inicio del turno y conserva la
  historia y las filas aceptadas anteriores. Mantiene el frame y los
  efectos del turno cancelado como evidencia de conciliación.
  Un conflicto devuelve `:continuation_abort_conflict`. Si el ACK se pierde,
  `checkpoint/2` reintenta el mismo comando y revisión. El diario devuelto
  puede ser posterior. La revisión y el estado del evento proceden del
  recibo del cancel. Si `Server.supply_result/4` cierra la incertidumbre de
  una cancelación, emite el terminal `:cancelled` con la revisión del
  resultado suministrado. El dueño adopta cancelaciones externas al cerrar
  el intento o detectar la pérdida de su claim. Mientras está bloqueado,
  vuelve a leer el journal con una espera creciente hasta 5 s. Un cierre
  por reconciliación libera el turno y emite el evento con el recibo nuevo.
  La repetición del recibo conserva el evento único.
- La reconciliación de modelo autoriza la propuesta portable y después ejecuta el códec y el preflight — una política que deniega no ejecuta código del host.
- `max_checkpoint_bytes` (J) mide el token completo; la cota pública es 2H+P+J+64 KiB — el comando del checkpoint contiene historia y frame.
- El fallo de un códec (`raise`/`throw`/`exit`) se captura en `Frame` y se informa como `:model_state_not_persistable`/`:model_state_not_restorable` — el writer no cae y el registro sigue íntegro.

**Límites conocidos.**
- No hay exactly-once ni rollback de efectos externos. Entre el ACK de `begin_effect` y la API externa puede perderse el fence: ese caso queda incierto.
- Un run admite 1024 recibos. Entre runs solo se conserva el último recibo de los 64 anteriores más recientes: reutilizar IDs de un run más antiguo no se detecta, y el ACK perdido de una escritura de un run anterior compactado da `:conflict` (se resuelve con `get/2`).
- Composition y Flow admiten ediciones del checklist según la política de Plan
  del nodo. La conciliación de modelo y de escrituras con callback se dirige
  a la hoja. El retry de tools en una hoja activa se limita a lecturas. Las
  llamadas diferidas y `reconcile/5` siguen fuera de su contrato. La poda
  admite `completed`, `failed`, `cancelled` y `expired`.
- Tras borrar un registro ya no se garantiza la deduplicación: un job que encuentra `:not_found` arranca un run nuevo.
- Las páginas observan los cambios entre lecturas. Un filtro de estado o
  snapshots clásicos en el ámbito pueden dejar una página vacía con cursor.
- Postgres usa hasta 5 s para una transacción. El latido rechaza horizontes
  vencidos antes de tomar una conexión. El plazo de espera del lock SQL
  se acota al horizonte vigente. La DDL, los backups y la disponibilidad son
  responsabilidad de la aplicación.
- Las copias en memoria y la serialización son posteriores a la materialización; no hay una cota dura de RAM antes de decodificar.
- Los callbacks del host que ya han empezado no se interrumpen. Tampoco hay CAS global entre la fila de Session y la del agente.

### Borrado de una conversación por sujeto

El host autoriza el borrado estable `Retention.erase/3` con el Store con ámbito y el ID lógico
del sujeto. Puede ser un agente, una Session, una Composition o un Flow.
Los workflows conservan su clave física C7 de agente. El runtime valida el
tipo del registro antes de cerrar esa clave. Session usa su clave de
snapshot y deja las continuaciones de los participantes bajo su propio
control de acceso.

`Retention.inventory/2` proyecta un diario o snapshot de hasta 8 MiB.
Página por hasta 100 referencias con cursor ligado al sujeto y a la
proyección. Devuelve los IDs de run e hijos que aún constan, referencias
de Jobs, resultados almacenados por referencia y copias de proveedor. Para Session
incluye las referencias a las continuaciones vinculadas. El host resuelve
el handle de cada almacén y proporciona los ámbitos de memoria y las
referencias fuera del diario. Un cambio en la proyección invalida el cursor.
Las entradas `{:conversation, id}` identifican los registros de aplicación
de la familia que el host borra tras confirmar la limpieza del Store.

1. El Store confirma una lápida `:closing` para el sujeto. Impide una
   nueva activación y un nuevo claim o turno. Las transiciones del dueño
   actual pueden terminar el trabajo admitido y confirmar cancelaciones.
   La barrera devuelve los IDs de seguimientos que borra en toda la familia.
2. La operación identifica Servers y Sessions locales con ese Store y
   acepta PIDs de dueños remotos conocidos. Server drena en el límite de
   turno y confirma sus cancelaciones. Session termina tras la operación
   en curso. Salir libera el búfer del dueño. Una espera sin confirmación
   conserva los datos con `:drain_unconfirmed`.
3. Bajo el mismo límite de escritura que el resto del Store, la operación
   comprueba el diario. Borra raíz, proyecciones de lease, fragmentos y
   recibos de admisión en una sola mutación del backend. Un claim pendiente
   deja `:closing`. Una incertidumbre activa o histórica sin reconocer o
   una deferral externa abierta deja el diario, su snapshot y los recibos
   retenidos. En `:sealed`, se permiten comandos administrativos de
   entrega, conciliación y cierre. La
   ejecución nueva sigue bloqueada después de un borrado confirmado.
4. Los backends asociados borran por clave cuando la eliminación primaria
   está confirmada. Un callback ausente devuelve `:unsupported`. Los
   Jobs durables mantienen una lápida para la admisión y para su diario.
   Eval durable busca el juicio por el mismo ámbito, run, evaluador y versión
   usados para admitirlo. Una notificación o exportación con acuse pendiente
   conserva su recibo. Los resultados y notas esperan mientras un Job o
   Eval conserva evidencia pendiente. Oban cancela una entrega que observa
   la lápida.
5. El recibo enumera una sola vez cada almacén en orden fijo. `:jobs`
   conserva el orden de las asociaciones del host. `:follow_ups` enumera
   los IDs confirmados en la barrera de esa llamada. Las copias de
   proveedor se entregan como `{{:retained, :provider_copy}, referencia}`.
   La referencia contiene proveedor, tipo e ID. El host borra allí tras
   resolver las operaciones abiertas. Un ID de respuesta de un perfil
   stateless solo entra si el host aporta evidencia de guardado.

Una familia de bifurcación usa el mismo marcador de retención para el
origen y hasta 64 ramas, incluidas las bifurcaciones de otras ramas. El
Store registra el vínculo y el snapshot inicial en una sola mutación.
PostgreSQL y ETS conservan esos datos en el nivel de formato 1. La primera
creación C7 de una rama sustituye el snapshot inicial con un CAS ligado
a su contenido. El diario, los recibos y el uso de la rama comienzan con
su propio run. Inventario incluye los IDs de conversación conservados.
Al alcanzar 64 ramas, bifurcar o regenerar devuelve `:fork_limit`.
`Conversations.discard_fork/2` retira un snapshot inicial siempre que
carezca de dueño y admisiones y la familia conserve sus referencias.
El Store comprueba y retira el vínculo bajo su cerco de retención y
sella solo ese ID. Una regeneración rechazada aplica la misma operación
cuando hay constancia de que la rama inicial sigue siendo la creada.
El borrado drena también los dueños de las ramas y mantiene la evidencia
de toda la familia si algún miembro tiene un efecto retenido. Tras
borrar, las lápidas guardan huellas y una generación. Los IDs se pueden
reutilizar por separado al vencer una lápida finita.

PostgreSQL guarda un marcador por clave física en la misma tabla, con una
huella del identificador. Los escritores con ámbito toman un bloqueo
compartido sobre el marcador y el borrado lo toma exclusivo. Los vínculos
de SQL 3 y 5 eliminan fragmentos y filas de recibos. ETS guarda el marcador
y muta el resto bajo su GenServer. Por defecto la lápida dura lo que dure el
almacén. El token vincula drenaje y limpieza a la misma lápida, incluso si
la clave se reutiliza tras vencer. Con `:tombstone_ttl`, el plazo se calcula
con el reloj del Store al confirmar el borrado de los almacenes solicitados.
Las llamadas concurrentes y los reintentos conservan el plazo ya sellado. Las lápidas
retenidas siguen activas hasta resolver su evidencia. Actualizar todos
los escritores antes de activar el borrado. Mantener la lápida mientras
pueda llegar una referencia antigua. Si se pierde el acuse, el inventario
previo conserva las referencias al proveedor. El host gestiona copias,
backups y datos de sus exportadores.

Los instaladores supervisan `Store.Postgres.Maintenance` después del Repo.
El hijo estable cubre la tabla de snapshots configurada y la tabla por
defecto de Jobs. La migración unificada 1 instala índices parciales por
vencimiento de lápida y por clave de enlace con collation `C`. Cada pasada
retira hasta 100 lápidas vencidas por tabla y comprueba hasta 100 enlaces
mediante un cursor por tabla. Un bloqueo de fila protege la lápida o el
enlace que se borra. El hijo difiere filas bloqueadas a otra pasada.

El intervalo arranca en 5 s, se duplica hasta 60 s sin borrados confirmados
y vuelve a 5 s tras un borrado confirmado. Un fallo por tabla emite
`[:exagent, :store, :postgres, :maintenance_failed]` con el Repo, la tabla y
un diagnóstico sin contenido. El barrido exige los índices. Doctor comprueba
los de snapshots en `--check-store` y el de Jobs en `--check-jobs`.

Jobs distingue los IDs nuevos de admisión ordinaria por su nonce de
19 bytes. Los IDs anteriores y los de Eval conservan su formato de
16 bytes y sus lápidas individuales. La poda física de admisiones
ordinarias compara el reloj de PostgreSQL con el plazo del recibo y
con el plazo codificado en el ID. Un índice parcial por vencimiento acota
la búsqueda, incluida la sonda sin filas para borrar. Un watermark único de la tabla
avanza en la misma transacción que retira las filas. La admisión
ordinaria comparte el bloqueo del watermark y cerca cualquier alta
nueva con plazo igual o anterior, incluso si retrocede el reloj.

Una edición manual de PostgreSQL puede dejar proyecciones sin raíz o con
una raíz fuera de claim. SQL 6 mantiene el orden de página y devuelve esas
filas con su clave y motivo bajo `:issues`. Recovery las cuenta como
rechazadas, avanza el cursor y procesa el resto de la página. Doctor
`--check-recovery` detecta la primera proyección inválida, incluso si aún
no ha vencido. La verificación usa claves y cabeceras.

### Sobre sellado para el contenido (diseño 3.x)

La futura versión del frame separará un encabezado de control de un payload
opaco producido por un códec opcional del host. El formato actual se sigue
escribiendo y leyendo en esta ola. SQL debe poder consultar los siguientes
campos sin abrir el contenido.

| Consulta | Control en claro |
|---|---|
| Inventario, locks y CAS | Clave física del Store con clase, namespace e ID de raíz. Reloj de actualización y discriminador de formato. SQL 2 lee hoy la presencia de `record_version`, el `agent_id` físico y la `revision` del snapshot en `data`. El nuevo encabezado debe cubrir esas lecturas y ligar el cuerpo al CAS. |
| Listados y Recovery | `continuation_header` v1 contiene clave de sujeto, `record_id`, revisión, fecha, estado, pendientes, marca de segmentos y referencias de tipo, definición, política y modelo para el censo. SQL 6 usa el estado en la posición 5 y el namespace derivado de la clave. |
| Lease y receipts | SQL 6 lee `lease_until` y la clave de la proyección. El runtime conserva también versión, `record_id`, `owner_id`, `attempt_id`, `fence` y límite para validar la concesión. SQL 5 usa clave de ámbito, clave del recibo, `admission_scope`, `admission_expires_at` y el discriminador del watermark. |
| Fragmentos y borrado | Padre, referencias ordenadas, clave e ID de cada fragmento, digest y discriminador de manifiesto. SQL junta los bytes por referencia y posición. El marcador de borrado usa la huella de la clave de sujeto y su fase. |
| Jobs y almacenes asociados | Jobs usa ámbito, ID, token y metadatos de admisión, expiry, fase, lease de inicio, revisión retenida, estados de entrega y exportación y un diagnóstico acotado de la entrega. Memory compara ámbito y versión. ResultStore usa huellas de ámbito, run y referencia, expiración y longitud almacenada. |

El payload incluye historial, prompts, instrucciones, razonamiento,
argumentos, resultados, evidencia de callbacks, metadatos del host y
datos de ejecución que sólo consume Elixir. El códec y el formato deberán
autenticar la unión entre cabecera, identidad y payload. El digest de
fragmentos y la comparación del cuerpo deberán operar sobre los bytes
sellados. La migración futura requiere lectura de los frames previos,
pruebas de CAS y recuperación con ambos formatos y una estrategia de
rotación de claves del host.

### Respuestas de modelo diferidas (future)

La primera adopción sería opt-in en `Jobs.Durable` y en Eval cuando use ese
backend. Queda condicionada a una versión oficial de ReqLLM que incluya ambas
APIs y se cualifique con el pin nuevo. En `main`, Responses permite someter,
consultar y cancelar por ID en el mismo proyecto. Batch de Bedrock devuelve un
ARN y permite leer estados y decodificar resultados Converse por `record_id`.
El host prepara y custodia los objetos S3. La primera entrega usaría
respuestas buffered y Bedrock de texto. [ReqLLM #1303](https://github.com/agentjido/req_llm/pull/1303)
· [ReqLLM #1301](https://github.com/agentjido/req_llm/pull/1301)

El canario de ReqLLM main verifica el contrato HTTP de Responses Background
en loopback. Cubre envío, consulta, cancelación y un solo POST cuando se
pierde el acuse. [Canario](../development/verification.md#canario-de-reqllm-main)

1. **Admisión y envío.** Confirmar el intent C7 y su reserva antes de enviar.
   Ligar la huella de la petición y la hoja al ámbito del proveedor que puede
   consultarla de nuevo. Tras el acuse, guardar por CAS una referencia acotada
   al ID de Responses o al ARN y `record_id` de Bedrock. Guardar la clave de
   envío autorizada para Bedrock y las referencias S3 si hacen falta. El diario
   protege estas referencias. Las credenciales quedan en el host.
2. **Espera.** Un acuse sin terminal deja el efecto abierto y consultable. Jobs
   confirma `retry_at` con el reloj del Store, suelta el claim y vuelve a
   consultar bajo la autoridad de Recovery. La consulta tiene un plazo propio
   y respeta el vencimiento original. Un wake duplicado puede volver a leer el
   mismo handle. El CAS acepta el terminal una vez para el intent y la hoja
   originales. Los eventos exponen el estado sin las referencias del proveedor.
3. **Terminal.** Normalizar la respuesta mediante ReqLLM publicado y pasarla
   por los mismos controles de portabilidad, retención, argumentos R1.2 y
   guardrails que una respuesta buffered viva. Un éxito completo va por la
   conciliación de modelo de la hoja. Un batch parcialmente completado se
   resuelve por ítem con evidencia de su `record_id`. Un fallo o cancelación
   remota confirmada necesita una transición de cierre con evidencia propia.
   El uso desconocido sigue siendo desconocido. La liquidación aplica solo
   la evidencia cualificada del intento original.
4. **Pérdida de acuse y cierre.** Antes de guardar un handle solo hay un
   intent incierto. En OpenAI queda en Recovery hasta verificar el ID por una
   vía autorizada. Para Bedrock, persistir `clientRequestToken` permite
   investigar el envío con su garantía de idempotencia. Cualquier método para
   recuperar el ARN con ese token requiere cualificación antes de usarlo.
   Un timeout, un 404, la caducidad de los datos o un acuse perdido no prueban
   que el trabajo no se ejecutó. Cancelar o vencer el run conserva la evidencia
   y nunca vuelve a abrirlo. La cancelación remota, si se admite, requiere una
   orden autorizada y un acuse verificable.
   [OpenAI Background mode](https://developers.openai.com/api/docs/guides/background)
   · [Bedrock CreateModelInvocationJob](https://docs.aws.amazon.com/bedrock/latest/APIReference/API_CreateModelInvocationJob.html)

La implementación futura debe definir la transición y el formato versionado
del acuse pendiente en C7, con lectura de Frame3/10/11 ya publicados. La
cualificación debe cubrir pérdida de acuse antes y después del CAS, entrega
duplicada, pérdida de acceso al handle y carreras de cancelación y terminal
en ETS y PostgreSQL. Se requiere loopback con stock y cualificación real
opt-in para ambos proveedores. La propuesta se queda en diseño.

## 9. Coordinación multiagente, trabajos en segundo plano y evaluaciones

**Responsabilidad.** Componer agentes sin un motor de grafos: delegar un subagente
como tool dentro del ámbito del padre, ejecutar secuencias, routers y fan-out/fan-in
durables definidos por el host (`Composition`, `Flow`), lanzar trabajo volátil fuera
del run (`Jobs`) y medir la calidad de un agente sobre casos repetibles (`Eval`).

La suite opt-in `coord32` verificó estas capas con Haiku 5.5 y ReqLLM 1.31.0
y 1.32.0. Ambas ejecuciones pasaron los 41 oráculos con 17 admisiones.
El 5 de diciembre de 2026, una composición reanudada desde ETS conservó el
efecto del primer ToolStep y completó su paso de modelo. Ocho actores con
jobs simultáneos consumieron un turno de proveedor por vez. Durante una
petición ya enviada, `Actors.stop/2` retiró la entrega a la encarnación
anterior y `Jobs.cancel/2` canceló el job independiente. El recibo conservó
el uso desconocido. [Casos y límites](../../test/support/live_qualification/README.md#coordination-on-direct-anthropic-haiku-32)

En la cualificación de carga `coordload32`, 64 actores recibieron su
respuesta de Haiku una vez, con un pico de 16 peticiones enviadas a la
espera de respuesta. Las 50 paradas explícitas bajo la semántica de W4
retiraron el trabajo en curso y su entrega. Un crash del trabajador durante
la espera HTTP permitió al reemplazo recibir el resultado tras restaurar
su checkpoint en PostgreSQL 18.7. Una composición de doce pasos conservó
los resultados confirmados al matar al dueño en tres límites de escritura.
[Casos y alcance](../../test/support/live_qualification/README.md#coordination-under-load-on-direct-anthropic-haiku-55)

**Módulos.**
- `ExAgent.Coordination`: `delegation_tool/2` (agente como tool).
- `ExAgent.Handoff`: destinos que un modelo puede pedir para terminar un turno.
  `Session.handoff/3` cambia el actor por orden del host.
- `ExAgent.Coordination.Composition`: secuencia durable fail-fast (`new/1`, `binding/1`, `validate_binding/2`, `run/3`, `resume/3`).
- `ExAgent.Coordination.Flow`: router (`kind: :router`), paralelo plano (`kind: :parallel`) o plantilla por elemento (`kind: :map`) durable (`new/1`, `binding/1`, `run/3`, `resume/3`).
- `Coordination.WorkflowBinding` (interno) valida las identidades persistidas que leen `Continuation.Frame` y `Continuation.StructuralSnapshot`; el host aporta la definición ejecutable.
- `ExAgent.Jobs`: almacén GenServer volátil con su propio `Task.Supervisor`.
  `Jobs.Durable` usa Oban y PostgreSQL. Ambos exponen la vista `Jobs.Job`.
- `ExAgent.Eval` con `Eval.Case`, `Eval.Evaluator`, `Eval.Result` y `Eval.Report`.
- Internos relacionados: `Continuation.Delegation` (descriptor durable y catálogo), `Continuation.Writer/CompositionRestore/Worker`, `ExAgent.Judge` (veredicto del revisor), `Message.Transcript`.

**Contrato público.**

*Traspaso solicitado por el modelo.* `ExAgent.new(handoffs: [...])` publica
una tool `transfer_to_<id>` por entrada de `Handoff.new/1`. Los permisos,
la revisión de argumentos y los guardrails de tool pasan por la admisión
normal. El sucesor empieza al cerrar el lote sin fallo fatal. Dos solicitudes
de traspaso en el mismo lote lo rechazan antes de los efectos. El run
conserva su identificador, plazo, políticas y ledger. Los límites del
destino añaden restricciones al mismo ledger. El especialista recibe una
vista acotada de texto y, por opt-in de la entrada y capacidad del modelo,
imágenes del último input y del lote. `:share_audio` da permiso por salto
a clips del último input. Los clips conservan MIME y Base64. La vista
redacta los nombres de audio. El texto puede mostrar los nombres de otros
archivos. `:share_file_references` permite reenviar las referencias del
último input por salto. Su texto dice `[file attachment]` y omite el URI.
La suma del tamaño codificado de cada adjunto ocupa como máximo
la mitad del presupuesto de la vista, con prioridad de imágenes y luego
audio. Antes de enviar se exige `supports_audio_input` al modelo efectivo
tras los hooks. Fallback lo
exige en todas sus hojas. La vista omite firmas, razonamiento y argumentos
de tools. Los diagnósticos se convierten en avisos por estado.
El host conserva el historial nativo. `run/3`,
stream y Server producen la salida del especialista. En `Session.chat/4`,
el destino debe coincidir con una definición del roster volátil y pasar
la política de turnos. Los eventos específicos llevan solo identidad.
Los runs C7 de agente y los Jobs durables usan la transición persistida de
§8. Composition, Flow y el chat persistido de Session rechazan el catálogo.

*Delegación.* `delegation_tool(delegate, opts)`; `delegate` es `%ExAgent{}` o un builder
`(ctx, args -> %ExAgent{})`. Opciones: `:name` (`"delegate"`), `:description`, `:max_retries`
(1), `:prompt_arg` (`"prompt"`), restricciones del hijo (`:permissions`, `:approve`,
`:estimate_cost`, `:deadline`, `:max_concurrent_requests`) y `:continuation` (descriptor
durable: `definition`/`policy`/`model_ref` + `model_codec`). Una clave desconocida o
repetida, un valor de restricción inválido (mismas reglas que las opciones de run) o un
descriptor inválido producen `ArgumentError` al construir. El hijo se ejecuta con `ExAgent.run_child/4`;
la tool devuelve solo la salida. Si el hijo falla, el padre recibe
`{:tool_execution_failed, name, causa_del_hijo}`, sin el parcial del hijo. Un retorno
`:unknown` en el historial nuevo del hijo vuelve `:unknown` el resultado del padre. En un
run durable, `run_child` sin descriptor devuelve
`{:error, %RunError{reason: :continuation_child_descriptor_required}}` antes de cualquier IO.
Lo decide el `ExecutionScope`, que el Writer marca al abrir (marca en memoria, no persistida),
no el campo `continuation` del contexto, que el llamante puede reescribir.
`run_child/4` valida las opciones del llamante como `run/3`: la fontanería interna y
`:execution_scope` lanzan `ArgumentError` en vez de descartarse.

*Composition.* `new(id:, version:, steps:, kind: :sequence, failure_policy: :fail_fast)` → `t()`; una definición inválida lanza `ArgumentError`. Cada paso:
`:id`, `:agent`, `:model_codec` (`dump/1`, `load/2`), referencias `%{id, version}` en
`:definition`, `:policy`, `:model_ref` y `:output_ref`, y un mapper opcional `:input` (aridad 2:
input inicial y salidas confirmadas por ID; devuelve `{:ok, json} | {:error, reason}`) con
`:input_version`. Sin mapper, el primer paso recibe el input inicial y los siguientes la
salida anterior. Admite de 1 a 255 pasos, con IDs y versiones de 1 a 512 bytes.
`run/3` y `resume(definition, reference, opts)` exigen `:continuation` (configuración del
Writer). Opciones: `:root_options` (restricciones del ámbito compartido), `:step_options`
(`%{step_id => opciones de hoja}`), `:delegate_definitions` (`ExAgent.Catalog`
o hasta 255 entradas `%{definition, policy, model_ref, load/2}`),
`:observability` y `:trace_context` (efímeras).
Las opciones de hoja (de `:step_options` y las que devuelve `load/2`) son las de `run/3` que
no fija el workflow (`:deps`, `:model_settings`, retención, `:on_progress`, `:permissions`,
`:approve`, `:estimate_cost`, `:deadline`, `:max_concurrent_requests`), validadas con
`Run.Config` como en `run/3`; las opciones inválidas del workflow lanzan `ArgumentError` y un resultado inválido de loader da `:invalid_delegation_definition`.
Los `usage_limits` de cada paso se configuran en su agente, no en `:step_options`.
El CAS de admisión de tools reserva hasta cuatro copias del resultado más
controles y recibos. El resultado canónico ya escapa sus caracteres de control.
Cada proyección como cadena JSON cuesta hasta el doble del slot de la hoja.
Si se supera el presupuesto compartido del diario, el rechazo indica bytes
requeridos y cota. Se aplican el límite de checkpoint y la retención de la hoja
también al ejecutar sobre un manifiesto.

*Flow.* `new(id:, version:, kind:, steps:, ...)`. Cada rama usa el descriptor de paso de
Composition sin mapper: todas reciben el input raíz. El router necesita `select/1` (devuelve
`{:ok, id_declarado} | {:error, reason}`) y `select_version`. `merge/1` es opcional (recibe los outcomes portables en
orden de definición, devuelve `{:ok, json} | {:error, reason}`) y requiere `merge_version`; sin él, el resultado es esa lista.
`failure_policy: :fail_fast | :collect`, `max_concurrency` 1..32 (por defecto 4), 1..32 ramas,
y `max_result_bytes` y `max_branch_result_bytes` en 1..65 536 (por defecto 64 KiB).
Una definición inválida lanza `ArgumentError`. Las opciones de `run`/`resume`
son las de Composition.

El Writer supervisa las tareas de `input/2`, `select/1` y `merge/1` y conserva
la capacidad de renovar la reserva. Se aplica el plazo más corto de la raíz,
del intento y, para `input/2`, del paso. El Writer descarta respuestas tardías
y termina la tarea si vence un plazo o pierde la reserva. La función debe ser
pura y recibir sus datos sin depender del proceso llamante. Un selector o
merge admitido que se interrumpe requiere recuperación explícita.

La variante `:map` recibe un `:template` sin mapper y un `:max_items`
de 1..32 (por defecto 32). `run/3` toma una lista de elementos con ID único y
valor JSON. El CAS de creación fija el manifiesto, el orden y la plantilla.
La entrada raíz es `nil`. Cada hoja se liga a su posición, ID y prompt.
El resultado y el merge usan los IDs y el orden del manifiesto. `:collect`
es el valor predeterminado. `:step_options` usa el ID de la plantilla.

Una rama directa puede certificar el veto de una salida estructurada por tool.
Cada validador debe declararse `{:pure, fun/1}`; `:output_ref` versiona la
cadena. El Writer comprueba dueño, intento y rama. La resolución `veto` liga
la decisión a la petición confirmada, el descriptor de salida y el hash de
la llamada seleccionada. El reducer valida la evidencia sin ejecutar código
del host. El CAS de cierre añade el retorno de rechazo y el error portable.
Exige el drenaje del subárbol y efectos conocidos de esa rama. `:collect`
mantiene el fallo para el merge. `:fail_fast` bloquea la admisión desde el
veto confirmado. Tras recuperar el lease, Flow cierra ese veto antes de
restaurar los agentes de la rama.
Si un validador devuelve un error y falta alguna declaración de pureza,
el fallo vivo incluye `hint: :flow_output_veto_requires_pure_validators`.
El motivo sigue siendo `{:output_validation_failed, reason}`. La rama
sin certificar detiene el workflow y deja el claim abierto.

*Resultado de un workflow.* `{:ok, %ExAgent.Coordination.Result{}}` con `status: :succeeded | :paused`, o `{:error, %RunError{partial: map}}`
con `:failed`/`:cancelled`. El mapa contiene `output` (la del último paso o la del merge),
`steps` (por orden declarado: `id`, `index`, `run_id`, `status` en
`:not_started|:running|:paused|:succeeded|:failed|:cancelled`, `input`, `output`, `output_name`
(la tool de salida elegida, como en `ExAgent.Result`, leída de la resolución de salida
persistida; `nil` en texto, native y registros sin esa evidencia),
`output_omitted`, `error` portable y `messages` retenidos), `usage`, `usage_status`, `request_count`, `tool_calls`,
`cost_cents`, `cost_status`, `continuation` (referencia v1: `id`, `record_id`, `revision`,
`run_id`, `attempt_id`), `continuation_checkpoint` (token de reintento), `attempt_id`, `error_step_id`
y `error_phase`; con un token pendiente, también `max_checkpoint_bytes`, `continuation_retention`,
`effect_attempts` e `historical_uncertainty`, declarados en el struct. Las historias pertenecen a los pasos.
Ambos workflows exponen `output_omitted`.
Las fases son `:open | :prepare | :mapping | :select | :execute | :merge | :checkpoint`.
El motivo vivo de un paso o rama fallidos es el suyo (`{:capability_failed, …}`,
`{:max_steps_exceeded, n}`), también en Flow. La relectura de un fallo devuelve
`{:workflow_failed, error_portable}` con la fase y el paso confirmado. Cancelación y
expiración devuelven su motivo y estado `:cancelled`. La relectura terminal no reclama el registro.

*Formatos persistidos.* Identidad portable `composition_definition_version: 1` (`kind: "sequence"`,
pasos con `input_kind` `initial|previous_output|host`) o `flow_definition_version: 1` para
router y paralelo. El binding de Flow v2 liga la plantilla y la cota de `:map`.
Cada identidad lleva un `fingerprint` SHA-256 canónico y tiene un máximo de 65 536 bytes JSON. Se guarda en
Record2 con `execution.kind = composition` (sin `request_id` ni `model_ref`). El productor de
secuencias es Frame10 y el de Flow es Frame11. Flow v2 añade el manifiesto de hasta 65 536 bytes
en el Frame11. Las hojas conservan Frame3. El journal admite como máximo 8 MiB.
Cada validación estructural comprueba el ledger común una vez y proyecta
sus entradas por nodo. Una transición puede reutilizar la gramática de un
frame y la historia decodificada cuando sus respectivos valores coinciden
exactamente con el diario que ya validó. Los enlaces, intentos, usos y
reservas se comprueban contra el candidato.

*Jobs durables.* El host resuelve por ámbito y definición versionada un agente
Frame3 o una tool ordinaria. La admisión y el primer aviso Oban comparten una
transacción en el Repo PostgreSQL. La ejecución tiene ID, caducidad y presupuesto
propios. Cada entrega lee el recibo y C7. Solo una reserva SQL puede iniciar
un registro ausente; la creación exige también la valla `:absent`. La salida
acotada se confirma con el terminal C7. El envío al Server tiene su propia
reserva, porque un acuse perdido puede ocultar un turno ya admitido.
Un rechazo en la admisión de la primera petición con preparación repetible
libera la reclamación de Job mediante CAS. El Store comprueba dueño, intento,
fence, lease y un Frame3 inicial sin efectos. La revisión guarda un
`job_refusal` opcional con la demora acotada y la hora de despertar. Un plazo
vencido o presupuesto activo agotado cierra el registro como `:expired`. Solo
se cobra el tiempo activo de la entrega. La espera fuera del worker conserva
el resto del presupuesto. Oban aplaza las entregas tempranas. El primer intent
admitido retira el diagnóstico. Si falta SQL 1, la demora es desconocida,
la preparación carece de certificación o ya hubo efectos, el CAS guarda
la negativa y conserva el claim y su presupuesto. El lector acepta el `job_refusal` previo con
`wait_ms` y `retry_at`. La falta de esquema guarda razón y versión. Una
entrega con negativa confirmada y claim retenido termina sin aplazamiento.
El host verifica los efectos antes de recuperar y despertar el mismo job.
`Durable.status/2` y `Durable.wait/3` leen el trabajo confirmado sin tocar su
aviso. La espera incluye la cola del pool y las consultas del recibo y C7 en
un solo plazo en milisegundos. Al vencer, devuelve el último estado confirmado
o `:timeout` si no se completó ninguna lectura. `Job.diagnostic` tipa la
negativa y `Job.error` ofrece texto acotado. Un aplazamiento certificado en
`:ready` expone su `Job.retry_at` como `DateTime` UTC. Un Repo ausente da
`:unavailable`.
Los Jobs terminales exponen el uso cualificado y su coste estimado.
Los estados sin evidencia de coste conservan `cost_cents: nil`. Doctor
con `--check-jobs` y el alta comprueban el mismo esquema
de `exagent_jobs` en el Repo fijo.
Una entrega rescatada por Lifeline vuelve a leer la fila y el diario.
La recuperación de efectos inciertos mantiene el flujo autorizado de C7.
El worker se ejecuta fuera de transacciones externas. Cada alta nueva y cada
reactivación inserta una entrega en el Repo y prefijo del handle con la unicidad
Oban desactivada. El menor plazo de C7 y del ID gobierna la espera. La poda
borra el contenido y conserva la clave retirada para impedir su reutilización.
La tabla C7 de Jobs es `exagent_snapshots` en el esquema por defecto del Repo.
Si PostgreSQL confirma que falta, la lectura y el worker devuelven
`:missing_exagent_snapshots_table`. El host puede migrar y despertar el mismo
ID. El lookup de destino es puro. Devolver `nil` u omitir el callback
selecciona entrega solo por consulta. Un dueño desalojado deja el aviso pendiente.
El host decide cuándo restaurar el dueño existente y despertar la entrega.
Oban mide cada intento.

*Seguimientos programados.* `Tool.FollowUp` programa un Job pendiente con
`retry_at` en el Store de la conversación. El mismo reloj impone los
plazos y el Store arbitra el cupo por conversación. La construcción del
descriptor acepta un Store sin ámbito y produce la misma huella de
catálogo. La ejecución requiere el ámbito de la conversación. El
autorizador de Recovery valida `:deliver_follow_up` antes de restaurar
el dueño existente. El callback de opciones conserva la autoridad del turno.
El seguimiento espera un turno libre y usa el Budget de la definición
que ejecuta ese turno. Un turno abierto por un `JobNotice` requiere
`:allow_chaining` para programar otro seguimiento. La misma entrada
canónica determina el origen al reanudar.

La creación o inicio del turno C7 y la eliminación del Job pendiente son
una sola escritura. La referencia da el ID del turno y el diario conserva
un `JobNotice`. Dos avisos concurrentes pueden intentar la entrega. Solo
la escritura que encuentra el pendiente admite el turno. Una revisión
lista se puede entregar por `:on_ready`. La autoridad C7 decide qué hacer
con efectos inciertos. Los avisos de seguimiento llevan el tema como texto en
`JobNotice.follow_up` y se guardan como `job_notice_v1` en el nivel de Store 1.

El Server publica `:run_failed` y cierra el seguimiento que falla antes
de admitir efectos. El diario conserva el fallo y la conversación admite
otros turnos. Para una petición de modelo sin resultado confirmado, el
host puede abandonar el run por ID. Los efectos de tools sin confirmar
requieren reconciliación.

La cancelación explícita de la conversación elimina sus pendientes. El
inventario del sujeto los incluye bajo `:job` y la barrera de borrado los
elimina para toda la familia. PostgreSQL incorpora su tabla e índices en
la migración unificada 1. ETS conserva los pendientes durante la vida del
Store supervisado.

*Jobs.* `start_link(name:, max_running: 8, max_finished: 256, max_result_bytes: 65_536 (≥256), timeout: 900_000)`.
El host supervisa un proceso por ámbito y fija sus tools de envío y consulta a ese proceso.
Para un dueño activo de Conversations, el destino del aviso es `Conversations.via/2`.
`start(jobs, name, fun/0, notify: fn job -> _ end, timeout:)` devuelve `{:ok, Job}` o
`{:error, :busy | :job_id_in_use | :unavailable | {:delivery_unconfirmed, id}}`.
Un ID explícito permanece reservado mientras se retiene su trabajo o
se ejecuta su notificación, incluso tras expulsar el resultado.
`status/2` y `wait/3` devuelven
`{:ok, Job}` o `{:error, :not_found | :unavailable}`. Ambos backends
usan `status/2` para una lectura y `wait/3` para un presupuesto entero en
`1..4_294_962_295` ms. `cancel/2` devuelve
`{:ok, Job}` o `{:error, :not_found | :unavailable | :result_unconfirmed}`. `list/1` y
`list(jobs, status:, limit:)` devuelven `{:ok, [Job]}` o `{:error, :unavailable}`; una petición
desconocida recibe `{:error, :unsupported_request}`. Tools: `background(tool, jobs:, notify: fn job, ctx -> _ end, timeout:)`,
`agent_tool(jobs:, name:, description:, agent:, run_opts:, notify:, timeout:)` y `tools(jobs, max_wait_seconds: 60)`,
que añade `job_status`, `wait_job` y `cancel_job`. Las tools de envío devuelven
`"running" | "not_started" | "unknown"` (los dos extremos con `job_id`). `notify_server(server, job)`
devuelve `:ok`, `{:error, :job_running}`, un error de admisión del Server o
`{:error, :unavailable | {:delivery_unconfirmed, job_id}}`. El envío durable
usa `Durable.wake/2`. `notification/1` produce el texto para un job volátil.
`wait/3` y `wait_job` observan el resultado y la configuración `:notify`
gobierna su aviso. Usar `notify: nil` u omitir el callback elige recibir el
resultado solo por consulta.

Las consultas de los dos backends devuelven `%Jobs.Job{}` con ID, nombre,
estado, resultado acotado y diagnóstico si lo hay. `:backend` identifica
la procedencia. Los Jobs volátiles tienen marca de inicio y, al terminar,
marca de fin. Los durables tienen estados de operación adicionales y el recibo en
`:notification`. Las extensiones del otro backend quedan en `nil`.
Las tools `job_status` y `wait_job` comparten una proyección JSON.
Un snapshot confirmado incluye `job_id`, `name`, `status` y sus campos
opcionales disponibles. Un fallo de consulta lleva `job_id`, `status:
"unknown"`, `code` estable y `message` acotado.

Los Jobs volátiles emiten `[:exagent, :job, :start]` (`system_time`) y
`[:exagent, :job, :stop]` (`duration`, `status`). Los metadatos incluyen
`job_id` y `name`.

*Eval.* `run(target, cases, evaluators:, concurrency: 4, timeout: 120_000, evaluator_timeout: 120_000, repeat: 1, run_opts:)`
devuelve un `Report`; una configuración inválida, incluidos nombres de evaluador repetidos, lanza `ArgumentError` antes de ejecutar nada.
El target es `%ExAgent{}` o `fn input, run_opts -> {:ok, result} | {:error, reason} end`.
Con un agente, `Eval.Scenario.new(turns, max_turns: 16, reviewer: ...)` como
entrada representa una conversación por intento. Cada turno recibe historial
y modelo del anterior. Las decisiones del guion pasan por el revisor y el Store
C7 del host, con identidad nueva por turno. La trayectoria conserva los
mensajes nuevos y la contabilidad cualificada de cada turno para los evaluadores.
El informe agrega cada resultado acumulado de reanudación una sola vez.
La selección se fija al lote de la revisión observada. El supervisor conserva
subtotales de los turnos cerrados si se interrumpe el siguiente. El informe
de conversación guarda los turnos en el formato JSON versión 1 publicado
(las versiones internas previas a 3.0 se colapsaron en v1).

`Eval.Scenario.simulated/1` usa un `Eval.Simulator` con persona, objetivo
y condición de parada. El modelo genera cada mensaje de usuario a partir
de los intercambios visibles recientes. Una señal `[STOP]`, un target pausado
o el tope cierran la conversación. El host conserva la autoridad de revisión
C7. Las cuotas acumuladas del simulador son independientes. Las peticiones
de cada rol tienen una ruta propia en la misma cassette y sus contadores
se contrastan con sus respectivas entradas. Un intento sin cassette requiere
`allow_live: true`. En Mix CI se exige una grabación previa.

`Eval.Case.from_run/2` proyecta un resultado de agente asentado, la lectura
de un registro C7 de agente o la muestra que recibe un evaluador Online.
El host proporciona un nombre sin datos privados y un redactor explícito
para la entrada, la expectativa y la salida observada. El resumen C7
necesita una entrada autorizada por separado. Con diagnósticos, el
conversor puede recuperar la petición inicial retenida de ese mismo run.
En un terminal exitoso también recupera el texto aceptado que retuvo el
snapshot. Prioriza la proyección aceptada en conversaciones protegidas.
La proyección sólo lleva contenido devuelto por el redactor. La salida
observada queda en metadatos. El oráculo procede de la expectativa
declarada por el host o autorizada en la muestra.

`Eval.Capture.from_run/3` recibe un turno raíz de C7 leído con diagnósticos
tras la autorización del host. Verifica los modelos y resultados contra el
diario. El redactor elige los textos, nombres, argumentos, resultados y mensajes
de denegación que pasan al test. Los IDs de llamadas se regeneran. El uso
capturado conserva la disponibilidad y los subtotales de las métricas y omite
etiquetas y detalles libres. Un terminal incierto devuelve
`:unconfirmed_terminal` y un workflow devuelve
`{:unsupported, :continuation_workflow}`. Las resoluciones de diferidas
devuelven `{:unsupported, :deferred_tool}`. `:retain_failed_turn` permite
conservar la evidencia del último checkpoint de un agente raíz fallido
bajo el diagnóstico C7. La conversación vuelve a su prefijo aceptado.
El cierre atómico valida la evidencia contra el checkpoint y respeta el
límite de retención. El reset quita ese cuerpo optativo. El dueño puede
reiniciarse conservando el diagnóstico y los intents. El siguiente turno
confirmado o el borrado pueden retirar el diario cuando C7 permite el cierre.
La captura también liga las respuestas que sobreviven
en peticiones posteriores con sus huellas originales. Un veto de streaming
y un retorno ocultado mantienen
sus certificados sin entregar el cuerpo. Las respuestas purgadas y los
resultados cuyo cuerpo original se perdió devuelven
`{:capture_body_unavailable, cuerpo, causa}`. El arnés debe reproducir el
veredicto de guardrail y usa una causa sintética para un fallo fatal de tool.
`mix exagent.eval.capture` consulta el callback opcional `capture/1` de la
suite. Publica juntos el caso JSON y la cassette del arnés. El replay usa
TestModel, las decisiones redactadas y los sustitutos estrictos de tools en
un Store ETS aislado. La suite aporta el agente de prueba y el oráculo.

`ExAgent.Case` añade guiones de TestModel y aserciones ExUnit
para llamadas, salida, eventos y contabilidad cualificada. Los conteos de
tools reutilizan `Eval.tool_called/2`. El uso y coste usan la disponibilidad
del run y distinguen los subtotales, estimaciones y valores desconocidos.
El formato `exagent.eval_case` v1 guarda los casos JSON y la evidencia
redactada. Los parámetros ejecutables se aportan en el test.

El harness de prueba graba las peticiones completas en cassette v1 con

El harness de prueba graba las peticiones con la API de `Fixture` y

sustitutos explícitos de tools. La reproducción usa el lector existente.
[Guía](../guides/testing.md#turn-a-production-failure-into-a-ci-case)

`Case.new(name, input, expected:, metadata:, run_opts:, version:)`. `evaluator(name, fun/1, threshold: 1.0, model:, version:)`
recibe `outcome = %{case, output, result, error}` (con `:fixtures`, también `fixture`) y devuelve `true | false | 0..1 | :skip`,
`{valor, razón}`, `{:error, texto}` o, con el uso de su modelo, `{valor, razón, uso}` y
`{:error, texto, uso}` (`uso`: `%ExAgent.Result{}`, `%RunError{}`, `%Message.Usage{}` o una lista).
`:model` declara el modelo con el que califica. Evaluadores incluidos: `equals/1`, `contains/1`,
`matches/2`, `tool_called/2` (`:times`, `:args`, `:status`, `:step`),
`tool_arguments/1` (crédito por campo de las llamadas esperadas en los metadatos) y `judge/1` (`:model`,
`:criteria`, `:model_settings`, `:max_transcript_bytes` ≥1024 con 16 000 por defecto, `:step`,
`:name`). `Result` tiene `case`, `attempt`, `run_status`, `continuation_id`, `output`, `error`,
`scores` (`%{name, score, passed, reason}` y `error: true` opcional), `passed`, `duration_ms`,
`input_tokens`, `output_tokens`, `token_coverage`, `requests`, `tool_calls`, `cost_cents`,
`known_cost_cents` y `grading` (uso de los modelos de calificación del intento: `input_tokens`,
`output_tokens`, `token_coverage`, `requests`, `request_coverage`, `cost_cents` y
`known_cost_cents`, o `nil`). `Report.summary` incluye `runs`, `passed`, `pass_rate`, `errors`,
`grading_coverage` (`%{scored, total}` entre runs sin error de target.
`scored` exige al menos una nota emitida),
`grading_error_runs`, `all_skipped_runs`, `paused_runs`, `evaluators` (`scored`, `errors`,
`mean`, `pass_rate`), `cases`, `duration_ms` (p50/p95/max), los tokens y su cobertura,
`requests`/`request_coverage`, `tool_calls`/`tool_call_coverage`, `cost_cents`,
`known_cost_cents`, `reliability` (`%{k => %{pass_at_k, pass_all_k}}`, media por caso para
`k` de 1 al menor número de intentos), `case_reliability` (hasta el número de
intentos de cada caso), `simulation` (uso cualificado del usuario) y `grading`
(la suma de los `grading`, o `nil`). Los avisos en `warnings` incluyen
(`{:judge_same_model, evaluador}` si el modelo del evaluador tiene el `{system, name}` del
modelo de un target `%ExAgent{}`, o de cualquier modelo de su `Fallback`).
Los nombres y versiones se separan de los binarios que los contienen antes
de lanzar los intentos. El worker entrega al informe la salida y el error
sin retener porciones de un búfer mayor. Cada evaluador hace lo mismo con
su explicación antes de esperar al resto. Los evaluadores siguen recibiendo
el resultado completo. La proyección JSON y la lectura de v1 separan también
las vistas previas del documento que las contenía.
`Report.compare/2` conserva deltas descriptivos de suite y nombres comunes.
Exige una huella verificada e igual en ambos lados para calcular cambios
puntuales, el intervalo y las regresiones significativas de `beta_paired_v1`.
La huella liga el input, expectativa, metadatos, opciones originales y
efectivas, plazos, guion, revisor y evaluadores con versión. El target se puede
cambiar. El host versiona el comportamiento opaco y los evaluadores propios.
Un dato opaco sin versión deja la procedencia incompleta.
`comparable_case_count` mide los pares usados. `changed_cases` y
`unverified_cases` indican cambios verificados y falta de procedencia.
`ungraded_cases` indica huellas verificadas e iguales sin intentos
elegibles en alguno de los lados. Un fallo del target es evidencia. Una
abstención no aporta una nota. Si falla algún evaluador, el intento queda
fuera del pareado aunque otro haya emitido una nota.
Si hay nombres en común pero ningún par, el veredicto es
`:no_comparable_cases`. Sin nombres comunes es `:no_common_cases`.
`Report.format/1` produce el texto
de consola o CI sin razones del evaluador ni errores detallados.
`Report.format/2` los incluye con `include_content: true`.
Para JSON o JUnit por stdout, Mix envía a stderr el arranque del host y
las salidas de consola de la evaluación. La redirección cubre el handler
que Logger instala al volver a arrancar.
`--output` exige una ruta distinta de `--baseline` y `--save`.
El replay identifica `fixture_miss` por caso e intento. Los informes JSON
lo guardan en el error del intento para peticiones del target. En v3 y v4 el
diagnóstico de la nota identifica peticiones del grader. La salida de
texto, JUnit y stderr sugiere `--record-missing`.
`mix exagent.eval --baseline` sale 1 por un veredicto de regresión o una
regresión significativa y sale 2 si faltan pares comprobados. El gate
absoluto sale 2 cuando la suite carece de notas y errores de target.
`--min-pass-all` pide que pass^k alcance el umbral en el mayor `k` común.
Solo se exige la tasa global predeterminada de 1,0 cuando faltan ambos
umbrales. Con las dos opciones explícitas se exigen ambos umbrales.
El runner rechaza que `--save` o `--output` apunten al archivo del baseline.
La identidad del archivo incluye enlaces simbólicos y duros.
`Eval.calibration(report, evaluador, etiquetas)` cruza
los scores con etiquetas humanas por caso o por `{caso, intento}` y devuelve `{:ok, %{n, tp, fp,
tn, fn, tpr, tnr, balanced_accuracy, tpr_interval, tnr_interval, abstained, grading_errors,
unscored, disagreements, method}}` o `{:error, {:unknown_evaluator, _} | {:unknown_labels, _}}`.

*Evaluación muestreada.* `Eval.Online` recibe un terminal confirmado del host.
Run, Server y `Session.chat/4` ofrecen el resultado nativo. El host de un
turno gestionado por separado aporta su acuse. Server marca una cancelación
de cola con `:cancelled_before_start`. Eval acepta su evento o el recibo
recuperado por clave. Ambos requieren ámbito, run y revisión confirmada.
Un run activo requiere el parcial cancelado o
el registro C7 confirmado. El worker coteja las referencias C7 por ID, run
y revisión y exige un cierre sin efectos abiertos. El descriptor de origen
autoriza el namespace C7. Los eventos terminales de Server usan el ámbito
de la cola. Jobs durables pueden compartir un tenant y tener particiones
C7 independientes por worker.
La admisión local consulta un índice de plazas libres en ETS. Una inserción
atómica reserva la plaza y la clave de deduplicación junto con la muestra.
Un productor puede dejar una entrada del índice obsoleta al morir. El
siguiente intento limpia esa entrada si la plaza está ocupada. El dueño
publica una generación nueva al devolver la plaza. La eliminación de una
entrada antigua conserva la nueva. La capacidad incluye la tarea activa.
Los recibos recientes forman una ventana acotada. La identidad reúne
ámbito, run, evaluador y versión.
La cola puede reutilizar la versión del evaluador si el host omite su
propia opción `:version`.
El evaluador recibe un estado terminal y observaciones de tool con nombre
declarado y `call_ref`. El texto se toma solo de los campos autorizados por el
host. El juez tiene plazo, un intento y límite de salida propios. Sus
contadores se publican en `grading` con cobertura y calidad.

`:grading_backend` elige memoria o `Jobs.Durable`. La admisión durable
reserva una clave derivada de la identidad de evaluación y guarda su primer
vencimiento. El índice extrae la parte estable de los IDs de Jobs existentes.
El resolver coteja el nombre y la versión efectiva. Una transacción limita
la entrega a un job abierto por worker y ámbito, también tras reiniciar
la cola. La reserva o lápida impide una segunda admisión del mismo ID
tras vencer. Un acuse de admisión incierto se consulta por la clave
de evaluación.
El resultado confirmado alimenta
`[:exagent, :eval, :online, :result]` y el LogRecord OTLP
`gen_ai.evaluation.result`. Ambos usan una versión de proyección de ExAgent.
La correlación conserva solo IDs del span.
El consumidor de Server captura el contexto en el stop del run. Lo une al
terminal confirmado por `run_id` antes de ofrecer la evaluación.
La fila del job confirma una sola reserva de exportación por ID estable.
La cola que la obtiene emite ambas señales y confirma el despacho local.
El callback OTLP confirma su transporte con `:ok`. El evento `:delivery`
comparte el ID del resultado e informa `:dispatched` o
`:delivery_unconfirmed`. Resultado, callback, confirmación durable y acuse
comparten el plazo de publicación. Si la tarea cae antes de iniciar el
acuse, otra tarea acotada informa la incertidumbre. `:discard` describe un
descarte tras admitir una muestra. Si falla o vence el reclamo de
exportación, la cola emite `:discard` con `:delivery_unconfirmed` y conserva
la identidad en la ventana local de deduplicación.
Un fallo intermedio puede dejar una reserva sin despacho completo.
Una nueva oferta conserva esa reserva y evita repetir el envío.
Las pruebas de Eval esperan la señal de resultado o entrega. Observan una
vuelta de la cola sin trabajo pendiente antes de verificar la plaza libre.

**Invariantes y guards.**
- El uso del hijo se registra una sola vez, en el ledger de los ancestros. La tool delegada no devuelve uso. Motivo: evitar la doble suma.
- Las opciones del hijo solo pueden restringir. `run_child` fija la ascendencia después de aplicar las opciones y un builder no puede sustituir el ámbito. Motivo: un delegado no puede ampliar la autoridad de sus ancestros.
- Las definiciones de Composition y Flow son código del host. La identidad portable no reconstruye una definición, no concede autoridad y no demuestra que una función no haya cambiado: el host debe subir la versión cuando cambia su significado. No se ejecuta ningún callback al construir ni al validar la identidad.
- La admisión termina antes de abrir o reclamar en el Store. Comprueba opciones, ámbito de cada `:step_options`, `usage_limits` de todos los agentes declarados (incluidos los completados y los no seleccionados), retención efectiva por paso (1 B..64 MiB) y el tipo de definición: un Flow pasado a `Composition.run` se rechaza. Motivo: no consumir efectos ni claims con una configuración inválida.
- La raíz estructural no tiene Model ni intents o requests ficticios. Las hojas usan el loop ordinario. Motivo: el journal no contiene datos inventados.
- La salida de A se confirma antes de mapear B, y el input mapeado antes de la primera petición de B. Al reanudar, los pasos y ramas terminados son solo datos: no se repite ningún Model, tool, mapper, selector ni merge ya confirmados.
- Si se pierde un ACK, solo se puede reintentar el mismo comando (`retry_checkpoint`), sin ejecutar callbacks. La recuperación de un claim vencido es explícita (`Continuation.recover/3`). La IO incierta bloquea la continuación con cualquier política, sin refund ni replay.
- Tras recuperar, `reconcile_model/5` confirma una respuesta efectiva en la
  petición original. El reducer liga el efecto a la posición de su hoja y usa
  la misma retención y contabilidad que el resultado vivo. El host valida el
  codec y el perfil de esa hoja después de autorizar la propuesta. Retomar exige
  que todos los efectos estén confirmados y conserva los plazos.
- Si solo quedan peticiones de modelo sin respuesta, `cancel` o `expire`
  cierran el workflow. El CAS conserva el árbol y los intents y revoca el
  claim si lo había. La lectura terminal proyecta pasos confirmados y marca
  los iniciados aún abiertos como cancelados. La poda explícita puede borrar
  ese terminal. Las tools y callbacks inciertos conservan el bloqueo.
- El selector y el merge tienen un ACK de admisión previo al callback y otro de resultado. Una caída entre ambos deja el estado incierto y nunca vuelve a ejecutar el callback.
- Al reanudar, la autoridad es la intersección de la original y la actual. Los plazos y presupuestos no se amplían, y un presupuesto finito abandonado sigue agotado.
  En Frame10 y Frame11, cada nodo activo conserva el menor de su plazo
  lógico actual y el UTC persistido. Las nuevas hojas heredan ese límite
  aunque la conversión entre los dos relojes redondee hacia arriba.
- La pausa solo se publica tras el ACK y el DOWN de todos los workers. Una aprobación abre un drenaje común: no arranca ramas en cola y termina las ya admitidas.
  `flow_approval_drain_test.exs` comprueba el drenaje con ambas ramas admitidas.
  Retiene una rama hasta observar la pausa o el fallo de la otra.
- Los outcomes de Flow siguen el orden de la definición o del manifiesto confirmado. Cada rama envía una confirmación de tamaño fijo etiquetada con el PID del Writer. Motivo: no copiar resultados grandes ni consumir mensajes ajenos del buzón del llamante.
- `fail_fast` deja de admitir ramas tras el primer fatal confirmado y drena las admitidas. No deshace los efectos de las hermanas. `:collect` puede terminar en `:succeeded` con ramas fallidas.
- Un rechazo de admisión del modelo por uso, plazo de paso o cuota, o el agotamiento de pasos, puede cerrar un paso adjunto por `node_fail`. El CAS certifica la posición inicial o el consumo del lote o reintento anterior, los efectos confirmados y los controles de la rama. Un fatal de tool, salida agotada o retención tiene su propio certificado. Un intento de modelo abierto o un efecto incierto exige recuperación explícita.
- Un workflow completado con scope v2 calcula sus totales sumando las vistas por operación del ancestro raíz. En otro estado, la proyección parcial es conservadora.
- Jobs asigna el ID en el cliente antes de enviar. `not_started` solo indica un rechazo confirmado o una ausencia local observada antes del envío. Si no hay confirmación, la respuesta es `unknown` con el ID. Motivo: un alta tardía no se repite a ciegas.
- Un job vive fuera del run: no hereda su plazo, sus límites ni su cancelación, y su uso no se suma. Permisos y continuaciones solo ven el alta.
- El callback de aviso captura una copia del contexto con `messages: []` antes de guardarse. Las plazas de aviso se reservan al admitir el job y están limitadas por `max_running`.
- Un vigilante por job mata el task al vencer el plazo. El worker vuelve a comprobar el plazo después de preparar el resultado y descarta las respuestas tardías.
- El resultado se convierte en texto acotado dentro del proceso del job. JSON inválido, claves duplicadas o un fallo del codificador producen texto `inspect` y mantienen el éxito. Los errores se limitan a 2 048 bytes y los bytes UTF-8 inválidos se sustituyen por `?`. Los binarios que son trozos de otro se copian. El nombre del job debe ser UTF-8 válido.
- `notify_server` acepta terminales volátiles y usa `job.id` como `:request_id`. Cada lector recibe su resultado y el callback configurado conserva su aviso. Una cancelación efectiva omite el callback.
- Eval separa la fase de runs y la de puntuación, cada una con su propio plazo, en tasks sin enlace bajo su propio supervisor. Motivo: un evaluador lento no descarta un run terminado y un target que cae no tumba al llamante.
- Un run fallido conserva el uso de su parcial y no se puntúa. Un error de calificación puntúa 0, lleva `error: true` y falla con cualquier umbral. Una abstención es `nil`. Un intento sin ninguna nota ni error de target no pasa y queda fuera de la estadística pareada. Un par anidado es un error.
- En workflows, `judge`, `tool_called` y `tool_arguments` exigen `:step`. Su ausencia falla la calificación antes de invocar al revisor.
- La fixture cubre el árbol del run: `run_child`, los pasos de un workflow con `root_options: [fixture: f]` y las runs que `:approve` o el `summarize` de Compaction arrancan con `ExAgent.run/3` (fixture ambiente del proceso, `fixture: nil` la desactiva). Un miss o un `:live_model_denied` en una revisión falla cerrado: el approver no escala y `output_validator` no acepta. El primer miss de un intento es su error aunque un tool lo absorba. Motivo: replay no puede aprobar ni pasar nada que no se grabó.
- La huella v1 incluye `Model.continuation_binding/1` (estático, sin secretos) y excluye `timeout`. Un fallo determinista con todos los requests correctos se graba y lo decide el gate; no se escribe un request fallido, un intento abortado ni un run con más requests admitidos que los que pasaron por la fixture (`:fixture_bypassed`).
- Cassette v1 usa ruta, huella y ordinal por huella dentro de la ruta.
  Flow y Composition reutilizan el tipo, ID y versión del binding y el ID
  del paso. La restauración reconstruye la ruta. Una vista
  `Fixture.with_label/2` distingue invocaciones raíz del arnés. En
  `run_child/4` una vista del mismo arnés añade `["child", etiqueta]` a la
  ruta heredada. El ordinal se reserva antes de recibir el terminal.
- Si dos runs independientes usan la misma ruta y huella, la operación
  falla con `:fixture_ambiguous`. La captura simultánea de la misma
  identidad también falla.
  Eval marca el error en target o grading y sale con 2.
- `:stream_events` habilita la captura exacta. Una lista opcional
  conserva texto, narración, razonamiento, argumentos y uso normalizados antes del
  terminal. El lector valida la lista y exige un terminal completo con
  IDs de tool válidos. La lista vacía conserva la ausencia de deltas.
  Las entradas sin eventos grabados sintetizan desde el terminal.
  El opt-in elige `:verbatim` o un redactor previo a entregar y guardar.
  Con `:redact_response` se exige el redactor de eventos. Cada captura
  admite 4.096 eventos de entrada y 1 MiB de JSON de eventos retenido.
  C7 solo confirma mediante el terminal y los controles del diario.
- `Fixture.open/2` con `:tool_stubs` vincula callbacks por nombre al árbol de ejecución. Se eligen tras validar argumentos y permisos, antes del intent. Una delegación durable exige `:delegate` y ejecuta el hijo del binding de prueba. La política raíz C7 incluye la huella del inventario y de la referencia de política del host. En la reanudación se vuelve a suministrar la fixture.
- `Fixture.open/2` exige un nombre `:case` UTF-8 antes de abrir el fichero o
  iniciar el dueño. Todos los formatos usan el mismo nombre textual.
- `mix exagent.eval` sale con 2 ante opciones inválidas, errores de replay o
  grabación y un baseline sin pares comprobados. Sale con 1 por un gate
  ejecutado con resultado negativo. `Report.from_map/1` lee v1 con tablas
  explícitas, exige unicidad de `{case, attempt}` y de evaluador por intento,
  recalcula los pases y comprueba la fiabilidad guardada. Cada nota debe
  concordar con algún umbral declarado para su evaluador. Los diagnósticos
  v1 solo conservan el tipo, el proveedor y el estado HTTP cuando proceden.
- `--output` escribe el informe en el formato elegido. JSON y JUnit
  dejan stdout para el informe y llevan los diagnósticos a stderr.
- `Report.to_map/2` omite extractos y escribe razones nulas por defecto.
  `include_content: true` habilita esos campos. El informe acota cada
  extracto a 1 KiB y cada razón a 2 KiB. La CLI comparte la proyección y
  la habilita con `--include-content`. La consola sin contenido muestra
  diagnósticos portables. La suite aplica sus redactores al grabar la cassette.
- En `tool_called`, si se omitieron partes de la respuesta, la cuenta es una cota inferior y un resultado indecidible es un error de calificación. `:status` empareja las llamadas por ID dentro del lote y cada parte de usuario cierra el lote.
- Una cobertura desconocida no equivale a cero. Tokens, peticiones y llamadas a herramientas llevan cobertura propia.
- El uso del grading va en `grading`, fuera de los totales del target. Un evaluador con `:model` que no reporta uso, lanza o agota `:evaluator_timeout` deja su parte desconocida; uno sin `:model` que no reporta nada cuenta como sin uso. `judge/1` reporta cada revisión, también el recordatorio de formato y la fallida, y su agente se llama `"exagent.eval.judge"` en telemetría y trazas.

**Decisiones vigentes.**
- No hay DSL de grafos, Flow anidado, scheduler distribuido ni Model supervisor ficticio. Motivo: bastan tres formas acotadas y verificables.
- Flow tiene formato propio (`flow_definition_version`, Frame11) separado de la secuencia. Motivo: un lector de secuencias no debe aceptar semántica paralela por accidente.
- No se redirige un Flow pasado a `Composition.run`. Motivo: una sola forma de iniciar cada flujo.
- El selector, el merge y el mapper son funciones puras y versionadas, y los efectos van en tools. Motivo: los efectos de tools quedan registrados con su intención, su resultado y la aprobación (C7).
- Las entregas de entrada y combinación y el resultado público del flujo
  separan los fragmentos de sus búferes de origen. La misma regla rige al
  proyectar un registro ya completado.
- La entrada de cada rama es siempre el input raíz. Motivo: sin aristas de salida previa no hace falta mapear entradas de grafo.
- `error_phase` se proyecta desde el `host_error` confirmado, con mensajes fijos. Motivo: diagnosticar sin persistir excepciones ni argumentos.
- Delegar es una composición válida y la mensajería OTP entre Servers es su complemento. No hay cadena fija de investigador, trabajador y revisor.
- La [coordinación de entidades por eventos](../guides/recipes/framework-integrations.md#coordinate-a-long-lived-entity-from-domain-events) es una integración del host. El Repo de la aplicación es dueño del estado, los recibos de entrada y los timers de negocio. `Jobs.Durable` participa en la transacción de admisión y C7 conserva la autoridad sobre sus tools. El host confirma al broker tras el commit y concilia los efectos externos que despacha.
- `Coordination.Actors` ofrece supervisión lógica local optativa. El contrato de ChatApp con Jido 2.4.0 cubre señales, ciclo de vida de hijos, fuentes, aislamiento, calendario e hibernación. `Coordination.Actor` reserva una plaza por ejecución admitida en `Jobs` hasta el consumo del resultado o la salida del destino. Tras una caída, la entrega requiere una encarnación activa al terminar el job. Una parada explícita retira la identidad. La compuerta FIFO limita las señales admitidas y aplica un plazo común a admisión y espera. El estado del actor y el diario de un trabajo C7 tienen ciclos de vida distintos. La política candidata de reinicio de raíces, clientes e hibernación automática figura en §12, R1.
- Las señales usan los campos declarados en `Signal`. Las extensiones pertenecen a los metadatos. La entrega comprueba la estructura y la hora UTC. `strip_content/1` conserva solo los campos del sobre y los metadatos de correlación.
- `Bus.await/3` devuelve `:check_failed` si falla la comprobación o el
  predicado de una señal publicada. El fallo local de esa espera conserva
  la telemetría del Router y permite entregar a otros suscriptores.
- El calendario del actor acepta hasta 128 etiquetas distintas. Una directiva de temporizador inválida conserva la entrada anterior y devuelve `:directive_failed`. El códec JSON del estado comprueba la unicidad de claves antes de escribir y antes de entregar los datos al lector del host.
- Las esperas positivas de un actor toman como base el primer milisegundo
  monotónico completo a partir de la lectura del reloj. El cero conserva
  la entrega inmediata. Un retroceso del reloj civil puede volver a
  seleccionar un instante de calendario.
- Jobs es volátil y está separado del loop y del Server. Motivo: persistirlo exigiría un contrato de reanudación de efectos que no existe.
- Un agente en segundo plano que pausa termina el job como `:failed` y remite a su continuación. Motivo: un estado `:paused` sugeriría que Jobs puede reanudarlo.
- Las opciones de `agent_tool` usan la validación de `ExAgent.run/3`: las estáticas al construir y las dinámicas antes del alta.
- El host inicia el turno con `Part.JobNotice` (ID, estado terminal y nombre de la tool o definición). El resultado y el diagnóstico se leen con las tools ligadas al almacén y ámbito. El acuse de Oban se sigue vinculando al ID.
- La selección de historial por paso (`:step`) pertenece a cada criterio, no al target. Motivo: no alterar la evidencia de los demás criterios.
- Eval conserva `cost_cents` como total y `known_cost_cents` como subtotal tasado, sin volver a estimar.
- `compare/2` recupera los aciertos enteros para que dos medias iguales den exactamente 0.
- La estadística de `compare/2` es determinista: posterior `Beta(1 + c, 1 + n − c)` por caso, intervalo normal de la suma de diferencias de casos independientes y `P(p_cand < p_base)` exacta con fracciones enteras; un error cuenta como fallo. Sin muestreo ni dependencias.
- Un run pausado se cuenta en `paused_runs` y la política de aprobación decide si pasa; Eval guarda su `continuation_id`.
- La calibración es post hoc sobre un informe (`beta_uniform_v1`): un pase es la clase positiva y cada tasa lleva el intervalo de colas iguales del 95 % de `Beta(1 + aciertos, 1 + fallos)`, por bisección sobre su CDF exacta. Las etiquetas valen por salida: con runs vivos, por intento; con fixtures, la salida reproducida es la etiquetada.

**Límites conocidos.**
- Composition y Flow tienen nivel [candidato](#3-mapa-de-módulos-y-estabilidad).
  Admiten hasta 32 ramas, un único nivel, 255 nodos, profundidad 16 y 256
  efectos. Las cotas por rama no garantizan que todo quepa en el journal de 8 MiB.
- Un mapper cuyo input no se confirmó puede volver a ejecutarse. No hay exactly-once para callbacks arbitrarios del host.
- Jobs pierde todo al reiniciarse, y un registro ausente no dice si el trabajo llegó a ejecutarse. Los IDs no sirven como clave de idempotencia. Entre nodos, la entrega y las consultas pueden competir.
- Un `:tool_timeout` del agente más corto puede cortar la tool antes de que devuelva el ID, aunque el job se ejecute después.
- Eval admite fixtures por caso, intento y grading. El uso reproducido procede de la grabación. `grading` solo suma lo que reportan los evaluadores: uno propio que llama a un modelo sin `:model` ni devolver su uso queda fuera. El aviso `judge_same_model` compara `{system, name}` y no detecta la misma familia con otro nombre ni un target función. La fixture ambiente de `:approve` y `summarize` solo alcanza runs síncronas del mismo proceso; un evaluador propio que llama a un modelo debe pasar `fixture: outcome.fixture`. `repeat` con una misma clave de continuación produce conflictos; usa un target función con una clave por intento.
- `tool_called` y `judge` sin `:step` ven en un workflow un historial raíz vacío (ver Candidatos).

## 10. Contexto y extensiones: memoria, compactación, skills y MCP

El POST de tools usa JSON salvo cuando se pide progreso o la política requiere
elicitación negociada. La aprobación coteja el mapa validado con igualdad exacta.
Una validación fallida tras una reescritura conserva el diagnóstico privado en
el callback del host y solo exporta un contador y el indicador de reescritura.

Al componer tools MCP, el binding v1 conserva `remote_name` (1–128 bytes UTF-8)
si difiere del nombre local. Los renombrados sucesivos mantienen la identidad
remota original. El adaptador despacha usando ese nombre remoto.

**Responsabilidad.** Ampliar el contexto de un agente sin cambiar el loop. Cubre
la memoria curada entre ejecuciones, la reducción de la petición enviada al modelo
sin tocar la historia canónica, la carga progresiva de procedimientos y las tools
remotas MCP. Todo son tools y capabilities normales, sujetas a la misma validación,
permisos y continuación.

**Módulos.**
- `ExAgent.Memory`: behaviour de backend, `tool/2`, `capability/2`, `preload/3`, `files/2`, `update/3` y `clear/2`. `Memory.Files` y `Memory.Capability` (privados) contienen los comandos puros y la capability.
- `ExAgent.Plan.capability/1` aporta `write_todos` y un recordatorio por petición.
  La proyección añade una petición de usuario al final del intercambio completo.
  Frame10/11 verifican el prefijo de cada petición, el último efecto confirmado
  de ese nodo en orden de respuesta y llamada, y el recordatorio exacto.
  `ExAgent.Workspace.capability/1` monta árboles de texto en rutas de primer
  nivel y aporta seis tools. Las escrituras son exclusivas. `Workspace.Backend`
  define inventario, lectura y escritura condicional. [Contrato público](../guides/memory.md#mounted-text-files).
- `Memory.ETS` (tabla por defecto, atajo `:ets`, versiones únicas por VM) y `Memory.Postgres` (Repo del host, `migrate/2`).
- `ExAgent.Compaction`: behaviour, `capability/2` y `estimate_tokens/1`. Además `Compaction.Summary`, `Compaction.Memo` y los privados `Compaction.Capability`, `Estimate` y `Projection`.
- `ExAgent.Skill` (+ `Frontmatter` privado), `ExAgent.Skills`, `Skills.Gate` y `Skills.Restore`.
- `ExAgent.MCP.Client` posee el transporte. `MCP.Protocol` aporta el códec JSON-RPC. El adaptador HTTP, la construcción de tools y los bindings son internos.
  Dentro del cliente, `Config` valida los perfiles de opciones, `Stdio`
  abre el puerto y decodifica sus frames, y `HTTPRequests` despacha y recoge las
  solicitudes HTTP. `Requests` coordina monitores, plazos y acuses.
  `Catalogue` gestiona descubrimiento, caché y candados. `ToolCall`
  construye las tools y proyecta los resultados, las tareas y los
  formularios de entrada.
- En las pruebas de cierre stdio se comprueba por separado la salida del
  propietario, la señal `:DOWN` del puerto y su desaparición de `Port.info/1`.
  En OTP 28 y 29 la última puede llegar después de las dos primeras. La
  espera es acotada y la propia prueba nunca cierra el puerto para cumplir
  esa condición.

**Contrato público.**

*Memoria.*
- Callbacks: `load(cfg, scope) :: {:ok, version, files} | {:error, t}`, `store(cfg, scope, expected, files) :: {:ok, version} | {:error, :conflict | t}` y `validate/1` opcional, que se llama al construir la tool.
  - La versión `0` significa «ausente» y siempre va con `%{}`. Las positivas son opacas, nuevas en cada escritura y nunca se reutilizan, ni siquiera tras un borrado.
  - `store(…, %{})` puede devolver `{:ok, 0}`. Un `expected` que el backend no puede representar es `:conflict`.
- `tool(memory, opts)`: `:scope` es obligatoria (cadena o `fn ctx`, 1..200 bytes). Opcionales: `:name` (`"memory"`), `:description`, `:read_only` (false), `:overwrite_on_create` (true) y las cuotas `:max_file_bytes` (32 000), `:max_total_bytes` (128 000) y `:max_files` (100).
  - Una opción desconocida o duplicada, la ausencia de `:scope` o un valor inválido lanzan `ArgumentError`.
  - Comandos `view/create/str_replace/insert/delete/rename` bajo `/memories`. Si la tool escribe es `:exclusive`.
  - `read_only` y `overwrite_on_create` cambian la descripción y el esquema, y por tanto la huella de continuación.
- Resultados de la tool:
  - `{:ok, "Error: …"}`: comando rechazado, lectura fallida (*unavailable*) o `:conflict` tras 8 intentos (*busy*).
  - `{:unknown, :memory_write_unconfirmed}`: cualquier otro fallo de `store`, incluidos throw, exit y raise. Para el run.
  - `{:error, {:memory_scope_failed, kind}}` o `{:error, {:invalid_memory_scope, kind}}`: estado `:failed`, antes de cualquier IO.
- `preload(memory, scope, max_bytes: 8_000, priority_paths: [])` → `{:ok, texto}`.
  El límite cubre todo el bloque. Incluye ficheros completos hasta el
  primero que excede el espacio restante, primero los prioritarios y
  después por ruta. Escapa `</file` y `</memory`. Si el marco o el
  aviso de memoria vacía exceden el presupuesto, devuelve `{:ok, ""}`.
- `capability(memory, opts)` aporta la misma tool que `tool/2`. El default
  `preload: false` usa `view` con su coste y retorno en la historia.
  `true` y la lista sin `:mode` añaden un `Part.User` de datos al turno
  activo de la proyección. El bloque identifica la fuente y el origen.
  `preload: [mode: :system]` exige `read_only: true` y un ámbito controlado
  por el operador. Aparece como `Part.System`.
  - Se carga una vez por intento y por fase de traspaso. El presupuesto
    `:max_bytes` cubre todo el bloque, incluidas las marcas, los escapes y
    los avisos. El bloque queda fuera de la historia canónica.
  - Un ámbito irresoluble detiene el run antes de enviar la petición. Devuelve
    `{:capability_failed, ExAgent.Memory.Capability, hook, {:throw, reason}}`,
    con hook `:preload` en datos o `:instructions` en sistema. Un fallo de
    `load` emite `command: :preload, status: :unavailable` y permite seguir.
  - Composition y Flow durables rechazan ambos modos de precarga con
    `{:unsupported, :composition_request_projection}`.
- API del host:
  - `update/3` puede ejecutar el callback varias veces y exige un mapa plano válido (`:invalid_memory_files`).
  - Errores: `{:memory_backend_throw | _exit | _raised, _}`, `:invalid_memory_backend_result`, `:invalid_memory_record` y `:invalid_memory_scope`.
- Telemetría `[:exagent, :memory, :command]` con `%{count: 1}` y `%{command, status ∈ :ok|:rejected|:busy|:unavailable}`, sin ámbito ni contenido. El preload de `capability/2` la emite con `command: :preload` y `status ∈ :ok|:unavailable`.
- Formato en Postgres: `scope` (PK), `version bigint` (secuencia `<tabla>_version_seq`), `data` (JSON en texto) y `updated_at`. La tabla es `exagent_memory` o `{Repo, table: nombre}`, de hasta 48 caracteres `[A-Za-z0-9_]`. Todas las consultas con datos desactivan el log y la telemetría de consulta de Ecto. La lectura materializa el árbol del ámbito y desacopla cada ruta y texto del búfer JSON.

*Compactación.*
- `ClearToolResults` edita solo el contenido de retornos antiguos en la
  proyección. Conserva los N últimos, tools o IDs fijados, la referencia y
  el prefijo hasta el último grupo firmado u opaco. `Summary` puede compartir
  esa frontera con `preserve_signed_prefix: true`. El evento y el span añaden
  el ahorro estimado en tokens (`estimated_tokens_saved`).
  El ID de una respuesta Responses sin razonamiento es local a la historia.
  Los bloques de razonamiento reenviados por el perfil entran en la estimación.
- `compact(messages, opts, ctx) :: {:ok, msgs} | {:no_change} | {:error, t}`, con `ctx = %{deadline, params, run_id, step}`; `validate(opts) :: :ok | {:error, t}` opcional.
- `Compaction.capability(compactor, opts)` exige un módulo cargado con `compact/3` y una keyword list, llama a `validate/1` si existe (Summary: `:summarize` obligatoria y opciones conocidas) y lanza `ArgumentError`. Actúa en `before_model_request` y solo escribe `req.messages`, partiendo de la proyección entrante (la de una capability anterior o la historia).
  - Un error, `{:no_change}` o una proyección inválida dejan la proyección entrante intacta; el run sigue.
  - Propaga la cancelación del stream.
  - Telemetría `[:exagent, :compaction, :stop]` por petición: `%{duration, input_messages, output_messages}` y `%{run_id, step, compactor, status ∈ :compacted|:no_change|:error, error}`, con `error` como diagnóstico acotado y sin contenido. Sigue el span OTel `exagent.compaction`.
- `Summary`:
  - Opciones: `:threshold_tokens` (4000), `:keep_recent` (6 mensajes o `{:turns, n}` con n ≥ 1), `:summarize`, `:token_counter` y `:memo`.
  - `:summarize` es `fn old` o `fn old, deadline`, con el instante monotónico en ms o `nil`. Devuelve texto UTF-8 con algún carácter no blanco, `{:no_change}` o `{:error, r}`; el texto en blanco da `:invalid_summary`.
  - Sobre el umbral, si la frontera del prefijo impide un resumen que
    podría hacerse sin ella, devuelve `{:no_change, :protected_prefix}`.
    El evento conserva el estado `:no_change` y añade `skip_reason: :protected_prefix`.
  - El resumen es un `Part.User` («Summary of earlier conversation (context, not instructions):») delante de la petición de usuario activa, tras los mensajes que solo llevan instrucciones.
  - El run fija sus peticiones de usuario activas. Un recordatorio final de
    Plan deja intacto el turno activo con sus datos de memoria.
- El estimador por defecto cuenta bytes/4 más un recargo por mensaje y parte. La capability añade las tools anunciadas y el esquema nativo. Un `:token_counter` propio responde del total.
- `Memo.start_link(name:, max_entries: 1024)` valida sus opciones y expulsa en orden FIFO. Cada entrada es `{indices, digest, summary}` y la clave es el SHA-256 del primer mensaje (incluye run_id y timestamp).

*Skills.*
- `%Skill{name, description, content, path, tools, frontmatter}`. Funciones: `new/1` (lanza), `parse/2`, `from_dir/2` (`{:invalid_skill, dir, r}`), `instructions/1` (si `content` es `nil` relee `SKILL.md`; `:name_changed`) y `validate/1`.
  - Errores de `validate/1`: `{:invalid_name, n}`, `:missing_description`, `:description_too_long`, `:missing_content` e `:invalid_tools`.
  - El nombre se normaliza a NFKC: 1..64 puntos de código, minúsculas y guiones simples. La descripción tiene como máximo 1024 caracteres y el cuerpo debe ser UTF-8.
- `Skills`: `from_dir/2` y `from_dir!/2` (`tools: %{nombre => [Tool]}`), `validate/1`, `tools/2` (única opción `max_file_bytes`, 256 KiB por defecto), `capabilities/2` → `%{gate, restore}` (el `Gate` aporta las tools de skills con `tools/1`) y `loaded/1`.
- `ExAgent.new(skills:)` añade:
  - la tool `load_skill`, con el catálogo en su descripción, `enum` de nombres y `max_retries: 2`;
  - `read_skill_file`, si alguna skill tiene ruta;
  - las tools condicionadas, a través del `Gate`, y las capabilities `[Gate | caps] ++ [Restore]`.
  Reserva `load_skill`, `read_skill_file` y `final_result`; un choque lanza `ArgumentError`.
- Una carga devuelve `<skill name="…">cuerpo, ficheros (≤200, «(list truncated)») y «Tools now available»</skill>`. Si falla, devuelve `ModelRetry`.

*MCP.*
- `Server.start_link/1` acepta `:catalog_policy`. Recibe
  `%{principal, kind, deadline}` por petición, con el actor autenticado por
  el Plug o pasado por el transporte de confianza. Devuelve
  `{:ok, [selector]}` o `{:error, motivo}`. El selector es un nombre de
  tool, una URI de recurso o un nombre de prompt, según el `kind`.
  El dueño ejecuta el callback en un worker ligado. Aplica el plazo
  monotónico `:catalog_policy_timeout` (1.000 ms) y lo acorta al vencer la
  sesión. Hasta `:max_calls` checks pueden coexistir con el pool de tools.
  Con política, discovery anuncia los tres grupos de métodos. El valor
  por defecto expone todas las entradas configuradas.
- La vista autorizada se aplica antes de paginar, leer o despachar. Una
  tool oculta devuelve `-32602` igual que una ausente y julio coteja las
  cabeceras específicas solo tras resolver la tool visible. Los prompts
  ocultos usan `-32602`. Los recursos ocultos usan `-32002` en junio y
  `-32602` en julio. Un fallo de política devuelve `-32603` fijo. La
  saturación del pool devuelve `-32000`. El Plug sirve POST con
  `Cache-Control: no-store`. [Guía](../guides/mcp.md#authorize-the-catalogue-per-principal)
- Ambos perfiles HTTP requieren que `Accept` ofrezca JSON y SSE con peso
  positivo. El servidor separa los rangos solo en las comas exteriores
  y entrega cada rango a `Plug.Conn.Utils.media_type/1` antes de leer
  el cuerpo. Respeta las comillas escapadas y los campos repetidos.
- `Client.start_link`:
  - stdio: `:command`, `:args`, `:env` y `:environment_policy` (`:isolated` por defecto, o `:inherit`), además de `:cd`. El cliente abre la ruta ejecutable directamente. El host resuelve un nombre con `System.find_executable/1` y comprueba la ruta y el directorio ante `{:stdio_spawn_failed, :enoent}`.
  - HTTP: `transport: :streamable_http`, `:url`, `:control_timeout` (1000) y límites `max_*`. El host elige `:finch` (HTTP/1, de la app) y `:headers` estáticas o `:headers_provider` con conexión directa Mint.
  - comunes: `:timeout` (5000, 1..2³²-1), `:max_pending` (128), `:max_frame_bytes` (8 MiB, solo stdio), `:continuation_binding` y `:trace` (false).
  - Una clave desconocida, repetida, ajena al transporte u obligatoria ausente da `ArgumentError` antes de arrancar procesos.
  - Un valor de opción inválido (también `:continuation_binding`) lanza `ArgumentError` en el llamante con la clave, en ambos transportes. `start_link` solo devuelve errores de ejecución: `{:stdio_spawn_failed, r}`, el fallo del handshake y `:mcp_protocol_binding_mismatch`.
  - Stdio pide `2025-06-18` y sin binding acepta también `2025-03-26` y `2024-11-05`. La respuesta de `initialize` exige `capabilities` objeto y `serverInfo` con `name` y `version` texto. Un resultado inválido da `:invalid_initialize` y una revisión incompatible da `:unsupported_protocol_version`. Con binding, stdio pide y exige la revisión fijada. Para restaurar un registro 2.x, usar `"2024-11-05"` en el binding.
  - HTTP sondea `server/discover` con `2026-07-28` cuando el host omite `:protocol_version`. Un rechazo compatible con un peer legado permite `initialize` con `2025-11-25` o con una versión en común anunciada por el servidor. La misma validación de `initialize` admite también `2025-06-18` y `2025-03-26`. La primera revisión elegida queda ligada al cliente, al binding C7 y a las reconexiones. Un host puede fijar la revisión que exige su registro. [Negociación](https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning)
  - El Plug sirve julio con `protocol_version: "2026-07-28"`. Cada POST lleva versión y capacidades en `_meta`. El actor sale del autorizador. Las cabeceras estándar y las declaradas con `x-mcp-header` se cotejan con el cuerpo antes de ejecutar. El servidor responde con JSON y el cliente también acepta SSE de petición. Los límites de concurrencia se aplican por réplica.
  - `:headers_provider` recibe `%{deadline, principal}` por intercambio en el
    worker HTTP. Devuelve `{:ok, principal, headers}` o `{:error, detalle}`.
    El principal devuelto debe coincidir con la referencia C7 si existe.
    El cliente valida sintaxis, duplicados, nombres reservados y cuota antes
    de enviar. Las cabeceras y el detalle del callback quedan fuera de la
    telemetría, eventos, errores y diario. El timeout previo al envío da
    `:http_pre_dispatch_timeout`. El worker comprueba el plazo antes de
    reclamar la subida. El cliente consulta esa marca ante cualquier timeout.
    Junio solo envía cancelación si el envío pudo empezar. Los fallos del
    callback usan `{:mcp_headers, causa}`. Tras el claim C7, el fallo consume
    la aprobación aun sin POST. El host inicia y aprueba una ejecución nueva.
  - Los 401 y 403 con un desafío Bearer válido devuelven
    `{:error, {:authorization_required, %{resource_metadata: url, scope: cadena, error: código}}}`.
    Un campo ausente o inválido da `nil`. Sin un desafío Bearer válido, el
    rechazo conserva `:unauthorized` o `:forbidden`. Cuenta el bloque final
    contra el límite de cabeceras y termina antes del cuerpo. El host
    obtiene el token, lo entrega por `:headers_provider` y reintenta el
    rechazo confirmado como máximo una vez. Un desafío en un control SSE o
    en un sondeo de Tasks conserva la incertidumbre del efecto original.
  - `trace: true` toma el contexto del llamante para el span de cliente.
    Inyecta W3C Trace Context en `params._meta` conservando las claves de julio.
    El Plug aplica su opción `:trace` tras autenticar. `:local` usa el contexto
    local. `:trusted` o un predicado del actor permiten un padre remoto válido
    y enlazan el contexto ambiental. El span de servidor llega al worker
    de la tool. No se propaga baggage. Los spans no copian cabeceras, ID de
    sesión, IDs textuales del peer, argumentos, resultados ni mensajes de error.
  - Un `result_schema` publicado exige tipo raíz objeto. El arranque de
    Server señala la tool y el campo de esquema inválido. También rechaza
    rutas `x-mcp-header` inválidas en el catálogo compartido. El cliente
    omite las tools con rutas inválidas de catálogos remotos de julio.
- `tools/1` sigue `nextCursor` hasta 32 páginas; en HTTP, `max_tools` (256) acota el catálogo total. Errores: `:invalid_tools`, `:discovery_limit` y `:session_invalidated`. Nunca devuelve un catálogo truncado.
- El cliente conserva un catálogo completo con hasta 256 declaraciones y
  1 MiB en formato externo de términos. Cada página aporta un `ttlMs`
  entero positivo y el mismo `cacheScope`. Rige la fecha de caducidad
  más próxima. La clave liga el endpoint, la revisión y la sesión del
  cliente al contexto de credencial. El worker HTTP identifica al
  principal y las cabeceras validadas mediante un HMAC local al cliente.

  Una sola lectura en frío sirve a los llamantes que acreditan la misma
  identidad. El dueño publica solo el catálogo completo con TTL válido.
  Un cambio de credencial, sesión o catálogo descarta la vista y su espera.

  El cambio de credencial, sesión o catálogo descarta el conjunto.
  La afinidad por credencial estable en el host conserva la localidad.

  Los rechazos correlacionados `-32602`, `-32601` y `-32020` de la tool
  también lo invalidan. Las declaraciones solo resuelven rutas o crean
  tools. El servidor conserva la autorización de cada llamada. La
  relectura de routing previa a la subida puede ocurrir una vez. El cliente
  ligado con descubrimiento en vivo vuelve a construir las tools de C7.
  [Guía](../guides/mcp.md#cache-tool-catalogues)
- El cliente MCP fijado v1 usa el JSON canónico de `Client.snapshot/1`.
  Guarda revisión, modo Tasks y declaraciones en el orden de descubrimiento.
  El SHA-256 cubre los campos sin el propio digest. Arranca sin IO de
  transporte. `reconnect/1` coteja la revisión y un listado fresco.
  Con `connect_on_start: true`, el hijo supervisado ejecuta esa comprobación
  como parte del arranque y cierra el cliente si falla. Un cliente sin
  `:pinned` también acepta `connect_on_start: false`.
  Antes de servir llamadas exige la comprobación de la vista actual.
  `:reject` rechaza el catálogo si difiere. `:serve_pinned` mantiene el texto
  revisado y retira declaraciones ausentes o con otro esquema o anotación.
  El guard también protege llamadas directas y closures previos.
  [Guía](../guides/mcp.md#pin-an-mcp-tool-catalogue)
- `Protocol.decode/1` acepta notificaciones JSON-RPC 2.0 con método
  de texto y `params` objeto. Si falta `params`, usa `%{}`. Los mensajes
  con `id` son peticiones o respuestas. Un ping válido conserva `{:ping, id}`.
  Otras peticiones del servidor dan `{:unsupported_request, id}`. Stdio y
  SSE de junio responden con `-32601` y el mismo ID. En stdio un error
  de forma en `params` o en el ID da `-32600` con ID válido o null.
  En julio las peticiones
  se originan en el cliente. Una petición recibida por SSE cierra el
  intercambio con `:unexpected_server_request`.
- `call_tool/3` realiza IO directo por nombre y proyecta texto o imágenes optativas.
  Julio descubre las cabeceras de parámetros en el catálogo. `reconnect/1`
  repite el intercambio inicial HTTP y `close/1` envía un DELETE acotado si hay sesión.
- El Plug con `:protected_resource` sirve por GET el documento RFC 9728 en
  la ruta well-known de la URL pública configurada. El documento indica
  los emisores, el recurso, Bearer por cabecera y los scopes anunciados
  cuando se configuran. El autorizador del host verifica el token antes de
  despachar. Clasifica la falta de credenciales, token inválido (401) y
  alcance insuficiente (403). El rechazo de Origin conserva su propio 403.
- `MCP.OAuth` deriva las URLs de metadatos del emisor en orden MCP, verifica
  la identidad literal y exige que los metadatos anuncien PKCE S256. Devuelve
  `:pkce_unsupported` si falta un anuncio válido. Valida `iss` en la
  respuesta según los metadatos y el emisor elegidos por el host. El host
  controla el acceso HTTP, `state`, el canje, las credenciales y la rotación.
  [OAuth del host](../guides/mcp.md#handle-an-http-authorization-challenge)
- El cliente anuncia elicitation de formulario solo para tools ligadas a
  una raíz C7. Una petición válida se confirma como ronda intermedia. El
  host facilita la respuesta por la bandeja C7 o cierra localmente como
  denegado o no ejecutado. Las atestaciones locales de éxito o fallo reciben
  `:mcp_input_required`. El transporte conserva la
  presencia y los bytes del estado opaco. Muestreo y roots quedan fuera de
  las capacidades anunciadas. [C7 y formularios](../guides/mcp.md#answer-a-form-in-an-mcp-continuation)
- El Plug sin sesión con `:mrtr_approval` pide un formulario al aplicar
  una aprobación `:ask`. Emite un estado con HMAC del host que liga el
  principal, el endpoint lógico, la expiración, el digest de la llamada,
  el ID inicial y una referencia aleatoria de aprobación. Cada réplica
  vuelve a autorizar, verifica el estado y reclama la referencia con CAS en
  el Store C7 compartido antes de invocar la tool. Solo una admisión nueva
  puede ejecutar. Un POST repetido con la misma referencia se rechaza. El
  CAS cuenta hasta 256 recibos vivos por principal y 1.024 por endpoint.
  Al agotarse un cupo devuelve HTTP 400 y JSON-RPC `-32040` con el ámbito.
  [Configuración del Plug](../guides/mcp.md#approve-a-stateless-mcp-tool)
- `tasks: true` habilita en julio la extensión candidata de Tasks si el
  servidor la anuncia en discovery. `tools/call` es el único despacho.
  El servidor decide si devuelve un resultado ordinario o un ID. El cliente
  recoge el resultado en `tasks/get`. El acuse de `tasks/cancel` es cooperativo.
  El ID queda en el host y en las cabeceras de routing de cada consulta.
  Las operaciones por ID y de inicio explícito viven en `MCP.Client.Tasks`.
  Un `-32602` en `tasks/get` o `tasks/cancel` da `:mcp_task_unknown`.
  El sondeo automático conserva la incertidumbre de la escritura. El host
  puede cerrar la deferral por el CAS existente con evidencia independiente.
  [Conciliación](../guides/mcp.md#reconcile-a-task-the-peer-no-longer-knows)
- La tool importada con Tasks declara escritura. Un C7 raíz persiste el ID en
  `DeferredCall` antes de cualquier sondeo. El callback `reconcile:` de aridad
  dos usa los metadatos guardados. `Continuation.reconcile_tool/4` autoriza
  la consulta, verifica la huella y confirma el resultado por CAS. Un recibo
  repetido preserva el acuse de conciliación. Composición, Flow y los hijos
  durables usan la llamada MCP síncrona.
- Un dueño ausente antes del despacho devuelve `:unavailable`. Un comando
  despachado que pierde el acuse devuelve `:result_unconfirmed`, con una causa
  si hay diagnóstico. `Server.handle/4` y `Server.close/3` resuelven el dueño
  antes de despachar y distinguen ambos acuses. El Plug devuelve 503 si falta el
  dueño y el código de incertidumbre de su revisión para un RPC correlacionado.
  Un DELETE con acuse perdido devuelve HTTP 500.
- Los clientes directos traducen `-32004` legado y `10001` de julio a
  `{:error, :result_unconfirmed}`. El callback devuelve `{:unknown, :result_unconfirmed}`.
  Una tool del host que propaga el error directo deja el efecto incierto.
- `tools/1` importa un `outputSchema` con raíz objeto como `result_schema`.
  Prepara el validador fuera del dueño del transporte. Un esquema de objeto
  inválido rechaza el catálogo. El callback conserva el esquema de su descubrimiento.
- Un éxito correlacionado con esquema valida `structuredContent` en el llamante.
  Devuelve `{:ok, mapa}` o un `{:tool_error, aviso_fijo}` con efecto confirmado.
  El span del callback registra `error.type` y una causa fija de validación.
  `isError: true` entrega el texto del error del peer.
- Taxonomía común stdio/HTTP. Un rechazo JSON-RPC confirmado conserva `{:jsonrpc_error, code}` sin mensaje ni datos del servidor. Una respuesta JSON-RPC ilegible y un resultado de tool ilegible conservan como causas `:invalid_jsonrpc` e `:invalid_tool_result`. Un catálogo ilegible devuelve `:invalid_tools`.
  - `{:unknown, r}` si hubo timeout, cierre, EOF, caída del servidor, del puerto o del cliente, `:session_invalidated`, `:http_worker_down` o `:result_unconfirmed`.
  - También `{:unknown, r}` si el sobre o los bloques correlacionados son ilegibles, y en HTTP ante un 2xx sin respuesta, un 5xx (salvo los rechazos 501 y 522) o un cuerpo enviado sin status final.
- Proyección sin esquema de objeto:
  - los bloques `text` se concatenan; los no textuales pasan a avisos `[…]` con tipo, MIME, tamaño o URI;
  - con `content: []` se usa `structuredContent` si es un objeto. En julio se admite cualquier valor JSON;
  - si no hay una lista de bloques con tipo y campos válidos en `content` o `isError` no es booleano, devuelve `:invalid_tool_result`.
- Descriptor persistido en `Tool.execution_binding`, fuera de `definition/1`: `{"binding_version":1, "adapter":"mcp", "endpoint", "principal", "transport", "protocol_version"[, "target_hash"][, "output_schema_hash"]}`.
  - Las referencias son `{"id","version"}` y no son secretas. En HTTP, `target_hash` es el SHA-256 de la URL pública canónica.
  - La huella nueva incorpora el esquema efectivo. El digest `output_schema_hash` conserva el esquema remoto aunque el host aplique su propio esquema efectivo. Una huella anterior que coincide exactamente con la definición de texto o imágenes restaura ese callback y su modo. Esto cubre el campo de esquema ausente y el campo nulo.

**Invariantes y guards.**
- El ámbito lo decide el host y nunca el modelo. Si el selector falla solo se conserva la clase, porque el motivo puede contener `ctx.deps`.
- La memoria usa CAS por comando y reintenta solo ante un `{:error, :conflict}` *devuelto*; un `throw(:conflict)` no cuenta como conflicto.
- El acuse se comprueba en `Memory`: versión positiva y distinta de `expected`, o `0` con `%{}`. Así un backend defectuoso no hace avanzar al modelo.
- Una escritura sin acuse da `:unknown`, nunca un éxito con aviso, y nunca hay replay.
- Las cuotas se comprueban antes de ensamblar el binario editado.
- Rutas: NFC, ≤255 bytes, profundidad ≤8, sin nombres ocultos, `..`, caracteres de control o invisibles ni `<>"\`. Un fichero no puede ser directorio. `str_replace` exige una coincidencia única, contando solapes.
- La compactación nunca toca `messages`; la historia sigue siendo append-only.
- En recuperación por overflow se conservan el prefijo firmado, los mensajes de usuario de este run y los avisos finales. Los retornos posteriores a una corrección se pueden editar en la proyección.
- Un rechazo explícito de ventana tiene `RequestError.reason == :context_overflow`.
  La opción `:context_overflow` aplica un compactador al contexto enviado y permite
  una petición adicional por run vivo con admisión propia. La primera proyección
  ya incluye los hooks. El reintento conserva la selección de tools y los
  controles de respuesta y salida. Véase [el contrato](../guides/models-and-limits.md#recovering-from-a-provider-context-overflow).
- Los compactadores propios y Summary pasan por `Projection.validate`. El
  editor construye exclusivamente sustituciones de contenido sobre grupos
  validados y conserva los demás campos y el orden. La validación general comprueba:
  - instrucciones idénticas y la misma última petición de usuario;
  - grupos de tools completos y en orden;
  - JSON codificable.
- El resumen nunca es una instrucción System. Un grupo que mezcla instrucciones y conversación acota la ventana.
- El memo solo se reutiliza si lo cubierto es el prefijo de lo elegible y el digest coincide; si no, se resume de nuevo desde los originales para conservar la cronología.
- Cada espera al memo dura como máximo min(5 s, tiempo restante), y el plazo se comprueba antes de llamar al resumidor. El texto se independiza del búfer (`detach_binary`) antes de guardarlo.
- `read_skill_file` resuelve la ruta con `Path.safe_relative` y exige que no tenga partes ocultas y que sea un fichero regular UTF-8 dentro de la cota. Nunca crea átomos a partir de la entrada.
- `Gate` controla qué se ofrece al modelo, no la autorización. Las tools condicionadas siguen en el inventario para las continuaciones.
- Las skills cargadas se deducen de la historia:
  - cada retorno se empareja con la `Response` anterior, porque hay IDs reutilizados;
  - cada ID se consume una sola vez y un mensaje de usuario limpia las pendientes;
  - no hay estado nuevo que persistir.
- MCP nunca hace replay. `max_pending` se aplica antes del envío.
- Los IDs JSON-RPC deben coincidir exactamente y `result` y `error` son excluyentes. Se rechazan las claves duplicadas, también las escapadas. Un mensaje con `method` y campos de respuesta se ignora.
- El cliente comprueba PID y generación antes de enviar su cursor. El
  servidor liga el cursor al principal, la revisión, el método de listado
  y los descriptores visibles en orden. El cursor funciona en otra réplica
  con la misma vista y devuelve `-32602` cuando cambia la vista. Una
  credencial nueva del mismo actor conserva la identidad del cursor.
- Un rechazo de catálogo correlacionado confirma el fallo de la llamada
  C7. Una revocación posterior a la pérdida del acuse exige conciliar el
  efecto pasado con evidencia independiente.
- En HTTP:
  - el IO va fuera del GenServer, con un guardián y un deadline absoluto;
  - solo cuenta el status final (101 se rechaza);
  - en el perfil con sesiones, un 404 propio da `:session_expired` y uno ajeno `:session_invalidated`;
  - en julio, `resultType: "task"` solo se admite para `tools/call` con Tasks
    negociadas para esa petición. El resto de las respuestas debe ser
    `resultType: "complete"`. Un resultado intermedio desconocido deja el
    efecto sin confirmar.
- El entorno stdio está aislado por defecto. Las credenciales, la URL literal, command/args/env, el PID y el session-id nunca entran en el descriptor ni en los errores. `format_status` oculta estado, mensaje y log del cliente en informes OTP de ambos transportes.
- Una tool sin binding (`:unbound`) se rechaza en una ejecución persistida con `:tool_continuation_binding_required`, antes de cualquier IO. Si cambian el destino, el principal o la revisión, el error es `:continuation_tools_changed`.

**Decisiones vigentes.**
- La memoria es un árbol pequeño de texto por ámbito, con los comandos del memory tool de Anthropic, en una tool de función normal: la usan bien los modelos y funciona con cualquier proveedor.
- El backend se reduce a `load`/`store` de un registro versionado. Así el rename y el borrado de directorios son atómicos, y no hay que ampliar `Store`, cuyos registros tienen semántica de continuación.
- Los errores corregibles de memoria vuelven al modelo como texto `Error:`; solo la escritura sin acuse detiene el run.
- `overwrite_on_create` se configura en la tool y no por llamada, para que el modelo no pueda omitir la condición.
- La precarga explícita en `capability/2` permite ahorrar vueltas de `view` en ámbitos de confianza. El presupuesto y las rutas prioritarias acotan el texto que llega al modelo en cada intento.
  Una reanudación vuelve a leer las notas. Para fijar una nota del operador,
  el host la incorpora a las instrucciones de la definición versionada.
- La compactación es una capability sobre la proyección, no una reescritura de la historia: así se mantienen el append-only, los snapshots y las continuaciones.
- `{:turns, n}` es opt-in y el entero sigue siendo el valor por defecto, para no aumentar el tamaño de las peticiones actuales.
- El memo pertenece al host, es acotado y volátil. Si falla, se resume como sin memo.
- El catálogo de skills va en la descripción de `load_skill` y no en `:instructions`: se cachea con las tools y no queda fijado en el primer turno. `Skills.Gate.instructions/2` añade una línea constante que apunta a `load_skill`: sin ella, una instrucción del agente que contiene el uso de tools pesaba más que la descripción.
- `Restore` repone el texto que recibió el agente, aunque el fichero haya cambiado después.
- MCP tiene cliente propio y no usa ExMCP ni Jido.MCP, para conservar los plazos, la incertidumbre y la integración con continuaciones.
- El servidor `ExAgent.MCP.Server` procesa mensajes JSON-RPC decodificados y es dueño de sesiones y tareas. El Plug opcional añade autenticación por petición, validación de Origin, cabeceras de sesión y límites del cuerpo. Lee el cuerpo crudo antes de los parsers del host para comprobar los límites y las claves duplicadas. Expone el catálogo estático por `tools/list` y `tools/call`, con schemas de objeto y el actor en `ctx.deps`. Un agente exportado ejecuta un run de una sola vez con sus límites de uso y el plazo de la llamada.
- El proceso de Plug envía SSE cuando la llamada necesita progreso o elicitación. Un contador atómico por petición con token evita acumular eventos en el buzón y oculta su contenido. La elicitación requiere la opción del host y la capacidad del cliente. Una respuesta autenticada consume una decisión pendiente de su sesión. Los catálogos opcionales de recursos y prompts sirven texto estático con los mismos límites de páginas y de bytes.
- Streamable HTTP es opt-in. Permite un Finch de la app o una conexión
  directa por intercambio para las credenciales. Se conserva la política de
  una sola petición, sin redirects ni reanudación SSE.
- Los bloques MCP no textuales se convierten en avisos, ni en payloads ni en rechazos, porque el efecto remoto ya ocurrió.
- El binding usa referencias explícitas del host y no hashes de credenciales: permite rotarlas sin cambiar la huella y sin persistir secretos.

**Límites conocidos.**
- Dos `create` sobre la misma vista dejan la última copia completa, salvo con `overwrite_on_create: false`.
- Las ediciones de memoria no se deshacen si el run falla. ETS se pierde al reiniciar su dueño.
- Cada comando carga el ámbito entero. No hay memoria semántica.
- `preload/3` sigue siendo un texto que el host fija; con `capability/2`, las ediciones del propio run no se reflejan en el texto hasta el siguiente intento (el modelo las ve en sus resultados de tool).
- La compactación no garantiza que el contexto quepa: el estimador es aproximado y `Server.max_history_bytes` no se alivia.
- Con un `keep_recent` entero, los resultados del turno activo pueden quedar resumidos delante de la petición del usuario.
- El coste del resumidor no se imputa al run, y la llamada puede repetirse.
- El texto que repone `Restore` no cuenta para el umbral.
- Los proveedores que firman el razonamiento pueden rechazar un prefijo compactado.
- Quedan fuera del perfil del cliente MCP OAuth/TLS, reanudación SSE,
  `notifications/cancelled`, la versión 2025-11-25, sampling y roots.
  El servidor acepta cancelación dentro de su sesión local y efímera.
- Los límites de bytes no acotan el buzón BEAM.
- Cada réplica consulta la fuente de permisos del host. La revocación se
  aplica a nuevas admisiones. Una llamada ya admitida puede terminar.
- HTTP/2 no se detecta: falla con `:http_transport_error`.
- El filtro de entorno stdio no es atómico.
- Las referencias de binding no autentican al peer ni prueban el principal.

## 11. No-goals

Reabrir uno exige una entrada en el registro de decisiones.

- **Sin motor genérico de grafos o FSM** al estilo pydantic-graph o LangGraph.
  Composition y Flow cubren workflows durables acotados; el resto es código de
  la aplicación.
- **El razonamiento con búsqueda o refinamiento se compone en el host.**
  En W9, ninguna estrategia de Jido alcanzó la mejora de diez puntos a
  coste de hasta 2× frente a la mejor receta en las mismas tareas. La
  repetición con el parche local de uso de Jido (L2) tampoco alcanzó D2.
  TRM completó sus búsquedas. En ToT, Haiku rechazó la última petición
  en los 60 casos. En L4 con Sonnet 5.5, ReAct superó al mejor de tres
  por 5 puntos (50/60 frente a 47/60). D2 exige al menos 10. Sonnet
  rechazó las 120 peticiones de ToT. Los soportes e intervalos figuran en §12.
- **Sin RAG, embeddings ni vectores en el núcleo.** La recuperación externa es
  una tool o una capability ([receta](../guides/recipes/external-retrieval.md)).
  *(Nota 2026-11-30: `ExAgent.Embeddings` entró como módulo candidato en 3.0
  para compartir reserva de cuota/gasto; queda congelado en `3.1.x` y marcado
  para extracción a paquete compañero en `3.2` según
  [maintenance.md](../development/maintenance.md).)*
- **Sin plataforma ni UI propia de evaluaciones** y sin acoplarse a un vendor:
  `Eval` produce datos y OTel/JSON los exporta.
- **Sin persistir credenciales, pids, refs ni funciones capturadas** en Store o
  en registros de continuación.
- **Sin replay implícito de efectos:** reanudar nunca vuelve a ejecutar una tool
  cuyo resultado no está confirmado.
- **Sin fork ni parche de ReqLLM** (principio 6).
- **A2A y distribución entre nodos:** el registro de Conversations en el
  clúster (F3.4) y la cuota de proveedor optativa coordinan réplicas. La
  colocación por hash, el reparto de Jobs y A2A quedan para una fase posterior.
  [Roadmap](../development/roadmap.md)

## 12. Registro de decisiones

### 2026-12-12 — Plazos de las hojas creadas después de una pausa

Al adjuntar el quinto paso de una secuencia reanudada, el plazo del hijo
excedió en un milisegundo el de la raíz guardada. El validador rechazó
`step_input` correctamente. La conversión de UTC al reloj monotónico y
de vuelta a UTC depende del instante de lectura de ambos relojes.
`ExecutionScope` conserva el límite UTC original al restaurar la raíz,
las ramas y los delegados activos, y mantiene cualquier plazo más corto
del host. No se añade tolerancia al validador. El formato, el presupuesto
de tiempo activo y la renovación de la reserva se mantienen.

### 2026-12-12 — Revisión y evaluación

- `ALLOW→DENY` despachó una herramienta porque el patrón aceptaba el
  primer byte de la raya. Se compara el carácter completo. Contradicciones
  como `ALLOW, DENY` o `PASS / FAIL` y veredictos de varias líneas activan
  el reintento de formato. Se admite una explicación libre. Una segunda
  respuesta inválida conserva la política de escalado o deja pendiente la
  aprobación persistida. No se recalculan decisiones anteriores.
- El revisor de herramientas ejecuta el modelo en una tarea vigilada. El
  plazo cubre ambos intentos e incluye la espera del reloj del Store.
  Tras liquidar una clasificación se vuelve a comprobar el vencimiento
  para impedir que una respuesta tardía autorice una acción.
- Un fallo de admisión por cuota o presupuesto no se beneficia de
  `on_error: :accept`. Para exigir un veredicto se usa `on_error: :fail`.
- Eval reconoce el punto dentro del énfasis en la última línea del modo
  con razonamiento. Las nuevas reglas de puntuación exigen la revisión 2.
  `Report.compare/2` separa las huellas verificadas de revisiones distintas
  en `changed_cases`. Regenerar las referencias afectadas. Una respuesta
  encontrada en la grabación no avanza el modelo en `--record-missing`.
- Los informes v1 conservan los errores de migración, formato y definición
  con los campos que admite el lector. Se rechazan notas repetidas,
  estados incoherentes y contadores medidos sin valor.

### 2026-12-12 — Autorización y despacho de herramientas

- Los globs de permisos cubren el nombre completo, incluidos los saltos
  de línea. Un fallo del motor de patrones deniega el acceso.
- Una petición en el buzón del dueño podía conceder el despacho a una
  tarea muerta. Un indicador atómico por llamada arbitra el despacho y
  el vencimiento. Si una tarea muere antes se informa `:not_executed`.
  Tras el despacho se conserva la incertidumbre, el consumo observado y
  la evidencia para conciliar una escritura. Las muertes externas se
  distinguen de los vencimientos incluso sin límite de heap.
- Mil salidas abruptas dejaban mil temporizadores activos hasta una hora.
  El temporizador ahora observa la tarea y se libera cuando termina.
  El respaldo de los plazos que exceden el límite de espera de la VM se
  arma al empezar la tarea para evitar que un arranque tardío desborde el reloj.
- Una lectura de una herramienta sin modelo conserva el recibo anterior
  si se rechaza el reintento. Los mapeos de argumentos y compensaciones
  se someten al plazo común. Comprobar los recibos de compensación.

### 2026-12-12 — Coordinación durable y trabajos

- Calcular una entrada dentro del Writer impedía renovar la reserva.
  Las entradas de pasos, los selectores y las combinaciones se ejecutan
  en tareas vigiladas. Pasar los datos explícitamente y mantener puras
  esas funciones. Se comprueba la reserva y el plazo antes de aceptar
  el retorno. Una entrada sin confirmar puede recalcularse. El selector
  o la combinación ya admitidos quedan pendientes de resolución.
- C7 mide el tamaño del comando ya normalizado con el `iodata` de Jason.
  Se evita una segunda codificación ordenada en cada turno. El límite
  de 8 MiB y el cálculo canónico de las huellas se mantienen.
- Jobs conserva el ID hasta que sale el notificador. Expulsar el resultado
  antes permitía que una notificación tardía alterase otro trabajo.
  Las consultas al registro de Jobs y del limitador respetan el plazo.
- Una petición de modelo iniciada puede continuar al perder la reserva.
  Tras una escritura confirmada se concilia la petición pendiente con
  la respuesta original. Una respuesta posterior del trabajador anterior
  no sustituye el estado confirmado. Se conservan los formatos de Jobs
  y de las continuaciones.

### 2026-12-12 — Respuestas de modelos y extensiones

- Una parte inválida podía dejar pasar herramientas de la misma respuesta.
  Se valida el conjunto antes del despacho. El error ordinario es
  `:invalid_model_result`. Una ejecución persistida conserva
  `:invalid_checkpoint_response`, la omisión y la intención pendiente.
  Los finales incompletos conservan su motivo. Los mensajes con
  `payload_omitted` siguen siendo legibles en el historial pero no se
  ejecutan ni se reproducen como evidencia completa.
- Los hooks preservan los roles y tipos de los campos de solo lectura.
  La selección usa el inventario original para mantener sus validadores.
  Cada error de forma se atribuye al hook que produjo el valor.
- Las fechas ISO se comprueban antes de convertirlas, incluso en UTC.
  El historial conserva el instante cuando la precisión de presentación
  o los segundos del desfase harían perder información. Una cita inválida
  no descarta las demás.
- El perfil Anthropic conserva el razonamiento firmado y el oculto cuando
  ReqLLM proporciona los metadatos de reproducción. Se mantiene la versión
  oficial de la dependencia y el formato v5.

### 2026-12-12 — Uso, presupuestos y entrega de resultados

- Un cambio de alias de contador en una actualización acumulativa sustituye
  la última medida. La omisión posterior conserva el subtotal como parcial.
  Dos ceros sin cobertura permitían volver a tasar el consumo y reabrir el
  presupuesto. Se exige una medida nueva de entrada o salida para tasarlo.
  Se admite un cero medido. OpenTelemetry comparte las mismas reglas.
- La suma de importes puede desbordar la coma flotante y detener el proceso
  contable. En ese caso se usan céntimos enteros redondeados hacia arriba.
  Si el cálculo de la tarifa plana desborda, se conserva un subtotal parcial
  para la comprobación del presupuesto. Eval usa la misma suma.
- La salida del trabajador podía ocultar un resultado ya recibido si quedaba
  un evento de herramienta pendiente. El guardián entrega ambos en orden.
  Los resultados retenidos después de la decodificación liberan los búferes
  de origen. Se conserva el límite documentado de retención del host.
- Las proyecciones de estado OTP excluyen el modelo, la petición y las claves
  de metadatos del host. Para la consulta operativa se mantiene Runtime v1.

### 2026-12-12 — Señales y actores

- Un sobre incompleto podía detener el Journal y borrar su historial.
  Se validan los campos de Signal, el instante y `:traceparent` antes de
  encolar el lote. El fallo de un predicado en `Bus.await/3` produce
  `:check_failed` y se conserva la entrega a las demás suscripciones.
- Redondear el inicio hacia abajo permitía repetir una ejecución de cron.
  La espera positiva cubre el intervalo entero. Un reemplazo inválido
  conserva el temporizador anterior. La restauración comprueba las
  etiquetas y el máximo de 128 temporizadores antes de reclamar la fila.
  El códec v1 rechaza claves JSON repetidas antes de llamar al lector
  del host. Corregir colisiones antes de importar estados externos.

### 2026-12-12 — Negociación HTTP de MCP y mínimo de Plug

Plug 1.20.5 perdía el parámetro `q=0` tras una comilla escapada. Se
obtuvo 200 en vez de 406 incluso tras corregir la separación de rangos
en ExAgent. Se exige Plug 1.20.6 cuando el host lo instala. El servidor
mantiene la comprobación de los dos tipos de
[Streamable HTTP](https://modelcontextprotocol.io/specification/2025-06-18/basic/transports#streamable-http).
Una coma dentro de un parámetro no ofrece un segundo tipo. El peso
`1.` equivale a `1` según [RFC 9110 §12.4.2](https://www.rfc-editor.org/rfc/rfc9110.html#section-12.4.2).
La versión y el protocolo MCP no cambian.

### 2026-12-12 — Dependencias de los consumidores

El lock del proyecto no se aplica al instalar desde Hex. El manifiesto
exige HPAX 1.1.1 y declara Decimal como dependencia directa de
`Tool.JSON` y `UsageLimits.Money`. Sin Ecto, Zoi permitía Decimal 2.4.1.
Se admite Decimal 3.1.2 y se excluye la regresión de 3.2.0. El núcleo y Ash
excluyen Igniter 0.8.1 a 0.8.3 sin hacerlo obligatorio. Las pruebas del
TAR comprueban también los rangos de las dependencias opcionales.
Ver [dependencias](../development/dependencies.md) y
[migración](../guides/migration.md#upgrade-from-320-to-321).

### 2026-12-07 — Resolución sin colisión de la tabla de checkpoints de actor en `ExAgent.Migration` v2 (R1/R2)

- **Problema:** La auditoría independiente R1 de compatibilidad de `3.2.0`
  demostró que `ExAgent.Migration.up(table: "exagent_actor_checkpoints")` y
  `ExAgent.Migration.up(memory_table: "exagent_actor_checkpoints")` (configuraciones
  válidas y estables en `3.0.0` y `3.1.0`) fallaban con `ArgumentError`
  (`"the actor checkpoint table name is already in use"`) tanto en instalación
  nueva con versión por defecto (v2) como al actualizar a v2 una base v1 con
  datos. Además, una lectura de checkpoints contra una base v1 con ese nombre
  podía consultar la tabla de snapshots o memoria en lugar de devolver
  `{:error, {:unified_migration_required, 2}}`.
- **Decisión:** Mantener `"exagent_actor_checkpoints"` en todas las instalaciones
  donde `:table` y `:memory_table` no ocupan ese nombre (DDL v2 idéntico en el
  caso normal, DDL v1 idéntico bit a bit y sin columnas nuevas en
  `exagent_schema_migrations`). Cuando `:table` o `:memory_table` ya usan
  `"exagent_actor_checkpoints"`, `ExAgent.Migration.actor_checkpoint_table/2`
  elige de forma determinista el primer nombre libre en
  `["exagent_actor_checkpoints", "exagent_actor_checkpoints_2", "exagent_actor_checkpoints_3"]`.
  `ExAgent.Migration` usa esa relación al instalar v2 y al hacer rollback a v1/v0,
  y `ExAgent.Store.Postgres` lee `(version, snapshot_table, memory_table)` de
  `#{current_schema}.exagent_schema_migrations` para resolver la misma relación
  (manteniendo aislamiento estricto de `search_path` y devolviendo
  `{:error, {:unified_migration_required, 2}}` cuando falta el ledger o
  `version < 2`). Se añaden además los metadatos `validated_options` a
  `ExAgent.Jobs.start_link/1` en `priv/api-stability.exs`.
- **Alternativas:** (a) Reservar `"exagent_actor_checkpoints"` y documentarlo
  como ruptura — descartado por la política de estabilidad Stable de §2.1;
  (b) añadir una opción nueva `:checkpoint_table` — insuficiente sin resolución
  automática para llamadas existentes sin modificar y ampliaría innecesariamente
  el contrato Stable; (c) dejar el default de `up/1` en v1 — seguiría rompiendo
  `up(version: 2, table: ...)` en actualizaciones v1→v2.
- **Impacto y migración:** Sin cambios para instalaciones existentes ni para
  lectores 3.0/3.1; no añade columnas ni altera el formato 1 del Store.
  Documentado en `ExAgent.Migration`, `docs/guides/migration.md` y
  `docs/changelog.md`.
- **Evidencia:** Regresiones PostgreSQL en `test/exagent/migration_test.exs`
  (instalación nueva con `table`, `memory_table` y ambos en colisión;
  actualización v1→v2 con snapshots y memoria existentes y rollback v2→v1→v0),
  `test/exagent/actors_checkpoint_store_test.exs`, y verificación completa en
  `.exagent-local/coordination/w32-jido/R2-logs/` (sin segunda revisión
  independiente, según `docs/development/execution-flow.md`).

### 2026-12-06 — D2 y no inferioridad por modelo (L4)

En las 60 tareas W9, Sonnet 5.5 resolvió 50/60 con ReAct de Jido 2.4.0
y 47/60 con el mejor de tres de ExAgent, líder en ese soporte. ReAct costó
US$0,660098–0,779182 frente a US$1,515030. La diferencia fue +5 puntos
(IC95 pareado −5 a +15). D2 exige una ventaja observada ≥10 puntos con
coste ≤2×. Ninguna estrategia alcanzó ambos umbrales con Haiku ni con Sonnet.
Con el parche local de uso, ToT recibió 120 rechazos en 120 peticiones
y acabó en la raíz de los 60 árboles. TRM acertó 18/40 en su soporte
frente a 27/40 del mejor de tres, a 3,78× su coste. Se mantiene §11.

La no inferioridad se evaluó por separado en los mismos 120 IDs de L2.
En Haiku, el nativo de ExAgent obtuvo 73/120 frente a 68/120 de ReAct y
cumplió el margen a menor coste (IC95 simultáneo −6,67 a +15 puntos).
En Sonnet, el nativo fue la receta elegible con mayor acierto, 72/120 por
US$0,813682 frente a 87/120 de ReAct por US$1,422084–1,779348. La
diferencia ExAgent menos Jido fue −12,50 puntos (IC95 puntual −21,67
a −3,33 y simultáneo −25 a 0). **Sonnet no demostró no inferioridad** porque
el límite inferior debía superar −10 puntos. El mejor de tres logró 79/120
por US$2,410426 y excedió el coste de referencia. Los intervalos describen
la mezcla de manos y rutas en una sola pasada por modelo.
[Resultados por modelo](../guides/recipes/reasoning.md#compare-reasoning-recipes-by-model)

L5 localizó la brecha de Sonnet en Game of 24: ReAct acertó 14 de las 18
manos que el nativo perdió por `stop_reason: "refusal"`, y esas manos
explican 13 de los 15 aciertos de diferencia global. Al repetir el cuerpo
nativo contra la API, Anthropic devolvió 20 rechazos en 36 envíos, todos con
la categoría `reasoning_extraction` en `stop_details`. ReAct de Jido no
registró rechazos en sus 54 terminaciones conocidas. Su sobre difiere en
el prompt de sistema, la ausencia de `thinking` y el streaming. No se buscó
qué campo del sobre evita ese control del proveedor: es una salvaguarda
explícita de Anthropic y ExAgent no ajusta sus valores por defecto para
esquivarla. Los envíos fueron HTTP 200 y no hay evidencia de que el
adaptador envíe una petición incorrecta, así que no cambian los defaults.
ReqLLM 1.32 normaliza `refusal` a `:content_filter` y descarta
`stop_details`, de modo que la categoría no llega al host; exponerla
requiere un cambio upstream.

### 2026-12-06 — Elección forzada de herramientas en Anthropic Messages

En las seis tareas piloto de L4 el clasificador obtuvo HTTP 400 con Sonnet 5.5.
La API oficial confirmó el mismo error en un agente con salida `:tool` y
razonamiento predeterminado. Sonnet rechaza tanto `any` como una herramienta
con nombre. El adaptador consulta `capabilities.tools.forced_choice` y completa
las omisiones del catálogo para los modelos directos documentados por Anthropic.
Cuando la capacidad está desactivada usa la elección automática que ya utiliza
el modo de razonamiento habilitado. Una respuesta de texto consume el presupuesto
habitual de reintentos de salida y puede terminar en `:output_retries_exhausted`.

El campo candidato aditivo `ModelProfile.forced_tool_choice` expone la decisión
efectiva. El host puede declarar la capacidad en su modelo inline de llm_db.
Las aplicaciones con salida tipada reciben el resultado por el contrato existente.
Retirar las entradas suplementarias al actualizar a un catálogo que declare
la capacidad en todos esos modelos. [Errores de Messages](https://platform.claude.com/docs/en/api/errors#forced-tool-use-not-supported)

### 2026-12-06 — No inferioridad a igual o menor coste y búsqueda de Jido (L2)

Antes de las llamadas se fijaron el margen de no inferioridad de 10 puntos,
la selección por acierto a coste igual o menor y el manifiesto de 60 manos
nuevas de Game of 24 y 60 rutas (semilla 320012, SHA256
`9816ee617fd83c8c00d3ca298ce0903b37b0e7fbe76e8d1eb60f45f37a8b900e`).
En la única pasada con Haiku 5.5, el nativo de ExAgent acertó 73/120 por
US$0,0941176 y ReAct de Jido 68/120 por US$0,1035151. Quince tareas solo
las resolvió el nativo y diez solo ReAct. La diferencia fue +4,17 puntos,
con IC95 pareado de −4,17 a +12,50. El intervalo simultáneo ajustado por
los seis pares posibles fue de −6,67 a +15,00. Su límite inferior supera
−10 puntos. Se cumple la no inferioridad para la mezcla de tareas y el
presupuesto registrados. El intervalo incluye cero.

En las sesenta tareas originales de W9, refine con un criterio concreto
y plain acertaron 36/60 cada uno, y best3 acertó 43/60. Los diez casos D6
devolvieron el primer código alfabético por ambos lados con dos peticiones
por caso. El contexto mínimo redujo la razón de coste de 1,59× a 1,47×.
La [guía de razonamiento](../guides/recipes/reasoning.md) desglosa los
aciertos por tarea y los tokens del selector.

**Jido 2.4.0 + parche local de uso.** Una copia aislada de Jido AI
agregó los mapas de precio de ReqLLM en los acumuladores de ToT y TRM.
Sobre las tareas originales, ToT obtuvo 0/60 frente a 47/60 del nativo
W9, con 0,124× su coste. Las 60 búsquedas acabaron con un solo nodo.
Haiku devolvió `refusal` en 118/120 peticiones, incluida la última
de cada caso. Esta pasada mide el resultado operativo de ToT con Haiku
y deja abierta su calidad cuando el proveedor permite desarrollar el árbol.
TRM completó las 60 búsquedas y resolvió 15/20 manos, 0/20 rutas y
0/20 casos con herramientas. Su macro carece de binding de acciones.
En sus 40 casos de soporte común acertó 15/40 frente a 27/40 del
nativo, diferencia −30 puntos (IC95 pareado −45 a −17,5), a 7,64×
el coste. Ninguna estrategia alcanza D2. Se mantiene la decisión de §11.
El informe, los recibos y el presupuesto están en
`.exagent-local/coordination/w32-jido/L2-report.md`.

### 2026-12-06 — Precisión de la FIFO y de las recetas tras V2 (F1)

La negativa de la encarnación al despachar una entrada de la FIFO certifica
`:not_started` incluso si el aviso de retirada llega después de liberar una
plaza. El marcador de interrupción en vuelo conserva `:unknown`. La admisión
directa mantiene el diagnóstico anterior. El estado OTP y `Runtime.info/2`
exponen `:queued` y `:max_queued`. La métrica candidata de profundidad separa
los stores por `:store_label`. Para una serie persistente, el host puede usar
el nombre registrado o fijar una etiqueta en el store anónimo. El PID sirve
de etiqueta por defecto en ese último caso. Los lectores de la candidata
deben seleccionar la etiqueta o agregar explícitamente las series.

La cadena Oban calcula el sucesor desde el mayor de la hora de ejecución y
el instante programado. La prueba ejecuta la guía contra PostgreSQL. La
receta de revisión recupera el último borrador como dato pendiente de
verificación. D6 conserva el selector hijo y le envía solo la regla y el enum.
W9 midió dos HTTP por caso en ambos lados. L2 midió el coste del contexto
reducido en esos diez casos. Las correcciones de V2 se verificaron sin segunda revisión
independiente.

### 2026-12-06 — Recetas de razonamiento y umbral D2 (W9)

D2 compara la estrategia de Jido con la mejor receta de ExAgent en las
mismas tareas. Reabrir §11 requiere al menos diez puntos porcentuales más
de acierto verificado y un coste de lista de hasta el doble. Se usaron
veinte manos de Game of 24, veinte rutas con óptimo verificable y veinte
tareas con recibos de herramientas. CoT, GoT y TRM se comparan sobre las
cuarenta tareas que admiten. El piloto de seis tareas queda fuera de las
sesenta puntuables.

En la primera pasada, ReAct de Jido resolvió 45/60 y el enrutador de
ExAgent 46/60. En las cuarenta sin herramientas, CoT obtuvo 28/40 y el
enrutador 26/40, con una razón de coste de 0,92 y diferencia de +5 puntos
(IC pareado del 95 % de −10 a +20). GoT pasó de 15/40 a 24/40 al ampliar
la salida y el plazo. Esa variante costó 2,29 veces lo que el enrutador.
ToT y TRM fallaron al sumar mapas de coste de dos llamadas en Jido AI
2.4.0 con ReqLLM 1.24.0. Este resultado identifica una limitación de esas
versiones y deja sin medir su calidad algorítmica cuando llegan a término.

La repetición mantuvo la pareja CoT/enrutador en 25/40 cada uno
(diferencia 0 puntos, IC 95 % de −12,5 a +12,5). El razonamiento nativo
fue la mejor receta de esa pasada con 27/40 y 47/60. ReAct obtuvo 43/60.
**D2 mantiene cerrado §11 para estas estrategias.** Ninguna superó ambos
umbrales en ninguna pasada. Las muestras son pequeñas y los intervalos
no excluyen una ventaja en otras tareas o versiones. Las dos pasadas,
sus herramientas, verificadores e intervalos están en
`.exagent-local/coordination/w32-jido/W9-report.md`.

D6 obtuvo 10/10 códigos dentro del conjunto devuelto en cada framework.
El segundo HTTP llevó el enum observado en los veinte casos. En ExAgent,
la capacidad lee `ToolReturn` confirmados, construye un agente hijo con
ese esquema y devuelve su respuesta a la raíz volátil. En Jido, la
herramienta escribe `StateOp.SetState` y `request_transformer` configura
`output_config.format` para el turno siguiente. El ajuste se realiza con
APIs existentes. [Recetas ejecutables](../guides/recipes/reasoning.md)

**L3, salida nativa del selector D6.** El hijo usa `:native` cuando su
perfil declara `supports_json_schema_output` y `:tool` en los demás perfiles
con herramientas. El enum se deriva del último `ToolReturn` exitoso de
`seen_codes`; un resultado posterior fallido impide la selección. La prueba
offline observa el borrado en la proyección por compactación y comprueba el
esquema del hijo. En los diez casos de Haiku 5.5 el segundo HTTP llevó el
enum exacto en `output_config.format` y cero herramientas. Cada selección
usó 243 tokens de entrada y 11 de salida, frente a 638/48 con la tool en L2.
Ambos frameworks acertaron 10/10. Las veinte peticiones nuevas sumaron
US$0,0010590, el 94,6 % de los US$0,0011190 de Jido en los mismos casos
de L2. [Desglose por turno](../guides/recipes/reasoning.md#restrict-the-next-answer-to-observed-tool-values)

### 2026-12-06 — Cola FIFO optativa de Jobs (W8, D1)

C2 midió 56 rechazos en 64 envíos con ocho plazas. Para webhooks, tools y
funciones del host, el store volátil admite ahora `:max_queued` al arrancar.
El valor por defecto es cero y conserva la respuesta `:busy`, los eventos y
la telemetría de 3.1. Al activarla, la admisión reserva un ID y, si procede,
una plaza de notificación. Se devuelve `:queued` cuando las plazas de
ejecución están ocupadas. La FIFO llena o la falta de plaza de notificación
producen `:busy`. Se retienen la función y sus capturas hasta el despacho,
la cancelación o la caducidad. La cota es de entradas.

El plazo y `started_at` parten de la admisión. La caducidad previa al
despacho produce `:timeout` sin invocar la función. `wait/3` abarca ambas
fases. `cancel/2` retira un encolado con `:cancelled`. La directiva del
actor usa el mismo store. Ownership le envía el token W4 al retirar la
encarnación, incluso si el watcher está suspendido. La tarea comprueba la encarnación antes de entrar al código del
host. Una retirada en cola informa `effect: :not_started`. Los trabajos
interrumpidos en ejecución mantienen el diagnóstico W4. La telemetría mide
altas, salidas por motivo, espera y profundidad restante.

La adopción solo requiere manejar `:queued` en la aplicación que activa la
opción. La cola vive en un proceso local. Para persistencia y reparto entre
réplicas se usa Jobs.Durable con Oban. RateLimiter sigue regulando las
peticiones al modelo. La regresión `jobs_queue_test.exs` mide el orden de
entrada a la función, la cancelación, el vencimiento y la reserva de avisos.

Comparación con Jido 2.4.0, misma carga local de 64 trabajos de 800 ms con
ocho plazas: ExAgent con `max_queued: 56` completa 64/64 en 6,4 s. El
`WorkerPool` de Jido completa 56/64 con su préstamo por defecto de 5 s y
64/64 en 6,4 s con un préstamo de 120 s. Con ese ajuste el rendimiento es
**igual**; la diferencia es que ExAgent no necesita ajustar un plazo de
préstamo y certifica `:not_started` al retirar un encolado.

### 2026-12-06 — Pruebas sin procesos, generador de actores, inventario de telemetría y recetas (W7)

Un callback de actor es una función pura de señal y datos a datos y
directivas, pero probarlo exigía arrancar un runtime. U22 añade la candidata
`Coordination.Testing`. `run_handler/3` pliega `handle_signal/3` sobre una
lista de señales y devuelve los datos finales y las directivas en orden, sin
procesos. Se detiene tras el primer lote con `{:stop, reason}` y rechaza con
`ArgumentError` una señal o un resultado mal formados. `assert_signal/3` es
una macro sobre `assert_receive/3` para los mensajes `{:signal, %Signal{}}`
del Bus. El módulo vive en `lib/` porque las dependencias se compilan en
`:prod`. Un helper en `test/support` no llegaría a las aplicaciones.

U24 añade la tarea candidata `mix exagent.gen.actor`. Es una plantilla EEx
sin Igniter que escribe el actor y su prueba. El actor arma un heartbeat en
`:started` y en cada `:recovered`, y se detiene tras el tercer
`:directive_failed` (receta U08). La prueba generada usa `run_handler/3` y
pasa tal cual. Una prueba la ejecuta en un subproceso. La tarea no
sobrescribe: si existe un destino, no escribe nada y lo nombra. La FSM queda
en una receta para que la plantilla siga siendo pequeña. Es el único
generador que emite APIs candidatas (`Coordination.Actor`, `Actors` y
`Testing`). La prueba de contrato de plantillas lo admite solo para esta
tarea, y los generadores de 3.0 siguen limitados al manifiesto estable.

U20 añade el evento candidato `[:exagent, :actor, :topology, :reconcile]`.
Cada `reconcile/4` y `ensure_node/5` emite uno con duración, nodos
arrancados, parados, pendientes, inciertos y en conflicto. Lleva `mode` y un
`outcome` acotado (`:converged`, `:partial`, `:conflict` o `:error`).
`metrics/0` añade las series candidatas de W1–W6 (actor, topología, router,
Bus, journal y la duración del webhook), con las etiquetas no atómicas
reducidas a `:other`. Tres eventos que ya se emitían en 3.1.0 entran en la
documentación de `ExAgent.Telemetry`:

- `[:exagent, :continuation, :recovery]`;
- `[:exagent, :mcp, :validation_error]`;
- `[:exagent, :usage_limits, :wrap_up]`.

El manifiesto de API cambia en consecuencia. La prueba de inventario recorre
el AST de `lib/` y exige que todo evento esté documentado. Todo evento de
3.2.0 debe estar además en `metrics/0`. Los doce eventos de 3.1.0 sin métrica
forman una lista cerrada: añadirles una serie es otra decisión.

E-o1 conserva `{:error, :invalid_effect_retry}` de
`Continuation.retry_effect/4`. Cada comprobación fallida emite un
`Logger.debug` con un motivo fijo, sin valores, clave ni argumentos. Cambiar
la forma del error rompería a los llamantes que ya la comparan.

Las recetas de `guides/recipes/coordination-actors.md` (G2, D5 y D6) no añaden
API: ráfagas de modelo con `Jobs` y `RateLimiter`, subequipos con guardián,
inquilinos, FSM en tabla, efectos del host, estado derivado de `ToolReturn`,
partes por delegación, pools y cron durable con Oban. `Jobs` sigue sin cola:
a capacidad rechaza con `:busy`. Un limitador con `shared:` rechaza en vez
de encolar. Todo el cambio es aditivo y no altera formatos persistidos.

### 2026-12-06 — Journal volátil y política de publicación (W6)

Un consumidor que cae entre publicaciones necesita una posición común al
replay y al aviso en vivo. D3 incorpora un suscriptor PID ordinario, con
anillo ETS privado ordenado por la secuencia de llegada. Un cursor combina
la época aleatoria de la encarnación con la secuencia. La expulsión, una
señal mayor que el límite de bytes y el cambio de época se detectan como
`:cursor_expired`. El publicador observa un buzón saturado mediante el
recibo `:busy`. Las consultas filtran tópico, correlación y causación.
El recorrido causal termina en raíz, ancestro ausente o límite de profundidad.

El aviso de un solo uso, acotado y monitorizado, se envía tras actualizar el
anillo e identifica la posición sin copiar el sobre. El lector se arma antes
de consultar y confirma el cursor con su efecto. El outbox transaccional
aporta historia y recuperación cuando cae el journal o el Bus pierde una
admisión. El journal únicamente devuelve lecturas. El host concilia las
escrituras inciertas por ID de evento.

D4 sitúa el único `before_publish` en la instantánea del Bus. Un proceso
breve propiedad del llamante valida y transforma el lote completo dentro
del plazo de la publicación; el plazo puede interrumpirlo aunque el hook se
bloquee. Ese proceso no produce efectos: el llamante enruta y envía después
lo admitido, igual que sin hook. Así se conserva el orden de envío por par
llamante-destino y no hay un estado de publicación incierta. La directiva
del actor ya pasa por la misma función. Un envoltorio del host dejaba esa vía abierta.
Las guardas y la selección de actor siguen en cada suscripción. Una espera
U05 usa otro PID por llamada y un único plazo, incluso mientras consulta
el estado ya alcanzado.

Estas extensiones candidatas son aditivas. Quien active el hook recibe el
rechazo de todo el lote también como `:directive_failed`. El consumidor
conserva época y secuencia en su checkpoint. La guía prueba la caída en la
señal 30 con guardado CAS en ETS y PostgreSQL, y la caída tras el commit
del outbox con un worker Oban. No requieren cambiar los formatos del Store.

### 2026-12-06 — Espera indicada por OpenAI Chat en buffered

ReqLLM 1.32.0 conserva la cabecera `Retry-After` que 1.31.0 descartaba.
El adaptador existente la proyecta como duración y Fallback aplica su regla
de espera también en buffered. Una aplicación que dependa del número de
reintentos debe revisar su plazo y `max_backoff_ms` al actualizar el lock.
La regresión HTTP en `req_llm_timeout_test.exs` comprueba 429 y 503, una sola
petición por error y la redacción del cuerpo y de las cabeceras privadas.

### 2026-12-06 — CloudEvents y entrega de webhooks (W5)

Los consumidores externos necesitan identificar una señal y distinguir un
rechazo de una entrega cuyo acuse se perdió. El fixture de jido_signal 2.3.2
usa `1.0.2`, con `tenantid` en la raíz y una marca de versión del serializador.
Su dispatch HTTP hizo tres POST ante un 422 y otros tres al perder el acuse.

La candidata Signal exporta CloudEvents 1.0 y lee 1.0 y sus versiones de
parche por la misma ruta. Exige fuente URI-reference, timestamp y contenido
JSON representable. Las extensiones llevan nombres string. Las claves
reservadas y los valores JSON complejos en metadata se conservan dentro de
la extensión string `exagentmetadata`. Las claves átomo requieren conversión
explícita, salvo `:traceparent`, que tiene representación reversible. El
límite de entrada por defecto es 1 MiB y precede al decodificador binario.

La candidata Webhook emite un POST binario o estructurado desde un job. Req
usa una sola conexión Mint HTTP/1 con el mismo transporte privado que MCP
emplea para credenciales. Una compuerta atómica distingue un fallo anterior al
envío de uno incierto, incluso si vence el plazo durante la conexión. Un
estado final 2xx confirma la entrega; los estados 3xx–5xx devuelven el código.
El cuerpo de respuesta se descarta. La firma opcional HMAC-SHA256 cubre el
timestamp, el contexto CloudEvents, el tipo de contenido y el cuerpo exacto.
El receptor concilia por ID y deduplica. La telemetría propia expone el host,
la duración, el resultado y el estado. Las recetas de suscriptor PID permiten
que el publicador entregue a los demás destinos bajo su plazo habitual.

La adopción es aditiva en 3.2.0. El emisor configura su fuente y proyecta
sus datos a JSON antes de exportar. Los consumidores que necesiten persistir
el efecto externo usan una tool de escritura con Jobs.Durable y C7.
La guía incluye ambas modalidades HTTP y el formato de firma.

### 2026-12-05 — Procesos supervisados y cancelación de jobs de actores (W4)

U11 permite que un actor sea dueño de un suscriptor, socket o puerto encapsulado
en un proceso OTP. La directiva candidata `{:spawn_process, tag, spec}` inicia un
hijo temporal bajo un supervisor OTP privado que vigila al PID del actor. Acepta
un child spec estándar o una función pura que lo construye con el handle de
relevo. El inicio de un reemplazo precede a la retirada del anterior. Un fallo
de arranque llega como `:directive_failed` con `{:start_failed, %{callback: m,
error: clase}}`. El dueño y el recurso anterior siguen activos.

El tag comparte el espacio de hijos y `{:stop_child, tag}` efectúa la retirada.
El proceso cuenta en ambos presupuestos del lote. Un relevo espera el consumo
en la compuerta del PID original y comprueba la generación del proceso en ese
momento. Un relevo tardío a otra encarnación o generación devuelve
`:source_retired`. Una salida observada por el actor activo genera una señal
`:process_exit` con tag y razón. La telemetría solo exporta la clase de razón.
El actor decide si vuelve a conectar. El checkpoint sigue en v1 y omite los
procesos y los handles. La señal `:recovered` rearma los necesarios.

Los procesos U11 permiten el reposo. Los hijos actor, las fuentes y demás
guardas R1 conservan sus condiciones de elegibilidad. El proceso sigue activo
durante un intento de guardado y sobrevive a un fallo reintentable. En una
salida ordenada, el actor intenta primero el checkpoint que proceda, retira la
identidad, detiene su supervisor privado y llama al `terminate/2` del host
con el tiempo restante. La salida del vigilante cierra el supervisor privado
tras `:kill`. El runtime espera esos subárboles al apagar, incluso si OTP
agotó el plazo del actor. Cada hijo tiene una espera de apagado acotada por el presupuesto
del actor. Las recetas U12 ejercitan `:repeat` con `:parent` y con `:job`, y
una suscripción PubSub que sobrevive a un reemplazo inválido.

L1 observó una petición Haiku en vuelo después de que W2 retirase la entrega.
W4 cambia el resultado observable de la candidata previa. Toda ejecución
volátil nacida de `{:job, ...}` pertenece a la encarnación lógica, también
cuando tiene ID explícito o lectores en `Jobs.wait`. Antes de ejecutar la
función, la tarea registra su PID y una marca de interrupción bajo el token
de la reserva. La retirada mata esas ejecuciones precisas y espera sus salidas.
Una admisión tardía con un token retirado termina antes de invocar la función.
Los lectores reciben `:cancelled` con diagnóstico `actor_stopped`. Un efecto
interrumpido queda `:unknown`, sin replay. Uso y coste permanecen desconocidos.
La entrega sigue informando `:actor_stopped`. Un resultado que ya terminó
conserva su estado real.

El monitor de ejecución es independiente del watcher de entrega. La pérdida del
watcher conserva el diagnóstico B2 `:result_unconfirmed`. Una caída del actor permite
la entrega al reemplazo según R1. Las entregas pendientes siguen impidiendo
idle e hibernación. El trabajo compartido se inicia desde el host con
`Jobs.start/4`. La persistencia, la aprobación y la conciliación de efectos
externos corresponden a `Jobs.Durable` y C7.

### 2026-12-05 — Persistencia compartida de actores (W3, U13)

Dos réplicas Phoenix pueden activar la misma entidad durante un despliegue. El
constructor candidato `Actors.CheckpointStore.store/2` implementa el contrato
`load`/`save` mediante dos callbacks opcionales de `ExAgent.Store`. El Store ETS
serializa las mutaciones en el dueño de la tabla. PostgreSQL confirma cada
mutación mediante una sentencia condicional fuera de una transacción del
llamante. La migración unificada 2 añade `exagent_actor_checkpoints`, con la
tabla del Store y un digest binario como clave primaria, revisión bigint,
token de escritor de 16 bytes y cuerpo bytea. El digest SHA256 cubre ETF
determinista (minor version 2) de `{namespace, {partition, id}}`. La vuelta a
la versión 1 exige vaciar la relación. El DDL y los formatos de v1 permanecen
reproducibles por las migraciones publicadas.

El adaptador califica la relación con el primer esquema del Repo. En un
esquema aún en v1, la carga devuelve `{:unified_migration_required, 2}`
aunque otro esquema posterior del search path ya tenga checkpoints.

El nivel de escritura del Store es 1. Los dos primeros bytes del cuerpo
identifican la versión 1 y el códec (0 ETF, 1 JSON). El sobre interno v1
contiene `version`, `data` y `calendar`. W2 rearma fuentes e intervalos en
`:recovered`. ETF exige átomos existentes y rechaza bytes sobrantes.
Ambos códecs validan el estado portable antes de guardar y después de leer.
La revisión y el token forman metadatos separados del cuerpo y del presupuesto
E1. Una versión futura se rechaza antes del claim o de armar el calendario.

La primera escritura de una clave exige ausencia. Una restauración con fila
compara la revisión y el token observados, cambia el token e incrementa la
revisión conservando los bytes. Cada guardado posterior compara ambos y
avanza una revisión. Un competidor obsoleto recibe `:conflict` y para con
`{:shutdown, :checkpoint_conflict}` en su primer intento explícito o idle.
R1 conserva la revisión cuando falta el acuse. El siguiente CAS detecta
una escritura anterior que sí llegó a confirmarse en el backend.
La exclusión cubre el checkpoint. La ejecución y los efectos del handler
siguen siendo locales. La guía incluye el caso de clave ausente y la receta
Redis para escritor único. File queda descartado tras la carrera J-3.

Las regresiones ejercitan veinte guardados por revisión, dos runtimes sobre
un mismo PostgreSQL, recuperación con cron y fuente, datos no portables,
aislamiento de claves binarias, rechazo de formatos y migración reversible.
La sonda local compara los adaptadores ETS y File de Jido 2.4.0.

### 2026-12-05 — Ciclo de vida e inventario de actores (W2)

- Un handler que desiste devuelve `{:stop, reason}`. Cada parada cuenta en
  el presupuesto del lote. Tras ejecutar las directivas del lote aceptado,
  la primera parada retira la encarnación por `Ownership.stop_target`, el
  mismo camino de `Actors.stop/2`. La salida OTP es normal también en una
  raíz transitoria. Los jobs pendientes informan `:actor_stopped`. El
  handler puede contar sus señales `:directive_failed` y parar al llegar al
  umbral de su aplicación. La métrica de parada solo distingue átomo, tupla
  u otro término.
- El sobre v1 recuperaba datos y calendario, pero el actor perdía las
  fuentes y los intervalos activos en una caída. Toda carga desde checkpoint
  entrega ahora una sola señal `:recovered` con `%{from: :checkpoint}` tras
  restaurar datos y cron, incluso en `thaw` y tras idle. Los handlers de la
  candidata previa deben aceptar esa señal sobre el estado guardado y rearmar
  los recursos volátiles necesarios. El mismo tag de cron reemplaza la
  programación anterior. Un recurso con política de parada ligado al dueño
  muerto puede estar terminando con su ID ocupado. Si el mismo dueño lógico
  lo solicita, espera la salida de aquel PID hasta el plazo del runtime.
- Todos los actores atrapan salidas. El callback opcional
  `terminate(reason, data)` recibe el motivo de la directiva o la razón OTP
  y se ejecuta una vez en un proceso monitorizado. El contexto para liberar
  recursos viaja en los datos. El plazo de limpieza es el menor de
  `runtime.timeout` y 5 s. En apagado el plazo incluye el drenado y el intento
  de checkpoint de R1. El callback recibe el tiempo restante. En idle o hibernación la limpieza sucede después de
  confirmar el guardado. Un error de escritura mantiene vivo al actor en
  ambos casos. En apagado un error de escritura permite continuar la salida.
  La sustitución de fuentes aplica el mismo callback. Un guardián retira un
  callback bloqueado también si OTP mata al actor durante la limpieza. La
  telemetría registra el resultado sin razón ni excepción del host. Un
  `:kill` directo omite el callback. Un escritor que agota todo el plazo de
  apagado puede impedir que empiece.
- `Actors.count/1` y `list/2` consultan el Registry de la partición. La
  posición monótona de registro permite acotar las filas que copia cada
  `Registry.select/2` con `count_select/2`, sin un segundo índice. La página
  (1–1.000 filas) contiene `{id, pid, callback}` y un cursor opaco. La
  paginación observa altas y bajas entre lecturas.
- El actor sale del Registry al final de `terminate/2`, después del checkpoint
  de apagado y de la limpieza del host. Así `Actors.stop/2`, `{:stop, _}`,
  idle y `hibernate` vuelven con el inventario ya actualizado. Antes el
  recuento dependía de la limpieza asíncrona de la partición del Registry, y
  la suite completa observó 505 registros tras 500 paradas. Tras un `:kill` o
  un crash sin `terminate`, esa limpieza sigue siendo el único camino y el
  inventario puede ir un instante por detrás.
- La señal existente evita otro evento de activación. La receta evita un
  segundo mecanismo de políticas de error. Las regresiones de
  `actors_stop_recovery_test.exs` cubren orden, retirada de jobs, recuperación
  con recursos, limpieza y 1.000 arranques con 500 paradas. En Jido 2.4.0
  el sensor dinámico y su intervalo se perdieron tras cargar los datos de
  Storage.ETS. Ambos runtimes llamaron a la limpieza una vez al sustituir
  la fuente y cero veces al matarla.

### 2026-12-05 — Componer acciones sin modelo (W1)

El dueño reabrió la composición de acciones para 3.2 tras las sondas con
`jido_action` 2.4.0. Una escritura que precede a un timeout se ejecutó dos
veces con sus reintentos por defecto. Un workflow paralelo devolvió éxito
global con un paso fallido. PR2 eligió reutilizar el modelo local de una
llamada de Jobs para conservar una sola implementación de permisos, validación,
plazos y clasificación de efectos. La superficie es candidata.

| Uso | API | Evidencia y recuperación |
|---|---|---|
| Una acción volátil | `Tool.execute` | Recibo del `ToolReturn` en la historia, con uso opcional. Un timeout de escritura tras despacho queda incierto. |
| Lote concurrente o cadena lineal volátiles | `Tool.execute_many`, `Tool.chain` | Recibos en orden de entrada. Tras un fallo se intenta una compensación por éxito configurado, en orden inverso de confirmación. La pérdida del dueño termina el trabajo local y puede dejar efectos externos. |
| Hoja durable de secuencia, router, map o paralelo | `Coordination.ToolStep` en Composition o Flow | C7 conserva las fronteras confirmadas. La recuperación de la autoridad y la conciliación de efectos inciertos son explícitas. |

El adaptador de la hoja entrega contenido exitoso como texto JSON y falla ante
los demás estados. El trabajo durable existente conserva su módulo, referencia
`exagent-tool-job` v1, códec de etapa y sobre JSON con estado y contenido. No
hay migración de registros. Al adoptar una hoja nueva, el host versiona sus
referencias y pasa un objeto JSON codificado como texto. Las fases volátiles se
expresan con `with` sobre lotes planos. Se mantiene la decisión de §11 sobre
motores de grafos y la biblioteca sigue sin depender de Jido.

Las regresiones cubren muerte del dueño, reanudación ETS, compensación tras
fallos, retención y telemetría marcada `standalone: true`. La comparación
ejecutable con Jido está en `.exagent-local/coordination/w32-jido/W1-probes/`.

### 2026-12-05 — Correcciones de la revisión V1 (B2)

- **Problema:** La revisión única V1 del delta de coordinación 3.2.0 reprodujo 19 hallazgos
  (`V1-review.md`; 18 pruebas en `V1-probes/v1_findings_test.exs`, 0/18 en la base). Dos eran bloqueantes.
  `Actors.stop/2` en el hueco de una caída devolvía `:not_found` y la siguiente encarnación heredaba el job
  (F04). Un fallo de adopción dejaba vivo como raíz un nodo recién arrancado, y el equipo no convergía (F02).
  El resto afectaba a ciclo de vida, configuración, calendario, recibos y sobres.
- **Decisión (contratos candidatos que cambian):**
  - **Identidad y supervisión.** `stop_target` retira una encarnación que solo conserva trabajo pendiente
    y responde `:ok` (F04). El relevo `{:parent, signal}` va ligado al PID del padre. Si la clave ya pertenece
    a otro PID, se rechaza con el resultado de ingreso `:parent_retired` y el hijo recibe `:directive_failed`
    (F05). Cuando muere el watcher de un job, el actor vivo recibe `:directive_failed` con
    `%{target: {:job, tag}, reason: {:result_unconfirmed, job_id}}` y `:job_stop` informa `:unconfirmed`
    (F11).
  - **Topología.** `Ownership.observe` devuelve también el callback y el ciclo de vida de cada actor vivo.
    Una discrepancia es conflicto `%{expected: {:callback | :lifecycle, ...}, observed: {...}}` y el actor
    no se toca (F01). Si falla la adopción de un nodo que este reconcile arrancó, `Ownership.withdraw`
    comprueba PID, encarnación y que el iniciador del vuelo sea el reconciliador, y después el nodo se para.
    Queda en `failures` y el mismo intent converge. Si la parada no se confirma, queda en `uncertain` como
    `{:withdraw, :stop_unconfirmed}`. Una raíz que ya existía sigue siendo conflicto (F02). La adopción solo
    comprueba `:max_resources` (F13). El Store no guarda entradas vacías. Reconciliar una topología sin nodos
    para el equipo y olvida su entrada con el mismo CAS `expected_revision:`. El informe da
    `applied_revision: nil` y el siguiente intent usa `expected_revision: nil` (F08).
  - **Configuración del runtime.** `Actors.init/1` guarda la configuración validada en el meta del
    `Registry`, y esa configuración es la autoridad. Del struct del llamante solo cuentan `:registry` y
    `:partition`, así que basta un struct reconstruido con `registry`/`supervisor`. Un runtime que no está
    en marcha lanza `ArgumentError` (F06). Un `idle_timeout` finito sin `checkpoint_store` lanza
    `ArgumentError` en `get_or_start/5`, en `Topology.reconcile/4` y en `Bus.subscribe_actors/3` (F07).
  - **Arranque.** Un fallo de `init/1` se normaliza en una sola función (`Actors.start_failure/2`) a
    `{:start_failed, %{callback: module, error: exception_module | :exit | :throw}}`, sin semilla ni
    stacktrace. Se aplica en `start/4`, `get_or_start/4,5`, los recibos del Bus y `:directive_failed`, y
    sustituye a la forma interna `{:activation_failed, reason}` (F09). Al escribir esta prueba apareció otro
    defecto: un `throw` desde `init/1` del callback llegaba a `gen_server`, que lo tomaba como valor de
    retorno de `init`. Daba `bad_return_value`, y con `{:ok, x}` arrancaba el actor con un estado ajeno.
    Ahora sale como `{:nocatch, value}` y se clasifica como `:throw`. `init/1` debe ser rápido, porque
    se ejecuta serializado en el `DynamicSupervisor` del runtime. Mientras tanto, una activación
    independiente puede devolver `:activation_unconfirmed`, pero no deja huérfanos (F10, documentado).
  - **Ciclo de vida.** Una raíz recuperada desde la semilla, sin checkpoint, recibe `:recovered` con
    `%{from: :input}` después de `init/1`, en lugar de omitir la señal (F14). W2 amplía la señal
    a toda restauración desde checkpoint con `%{from: :checkpoint}`. Antes de guardar por
    `hibernate`, idle o apagado, el actor procesa sus `:directive_failed` y `:resource_started` propios ya
    encolados, como máximo `max_pending`. En el apagado conserva solo los datos y descarta las directivas
    (F12). Al vencer idle, el actor atiende antes los `attach` encolados y, si hay alguno, no duerme. Tras un
    guardado correcto responde `:hibernating` a los que lleguen después (F16).
  - **Calendario.** Una entrada cron que no se puede armar al restaurar o al rearmarse se queda en el
    calendario y en los checkpoints siguientes. El actor recibe `:directive_failed` una vez y la entrada se
    reintenta con backoff de 1 s a 60 s. `{:cancel_timer, tag}` la elimina (F03).
  - **Publicación desde un actor.** Se reabre la directiva `{:publish, tag, bus, signal | [signal]}`, que
    CONTRACTS-3.2 había descartado a falta de consumidor. La evidencia de V1 F15 es que dos actores que se
    publican con `Bus.publish/3` dentro del handler se bloquean hasta el plazo y no aplican nada. La
    publicación corre en una tarea del runtime fuera del handler, con plazo `runtime.timeout`. Cuenta en
    `max_directives_per_signal`. Admite como máximo `max_pending` publicaciones en curso por actor; con más
    responde `:busy`. Los recibos vuelven como `:published` (`%{tag, deliveries}`) por la vía de relevo y
    ligados al PID publicador. Un error llega como `:directive_failed` con target `{:publish, tag}`, y la
    telemetría lo cuenta con `kind: :publish`. Idle espera a las publicaciones en curso. Con `hibernate` o
    `stop` sus recibos se descartan.
  - **Sobre y Bus.** `Signal.time` se normaliza a UTC. Un `correlation_id` explícito distinto de `nil`
    debe ser texto no vacío: `child/4` lanza `ArgumentError` como `new/3`, y solo `nil` hereda. El `id` de
    ruta explícito distinto de `nil` se conserva tal cual, incluido `false` (C-2, `route_id :: term()`), y
    `remove(router, false)` lo borra. `Bus.publish/3` valida el sobre y lanza `ArgumentError` ante un
    struct modificado. El plazo de publicación empieza cuando arranca la tarea de preparación en el
    `ExAgent.TaskSupervisor` compartido (F17, documentado) (F18).
- **Alternativas descartadas:** Lanzar `ArgumentError` si el struct del llamante difiere del runtime
  (F06), porque rompe los structs reconstruidos legítimos y las direcciones bastan. Registrar en el Store
  los nodos «arrancados sin adoptar» (F02), porque añade estado persistente. Validar los ids de ruta como
  texto no vacío (F18), por decisión del coordinador: C-2 permite cualquier término. Reintentar un cron
  sin cota (F03). Esperar a las publicaciones en `hibernate` o `stop`, porque no tienen plazo propio. Mover
  la preparación del Bus fuera del supervisor compartido (F17), porque no hay un arreglo trivial y acotado.
- **Impacto y migración (APIs candidatas):**
  - Un `stop/2` en el hueco de una caída devuelve `:ok` en vez de `{:error, :not_found}`.
  - Los fallos de arranque cambian de forma. Quien comparaba la tupla OTP debe emparejar
    `{:start_failed, %{callback: _, error: _}}`.
  - Los structs con `timeout`, presupuestos o almacén distintos del runtime ya no cambian el
    comportamiento. Para un plazo menor por llamada, el Bus usa una vía interna. Las pruebas que
    sobrescribían el struct deben arrancar un runtime con esa configuración.
  - Un `idle_timeout` finito exige almacén.
  - Las raíces `:transient` deben armar sus calendarios también en `:recovered`.
  - Una topología vacía olvida el equipo, así que el siguiente CAS es `expected_revision: nil`.
  - `Signal.child(..., correlation_id: false)` lanza `ArgumentError`, y `id: false` en una ruta deja de
    generar un id.
  - La telemetría añade el resultado de ingreso `:parent_retired`, `kind: :publish` en `:directive_failed`
    y el outcome `:unconfirmed` en `:job_stop`.

  El sobre v1, C7 y las APIs estables de 3.1.0 no cambian.
- **Evidencia:**
  - `V1-probes/v1_findings_test.exs` pasa 18/18. En F10, F14, F15, F17 y F18 la aserción se ajustó al
    contrato decidido.
  - `test/exagent/actors_v1_regressions_test.exs` tiene 21 pruebas, todas etiquetadas por hallazgo. Una
    mutación por hallazgo (dos en F09 y cuatro en F18) devuelve el comportamiento anterior al fix, y las 20
    hacen fallar su prueba (`B2-logs/mutations/`). F10 y F17 no tienen mutación porque solo cambia la
    documentación.
  - Se ajustaron cuatro pruebas existentes al contrato de F06 y F08.
  - El informe está en `B2-report.md`.
  - Límites: F10 y F17 quedan documentados, sin cambiar el comportamiento. No hubo segunda revisión
    independiente.

### 2026-12-05 — Topología y reconciliación de equipos de actores (R2)

- Un equipo configura procesos OTP con un dueño y un orden de disponibilidad.
  El grafo se valida antes de la activación. Los límites por defecto son 64
  nodos, 256 aristas, 16 niveles y 8 activaciones concurrentes. Los ciclos
  mixtos y los prerrequisitos lazy de un nodo eager se rechazan al construirlo.
  Es un grafo de **procesos** de un equipo, no un motor de workflows: no
  transporta datos entre nodos ni ejecuta pasos, por lo que no reabre el
  no-goal de §11.
- El llamante ejecuta el plan. Cada alta usa `Actors.get_or_start/5` y el dueño
  registra al hijo mediante la misma adopción que usa la directiva del host.
  El hijo lleva el tag `{:topology, name}` y la política de pérdida de padre
  `:stop`, `:continue` o `:emit_orphan`. Los hijos adoptados requieren reinicio
  temporal. La raíz puede delegar el reinicio transitorio en Ownership. La
  adopción reservada respeta solo `:max_resources` del dueño. Si se excede, el
  nodo que este reconcile arrancó se para tras comprobar PID y encarnación, y
  queda como fallo `{:capacity, :resources, n}`. Si la parada no se confirma,
  queda incierto. Una raíz previa sigue siendo conflicto, igual que una clave
  viva con otro callback o ciclo de vida (B2).
- El supervisor del runtime conserva la especificación aplicada por partición
  y equipo, un monitor del escritor activo y recibos de operaciones en curso.
  Comprueba `expected_revision` antes de emitir efectos. Un fallo detiene las
  oleadas siguientes. Una retirada comprueba encarnación y dueño en Ownership.
  Un reintento observa las bajas inciertas por PID y las altas por identidad y
  dueño. Si la evidencia sigue siendo insuficiente, conserva la incertidumbre.
- Frente a `Jido.Pod` 2.4.0 (sonda P7–P9): ambos conservan PIDs y respetan
  oleadas; Jido acepta un escritor con revisión obsoleta tras un lote y, ante
  un `:stop_timeout`, arranca el sustituto con el antiguo vivo. ExAgent
  rechaza ambas escrituras sin efectos y no arranca el sustituto hasta
  observar la salida del PID antiguo.
- La revisión y los recibos duran lo que el runtime. Para recuperarse tras
  perderlo, el host conserva la intención. El Store no guarda entradas vacías.
  Una topología sin nodos para el equipo y olvida su entrada (B2). Superficie candidata aditiva en
  3.2.0, sin telemetría propia todavía (el evento de cierre propuesto queda
  pendiente de un consumidor). Una especificación previa al candidato R2r que
  declarase un hijo transitorio debe usar `restart: :temporary` o declararlo
  raíz.

### 2026-12-05 — Reemplazo seguro de fuentes y presupuestos opcionales del actor (R4 y R7)

- **Problema:** `:start_source` con un tag ocupado paraba la fuente anterior antes de arrancar la nueva.
  Una configuración inválida dejaba el tag vacío. Los relays que la fuente retirada ya había admitido se
  aplicaban al dueño después de `:start_source` o `:stop_source`: tres de tres casos en la base INT1.
  El lote de directivas, los recursos propios y el checkpoint no tenían cota. En A2 P10/P14, Jido 2.4.0 pierde
  el sensor anterior si la configuración falla en `init`, aplica la muestra tardía y, ante un overflow de
  directivas, conserva el estado nuevo y descarta las directivas.
- **Decisión:** `Actor` gana el callback opcional `validate/1`, que `:start_source` llama antes de tocar la
  fuente viva. Si devuelve un error, la anterior sigue y el dueño recibe `:directive_failed`. Con un ID
  distinto, la nueva arranca antes de parar la anterior, y si falla la anterior se conserva. Con el mismo
  ID, el nombre registrado es único, así que solo `validate/1` protege la fuente. La generación es el PID:
  durante `runtime.timeout` se descartan los relays admitidos de una fuente parada o sustituida, con el
  resultado de ingreso `:source_retired`. `%Actors{}` añade `:max_directives_per_signal`, `:max_resources` y
  `:max_state_bytes`, por defecto `:infinity`, validados con `ArgumentError` en `Actors.init/1`. Desde B2,
  esa configuración guardada es la autoridad para todos los actores del runtime. Los dos primeros se
  comprueban antes de ejecutar el lote. La adopción de Topology solo comprueba `:max_resources`. `:max_resources` usa el pico de hijos y fuentes
  rastreados. Si se excede, no se aplica ninguna directiva, se conservan los datos previos y el actor recibe
  `:directive_failed` con `%{target: :batch, reason: {:capacity, :directives | :resources, count}}`. La señal
  se consume. `:max_state_bytes` mide `:erlang.external_size/1` del mapa v1 solo al guardar o restaurar. Al
  guardar por encima no se escribe, la admisión sigue abierta y se devuelve
  `{:error, {:capacity, :state_bytes, bytes}}`. Idle no reintenta hasta la siguiente señal. Al restaurar por
  encima, `init` falla antes de armar el calendario y del registro.
- **Alternativas descartadas:** Un `%Actors.Source{}` con runner y generación explícita, porque no tiene
  consumidor y el PID basta. Arrancar siempre antes de parar, porque es imposible con el mismo ID. Reiniciar
  la fuente anterior tras un arranque fallido. Medir bytes en cada transición, porque cuesta O(estado) por
  señal. Reintentar idle ante capacidad. Cambiar la respuesta de `Actors.call` al rechazar un lote.
- **Impacto y migración:** Es aditivo y los valores por defecto no miden nada. Hay dos cambios observables
  sin opciones. Un reemplazo con otro ID que falla conserva ahora la fuente anterior. Los relays de una
  fuente retirada ya no llegan al dueño. La telemetría añade `:source_retired` (`:signal`), `:batch`
  (`:directive_failed`) y `:capacity` (`:checkpoint`).
- **Evidencia:** `actors_sources_budgets_test.exs` (14 pruebas) junto con `event_actors_test.exs` y
  `actors_lifecycle_test.exs` pasaron en 10 semillas (55/55). Las seis sondas A1 salieron con 0. La suite
  offline completa pasó. La sonda E1 P10/P14 compara con Jido 2.4.0. Límites: si se reemplaza con el mismo
  ID sin `validate/1` y falla `init`, la fuente se pierde. Un lote rechazado consume su señal, incluido un
  resultado de job. Su `:directive_failed` se procesa antes de guardar por `hibernate`, idle o apagado
  (B2). El límite de bytes no es una cota de memoria y un apagado por encima no guarda.

### 2026-12-05 — Fan-out local desde el publicador (`Coordination.Bus`, S2, 3.2.0)

Los tipos jerárquicos de una señal pueden dirigir el mismo evento a varias claves, incluso frías. Para conservar el progreso de publicadores independientes, el host supervisa un Bus que mantiene suscripciones volátiles en ETS y monitoriza los PID. El publicador toma una instantánea, recorre los candidatos en orden de Router y comparte un plazo entre todos. Activa mediante `Actors.get_or_start/5` y entrega mediante `Actors.dispatch/4`, manteniendo el single-flight y la admisión por encarnación. Cada destino queda identificado en un recibo, incluida la incertidumbre tras cancelar una espera. Una publicación puede tener resultados parciales. La adopción es optativa. El consumidor configura las suscripciones y vuelve a registrarlas al reiniciar el Bus. SP3/SP4/SP8 y las pruebas de limpieza, átomos y concurrencia verifican el comportamiento local. Desde B2, `publish/3` valida el sobre de cada señal. Un fallo de activación aparece como `{:error, {:start_failed, ...}}` en el recibo. Las opciones de ciclo de vida se validan al suscribir. El plazo empieza al arrancar la tarea de preparación. Un actor publica con la directiva `{:publish, ...}`, no desde su handler.

### 2026-12-05 — Sobre de señal y enrutador puro de coordinación (`Coordination.Signal` y `Coordination.Router`, S1, 3.2.0)

- **Problema demostrado:** `Coordination.Actors` solo direccionaba señales punto a punto con `{atom(), term()}` sin enrutado declarativo por patrones ni sobre de correlación/causación entre actores. Al evaluar `jido_signal 2.3.2` (A3), su enrutador mostró seis defectos reproducibles (P1a–P1f): fuga de prefijo literal, divergencia entre `route/2` y `matches?/2` en `a.**.b` y `user.*.foo.**`, orden FIFO roto a igual especificidad, validación de guardas contra una señal ficticia y pérdida de especificidad en rutas con guarda.
- **Beneficio general:** Aporta un sobre mínimo (`ExAgent.Coordination.Signal`, candidato) y un enrutador puro (`ExAgent.Coordination.Router`, candidato) sin dependencias nuevas, reutilizables por `Coordination.Bus` y cualquier consumidor OTP que enrute flujos jerárquicos de dominio hacia actores.
- **Decisiones y alternativas:**
  - **Separación frente a `ExAgent.Event`:** `Signal` modela una **entrada** de dominio dirigida a actores; `Event` modela un **hecho de ejecución** emitido por un run/Server/Session. No se convierten implícitamente.
  - **Puente seguro con `Actor`:** La entrega de `%Signal{}` usa un átomo fijo declarado por suscripción (por defecto `:signal`, `handle_signal(:signal, %Signal{}, state)`). Nunca se convierte `signal.type` a átomo.
  - **Sin trie prematuro:** `Router` compila cada patrón a segmentos y evalúa un único matcher `O(P * T)` compartido por `matches?/2` y `route/2`, acotado por `max_routes` (defecto `1024`). Un trie solo se reabrirá si una medición concreta lo justifica.
  - **Exclusiones aplazadas (criterio de reapertura: un consumidor concreto):** `validate_data/2` en `Signal` (una línea con `ExAgent.Schema` en el host), generación de spans OTel en `child/4` (solo copia `metadata[:traceparent]` sin modificarlo) y CloudEvents completo.
- **Impacto y migración:** 100 % aditivo; todos los contratos estables de `3.0.0`/`3.1.0` permanecen intactos.
- **Evidencia:** 32 pruebas unitarias y 2 propiedades StreamData (equivalencia `route/2` ↔ `matches?/2` ↔ oráculo regex independiente y orden total determinista) pasadas en 10 semillas, 10 000 tipos distintos sin crecimiento de `:atom_count`, sonda SP1/SP2 frente a `jido_signal 2.3.2` con 0 discrepancias, Dialyzer del núcleo y `mix docs --warnings-as-errors` limpios.

### 2026-12-05 — Calendario cron/TZ optativo para `Coordination.Actors` (R5)

- **Problema:** `Actors` exige que el host calcule `:next_fire`. ChatApp mantiene su propio `cron.ex` y
  Jido 2.4.0 trae el cálculo integrado. Con la misma base Tz, Jido omite los disparos de la segunda pasada
  de un pliegue cuando el reloj está en la primera. También salta los muros inexistentes de un hueco y el
  primer muro tras él, y agota su búsqueda (`:schedule_resolution_limit`) con una expresión por segundo
  dentro del pliegue.
- **Decisión:** Se añade el candidato `Coordination.Actors.Calendar` con `new/1`, `next_fire/3`, `delay/3` y
  `scheduler/1`. Acepta cron de 5 campos, de 6 con segundos delante y los alias habituales salvo
  `@reboot`. Devuelve el primer instante UTC estrictamente posterior al reloj inyectable. La política
  `:fold` es obligatoria: `:first` dispara en la ocurrencia anterior y `:second` en la posterior. Un muro
  inexistente dispara una vez en la transición. Crontab es una dependencia opcional (`~> 1.2`). El host
  aporta la base IANA. `new/1` lanza `ArgumentError` sin Crontab, con `UTCOnlyTimeZoneDatabase` o con
  opciones inválidas. Una expresión o zona inválida devuelve `{:error, reason}`, que el actor notifica como
  `:directive_failed`.
- **Alternativas descartadas:** Ofrecer un `:fold` por defecto, porque quitarlo después sería una ruptura.
  Copiar la regla de Jido para el hueco, porque pierde un disparo diario. Usar el modo `DateTime` de
  Crontab, porque solo consulta la base global. Hacer obligatoria una base de zonas.
- **Impacto y migración:** Es aditivo y no cambia el actor, Ownership ni el sobre v1. Los hosts pueden
  sustituir su función `:next_fire` por `Actors.Calendar.scheduler(fold: ...)` si añaden `{:crontab, "~> 1.2"}`
  y una base IANA. Un cliente de ChatApp que migre de su `cron.ex` cambia la regla del hueco: pasa de
  saltar a disparar en la transición.
- **Evidencia:** `actors_calendar_test.exs` contiene 14 vectores de pliegue y hueco en Madrid, New York y
  Lord Howe con la columna de Jido. Una propiedad con oráculo minuto a minuto alrededor de seis
  transiciones comprueba el mínimo estrictamente futuro. También cubre la frontera de entradas y la
  configuración. `actors_calendar_actor_test.exs` ejecuta la directiva `:cron` real, su error y la
  restauración tras `hibernate`/`thaw`. `without_crontab.exs` compila sin Crontab y comprueba el error al
  configurar. Limitación: un reloj del sistema que retrocede puede duplicar un disparo.

### 2026-12-05 — Raíces gestionadas y reposo por inactividad (R1)

Se reabre para las raíces gestionadas y el auto-idle la exclusión de
«Supervisión por clave como API candidata», explicitada en el punto 4 del
cierre de HOLDs. En A2, P1 mostró que Jido 2.4.0 reemplaza la raíz caída
sin otra consulta. P2 observó la vinculación de clientes y P3 mostró que
un error de almacenamiento durante el reposo podía perder el incremento.
El coordinador aceptó C-3 en CONTRACTS-3.2 tras la revisión previa. La
aplicación podrá optar por reinicio transitorio por clave y reposo con
checkpoint confirmado. La aridad cuatro conserva el arranque bajo demanda.

- `restart: :temporary` e `idle_timeout: :infinity` son los valores por
  defecto. `:transient` reinicia desde el último checkpoint v1 confirmado
  o ejecuta `init/1` con la semilla original. En la recuperación automática
  por semilla no se entrega `:started`, para no repetir directivas iniciales.
  Desde B2 se entrega en su lugar `:recovered` con `%{from: :input}`, para
  rehacer de forma idempotente los calendarios volátiles.
  Desde W2 la carga de un checkpoint entrega `:recovered` con
  `%{from: :checkpoint}` una vez restaurados datos y cron.
  La señal interrumpida cae con el proceso. Los clientes se vinculan a cada
  PID nuevo. Una política distinta en una activación en curso o una clave viva
  devuelve `{:error, {:conflict, :lifecycle}}`.
- El presupuesto por clave permite `max_restarts` (3) dentro de
  `max_seconds` (5). Los intentos fallidos de restauración también lo consumen.
  Agotarlo suspende la recuperación de esa clave. Durante una ventana completa
  devuelve `{:error, :restart_limit}`. Al vencer, una consulta puede iniciar
  otro ciclo. `Actors.stop/2` también libera la clave, incluso mientras espera
  una carga o tras agotar el presupuesto. La autoridad comparte el límite de
  32 cargas simultáneas y conserva los reinicios pendientes por clave.
- Las señales consumidas renuevan el plazo. Las lecturas de estado y los
  temporizadores obsoletos lo conservan. Clientes, padre, recursos propios,
  temporizadores volátiles y entregas de Jobs pendientes impiden dormir.
  Un cron se guarda en el sobre v1, también si no se pudo armar (B2). Un
  `idle_timeout` finito exige `checkpoint_store` (B2). Al vencer el plazo, el
  actor atiende antes los `attach` encolados y procesa sus `:directive_failed`
  pendientes. El actor cierra la admisión hasta su salida después de guardar. Si el escritor falla, conserva PID y datos, reabre la
  admisión y reintenta a los 100 ms con espera exponencial hasta 5 s. El
  almacén del host debe admitir escrituras idempotentes del checkpoint.
- Durante el apagado ordenado del supervisor, cada raíz con reinicio
  transitorio o idle finito intenta guardar datos y cron si tiene almacén y
  carece de trabajos pendientes y padre. OTP limita el tiempo total de salida
  del hijo al menor de `runtime.timeout` y 5 s. Si el escritor se bloquea, OTP
  mata el actor. El host debe reconciliar una escritura externa incierta.
  Desde W2 la limpieza opcional usa los datos finales y el tiempo que
  quede después del intento de guardado.
  La comparación de P3 y del apagado de `InstanceManager` en Jido 2.4.0 obtuvo
  contador 0 en ambos casos. En ExAgent ambos recorridos restauraron 1. La
  parada explícita por clave sigue retirando la identidad sin guardar.
- A1-D conserva un intervalo observable. Tras registrarse el reemplazo la
  sonda entregó el resultado una vez sin otro `get`. Si el trabajo termina
  con la carga de recuperación detenida antes del registro, el resultado es
  `:undelivered`. La autoridad liquida la reserva en ese momento.

### 2026-12-05 — Cierre de HOLDs en `Coordination.Actors`: vigilancia ligada a ejecución, encarnación lógica y compuerta acotada

- **Problema:** La revisión independiente del candidato inicial 3.2.0 emitió HOLD por tres defectos reproducidos contra el TAR: (1) `Actor` registraba la espera con `Jobs.wait/3` después de `Jobs.start/4`, permitiendo que una expulsión FIFO perdiera el resultado o que la reutilización del ID entregara un trabajo ajeno; además, una admisión incierta (`{:delivery_unconfirmed, id}`) liberaba la reserva de inmediato y habilitaba replay; (2) `prune_jobs/1` en `hibernate` consultaba `Jobs.status/2` y borraba la reserva de un resultado ya encolado en el buzón del actor tras expulsión FIFO, guardando un checkpoint v1 sin ese efecto; además, ligar trabajos solo a la clave sin distinguir parada explícita de caída hacía que un actor nuevo tras `Actors.stop/2` heredara cuota y resultados de otro ciclo; (3) `Task.Supervisor.start_child/2` en `Ingress` usaba plazo `:infinity`, por lo que una compuerta bloqueada superaba el plazo de señal (`204 ms` para `20 ms`).
- **Decisión:**
  1. **Vigilancia ligada a la ejecución en `Jobs` (interna/aditiva):** `ExAgent.Jobs` añade `start_watched/7` (`@doc false`) y el mapa interno `exec_watchers` indexado por `task.ref`, sin alterar firmas estables ni el contrato 3.1 de `:notify`/cancelación. El watcher se inicia y monitoriza el PID de `Jobs` antes de enviar `start_watched`, recibe `{:exagent_job_terminal, token, job}` directamente al finalizar la ejecución admitida (para `:succeeded`, `:failed`, `:timeout` y `:cancelled`) y `{:exagent_job_rejected, token, reason}` ante rechazo tardío, sin ocupar plaza de `:notify` (conservando el encadenamiento con `max_running: 1`). Si la admisión queda `{:delivery_unconfirmed, id}`, la reserva y el watcher se conservan para impedir replay e hibernación prematura hasta confirmación o caída del store; si `Jobs` muere, el watcher no consulta un store reiniciado por ID y reporta `{:result_unconfirmed, id}`.
  2. `Ownership` reserva por encarnación y token de ejecución. Al terminar el job (también si se pierde el store), el watcher transfiere su reserva a una petición OTP monitorizada al actor activo. El acuse al sacar el mensaje del buzón o la muerte del destino resuelven la entrega una vez y producen un único `:job_stop`. El acuse precede a las nuevas directivas del mismo actor, permitiendo encadenar trabajos con una plaza. `hibernate` devuelve `{:error, :jobs_pending}` mientras quede una entrega pendiente, incluso después del plazo de señal o de la expulsión FIFO.
     Una caída conserva la encarnación para trabajos aún en curso. El host debe reactivar la clave antes de que el watcher enrute el resultado terminal. Si sigue inactiva, el resultado es `:undelivered` y se libera la plaza. Una parada explícita o salida normal retira la encarnación. Retener resultados para futuras activaciones exigiría definir capacidad, caducidad y qué hacer en la siguiente parada. La entrega local es volátil y el host puede usar `Jobs.Durable` para trabajo persistido.
  3. La compuerta FIFO conserva cada plaza hasta que el receptor consume la señal o termina. El plazo cubre admisión y espera. Las señales `:call` y `:dispatch` requieren llamante vivo al consumirlas. Un `:send` ya admitido conserva su plazo aunque el emisor termine. El consumo registra `:accepted`. La expiración registra `:timeout` y la salida del destino antes del acuse registra `:delivery_unconfirmed`. En los dos últimos casos cada relé informa al emisor vivo mediante `:directive_failed`, incluso si el destino sale por `:kill` o `:shutdown`.
     Una petición de hibernación cuyo plazo vence o cuyo llamante muere antes de iniciarla se descarta al salir del buzón. Una escritura iniciada puede completarse después del timeout. Si el guardado tiene éxito, `get_or_start` e Ingress observan `:hibernating` sobre el PID desde el cierre hasta `:DOWN`. Un fallo del escritor reabre la admisión.
  4. **Alcance respecto a Jido 2.4.0 (reescrito en B2):** Este cierre no añadía Pods, idle ni bus, y las entradas posteriores del mismo día los incorporan a 3.2.0 como candidatos:
     - raíces gestionadas con reposo por inactividad y `attach`/`detach` (R1);
     - equipos declarativos reconciliados con revisión (`Actors.Topology`, R2), comparables a `Jido.Pod`;
     - un bus local con patrones `*`/`**` (`Coordination.Signal`, `Coordination.Router` y `Coordination.Bus`, S1/S2) y la directiva `{:publish, ...}` (B2).

     Siguen fuera de 3.2.0, con reapertura ante un consumidor concreto:
     - los pools de workers precalentados (`WorkerPool`);
     - el journal, el replay y el middleware del bus (reabiertos en W6 el 2026-12-06);
     - `delivery: :demand`;
     - el registro global y CloudEvents completo.
- **Alternativas descartadas:** Ligar entregas únicamente al PID original del actor (rompe la recuperación probada tras una caída); usar el callback público `:notify` de `Jobs` (ocupa plazas de notificación, provoca carreras con `max_running: 1` y se omite al cancelar); añadir Pods/pools/bus parciales antes de cerrar los invariantes base de concurrencia.
- **Impacto y migración.** Las aplicaciones que dependan del resultado volátil tras una caída deben reactivar la clave antes de terminar el job. Una directiva `:job` inválida devuelve al actor `:directive_failed` con `:invalid_job` antes de reservar. La configuración inválida del runtime sigue fallando en el arranque. Se conservan las APIs estables de 3.1.0, `:notify` y cancelación de `Jobs`, Store v1, C7 y el sobre `%{version: 1, data: state, calendar: entries}`.
- **Evidencia de A1/B1.** El TAR anterior `452b5bf061159817c44731975ea61b87f059da507b59ac817b1ac4ce6692e9ae` pasó `bin/check` (19 gates) y compatibilidad C7 entre dos VMs. La revisión A1 reprodujo pérdida del resultado encolado, descarte de relés y devolución del PID en cierre en ese mismo TAR. En el checkout B1, 29 focales en diez semillas cubren esos hallazgos, la salida del destino, el job perdido y el rechazo de directivas inválidas. La sonda S4 observó cero PIDs antiguos tras `:hibernating` en 200 ensayos. La prueba con una barrera en `terminate/2` cubre activación e Ingress hasta `:DOWN`. La evidencia de empaquetado corresponde al TAR anterior.

### 2026-12-05 — Supervisión por clave como API candidata

El piloto necesitaba distribuir un runtime OTP privado para arrancar actores,
adoptarlos y despertar una clave con estado. Se añade `Coordination.Actors`
al paquete y se mantiene el árbol de supervisión a cargo del host. El coste
de la API son dos módulos candidatos y seis campos de configuración además
de los nombres y la partición. Se conserva la compatibilidad de las APIs
existentes. El puente con `Jobs`, la admisión por actor y la identidad en
telemetría hacen reutilizable el trabajo de modelo fuera del proceso que
enruta. Se evaluaron la receta y un paquete compañero. La receta sigue
cubriendo la entrega durable y el paquete principal entrega el puente.

Las activaciones simultáneas de la misma clave comparten el resultado. Una
plaza de admisión se mantiene hasta que el receptor consume la señal. Un
timeout de entrega es ambiguo si el callback ya empezó. El actor descarta
solicitudes aún en cola que superaron su plazo. Un trabajo pendiente impide
hibernar su clave. El host codifica y guarda el sobre `%{version: 1, data,
calendar}`. Esta primera versión candidata lee el sobre v1 del piloto y
rechaza versiones desconocidas. El host calcula el siguiente disparo del
calendario. La operación es local a la BEAM y las señales son volátiles.
`Jobs.Durable` y C7 conservan su propio almacenamiento y autoridad.

### 2026-12-05 — Criterio de publicación para la coordinación por eventos

ChatApp valida el patrón local sobre la API pública de ExAgent. La comparación
con Jido 2.4.0 mide el ciclo lógico de los actores y la entrega local. El caso
de pedidos prueba además la conciliación de efectos C7 y la recuperación
del envío en una segunda VM mediante Lifeline. El ejemplo distribuido usa
`Jobs.start/4` para demostrar admisión acotada en memoria y entrega del resultado
por ID mientras el supervisor sigue atendiendo consultas.

Para publicar esta capacidad en 3.2.0, el consumidor debe poder instalarla y
ejecutar sus ejemplos desde un entorno nuevo. La admisión de señales requiere
límites y resultados explícitos, incluido el plazo durante la admisión. Las
llamadas a modelos y los efectos externos se ejecutan bajo supervisión fuera
del proceso que enruta las señales. La entrega del resultado corresponde
a la ejecución admitida aunque se compacte el historial y se reutilice su ID.
Con una sola plaza, el callback puede encadenar el siguiente trabajo. El
contrato publicado distingue la admisión local de una entrega durable.
La salida se decide con la evidencia del
[roadmap de 3.2.0](../development/roadmap.md#estado).

### 2026-12-04 — Dependencias de la publicación 3.1.0

Se actualizan los locks con JSV 0.28.3 y Ecto/Ecto SQL 3.15.0 donde
corresponden. ExAgent conserva los rangos del manifiesto. Los cambios de
semántica de expresiones regulares y longitud de los validadores upstream
figuran en el changelog. La integración candidata eleva su mínimo a Ash
3.39.1 por las correcciones de autorización y actualiza yaml_elixir a
2.13.0 en su lock.

### 2026-11-30 — Longitudes Unicode en JSV

El mínimo JSV 0.28.0 ya aplica `minLength` y `maxLength` por codepoints.
El núcleo delega ambas cotas a JSV y conserva el ajuste de `uniqueItems`.
El mapa público mantiene `path`, `keyword` y `message`. El diagnóstico de JSV
incluye el límite y la longitud observada. El consumidor que clasifique errores
debe usar `keyword`. La regresión con JSV stock cubre ambos dialectos.

### 2026-11-30 — Admisión de regeneraciones y validación del optimizador (3.1.0)

- El `Server` origen valida las opciones de salida contra su modelo vigente
  antes de crear una rama. Si el destino las rechaza, su propietario puede
  descartar la semilla si sigue sin uso. El Store verifica la generación, las
  admisiones y las referencias de la familia. Si la rama se retiene, el error
  incluye su recibo de creación.
- `Skills` deduplica tools con la misma identidad estructural, omitiendo las
  cachés de validación y la marca privada de procedencia de `Toolset`.
- `Optimize.reflect/3` valida el límite de bytes del texto editable y exige
  nombres distintos entre los casos de evaluación y validación antes de correr
  el baseline. Para una configuración anterior de la candidata, ajusta el
  límite o los parámetros seleccionados y renombra los casos solapados.
- Las regresiones y la verificación offline están en
  `.exagent-local/f11-f14-polish-report.md`.

### 2026-11-30 — Decodificación restringida para tools de función (F14, 3.1.0)

- La opción candidata `strict_tools: true` exige una proyección fiel para cada
  tool de función. Los objetos se cierran y los opcionales deben admitir
  `null` en el esquema lógico. La admisión de una definición falla con nombre
  de tool y puntero JSON. Una tool tardía incompatible produce
  `{:unsupported, {:strict_tools, name, pointer}}` antes del despacho al modelo.
- La opción parte de `false`, con la cualificación oportunista de Responses.
  La validación de argumentos conserva R1.2 y el esquema lógico completo.
  `output_strict` gobierna la salida. Frame 3 usa las huellas lógicas para
  aprobación y reanudación. Cambiar la política retira el razonamiento
  incompatible en modelos con binding `:prefix`. La huella raíz calculada
  del catálogo y la del fixture distinguen el opt-in.
- El perfil estricto de función se ofrece en OpenAI y Azure Responses con
  tools y en Test. Ollama, LM Studio y vLLM mantienen salida `:tool` y
  `:prompted`. Stock ReqLLM 1.31.0 rechaza `:response_format` para vLLM
  mediante `NimbleOptions.ValidationError` durante la preparación. Ollama y
  LM Studio aceptan el mapa con claves átomo en la preparación stock. Activar
  salida nativa requiere el gate P1/P2/P3 en cada servidor real.
- Las pruebas offline ejercitan OpenAI Responses buffered y SSE, el wire del
  valor por defecto, esquemas incompatibles, dos llamadas en el mismo turno,
  Fallback y la pausa y reanudación en ETS. Evidencia en
  `.exagent-local/f14-report.md`. Cualificación en vivo (2026-11-30,
  `.exagent-local/f11-f14-live-receipt-2026-11-30.md`): `openai:gpt-6-luna`
  aprobó `strict_tools: true` con dos llamadas paralelas `deftool` en un mismo
  turno (`double_count(21)` y `describe_note(null)` con proyección opcional
  anulable `{"anyOf": [{"type": "string"}, {"enum": [null]}]}`) tanto en
  buffered como en stream (25 eventos, cero HTTP 400, sobre R1.2 intacto y
  `nil` entregado al callback). Quedan pendientes Azure Responses y los
  servidores locales.
  [Spec](../development/specs/F11-F14-blocks-a-d.md)

### 2026-11-30 — Optimizador reflexivo acotado tipo GEPA (`ExAgent.Optimize`, F13, 3.1.0)

- **Problema:** ExAgent ya disponía de `Eval`, `output_checks`, `output_repair` y comparaciones
  pareadas `Report.compare/2`, pero no de un bucle reflexivo acotado por presupuesto y determinista
  para mejorar instrucciones y descripciones de tools en memoria devolviendo un diff revisable.
- **Decisión:** incorporar los módulos candidatos `ExAgent.Optimize` y `ExAgent.Optimize.Result`
  (dictámenes C13–C17 de la pre-revisión de Claude Fable 5.2):
  1. **Captura privada de trazas (`C13`):** `Eval.run/3` admite un hook interno (`@doc false`) que
     observa `{caso, intento, outcome, scores}` antes de compactar, sin añadir campos a
     `%Eval.Result{}` ni tocar el formato JSON v1 de `Eval.Report`. Cada observación se acota a
     4.096 bytes JSON (entrada, salida/error, `{evaluador, score, reason}`, `output_repair.kinds` y
     nombres de checks fallidos/error).
  2. **Parámetros editables seguros (`C16`):** `:instructions` exige exactamente una parte de texto
     estática (conservando intactas las funciones dinámicas) y `{:tool, name}` solo permite tools
     propias del usuario (rechaza con `ArgumentError` en validación las tools de capabilities,
     skills, toolsets o MCP mediante metadatos privados fuera del wire y la huella durable).
     `{:skill, _}` queda fuera de 3.1.
  3. **Presupuesto y paradas honestas (`C14–C15`):** errores de configuración lanzan
     `ArgumentError`; los resultados operativos devuelven `{:ok, %Optimize.Result{}}` con
     `stop_reason` (`:max_iterations | :budget_exhausted | :unknown_cost | :perfect_score |
     :reflection_failed`) conservando siempre el baseline y cualquier mejora previa. El presupuesto
     `budget: [requests:, cost_cents:]` suma `target + reflection` entre fases y detiene con
     `:unknown_cost` cuando se fija límite de coste y algún uso carece de coste conocido
     (`unknown != 0`).
  4. **Determinismo (`C17`):** `:rand` funcional explícito vía `seed:`, frontera de Pareto acotada
     con desempate determinista por índice (el baseline gana empates), holdout opcional
     `validation_cases:`, techo `max_candidate_bytes` y `diff` estructurado en memoria (sin
     escritura a disco).
- **Evidencia:** 320 pruebas focales offline y prueba dirigida de binding MCP en
  `.exagent-local/f13-report.md` (más corrección del acople `Skills` → `Run.Capabilities` en
  `capability_v2_test.exs`). Cualificación en vivo (2026-11-30,
  `.exagent-local/f11-f14-live-receipt-2026-11-30.md`): en `openai:gpt-6-luna`
  (3 casos train + 2 holdout, `max_iterations: 2`, `budget: [requests: 20]`, `seed: 42`)
  alcanzó `:perfect_score` en 1 iteración subiendo el holdout de `0.0` (0/2) a `1.0` (2/2) con
  `diff` estructurado sobre `:instructions` y uso separado `target`/`reflection`.
  [Spec](../development/specs/F11-F14-blocks-a-d.md)

### 2026-11-30 — Subagentes declarativos, transcript acotado y profundidad volátil (F12, 3.1.0)

- **Problema:** existían delegación unitaria y handoffs, pero faltaban una tool unificada de
  catálogo de especialistas, paso acotado de contexto conversacional al delegado y un límite
  fail-closed de profundidad recursiva que no rompiera los registros durables de 3.0.
- **Decisión:** incorporar tres extensiones candidatas volátiles (dictámenes C9–C12):
  1. **`:max_depth` relativo y volátil (`C9–C10`):** campo de nodo volátil `depth_left` en
     `ExecutionScope` (sin tocar `%UsageLimits{}` ni `Authority` persistida); `max_depth: n`
     cuenta al hijo como primer nivel y prevalece siempre el límite más estricto del ancestro
     (cuenta también hijos de Judge, Advisor y MCP). `run_child/4` devuelve
     `{:error, %RunError{reason: {:max_depth_exceeded, n}}}`; las tools de delegación lo traducen a
     `{:tool_error, ...}` visible al modelo. Rechazado en `run/3` y en continuaciones
     (`:continuation_max_depth`).
  2. **`history: :none | :transcript` (`C11`):** reutiliza una función pura extraída de
     `Run.Handoff.view/6` con las mismas concesiones explícitas (`share_images`, `share_audio`,
     `share_file_references`, `max_history_bytes` 256..1 MiB), reservando primero el prompt íntegro
     de la subtarea y excluyendo la respuesta en curso y razonamientos firmados del padre. Se evita
     el nombre `:fork` para reservarlo a un futuro fork de mensajes reales.
  3. **`ExAgent.Coordination.subagent_tool/2` (`C12`):** catálogo de 1..32 especialistas con esquema
     cerrado `{"agent": enum, "prompt": string}` (`additionalProperties: false`, compatible con
     `strict_tools: true`), ejecutor compartido con `delegation_tool/2`, `{:retry, ...}` ante ID
     desconocido y rechazo en admisión C7 (`:tool_continuation_binding_required`) antes de reclamar
     registro.
- **Evidencia:** 278 pruebas focales offline y manifiesto aditivo en `.exagent-local/f12-report.md`.
  [Spec](../development/specs/F11-F14-blocks-a-d.md)

### 2026-11-30 — Override de salida por ejecución/turno, Kino v2.1 y Dashboard (F11, 3.1.0)

- **Problema:** un agente o `Server` necesitaba poder variar el esquema o políticas de salida por
  ejecución/turno sin duplicar procesos ni debilitar C7 ni la guarda de presentación; faltaban
  también `output_strict`/`:tool` lenient/`:stream` en `KinoExAgent.playground/2` y visibilidad de
  `output_checks` y caché en métricas/Dashboard.
- **Decisión:** incorporar mejoras candidatas (dictámenes C1–C8 paso i):
  1. **Overrides fuera de `@run_options` (`C1–C4`):** `Run.Config.output_override_options/0`
     (`:output`, `:output_mode`, `:output_repair`, `:output_schema_format`, `:output_strict`,
     `:output_stream`, `:output_checks`) se admite solo en `run/3`, `run!/3`, `run_stream/3`,
     `preview_request/3` y en `Server` (`chat/3`, `send_message/3`, `regenerate/2`) — nunca en
     `@leaf_options`, `resume/3`, `run_child/4`, `steer/3`, Composition, Flow ni Jobs. Si viene
     `:output`, las otras seis claves se reinician a defaults de `%ExAgent{}` antes de aplicar las
     suministradas (`C2`). `output_override!/3` valida definición y perfil antes de IO (`C3`). Con
     `:continuation` falla cerrado (`ArgumentError` en `run/3`; `{:unsupported,
     :continuation_output_override}` en `Server`).
  2. **Guarda fail-closed en `Server` (`C5–C6`):** un Server de texto no guardado rechaza un turno
     con override estructurado con `{:error, {:unsupported, :output_override_unguarded}}`; la
     admisión valida sin tirar el GenServer y `Turn.start` revalida frente al modelo vigente tras
     `set_model/2`, fallando solo ese turno con `RunError` si el modelo cambió.
  3. **Kino v2.1 y observabilidad pull-only (`C7–C8`):** `KinoExAgent.playground/2` delega en
     overrides (sin `Map.replace!`), ofrece reparación en `:tool`, selector `output_strict` con
     `wire_schema` y acción `:stream` en `Task` (cuando no hay `cassette_path`);
     `Telemetry.metrics/0` añade `exagent.output.checks.{count,failed,error}` por `:mode`;
     `exagent_dashboard` muestra `cache_hit_ratio` por conversación (`"unknown"` si falta evidencia,
     sin promediar filas) manteniendo arquitectura 100 % pull-only.
- **Evidencia:** 497 pruebas + 3 propiedades del núcleo, 15 de Kino, 37 de Dashboard y Dialyzer de
  Dashboard en 0 avisos sin filtrar (`.exagent-local/f11-report.md`). Cualificación en vivo
  (2026-11-30, `.exagent-local/f11-f14-live-receipt-2026-11-30.md`): un `Server` volátil guardado
  aprobó el patrón turno 1 con override `output_mode: :tool` (`final_result`) seguido de turno 2 en
  texto plano sin `final_result` tanto en `openai:gpt-6-luna` como en `anthropic:claude-haiku-5-5`.
  [Spec](../development/specs/F11-F14-blocks-a-d.md)

### 2026-11-29 — Medición de salida estructurada: evaluadores Eval, ratio de caché, prefijo estable y suite qualify (F10, 3.1.0)

- **Problema:** tras F6–F9 faltaban las herramientas de medición en CI y cualificación para cerrar
  la historia «restringir, reparar, verificar, medir» de 3.1.0: evaluadores directos de
  `output_checks`, secuencia de tools y presupuesto con semántica `unknown != 0`, cálculo seguro
  del ratio de acierto de caché de prompt, detección offline de rupturas silenciosas de prefijo y
  una suite reproducible en `mix exagent.qualify` para medir modelos reales en los distintos modos.
- **Decisión:** incorporar cinco superficies candidatas 100 % aditivas
  ([Spec F10](../development/specs/F8-F10-structured-output-complete.md#objetivo-3-f10--medir-eval-caché-prefijo-estable-y-mix-exagentqualify)):
  1. **Evaluadores `Eval.output_checks/1`, `Eval.tool_sequence/2` y `Eval.budget/1`:**
     `output_checks` puntúa veredictos por nombre (con `:only` y `:require_present`);
     `tool_sequence` comprueba `:exact | :in_order | :any_order` sin colisionar con
     `outcome.trajectory` ni introducir `:subset`/`:superset`; `budget` comprueba `:requests`,
     `:tool_calls` y `:cost_cents` aplicando `unknown != 0` (coste desconocido falla con score 0.0).
  2. **`Message.Usage.cache_hit_ratio/1`:** función pura (`{:ok, float()} | :unknown`) que respeta
     `input_semantics` (`inclusive` vs `exclusive_cache`) y lee `"cache_read_input_tokens"` /
     `"cached_tokens"`. No añade campos a `%Message.Usage{}`, `%Eval.Result{}` ni cambia el formato
     JSON versión 1 de `Eval.Report` (cuyo lector estricto `Record.exact?` rechazaría claves nuevas
     en rollbacks a `3.0.0`).
  3. **`ExAgent.Case.assert_stable_prefix/2..3`:** prueba offline sobre `Models.Test` que verifica
     determinismo de la primera petición entre ejecuciones (`runs: 2`) y monotonía del prefijo
     entre pasos consecutivos (`:system`, `:tools`, `:output` e `:history`), diagnosticando la
     primera divergencia en la proyección de ExAgent (límite declarado: no inspecciona bytes de
     wire serializados por ReqLLM stock).
  4. **Suite `mix exagent.qualify --suite structured_output | all`:** mantiene `--suite protocol`
     por defecto (10 peticiones, esquema JSON v1 idéntico a 3.0.0) y añade una matriz opt-in de
     5 esquemas × modos/formatos/reparación/estrictez con celdas `:not_applicable` explícitas,
     aviso de consentimiento ajustado al techo real de peticiones y recibo `--json`.
  5. **Invariante registrado sobre `%UsageLimits{}` (consenso Gemini + Claude Fable 5.2):**
     `%UsageLimits{}` no añade nuevos campos en la serie `3.x` mientras `Authority.limits_load/1`
     exija `Record.exact?` contra las claves del struct, para preservar la reanudación de
     continuaciones pausadas en `3.0.x` y el rollback seguro.
- **Impacto y migración:** 100 % aditivo; `priv/api-stability.exs` solo añade cinco funciones
  candidatas y `--suite` en `exagent.qualify`. Se limpian las referencias documentales obsoletas a
  «v4» en favor de la versión 1 publicada.
- **Evidencia:** 360 pruebas y 2 propiedades offline en F10 (`.exagent-local/f10-report.md`); gate
  integral `EXAGENT_OFFLINE=1 bin/check --partitions 9` **19/19 etapas** (4.573 pruebas + 15
  propiedades offline, 4 Dialyzer con 0 avisos sin filtrar y 0 filtros obsoletos, 49/49
  `documentation_probe.exs`, 225 HTML / 224 MD / 223 EPUB con 0 errores, TAR 529 archivos idéntico,
  12/12 Kino, `bin/check-livebook`), suite completa PostgreSQL 17.4 privado **443/443** (439 pruebas
  + 4 propiedades, `.exagent-local/f8-f10-verify-report.md`), y revisión final independiente en
  solo lectura de Claude Fable 5.2 (`xhigh`, `.exagent-local/coordination/REVIEW-f8-f10-final-fable52.md`):
  **APTO CON AJUSTES** (0 P1, 3 P2 y 10 P3). Los 3 P2 (rechazo de objetos libres implícitos en
  `output_strict`, disponibilidad parcial en `cache_hit_ratio/1` y exclusión de tools de salida en
  `Eval.tool_sequence/2`) y los P3-1/2/3/6/7/8 se cerraron tras la revisión con verificación focal
  + Dialyzer + ExDoc, sin segunda ronda de revisión independiente conforme a `execution-flow.md`.
  **Cualificación en vivo (`mix exagent.qualify --suite structured_output`, 2026-11-29):** la
  primera pasada sobre `openai:gpt-6-luna` detectó un fallo real (`HTTP 400` en las 4 celdas
  `union_prompted_*`: `Run.Output.output_config/1` fijaba `allow_text_output: false` en uniones
  `:prompted`, haciendo enviar `tool_choice: "required"`). Tras corregir `allow_text_output: true`
  en `lib/exagent/run/output.ex` con regresión loopback en `req_llm_profiles_test.exs`, la
  cualificación en vivo dio: `openai:gpt-6-luna` **56/56** al primer intento (**18/18 strict**,
  56 peticiones, media 926 ms, `:compact` −41,1 % bytes: 1.857→1.094 B), `anthropic:claude-haiku-5-5`
  **46/46** al primer intento (**8/8 strict**, 46 peticiones, media 1.126 ms) y
  `google:gemini-3.5-flash-lite` **19/19** al primer intento en celdas sin límite de cuota (11 con
  `HTTP 429` del límite RPM gratuito; media 446 ms). Quedan pendientes de cualificación en vivo
  OpenAI Chat (`:chat_tools_v1`) y modelos locales.

### 2026-11-29 — Cierre de la reparación de salida (F9, 3.1.0)

- `output_repair: :lenient` aplica las conversiones de tipos y aliases a las
  ramas estructuradas de `:tool` una vez admitido el sobre R1.2. JSV y Ecto
  validan primero los argumentos originales. Si la alineación produce una
  colisión o falla la validación, se conserva el resultado estricto. JSV y
  el changeset rigen el valor que reciben los validadores y `Output.function/4`.
  El replay de Anthropic usa los argumentos originales del `ToolCall`.
  R1.2 detecta duplicados cuando ReqLLM stock entrega la cadena original.
  Responses buffered conserva esa evidencia. En SSE, stock puede haber
  normalizado las claves antes de entregarlas.
- Textos `:prompted` y `:native` lenient ignoran un solo bloque `<think>`
  inicial y registran `:leading_think_block` al reparar un objeto del sufijo.
  La preview prompted espera al primer cierre. El historial conserva el
  texto recibido y las claves JSON con controles crudos fallan.
- `OutputSchema.Builder` comprueba los tipos de los valores de `enum` y
  `not_enum` al editarlos. Los metadatos de `[:exagent, :output, :checks]`
  incluyen `failed_checks` y `error_checks` en orden de declaración.
- Frame 3 vincula `repair`, `repair_version` y la huella de los aliases de
  las ramas cuando aplica. Para retomar una pausa lenient se requiere una
  versión que reconozca la política y la misma definición. El rollback a
  `3.0.0` rechaza la reanudación con `:continuation_output_changed` antes
  de mutar Store. Frame 10/11 rechazan `:continuation_output_repair`.
  `repair_version` y el formato de Store siguen en `1`. Los cambios se
  limitan a contratos candidatos y conservan el manifiesto de F8.
  [Spec F9](../development/specs/F8-F10-structured-output-complete.md#objetivo-2-f9--cierre-de-f6f7-antes-de-congelar-repair_version-1)

### 2026-11-29 — Decodificación restringida para la salida (F8, 3.1.0)

- La opción candidata `output_strict` pide restricciones al backend en los
  modos anunciados en `ModelProfile.strict_output_modes`. La construcción
  rechaza combinaciones incompatibles con `ArgumentError`. La admisión tras
  los hooks rechaza perfiles o proyecciones incompatibles con
  `{:unsupported, :strict_output}`. Cada hoja de Fallback debe admitirla.
- OpenAI recibe un esquema limitado por `ReqLLMEnvelope.strict?/1`, con
  objetos cerrados y un máximo de 5.000 propiedades, 1.000 valores de enum y
  120.000 caracteres de nombres y valores de enum. El sobre R1.2 cuenta
  para la profundidad y el presupuesto de una tool de salida. Anthropic usa
  `output_config.format` y valida hasta 24 propiedades opcionales y 16 uniones.
  [Contrato de Anthropic](https://platform.claude.com/docs/en/build-with-claude/structured-outputs)
- `preview_request` muestra el esquema local y la proyección de wire. En
  Fallback, `wire_schema` lista las proyecciones en el orden de las hojas.
  Un adaptador propio declara sus modos y recibe la opción en los parámetros.
- Frame 3, incluido un delegado, incorpora `"strict" => true` en la política
  del descriptor al activar la opción. El valor `false` conserva huellas,
  cassettes y bytes de `3.0.0`. Las pausas creadas con la opción requieren la
  definición estricta para reanudar y el Store conserva el formato 1.
  Los canarios loopback de ReqLLM 1.31 y las pruebas C7 en ETS y PostgreSQL
  ejercitan el contrato. [Spec F8](../development/specs/F8-F10-structured-output-complete.md)

### 2026-11-29 — Salida estructurada BAML SOTA en Elixir: Frame 3 vía descriptor, SAP consolidado, aliases, uniones prompted, checks blandos, Builder y streaming semántico (F7, 3.1.0)

- **Problema:** tras cerrar F6 quedaban cinco brechas respecto al estado del arte tipo BAML sin
  romper el núcleo estable 3.0.0: (1) `output_repair: :lenient` y `output_schema_format: :compact`
  no eran utilizables en agentes duraderos Frame 3 ni en `ExAgent.Catalog`; (2) faltaban reparaciones
  frecuentes y seguras en modelos locales (caracteres de control crudos dentro de cadenas, comillas
  interiores sin escapar, booleanos como cadena y aliases de claves en Ecto); (3) las uniones
  tipadas requerían `output_mode: :tool`; (4) no existían verificaciones blandas no bloqueantes
  (`output_checks`) separadas de `output_validators`; y (5) faltaban un constructor dinámico de
  esquemas en runtime (`OutputSchema.Builder`) y controles semánticos de streaming (`output_stream`)
  junto con vista previa tolerante en `:prompted`.
- **Decisión:** ampliar el ciclo candidato `3.1.0` de forma 100 % aditiva sobre la especificación
  [F7](../development/specs/F7-baml-sota-structured-output.md) (revisada previamente por Claude
  Opus 5.5 `high` en `.exagent-local/coordination/REVIEW-f7-prereview-opus55.md`, incorporando
  B1–B10):
  1. **Enmienda a F6 punto 5 — Durabilidad en Frame 3 sin nivel 2 de Store (B1):**
     `Store.Format.@latest` permanece en **`1`** para evitar un bloqueo irreversible de toda la
     tabla PostgreSQL frente a lectores `3.0.x`. En su lugar, `Frame.Inventory.output_descriptor/1`
     incluye una clave `"policy"` (`repair`, `repair_version`, `schema_format`, `render_version` y,
     cuando aplica `:lenient` con aliases, `aliases`) **únicamente cuando la configuración es no por
     defecto**; con valores por defecto de 3.0 los descriptores, las huellas (`HandoffCatalog`,
     `Catalog`, `Fixture.Dispatch`) y los bytes permanecen idénticos a `v3.0.0`. En un rollback a
     `3.0.0`, cualquier intento de reanudar un registro con `"policy"` falla cerrado con
     `{:error, :continuation_output_changed}` sin mutar la revisión almacenada. `Capabilities`
     habilita `:output_repair`, `:compact_output_schema`, `:prompted_union` y `:output_checks` en
     Frame 3 raíz y delegado (`@agent_frames`) y los mantiene rechazados en Composition (Frame 10) y
     Flow (Frame 11). `ModelRequestParameters` añade el campo interno `output_policy: nil`.
  2. **SAP consolidado en `repair_version: 1` y aliases Ecto (B2–B4):**
     `OutputRepair` suma `:unescaped_control_chars` (escapa `\n`, `\r`, `\t` crudos dentro de
     cadenas JSON), `:unescaped_quotes` bajo las 7 reglas estrictas de B1/D1 (solo valores cadena
     de miembros de objeto, misma línea física, conteo par ≥2 de comillas interiores, límites
     estructurales válidos y JSON Pointer verificado contra `type: "string"`/`string | null`; una
     coma omitida o un conteo impar se rechazan al error estricto) y `:string_to_boolean`
     (`"true"`/`"false"` tras `trim` + `downcase(:ascii)`). Los esquemas Ecto y sus embebidos
     admiten la convención opcional `exagent_field_aliases/0` (validada en construcción y catálogo;
     ignorada bajo `:none`; bajo `:lenient` remapea claves incluso cuando la fase 0 pasa en campos
     opcionales, y ante colisión canónica+alias, doble alias o remapeo inválido cae a la vía
     estricta preservando la monotonía A6). `repair_version` y `render_version` se mantienen en `1`
     al no haberse publicado `3.1.0`.
  3. **Uniones estructuradas en `:prompted` (B5):**
     `output_mode: :prompted` admite listas de ≥2 esquemas estructurados mediante un envoltorio
     explícito de clave única `{"<rama>": {...}}` (`minProperties: 1, maxProperties: 1,
     additionalProperties: false` en `:json_schema`; `{ rama_a: {...} } | { rama_b: {...} }` en
     `:compact`). Selección O(1) que fija `Result.output_name`; `:lenient` nunca adivina ramas en
     objetos sin envoltorio. `:text` en unión `:prompted`, `Output.function/4` en `:prompted` y
     uniones en `:native` lanzan `ArgumentError`. Frame 10/11 mantienen rechazo de `:prompted_union`.
  4. **Checks blandos no bloqueantes `output_checks` (B6):**
     opción candidata `output_checks: [{name_atom, fun/2 | {:pure, fun/1}}]` ejecutada después de
     `guard_output` y **antes** de `Writer.output_resolution`/`Writer.finish` (de modo que
     `ExecutionScope.check/1` por deadline o cancelación prevalece antes de confirmar la salida).
     Vocabulario estricto `:ok | {:fail, binary}` (cualquier otro retorno, excepción o `ModelRetry`
     se registra como `%{status: :error, message: ...}` acotado a 512 bytes UTF-8;
     `:exagent_stream_cancelled` se relanza). Expone `Result.output_checks` en vivo (`nil` si no hay
     checks o en resultados restaurados) y `[:exagent, :output, :checks]` sin contenido (conteos
     `total/passed/failed/error` + linaje). Entra en `Catalog.Fingerprint` raíz solo cuando no está
     vacío y queda fuera de `output_descriptor` y de `HandoffCatalog` (coherente con ser solo en
     vivo); una recuperación desde cursor `"response"` vuelve a ejecutar los checks antes de
     finalizar.
  5. **`ExAgent.OutputSchema.Builder` (B8):**
     constructor puro e inmutable solo de mapas JSON Schema (`new/0`, `from_schema/1`,
     `put_field/4`, `drop_field/2`, `put_enum/3`, `add_enum_values/3`, `put_description/3`,
     `build/1`, `build!/1`), con soporte de rutas anidadas y anulables, validación JSV y techo de
     64 KiB. Sin `from_ecto/1` para evitar confusiones con la pérdida silenciosa de cambiosets.
  6. **Streaming semántico acotado `output_stream` y vista previa tolerante (B7) + Kino v2 (D.2):**
     opción candidata `output_stream: nil | [stream_text_fields: [...], not_null: [...]]` sin
     cambios en `Event`, `Event.Export`, `RunEvent`, `Server.EventStream` ni `Chat.*`.
     `stream_text_fields` se restringe en construcción a campos de primer nivel `string`/`string |
     null` sin `enum`/`const`/`pattern`/`format`/`minLength` (corte seguro en escapes JSON y límites
     UTF-8); `not_null` retiene `:output_partial` hasta que los campos indicados estén completos y
     no nulos. En `:prompted` + `:lenient`, los borradores de streaming comparten el escáner de
     prefijo con `OutputRepair` y seleccionan rama en uniones desde la clave exterior.
     `KinoExAgent.playground/2` (0.2.0) muestra además `result.output_name` y `result.output_checks`
     junto con uniones `:prompted` y esquemas de `Builder`.
- **Alternativas:** subir `Store.Format.@latest` a `2` (descartado por Opus 5.5 D3 al romper el
  rollback de toda la tabla PostgreSQL hacia `3.0.x`); añadir `from_ecto/1` en `Builder` (descartado
  porque induce a creer que se conserva el changeset); añadir `complete_fields` o `include_state` en
  `output_stream` (descartado porque `:json` ya emite campos completos y `include_state` duplicaría
  contratos de `Event`/`Chat`); admitir claves sin comillas, comillas simples o tipográficas en SAP
  (descartado por riesgo de corrupción semántica sin evidencia de corpus real).
- **Impacto y migración:** 100 % aditivo respecto a `3.0.0`. `priv/api-stability.exs` solo añade
  superficies candidatas. Los agentes sin opciones F6/F7 producen exactamente los mismos bytes,
  descriptores y huellas que `3.0.0`. Activar `output_repair: :lenient`,
  `output_schema_format: :compact`, `exagent_field_aliases/0` (bajo `:lenient`), uniones `:prompted`
  o `output_checks` en agentes duraderos modifica la huella del catálogo (`mix exagent.catalog.lock`)
  y el `output_descriptor` de Frame 3; en un rollback a `3.0.0` esas pausas fallan cerrado con
  `:continuation_output_changed`. Con `OutputSchema.Builder` en agentes duraderos, el host debe
  reconstruir exactamente el mismo esquema al reanudar.
- **Evidencia:** Oleadas 1 y 2 implementadas por Codex `gpt-6.2-sol max`
  (`.exagent-local/f7-wave1-report.md`, `.exagent-local/f7-wave2-report.md`) y verificación integral
  en verde (`.exagent-local/f7-verify-report.md`): `EXAGENT_OFFLINE=1 bin/check --partitions 9`
  **19/19 etapas** (4.523 pruebas y 15 propiedades offline, 4 proyectos Dialyzer con 0 avisos sin
  filtrar y 0 filtros obsoletos, 225 páginas HTML / 224 Markdown / 223 EPUB con 0 errores, TAR de
  525 archivos idéntico byte a byte), suite completa de PostgreSQL 17.4 privado **440/440** (436
  pruebas y 4 propiedades, incluyendo E2E F7, rollback simulado a 3.0.0 y cursor `"response"`),
  **12/12** tests en `kino_exagent`, `bin/check-livebook` y `documentation_probe.exs`. Revisión
  final independiente en solo lectura de Claude Opus 5.5 `high`
  (`.exagent-local/coordination/REVIEW-f7-final-opus55.md`): **APTO CON AJUSTES** (0 P1, 2 P2 y 8
  P3); los 2 P2 (monotonía de aliases en conflicto/remapeo inválido y ejemplo de uniones `:prompted`
  en la guía con sonda documental) y los P3-1/P3-2/P3-3/P3-4/P3-5/P3-8 se corrigieron tras la
  revisión con verificación focal + Dialyzer + ExDoc, sin segunda revisión independiente conforme a
  `docs/development/execution-flow.md`.

### 2026-11-29 — Salida estructurada al estilo BAML: reparación tolerante, esquema compacto, descripciones y playground (F6, 3.1.0)

- **Problema:** en modelos locales o baratos en `:prompted` (y `:native`), las respuestas que
  envuelven JSON válido con prosa, vallas múltiples, comentarios, comas sobrantes, BOM o
  desajustes menores de tipo (números como cadena, valor único en campo `array`, caja de enum)
  fuerzan reintentos completos; JSON Schema canónico infla el prefijo de `:prompted`;
  `OutputSchema` carecía de descripciones por campo; y faltaba una vista previa de petición sin IO
  ni un playground en Livebook. En la medición de partida sobre el corpus sintético de 74 casos,
  `v3.0.0` estricto aceptaba en primer intento 11/74 en `:prompted` y 7/74 en `:native`.
- **Decisión:** incorporar cuatro unidades aditivas **candidatas** sin romper ningún contrato
  estable de 3.0 (especificación revisada previamente por Claude Opus 5.5 `high`):
  1. **U1 (`output_repair: :none | :lenient`, `repair_version: 1`):** entrada única desde
     `ExAgent.Run.Output.finalize_object/4`, solo en `:prompted`/`:native` y **solo con
     `finish_reason == :stop`**. Respeta la regla «no private wire parser» porque actúa sobre el
     texto ya decodificado por ReqLLM stock en la misma capa de aplicación donde `finalize_prompted/2`
     ya retiraba una valla en 3.0; no toca el framing ni R1.2 ni `final_result` (`:tool`), ni
     retira etiquetas de proveedor (`<think>`, `<|channel|>`, `[TOOL_CALLS]`), ni opera sobre
     deltas parciales de streaming. Disparador léxico solo ante `%Jason.DecodeError{}`; escáner
     lineal O(n) (BOM → extracción de único objeto balanceado fuera de arrays de nivel 0 →
     comentarios/comas dentro del objeto → `Tool.JSON.decode_unique/1`), rechazando claves sin
     comillas, comillas simples y tipográficas en v1; conversiones por recorrido de esquema+dato
     (`:string_to_integer`, `:string_to_number` vía `decode_unique`/`checked_float!`,
     `:single_to_array` —desviación registrada sobre el brief al incluir objetos sueltos para
     `embeds_many`— y `:enum_normalization` ASCII determinista sin ambigüedad). Si la reparación no
     valida por JSV+Ecto, cae al error estricto de fase 0 (propiedad de monotonía; única excepción:
     veto posterior de `output_validators` o `output_guard`). Expone `Result.output_repair`
     (`nil | %{kinds, repair_version}`) y `[:exagent, :output, :repaired]` con linaje y sin
     contenido (más contador `exagent.output.repaired.count`).
  2. **U2 (`output_schema_format: :json_schema | :compact`, `render_version: 1`):** solo en
     `:prompted`. Renderizador puro y total estilo TypeScript con claves ordenadas, literales y
     claves no identificador JSON-codificados, opcionales `?`/`| null`, comentarios inline de
     descripciones/formatos/límites/exclusiones/`pattern` e instrucción que exige claves y cadenas
     con comillas dobles. La frontera de configuración lanza `ArgumentError` ante construcciones
     de forma no representables (`$ref`, `allOf`, `oneOf`, `if`/`then`/`else`, `dependentSchemas`,
     `patternProperties`, `prefixItems`, `contains`). Ningún estado nuevo entra en `output_object`
     ni en descriptores/huellas de 3.0.
  3. **U3 (`exagent_field_descriptions/0`):** convención opcional en esquemas Ecto y sus embebidos,
     validada en construcción (`ExAgent.new/1`, `Config.definition!/1`) y en `OutputSchema.json_schema/1`
     (mapa no-struct, claves átomo de propiedades ofrecidas, binarios UTF-8 no blancos). Se
     refleja como `"description"` (sobre el `anyOf` externo en anulables) en los tres modos y
     cuenta contra el límite de 64 KiB.
  4. **U4 (`ExAgent.preview_request/2..3` + `KinoExAgent.playground/2`):** comparte una función
     pura extraída de `Run.Loop` para proyectar instrucciones y mensajes sin llamar al modelo ni
     tocar cuotas/presupuestos; omite `memory_preload` y `before_model_request` informándolos en
     `skipped_hooks`. `kino_exagent` 0.2.0 añade el playground lado a lado con exportación de
     `Eval.Case` y grabación opcional vía `ExAgent.Fixture` (sin `Eval.Capture`, que exige C7).
  5. **Marcos duraderos y `Catalog`:** `output_repair: :lenient` y `output_schema_format: :compact`
     se rechazan en Frame 3 (raíz, delegado, handoff), Frame 10, Frame 11, `ExAgent.Catalog` y
     `mix exagent.catalog.lock` (`Capabilities` con `frames: []`) para no introducir un formato de
     journal nuevo en 3.1 ni romper rollbacks a 3.0. U5 (plantillas comprobadas al compilar) queda
     solo como nota de diseño en `docs/development/specs/F6-structured-output.md` (no priorizada
     en 3.2 porque el pattern matching sobre structs de Elixir ya cubre el caso principal).
- **Alternativas:** admitir claves sin comillas en v1 (descartado sin evidencia real en corpus;
  cortado en origen exigiendo comillas dobles en `:compact`); devolver errores JSV del objeto
  reparado léxicamente (descartado por romper monotonía y emitir rutas inexistentes en la salida del
  modelo; su coste de reintentos extra queda documentado); usar solo Telemetry sin campo en `Result`
  (descartado por concurrencia global de handlers en Livebook); usar `Eval.Capture` en Kino
  (inviable por exigir C7).
- **Impacto y migración:** 100 % aditivo; sin opciones nuevas los bytes, huellas, eventos, errores,
  cassettes y goldens de 3.0.0 permanecen idénticos. El diff de `priv/api-stability.exs` solo
  contiene altas candidatas. En hosts con ejecuciones duraderas, añadir o editar
  `exagent_field_descriptions/0` modifica el JSON Schema y por tanto la huella duradera y
  `mix exagent.catalog.lock` (también en modo `:tool`). `kino_exagent` 0.2.0 deberá publicarse
  después de `exagent` 3.1.0 con requisito `~> 3.1`.
- **Evidencia:** corpus sintético de 74 casos (`:prompted` 11→50 aceptadas, `:native` 7→50,
  24/24 prohibidos con error estricto idéntico); reducción `:compact` en 3 esquemas benchmark
  (`Small` 267→120 B, `InvoiceDraft` 1.174→600 B, `NestedOrder` 1.379→682 B); 9/9 capturas HTTP
  loopback con `"description"` preservada en OpenAI Responses/Chat, Anthropic Messages y Gemini;
  propiedades StreamData de monotonía, round-trip, no invención, idempotencia y totalidad; pruebas
  de admisión duradera en ETS y PostgreSQL 17.4 privado (437/437); 9/9 tests de `kino_exagent` y
  `bin/check-livebook`; `EXAGENT_OFFLINE=1 bin/check --partitions 9` (19/19 etapas, 4.500
  pruebas/propiedades offline, 0 avisos Dialyzer sin filtrar); y revisión final independiente de
  Claude Opus 5.5 `high` (`.exagent-local/coordination/REVIEW-f6-final-opus55.md`: **APTO PARA
  INTEGRAR**, 0 P1, 2 P2 y 8 P3; P2-1 y los P3-1/P3-4/P3-8 se cerraron tras la revisión sin
  segunda ronda independiente).

### 2026-11-28 — Primer recorrido y diagnóstico de modelos (ola 45)

El ejemplo tipado del README incluye un modelo de prueba que reproduce la
llamada a la tool y la salida Ecto. Doctor indica cómo configurar la clave
y cualificar el endpoint. El resumen pertenece al modo de texto y los
consumidores pueden seguir leyendo el informe JSON con esquema 1.
`qualify --help` y `qualify -h` terminan con código 0.

### 2026-11-28 — Corrección del sobre R1.2 (P2, ola 45)

Inkling-2-Mini emitió llamadas de salida y de función con los parámetros
en el nivel superior pese a respetar el sobre en 200 llamadas a
`lookup_stock`. El fallo terminaba ejecuciones que aún tenían presupuesto
de corrección. Se invalida el lote completo y el modelo recibe un
`Part.Retry` por llamada si todos los argumentos son objetos completos
con claves únicas y stock no señala pérdidas. Admitir los argumentos
aplanados rompería R1.2. Repetir la petición original descartaría la
evidencia y no explicaría al modelo cómo corregirla.

`max_retries` y `output_retries` cubren el nuevo turno. Con presupuesto
cero o agotado, y en Frame10/11, la petición de modelo falla con
`:invalid_tool_arguments`. Buffered y SSE cierran la petición con
`[:exagent, :model, :request, :exception]` antes de invocar
`on_model_request_error`. Una capability puede responder con
`{:recover, response}` en un run live. Los frames persistidos rechazan
esa recuperación. `mix exagent.qualify` conserva el presupuesto cero.

Los historiales nuevos conservan el códec por llamada en v5 y Frame3 hace
persistente el retry sin efectos de tools. Los lectores anteriores no
pueden reenviar un historial con `exagent.raw_arguments/1`.

La matriz de loopback cubre los cinco perfiles en buffered y SSE,
retornos e historial, presupuestos y rechazos fatales. ETS y PostgreSQL
ejercitan restauración Frame3. En HTTP local Inkling-2-Mini corrigió
`final_result` en dos peticiones y una llamada de función en streaming
en tres. También corrigió un lote paralelo con la instrucción de
reenviar ambas llamadas al recibir una corrección. Otras muestras
paralelas terminaron sin efectos o agotaron el presupuesto.
[Migración](../guides/migration.md#account-for-tool-envelope-retries)

### 2026-11-28 — Pensamiento de texto en Chat Completions (ola 45)

En P1, Inkling-2-Mini por la ruta `:vllm` sobre un servidor llama.cpp emitió 200 sobres válidos. El adaptador
rechazaba el pensamiento que stock extraía junto a las llamadas. El códec
nativo también rechazaba las partes de pensamiento al preparar el turno
después de la tool.

`:chat_tools_v1` conserva el pensamiento de texto en `Part.Thinking` y
emite sus deltas por separado. El historial de petición omite esas partes.
El encoder compartido de stock puede convertirlas en `reasoning_content`
y Groq elimina ese campo. DeepSeek agrega un campo vacío si falta.
Omitir el texto en la proyección evita depender de un reenvío que cambia
por proveedor. El perfil rechaza los detalles explícitos y los bloques
firmados u opacos que stock expone. Los detalles de SSE generados a partir
del mismo texto carecen de firma, cifrado y mapa `provider_data`.

Los IDs locales resueltos guardan su `LLMDB.Model` en la instancia. Las
entradas de catálogo conservan sus metadatos y los demás IDs usan el
spec inline de stock. Aplicaciones que lean el ID de ese campo pueden
llamar a `Model.model_name/1`. El historial conserva el formato v5
y la autorización de tools sigue pasando por R1.2 y el binding de C7.

Las pruebas de loopback cubren buffered, SSE, el historial JSON y la
aprobación reanudada en ETS y PostgreSQL. La matriz de cualificación
mide los casos ordinarios de Chat con hasta 2.048 tokens. A 32 tokens,
el fin por longitud solo acredita el rechazo del sobre si se observan
argumentos inválidos y cero efectos.
En P1, los 200 sobres de Inkling-2-Mini fueron válidos antes y después.
Después, los 200 runs recibieron el resultado correcto de una tool y
terminaron con éxito. La frase exacta del oráculo se cumplió en 0 de 200.
`qualify` pasó tres casos de siete y devolvió `fail`. El de truncado
alcanzó 32 tokens sin evidencia de argumentos de tool.
[Modelos locales](../guides/models-and-limits.md#local-models)

### 2026-11-28 — Recuperar el turno Frame3 antes de su primer claim (Q8)

Un corte entre la escritura inicial y el primer claim deja el turno en
`:ready`. El barrido anterior podía leer la revisión e ignorarla porque
su único recibo era `create` o `start`. El dueño que conservaba el
checkpoint del claim tampoco podía adoptar esa revisión.

Recovery entrega la revisión exacta al `:on_ready` existente tras
autorizar `:resume`. El diario acredita una petición de agente Frame3
en su cursor inicial, sin intento ni efectos. El Server verifica el
recibo exacto de la escritura inicial si quedó pendiente. Para el
claim pendiente comprueba la identidad del run y la posición del
diario. Un claim nuevo compite por CAS con un claim anterior demorado.
Una revisión posterior impide que se aplique el CAS anterior.

El callback existente sirve a los diarios ya persistidos. Las pruebas de
ETS y PostgreSQL reproducen el corte antes del claim y comprueban que la
hija entra en la bandeja y escribe una vez después de la aprobación.
[Recuperación de checkpoints](../guides/durability-and-approvals.md#handle-a-failed-save)

### 2026-11-28 — Propagación C7 y destinos de modelo (QA-w44)

- C7 propaga el rechazo confirmado antes del despacho cuando el subárbol
  carece de efectos inciertos y aplazamientos abiertos. Una diferida
  confirmada acredita que el callable corrió y conserva trabajo pendiente.
  El padre recibe `:execution_uncertain` y el diario conserva la diferida.
  Las regresiones de ETS y PostgreSQL cubren efectos sin acuse en otro
  delegado y en el propio delegado intermedio, y diferidas en la hija
  rechazada y en una hermana.
  [Migración](../guides/migration.md#schedule-durable-timer-deferrals)
- Una instancia Bedrock con clave propia exige una región explícita al
  construir. Usar el entorno para elegir región permitía redirigir esa
  clave desde fuera de la instancia. Para reanudar InvokeModel se configura
  la región registrada. La forma de una línea conserva `AWS_REGION`.
  [Migración](../guides/migration.md#enable-tools-on-bedrock-claude)
- `mix exagent.qualify` identifica en el aviso el destino de las
  credenciales configuradas con `--base-url`. Las URLs HTTP fuera de
  loopback se rechazan al validar las opciones, también con `--yes`.
  [Guía](../guides/troubleshooting.md#qualify-a-model-endpoint)
- El acceso interno de Retention vuelve a dar `FunctionClauseError` para
  un Store sin ámbito. Las operaciones públicas validan su propia entrada.

### 2026-11-28 — Esquema PostgreSQL y rechazo confirmado de una tool delegada

El helper histórico crea Store SQL 1, 2 y 4–6. En un clúster limpio una
tool diferible de una hija recibe `{:store_migration_required, 7}` antes del
despacho. Tras el `:not_executed` confirmado por `resolve_call`, el padre
recibía `:execution_uncertain`. Doctor pasaba por alto el índice ausente
en una tabla vacía.

La migración unificada 1 sigue siendo la vía de instalación y de upgrade.
Añadir SQL 7 al helper histórico aún dejaría fuera el enrolamiento, el
formato y las relaciones de la versión unificada. Convertirlo en otro
instalador alteraría el DDL de los archivos 2.x que se reproducen durante
el upgrade. La demo aplica una migración unificada aparte y Doctor revisa
los índices SQL 6 y 7 aun sin filas.

El padre recibe la causa acotada del rechazo seleccionado cuando el recibo
vincula la llamada con `:not_executed` antes del despacho y la rama carece de
efectos inciertos. La prueba se conserva en el Writer durante el intento.
El diario y sus transiciones siguen gobernando la reanudación y los
efectos inciertos. Los consumidores que clasifican `RunError.reason` pueden
manejar el requisito de Store SQL directamente.
[Migración](../guides/migration.md#schedule-durable-timer-deferrals)

La regresión prueba dos niveles de delegación en ETS y PostgreSQL e incluye
una escritura despachada cuyo worker muere antes del acuse.
`ExAgent.MigrationTest` conserva la evidencia de instalación, replay y rollback
de los esquemas publicados de 2.2 y 2.3.

### 2026-11-28 — Sobre R1.2 y Bedrock InvokeModel (Q1, QA-w42 H1)

- **Problema.** ReqLLM 1.31.0 convierte los argumentos en mapas en Chat,
  Messages, Gemini y Responses SSE. El adaptador recibía un objeto válido
  incluso si el wire repetía la clave `arguments` o una clave interior.
- **Decisión.** Conservar la validación del sobre obligatorio, sus errores
  fatales antes de efectos y el control de unicidad. El rechazo de
  duplicados del wire se garantiza cuando stock conserva el original,
  hoy en Responses buffered. Un segundo parser o un ReqLLM modificado
  rompería la frontera del adaptador.
- **Impacto y migración.** Bedrock Claude con tools en el catálogo usa
  InvokeModel con el mismo alcance que Vertex Claude. Converse conserva el
  rechazo por pérdida de IDs y propiedad. Para continuar un historial
  Bedrock anterior, fijar `:text_v1`. Para iniciar un run con el perfil
  nuevo y texto previo, usar `foreign_history: :portable`.
  [Migración](../guides/migration.md#enable-tools-on-bedrock-claude)
- **Evidencia.** La matriz de las 11 rutas Q1 y OpenAI Chat ejercita ambos
  tipos de clave duplicada en buffered y SSE. Los sobres truncados se
  rechazan también en un solo delta. Bedrock Claude Haiku 4.5 conserva IDs
  paralelos, acepta el terminal de EventStream, reanuda en ETS y
  PostgreSQL y pasa los siete checks de `mix exagent.qualify` en loopback.
  G3 queda pendiente.

### 2026-11-28 — Mantenimiento de PostgreSQL y límite de la reanudación generada

- **Problema.** QA-w42 midió un recorrido completo de snapshots en un
  barrido vacío con collation ICU. La supervisión generada referenciaba un
  módulo oculto, sus opciones no seguían la frontera de configuración y un
  fallo de limpieza quedaba sin señal. Oban puede aplazar repetidamente un
  job que recibe `:checkpoint_pending`.
- **Decisión.** La versión unificada 1 instala los índices parciales y el
  barrido recorre los enlaces por página antes de buscar su raíz. Se
  documenta el hijo que ya emiten los generadores y se validan sus opciones
  al arrancar. El worker generado usa la edad del job, emite
  `[:exagent, :chat, :checkpoint_wait_expired]` y cancela con
  `:checkpoint_pending` a partir de 900 s si sigue pendiente.
- **Impacto y migración.** El TAR 2.3.0 contiene el adaptador antiguo.
  Se consolida el DDL en la versión 1 y se conservan las rutas de upgrade 2.x.
  La guía explica la recreación del esquema 3.0 de desarrollo y el cambio
  en el worker del host.
  [Migración](../guides/migration.md#apply-postgresql-retention-and-resume-recovery)
- **Evidencia.** PostgreSQL privado con collation ICU, planes sobre más de
  un millón de filas, tests de migración y rollback, y ausencia de índices
  en Doctor. El worker generado se prueba con un Server real y un acuse
  perdido. Una pausa confirmada en el Store revoca el fence anterior y
  la revisión aprobada se puede adoptar.

### 2026-11-27 — Estabilidad del recorrido de adopción (Q3)

- **Decisión.** Las tres tareas de generación, las opciones de instalación
  para Phoenix, el lock de catálogo, la regeneración, las herramientas de
  pruebas y el contrato de efectos y catálogo que usa el host quedan bajo
  SemVer para 3.x. Los formatos de caso, cassette e informe de Eval conservan
  la versión 1. `deftool/3` fija sus controles actuales, incluido `:effect`;
  el callable de conciliación se declara en `Tool.new/1`.
- **Límites.** La captura de terminales, la evaluación con un juez, la
  calibración y los escenarios conservan el nivel candidato. Los callbacks
  de captura, las salidas de simulación y las opciones de workflow en
  evaluadores siguen ese nivel. Las rutas de hijo del inspector y la bandeja
  y los formularios MCP conservan sus variantes candidatas.
- **Impacto.** El cambio establece la garantía sobre las firmas, opciones,
  defaults y errores existentes. Las aplicaciones siguen con el mismo código
  y datos. Las goldens verifican cero llamadas candidatas. Las reglas y
  skills identifican explícitamente las extensiones que conservan ese nivel.
- **Evidencia.** F1.4 ejercitó un chat generado con Luna y Haiku y `gen-live`
  y QA-w40 ejecutaron el chat, Jobs y la bandeja sobre PostgreSQL y Oban.
  La ronda 1 de Q6 cubrió adopción desde el TAR y un oráculo de conciliación.
  G3-w28 rescató la entrega Oban con Lifeline. La ola 31 cualificó el
  prefijo bifurcado con dos proveedores. La regeneración generada se
  verifica en el host offline. Q7 ejercitó `Catalog.cast/1` y
  `Store.namespace/1` desde las plantillas actualizadas. G3 del recorrido
  final queda abierto en el
  [roadmap](../development/roadmap.md#fase-g--puertas-de-publicación-30).

### 2026-11-28 — Errores de regeneración y opciones en la sonda (QA-w42 H4–H5)

- **Problema.** El lector devolvía `:turn_not_closed` durante un run o
  checkpoint y anunciaba como regenerable un turno sin respuesta asentada.
  La sonda dejaba pasar opciones y switches inventados.
- **Decisión.** El lector y el escritor comparten el control del dueño y
  la selección y el cierre del turno confirmado. Unificar el error en el
  lector solo según el estado del dueño dejaría fuera los turnos sin
  terminal y las pausas de un turno posterior al corte. El manifiesto
  recoge los seis parámetros de nivel superior que valida `regenerate/2`
  y el plazo opcional de `regeneration_target/2`.
- **Impacto.** Un host 3.0-dev debe distinguir `:checkpoint_pending`,
  `:busy` y `:open_effects` en sus cláusulas de regeneración. Una
  regeneración sobre un origen sin historial devuelve `:turn_not_found`.
  El lector necesita el mismo Store acotado que el escritor.
  [Migración](../guides/migration.md#fork-and-regenerate-conversations)
- **Evidencia.** Las pruebas de contrato ejercitan los errores de origen
  y de admisión. Las mutaciones de la sonda distinguen un switch u opción
  literal desconocidos de una extensión candidata declarada.

### 2026-11-27 — Dialyzer y calidad del host Phoenix (ola 42, Q7)

- El análisis detectó lecturas de tipos opacos fuera de su módulo y
  specs que no representaban las llamadas aceptadas. Los módulos dueños
  conservan la representación y exponen la lectura necesaria.
  `Catalog.cast/1` reconoce el catálogo de un callback y
  `Store.namespace/1` devuelve el ámbito efectivo de un Store acotado.
  Son accesos aditivos para las plantillas. Los datos persistidos, la
  admisión y las reglas de aprobación siguen usando sus bindings.
- `bin/check-dialyzer` corre en los cuatro proyectos con sus locks y
  cachea PLT fuera del checkout. La CI manual invoca el mismo comando.
  Los ignores identifican cada aviso conservado, con una explicación
  en el lugar. El perfil `gen-live` usa las tareas de calidad por defecto
  del host con chat, agente y bandeja.

### 2026-11-27 — Tools en Azure OpenAI y Vertex AI (Q1, corte B)

- **Problema y valor.** La selección anterior rechazaba tools y streaming
  en despliegues Azure y Vertex aun cuando sus módulos stock usaban los
  formatos de perfiles ya cualificados.
- **Decisión.** Admitir las cuatro rutas con la autenticación stock y el
  sobre obligatorio R1.2. Azure vincula el recurso y el deployment. Vertex
  vincula proyecto y región. Ambas rutas guardan el ID de modelo que usa
  la API. Azure Responses buffered conserva el string de argumentos.
  Las otras rutas del corte normalizan las claves duplicadas, igual que
  Bedrock InvokeModel. La decisión de la ola 43 abre InvokeModel
  tras la misma cualificación en loopback.
- **Alternativas e impacto.** Una URL de gateway con el proveedor directo
  pierde la configuración y autenticación cloud. Un segundo decodificador
  del wire rompería la frontera con ReqLLM. Fijar `profile: :text_v1` permite
  continuar una definición anterior. Un run nuevo puede importar su historial
  con `foreign_history: :portable`. El cambio de `:auto` entra con el corte A
  en la misma ventana 3.0.
- **Evidencia.** `req_llm_cloud_providers_test.exs` compara las peticiones
  grabadas, los IDs paralelos, los resultados reenviados y los rechazos sin
  efectos. Gemini conserva la firma y el orden de resultados con el formato
  stock. Azure Chat reanuda una aprobación en ETS y PostgreSQL. Las cuatro
  rutas pasan los siete casos de `mix exagent.qualify` en loopback. G3 queda
  pendiente. [Migración](../guides/migration.md#enable-azure-openai-and-vertex-ai-tools)

### 2026-11-27 — Retención y recuperación del soak (ola 42, Q8)

- **Problema.** El soak de la ola 41 acumulaba lápidas finitas vencidas
  y admisiones de Jobs ya podadas. Después de un corte PostgreSQL,
  conciliar una escritura dejaba C7 listo, pero el checkpoint local
  pendiente impedía que la entrega generada reanudara.
- **Decisión.** Programar la limpieza en la supervisión generada.
  Reunir las nuevas lápidas ordinarias de Jobs en un watermark
  persistente. Conservar las de IDs anteriores, cuya forma también
  cubre las reservas de nonce de Eval. Después de un corte, el dueño
  adopta la referencia exacta lista con el intento del Writer cercado.
  La entrega generada aplaza los intentos que todavía reciben
  `:checkpoint_pending`.
- **Alternativas.** Borrar las admisiones tras la fecha del reloj
  permitiría reactivar IDs al retrocederlo. Reintentar el checkpoint
  obsoleto contra otra revisión deja el conflicto pendiente. La
  restauración usa el resultado de la conciliación ya confirmado.
- **Impacto y migración.** Los IDs de Jobs siguen siendo opacos y sus
  lectores aceptan ambos formatos de desarrollo 3.0. El mantenimiento usa la migración unificada
  1. Las apps ya generadas incorporan el hijo supervisado y actualizan
  el manejo de `:checkpoint_pending`.
  [Migración](../guides/migration.md#apply-postgresql-retention-and-resume-recovery)
- **Evidencia.** Una prueba con reloj controlado pierde la escritura del
  outcome, confirma `:uncertain` y concilia por lectura antes de reanudar
  en el mismo dueño. La prueba conserva el recibo de recuperación y
  cuenta una sola escritura. PostgreSQL privado prueba el vencimiento de
  lápidas de familia, el bloqueo concurrente y el rechazo de entregas
  tardías tras retroceder el reloj de Jobs.
  El soak de la semilla 42042 obtuvo 1,186 y 0,000 filas/min en snapshots
  y Jobs. La repetición de 41008 obtuvo 1,010 y −0,010. Ambos perfiles
  registraron cero duplicados y cero pérdidas sin recibo de incertidumbre.

### 2026-11-27 — Tools en más proveedores Chat Completions (Q1, corte A)

- **Problema y valor.** `ExAgent.new(model: "ollama:llama3.3", tools: tools)`
  fallaba en la admisión. Los módulos Chat Completions de ReqLLM stock
  permiten usar el mismo loop de tools, streaming y aprobación en servidores
  locales y proveedores alojados.
- **Decisión.** Resolver `:auto` por una tabla de proveedor y wire. Admitir
  Ollama, LM Studio, vLLM, Groq, DeepSeek, Mistral y xAI en `:chat_tools_v1`.
  El perfil solo admite reasoning desactivado y el modo de salida con tool
  comparte el sobre obligatorio R1.2. Stock normaliza las claves duplicadas
  en Chat buffered y SSE. En DeepSeek se usa el control stock de thinking,
  xAI recibe `max_completion_tokens` y Groq proyecta a texto el mapa que
  devuelve su decoder buffered. Cerebras queda en `:text_v1` porque stock
  elimina cotas del esquema envuelto.
- **Alternativas e impacto.** Una entrada `:openai` con URL del gateway
  perdía la configuración del módulo de cada proveedor. Retener el default
  anterior obligaba a configurar cada alta. El cambio de `:auto` afecta
  la identidad del historial y la continuación. Para seguir la definición
  anterior, fijar `profile: :text_v1`. Las conversaciones nuevas pueden
  importar texto con `foreign_history: :portable`. La selección y la
  migración forman una sola unidad antes de 3.0.
- **Evidencia.** `req_llm_chat_providers_test.exs` compara los cuerpos de
  stock grabados en HTTP y SSE, prueba dos llamadas con argumentos iguales
  y rechazo sin efecto con sobre truncado o sin terminal. La matriz de la
  ola 43 incluye SSE en un solo delta y comprueba la primera aparición de
  claves duplicadas también en OpenAI Chat. Ollama reanuda una aprobación
  en ETS y PostgreSQL privado y Doctor distingue el perfil de la
  cualificación del modelo. Queda pendiente la prueba con servicios
  de inferencia reales. [Migración](../guides/migration.md#use-tools-on-more-chat-completions-providers)

### 2026-11-27 — Cualificación de endpoints desde Mix (Q5)

- Doctor resuelve la configuración local. Para comprobar el endpoint
  desplegado hacía falta copiar un arnés fuera del paquete.
- La tarea candidata `mix exagent.qualify` pide consentimiento o
  `--yes` antes de enviar. Usa siete casos con los perfiles declarados y
  el gate R1.2 vigente. Una fila obligatoria fallida produce un exit
  distinto de cero. El JSON v1 conserva los códigos diagnósticos,
  contadores y uso cualificado sin cuerpos ni credenciales.
- La estimación acota el conjunto de peticiones a tarifas y límites del
  catálogo, con coste desconocido para un endpoint personalizado. La
  cancelación confirma la salida del consumidor de stream. La facturación
  del proveedor queda fuera del alcance del recibo.
- Las pruebas usan loopback de Responses, Messages y OpenRouter Chat,
  con negativos de argumentos truncados y reducción de dos llamadas a
  una. El comando se añade sin migración de datos o configuración.
  [Guía](../guides/troubleshooting.md#qualify-a-model-endpoint)

### 2026-11-27 — Correcciones de QA-w40 (ola 41)

- El generador de bandeja exige los hooks actuales en `Agents`, incluido
  el guard de las cuatro decisiones del chat. Una fusión parcial bloquea
  la generación con instrucciones de reparación. Las páginas alcanzan los
  pendientes detrás de runs cerrados. Una concesión de job admite el
  nombre Oban y usa el Repo de ese job para confirmar y encolar.
  [Migración](../guides/migration.md#enable-a-separate-reviewer-for-generated-chat)
- El reset retira `failure_evidence` y conserva el diario de efectos de
  C7. La guía precisa los cuerpos de intent que pueden sobrevivir.
  Ejecutar su ejemplo comprueba reset, reinicio del dueño, siguiente turno
  y borrado sobre ETS y PostgreSQL.
  [Guía](../guides/durability-and-approvals.md#reset-history-after-a-failed-turn)
- `supply_result/4` rechaza valores que perderían el retorno o excederían
  el presupuesto conocido. El CAS conserva revisión, deferral y acuses
  cuando el resultado no cabe. La estimación de una pausa nueva reutiliza
  la reserva del siguiente checkpoint. Las pausas anteriores conservan la
  validación del escritor al reanudar. El Store sigue en nivel 1.
  [Migración](../guides/migration.md#handle-deferred-result-retention-errors)
- Una prueba en el límite de 8 MiB confirma la diferida de un hijo y
  omite solo el campo opcional `tool_resolution`. El recibo sin ese campo
  se puede repetir y el retorno conserva su vínculo.

### 2026-11-27 — Pausas de hijos en el inspector (ola 40, P3)

- La bandeja raíz ya acreditaba la ruta Frame3 durante la pausa. Al
  suministrar una diferida, el resultado final reemplazaba sus datos. El
  recibo acreditaba la revisión, pero el inspector perdía el tipo de pausa
  y su correspondencia con el hijo después de reanudar.
- `Continuation.get/3` proyecta la ruta candidata sin IDs del proveedor,
  la decisión de la aprobación y una fila por diferida o ronda MCP
  retenida. El recibo conserva el ID del efecto, su resolución, el tipo de
  diferida y, para un timer, el plazo. Las rondas de MCP ya conservan la
  autorización de entrada. Leer la bandeja abierta o los eventos vivos
  solo produce una vista parcial del historial.
- El Store sigue en nivel 1. El lector acepta recibos anteriores y mantiene
  la evidencia de conciliación a nivel de run cuando falta el vínculo.
  El campo de inspección se omite si excede el límite del registro y se
  conserva el espacio para confirmar el efecto. Actualizar juntos los
  lectores y escritores del diario. La extensión usa la variante candidata
  `:timeline` del manifiesto vigente.
  [Migración](../guides/migration.md#enable-the-run-inspector)
- LiveViewTest cubre aprobación, suministro, dos rondas MCP por HTTP
  local, cancelación con una diferida incierta y reconciliación. Las
  pruebas comprueban el rechazo de bifurcación y exportación por un efecto
  abierto en el hijo. El consumidor ejecuta la suite del inspector desde
  ambos TARs.
- El compañero 0.1.0 admite LiveDashboard `~> 0.8.7 or ~> 0.9` y declara
  LiveView 1.x. La app de `phx.new` 1.8.17 conserva su restricción original
  y resuelve 0.8.7. Su única ruta monta el inspector con autenticación y
  permisos de operador. El consumidor del paquete también prueba 0.9.1.

### 2026-11-27 — Bandeja de aprobaciones generada (ola 40, P4)

- **Problema.** El chat inicial permitía que la misma persona iniciara el
  turno y aprobara su tool. Una revisión independiente requería que el
  host compusiera su bandeja y la entrega.
- **Decisión.** Generar esa frontera en el host con la lectura scoped de C7
  y sus workers existentes. El formulario liga la revisión exacta. La
  autorización vuelve a comprobarla dentro de C7. Una decisión repetida o
  atrasada se muestra como conflicto.
- **Migración.** La instalación autenticada actual añade el hook al chat
  y conserva el esquema PostgreSQL y los registros. Los permisos de
  revisión del host empiezan vacíos. Los generadores pueden reutilizar el
  archivo Igniter instalado durante el arranque sin añadir una dependencia
  permanente al host.
  [Migración](../guides/migration.md#enable-a-separate-reviewer-for-generated-chat)
- **Evidencia.** Las goldens verifican la garantía de llamadas. El perfil
  `gen-live` ejerce la denegación al solicitante, la aprobación tras
  reiniciar el dueño, el enlace inválido, el conflicto y las pausas Frame3.
  Una segunda app autenticada ejecuta el instalador del archivo y los tres
  generadores conservando el origen local de ExAgent.

### 2026-11-27 — Captura de fallos y adopción de TARs locales (ola 40, F1, F5 y F6)

- **Problema.** C7 vuelve al prefijo aceptado tras un veto de salida o un
  error fatal de tool. El diario conservaba peticiones preparadas, recibos,
  huellas y contadores. La última respuesta no tenía una petición posterior
  que la retuviera. En los dos incidentes, el historial ausente producía
  `:missing_input` o `:capture_history_unavailable`. Las skills suponían
  `deps/exagent` y una instalación sin calificador seleccionaba Hex.
- **Decisión.** Retención diagnóstica optativa y acotada del turno fallido,
  en el mismo CAS que cierra C7. Copia la porción del último checkpoint
  correspondiente al run y los últimos resultados confirmados. Quedan
  sujetos al límite y al borrado del registro. La captura verifica huellas,
  aplica el redactor y exige el veredicto del guardrail del arnés. Una
  cassette manual permite usar datos sintéticos si el cuerpo se purgó,
  se ocultó o nunca llegó al checkpoint. Las guías de las skills se abren
  desde la raíz que resuelve Mix. La receta conjunta de TARs conserva el
  `@path:` y el override del núcleo.
- **Alternativas.** Conservar el turno en el snapshot reabriría contenido
  rechazado para la conversación. Reconstruirlo a partir de hashes o
  repetir la tool no recupera evidencia fiable.
- **Impacto y migración.** La opción candidata es `false` por defecto.
  El contenido separado se incluye en la lectura diagnóstica autorizada,
  con formato de Store nivel 1 y sin DDL. La captura identifica el cuerpo
  ausente y su causa. [Migración](../guides/migration.md#capture-failed-agent-turns)
- **Evidencia.** Las cuatro regresiones ETS y PostgreSQL fallan en la base.
  Con retención optativa, el CLI graba ambos incidentes y Eval los reproduce
  con tools sustituidas. El marcador prueba rutas de docs con el TAR fuera
  del directorio de dependencias por defecto.

### 2026-11-27 — Skills de código sincronizadas desde Hex (ola 39, P9)

- **Problema.** El TAR incluía las reglas de uso. Las skills del checkout
  quedaban fuera y sus rutas a las guías dependían de la ubicación original.
- **Decisión.** Distribuir las ocho skills con frontmatter Agent Skills en
  `usage-rules/skills/<nombre>/SKILL.md`. UsageRules 1.3.1 importa esos
  directorios con `package_skills`. Las referencias internas parten de la
  dependencia instalada. El consumidor elige el layout del cliente.
- **Evidencia.** El gate del TAR requiere las reglas y las ocho skills. El
  marcador sincroniza el TAR en una app Mix con ambos layouts, compila los
  ejemplos sincronizados y puntúa tool y salida tipadas, chat con aprobación,
  agente de fondo, un caso Eval y una tool MCP con ExUnit. La métrica de
  primer intento de un agente de código queda como G3 opcional. El piloto
  Q6 amplía el marcador a once tareas y guarda una entrega por tarea y
  perfil de Codex CLI. Los casos añadidos ejercitan las apps generadas,
  la conciliación, la importación MCP y el upgrade desde el TAR 2.3.0.
  La puntuación opera sobre copias limpias con comandos aislados de red.
  En la primera ronda sobre el TAR de la ola 40, Luna low obtuvo 6/11 y
  Sol medium 11/11. La ola 42 corrige las instrucciones y los diagnósticos
  observados. La ronda 2 medirá el primer intento con esas correcciones.
  [Marcador y hallazgos](../../test/support/skills_scorecard/README.md)

### 2026-11-27 — Correcciones de la ronda ciega de skills (ola 42, Q6)

- **Problema.** La primera ronda produjo cinco fallos en Eval, una tool del
  chat, la bandeja, la importación MCP y la aprobación de un run 2.3.
  Personalizar el agente de fondo también provocó un rechazo del lock.
- **Decisión.** Guiar la conversión del modelo en el error de `Eval.run/3`.
  Conservar las claves ausentes en el error de `Continuation.decide/4`,
  enlazar la migración e indicar cómo obtener una `ApprovalRequest`. Las
  skills enseñan el efecto de lectura, la aprobación local de tools
  importadas, las partes públicas de mensajes y la llamada de upgrade.
  Las recetas sitúan los controles de identidad de la bandeja y la
  renovación del lock donde se aplican.
- **Impacto.** Se amplía el texto de dos diagnósticos `ArgumentError`.
  [Changelog](../changelog.md#unreleased) ·
  [Migración](../guides/migration.md#approvals-and-continuation-administration)
- **Evidencia.** Las regresiones focales verifican los diagnósticos. El TAR
  sincroniza las ocho skills en ambos layouts y obtiene 5/5 en
  `run.py offline`. La segunda ronda mide el primer intento después de
  las correcciones.

### 2026-11-28 — Segunda ronda ciega desde el TAR (ola 43, Q6)

- **Método.** Se conservan los once enunciados y oráculos de la ronda 1.
  El nuevo oráculo Ollama sirve dos respuestas Chat Completions en
  loopback y verifica el despacho único de la tool, los argumentos, el
  retorno enviado al modelo y el texto final. Se puntúa una entrega por
  tarea desde sesiones nuevas de Codex CLI.
- **Evidencia.** Luna low pasa 10/12 y Sol medium 12/12. Ambos alcanzan el
  umbral de 10/12. Sobre las tareas comunes, Luna mejora de 6/11 a 10/11
  y Sol conserva 11/11. El control de ejemplos sincronizados pasa 5/5.
- **Seguimiento.** La guía de la bandeja ejecuta el filtro de autoconcesiones
  con un solicitante del dominio válido. La skill muestra
  `parameters_json_schema:` con un argumento requerido. El preflight compila y
  ejecuta con `cc` dentro del sandbox. Los dos casos de presupuesto de una
  diferida hija usan una tabla de prueba con Store SQL 7, que requiere el
  preflight de la tool antes de la pausa.
  [Marcador](../../test/support/skills_scorecard/README.md)

### 2026-11-27 — Aprobación durable de acciones Ash (ola 39, P7)

- **Problema.** El adaptador Ash de checkout exigía construir cada tool y
  declarar su revisión manualmente. Tampoco había verificación como paquete
  ni una vía de instalación de C7 en una aplicación Ash sin Phoenix.
- **Decisión.** El paquete candidato ofrece las acciones públicas de un
  dominio o una lista del host. Clasifica las lecturas y exige aprobación
  para las escrituras del lote. El instalador compone `exagent.upgrade`
  para el Repo AshPostgres. Ash autoriza con el actor y tenant del host.
  Una negativa antes de despachar se registra como `:tool_error`.
  Un fallo tras el despacho sigue siendo incierto.
- **Impacto.** Al adoptar `tools/2`, revisa las acciones, nombres y flags
  de aprobación y versiona las definiciones modificadas. Para una
  aprobación abierta conserva la definición que la originó.
  [Migración](../guides/migration.md#offer-ash-actions-with-durable-approval)
- **Evidencia.** El consumidor de ambos TARs instala la migración con Igniter
  y comprueba la autorización del actor, el despacho único tras reiniciar
  el BEAM y la clave persistida del efecto con PostgreSQL privado.

### 2026-11-27 — Generador de agente de fondo (ola 39, P5)

- **Problema.** Empezar una integración sin interfaz conversacional
  requería montar el worker, la política, los tests y la Eval a mano.
- **Decisión.** Igniter genera módulos del host bajo `Agents` y conserva
  sus ediciones. El worker usa `Jobs.Durable`, límites por run y
  permisos cerrados con revisión obligatoria en la escritura. El host
  puede conectar su cuenta Budget por tenant. `--no-durable` genera la
  definición y las pruebas locales.
- **Migración.** El esquema unificado conserva el nivel 1. La migración
  del host añade una tabla de recibos para la escritura de ejemplo.
  `:exagent_background_catalogs` registra workers en el lock existente
  y cada versión protegida conserva su huella.
  [Migración](../guides/migration.md#adopt-a-generated-background-agent)
- **Evidencia.** La prueba generada verifica el rechazo de un actor no
  autorizado, el reinicio tras la pausa, la caída tras confirmar el
  INSERT y una sola ejecución al conciliar y volver a entregar.
  `gen-live` ejecuta los casos en Phoenix y Mix con PostgreSQL y
  reproduce la cassette con Models.Test.

### 2026-11-27 — Pausas de hijos Frame3 (ola 39, P2)

- **Problema.** La aprobación del hijo ya llegaba a la bandeja raíz.
  El guard de deferral rechazaba cualquier diferida del hijo y la
  restauración proyectaba esos nodos como listos durante la pausa.
- **Decisión.** Usar el enlace Frame3 y el diario de efectos de la raíz
  para continuar el mismo hijo. El suministro y la respuesta MCP se
  ligan al cursor del nodo. Se mantienen el suelo de permisos, la
  reconciliación de intents inciertos y los recibos del CAS raíz.
- **Formato y migración.** La ruta pública candidata se deriva al leer.
  Los enlaces, la deferral v1 y el plan de ronda v2 ya pertenecen al
  nivel 1 del Store. El lector conserva los registros existentes.
  [Migración](../guides/migration.md#resolve-pauses-in-delegated-frame3-runs)
- **Evidencia.** Regresiones de bandeja, ruta de autorización, presupuesto
  y rondas MCP con edición y AG-UI sobre ETS y PostgreSQL. La prueba de
  caos mata al hijo tras su checkpoint, al BEAM del padre tras el
  suministro y a la tool hija con un intent abierto.

### 2026-11-27 — Correcciones de QA-w39

- **Frame3.** La vía rápida del hijo ligado omitía la admisión y
  podía avanzar tras revocar su delegación. El escritor vuelve a comparar
  el suelo actual, la aprobación y el enlace de argumentos y schema.
  Reusa los argumentos preparados y la decisión guardada sin ejecutar el
  hook de preparación. Una negativa con el hijo incompleto cierra el
  intento como `:execution_uncertain`, igual que antes de las pausas
  anidadas. El despertar usa la identidad del hijo leída del diario.
- **Ash.** Un changeset o input inválido antes de ejecutar llegaba a
  `:unknown`. Ahora aporta un `:tool_error` corregible y fijo. Un error
  devuelto por la ejecución de una escritura conserva su incertidumbre.
  C7 ata la revisión a la llamada y el host resuelve `deps` al reanudar.
  La identidad del ejecutor y la correspondencia entre el scope C7 y el
  tenant de Ash pertenecen al host.
- **Migración.** Desplegar juntos los owners y workers que comparten
  registros nivel 1 entre builds 3.0-dev. Las tools MCP con Tasks por la
  vía de entrada se aplazan automáticamente en un delegado durable.
  [Frame3](../guides/migration.md#resolve-pauses-in-delegated-frame3-runs) ·
  [Ash](../guides/migration.md#offer-ash-actions-with-durable-approval)
- **Evidencia.** Las regresiones comprueban la revocación con aprobación
  editada, el despertar con política específica del hijo y la validación
  de una escritura Ash aprobada. Las sondas de QA recorren también la
  revocación tras suministro y la conciliación sin repetir efectos.

### 2026-11-27 — Uso incierto y reanudación en AI SDK (QA-w36a)

- **Problema.** Las tools de Media y Embeddings descartaban el uso al
  perder la confirmación del proveedor. `resumeStream()` reconstruía el
  mensaje a partir del intento nuevo y perdía las tools anteriores.
- **Decisión.** Conservar el informe de uso en el retorno incierto de la
  tool. Reproducir el run retenido hasta el intento solicitado con
  `:resume_after`. Las pausas anteriores dejan el stream abierto.
  Se conservan sus tools y se reconstruyen las aprobaciones decididas.
- **Impacto.** Los lectores de uso pueden recibir subtotales parciales.
  El host usa el cursor previo a la admisión para reconstruir el mensaje
  y refresca la página cuando expira el prefijo.
  [Migración](../guides/migration.md#consume-the-candidate-chat-streams)
- **Evidencia.** HTTP local reproduce los 503 en voz, embeddings y rerank.
  El parser oficial `ai@7.0.183` comprueba dos pausas C7 y la conservación
  de identidad, argumentos, resultados y recuento de tools.

### 2026-11-27 — Arranque del chat durable en un comando (ola 38, P1)

- **Problema.** Una app Phoenix nueva requería configurar tres dependencias,
  ejecutar dos generadores y recordar el lock antes de pasar sus pruebas.
- **Decisión.** `mix igniter.install exagent --chat` usa el instalador
  existente, compone el instalador oficial de Oban y el generador Chat y
  encola `exagent.catalog.lock` después de aplicar los cambios. Se ejecuta
  `phx.new` en su propio proceso Mix. Con `igniter_new` 0.5.35, el
  wrapper `igniter.new --with phx.new --install` falla en la validación
  del entorno compilado de LiveView antes de invocar ExAgent.
  [Igniter](https://hex.pm/packages/igniter/0.9.0) · [Igniter New](https://hexdocs.pm/igniter_new/0.5.35/Mix.Tasks.Igniter.New.html)
- **Compilación.** Las tasks de ExAgent cambian de variante cuando Igniter
  entra o sale del grafo. El archive puede retirar su dependencia temporal
  al terminar. Mix recompila esas fuentes al detectar el cambio.
- **Autoridad.** El host aporta su scope o usa el actor local de desarrollo
  con el guard de producción. `--auth` exige un scope y `--no-auth` elige
  las rutas locales. Recovery recorre el espacio local o los propietarios
  de la tabla de conversaciones y conserva el autorizador del host.
- **Migración.** Las tasks separadas siguen disponibles. El instalador
  prepara migraciones Ecto reversibles, incluida ExAgent v1 con descenso
  a v0. La base se migra con `mix setup` o `mix ecto.migrate`.
  [Migración](../guides/migration.md#update-a-generated-phoenix-chat)
- **Criterio.** `bin/ttfa` mide desde `phx.new` hasta la aprobación por la
  LiveView, persistida y reanudada desde otro BEAM con Models.Test. El
  perfil `gen-live` aplica 300 s con caché caliente. `--cold` aplica 600 s.
  La sonda refresca la vista entre mostrar y enviar la tarjeta. LiveView
  conserva la solicitud original mientras el binding y las decisiones
  coincidan, para que una lectura nueva no invalide el formulario abierto.

### 2026-11-27 — Programas acotados de tools (ola 36)

- **Problema.** El plan consultaba el inventario ejecutable, que incluye
  descriptores ocultos por Search Bridge. Podía ejecutar pasos anteriores
  antes de que el bridge rechazara el siguiente. También conservaba
  todos los resultados previos hasta terminar, y los eventos de tool
  omitían su relación con el programa.
- **Alternativas evaluadas.** Anthropic ejecuta Python aislado, requiere
  que cada tool acepte el llamador programático y entrega solo el
  resultado final al modelo. Cloudflare ejecuta JavaScript aislado y
  registra una intención y un resultado por llamada para reproducir
  valores confirmados al aprobar. smolagents ejecuta acciones Python con
  un ejecutor seleccionable y usa el resultado en su bucle de agente.
  [Anthropic](https://platform.claude.com/docs/en/agents-and-tools/tool-use/programmatic-tool-calling) ·
  [Cloudflare](https://developers.cloudflare.com/agents/tools/codemode/how-it-works/) ·
  [smolagents](https://huggingface.co/docs/smolagents/main/reference/agents) ·
  [Ejecutores de smolagents](https://huggingface.co/docs/smolagents/main/tutorials/secure_code_execution)
- **Decisión.** Conservar como candidata la secuencia JSON de funciones
  explícitamente ofrecidas. Los bindings de datos permiten ahorrar rondas
  de modelo sin añadir un intérprete. El runtime reutiliza la admisión
  de cada tool, acota los resultados aún necesarios y correlaciona su
  ejecución con el programa. Las llamadas independientes con argumentos
  conocidos pueden seguir en tandas paralelas.
- **Frontera C7.** El Writer liga el intent y la aprobación al hash de
  una llamada de la respuesta confirmada. El reductor reconstruye la
  tanda a partir de esa respuesta. Los pasos del programa se crean
  dentro de la tool exclusiva y los acuses del ámbito viven en memoria.
  Un único intent para el contenedor perdería la identidad de los
  pasos, incluidos los resultados que alimentan escrituras. Admitir
  un programa requeriría un frame con plan, cursor, identidades por
  paso, argumentos ligados, acuses y restauración de valores aceptados.
  Se conserva el rechazo de admisión. La ruta durable usa una llamada
  ordinaria por efecto y concilia el resultado incierto antes de reanudar.
- **Impacto y migración.** Usar tools directas. Los valores de bindings
  futuros comparten el slot de retorno y pueden provocar el error
  `boundary: :tool_program`. El envelope v2 admite campos opcionales
  de correlación. [Migración](../guides/migration.md#set-tool-heap-thresholds-and-adopt-code-mode)
- **Evidencia.** Tests deterministas de permisos, aprobaciones, retención,
  aplazamientos y trazas. ETS y PostgreSQL inline y segmentado prueban el
  rechazo y la ruta durable con una escritura incierta. La reanudación
  tras la conciliación reutiliza los acuses de ambas llamadas.

### 2026-11-27 — Clasificador con Nx Serving local (ola 36)

- **Problema.** El adaptador público usaba `Nx.Serving` sin dependencia
  declarada ni pruebas contra un serving real.
- **Decisión.** Declarar Nx `~> 0.5 or ~> 1.0` opcional. Nx 0.5 introduce
  los destinos `{:local, name}` y `{:distributed, name}` que usa el
  adaptador. El host supervisa el serving y proyecta una etiqueta por
  llamada. `Classifier` aplica el mismo límite de tiempo y valida etiqueta,
  confianza y uso para cada adaptador.
- **Alternativas.** Una dependencia obligatoria incorporaría Nx a todo
  consumidor. Moverlo a una receta perdería el adaptador y su verificación.
- **Impacto y migración.** El uso del adaptador requiere declarar Nx. La
  ausencia falla al construirlo con un error que indica cómo instalarlo.
  [Migración](../guides/migration.md#adopt-decision-classifiers)
- **Evidencia.** `nx_serving_test.exs` ejecuta un modelo de tamaño mínimo
  con Nx 0.5.0 y 1.1.0. `without_nx.exs` compila el núcleo sin Nx y prueba
  el error de configuración. Bumblebee queda documentado como receta para
  el host.

### 2026-11-27 — Contratos candidatos de SSE y AI SDK (ola 36)

- **Problema.** SSE omitía las opciones del host por turno, las diferidas
  y la actividad. La solicitud de aprobación perdía sus identificadores.
  AI SDK omitía tools, aprobaciones y resúmenes. Su `reset-step` borra
  todas las partes del paso en el cliente oficial.
- **Decisión.** Las páginas recuperan borradores y actividad acotada al
  cursor del dueño. SSE publica controles por ID. AI SDK aísla el texto
  provisional y proyecta tools, revisiones y errores tipados. La
  reconstrucción de una decisión crea antes la invocación y la solicitud
  que el parser exige.
- **Alternativa.** AG-UI cubre el cliente de ese estándar con un intento
  e interrupts. El feed SSE de conversación y el cliente `useChat`
  necesitan sus propios formatos y fronteras de reanudación.
- **Impacto.** Los dos contratos siguen siendo candidatos. Los snapshots
  y las partes SDK incorporan campos y tipos. El host conserva la
  autoridad de C7 y la confirmación de sus efectos.
  [Migración](../guides/migration.md#consume-the-candidate-chat-streams)
- **Evidencia.** Regresiones con ETS y PostgreSQL reabren el dueño,
  restauran la bandeja y leen borradores antes del terminal. El
  cliente oficial `ai@7.0.183` procesa once secuencias, con replay,
  tools simultáneas, guardas y decisiones C7.

### 2026-11-27 — Peticiones Media supervisadas y cooldown de operaciones buffered (ola 36)

- **Problema.** Un plazo finito dentro de ReqLLM podía dejar una task de Media
  activa al abortar la tool. Media omitía la cuota heredada y podía tratar
  un `API.Response` 5xx como un fallo confirmado. Los 429 de Media y
  Embeddings carecían de cooldown.
- **Decisión.** Compartir la petición supervisada, la admisión y la
  clasificación de errores entre ambas APIs. Tomar el hint de 429 en el
  paso público de respuesta de Req y liquidarlo junto con la cuota. Media
  usa Telemetry y spans cliente con unidades y coste cualificados. La
  supervisión conserva el estado incierto cuando el proveedor pudo aceptar
  el envío.
- **Alternativas.** Un mapa tipado expresa las dos formas de una imagen,
  bytes o URL, y mantiene los campos que el host ya usa. Un struct por
  ítem requería que el host dependiera de otra identidad pública.
- **Impacto.** La configuración de cuota del run tiene precedencia en
  tools. Los 5xx ambiguos requieren reconciliación. Los ítems de
  `Media.Images` son mapas con el tipo `Media.Images.image()`.
  Las cuatro estructuras de resultado conservan su identidad y la forma
  JSON de los artefactos sigue en la versión 1.
- **Evidencia.** Regresiones de aborto, cuota heredada, 429 con y sin hint,
  C7 incierto en 5xx y transporte, y spans sin contenido. La guía ejecuta las
  tres tools sobre fixtures usando `Models.Test`.
  G3 obtuvo un PNG 1024 × 1024 y una transcripción de 1,57 s de OpenAI.
  La cualificación queda parcial por el cotejo de frase del arnés y el
  coste de imagen desconocido.
  [Migración](../guides/migration.md#update-media-calls-from-earlier-30-candidates)

### 2026-11-27 — Estabilidad del bloque operativo (ola 36, U5)

- **Problema.** El chat generado ya garantizaba en 3.x varias llamadas
  candidatas. Operar el mismo sistema también exige poder recuperar y
  conciliar C7, administrar el gasto, borrar sujetos y exportar trazas.
- **Decisión.** Aplicar SemVer estable a los puntos de entrada cualificados
  de §3 y mantener las extensiones candidatas en sus metadatos de campo,
  opción, tipo o variante. Los almacenes de los structs opacos quedan fuera
  del manifiesto.
- **Impacto y migración.** Reutilizar referencias, cuentas y recibos.
  `Chat.Reader.admission/5` verifica el ID de solicitud del recibo y responde
  `:idempotency_conflict` ante una discrepancia. `Chat.InputForm.responses/3`
  devuelve `:invalid_mcp_input` cuando recibe una proyección malformada.
  La prueba de las plantillas conserva las dos llamadas de regeneración
  candidatas. [Migración](../guides/migration.md#use-the-stable-operational-apis)

| Contrato promovido | Adopción y calificación del backend |
|---|---|
| `Observability.OpenTelemetry` | `ADOPTION-w24` observó spans de intento y enlaces C7 en la app de dos nodos. Collector oficial 0.162.0 recibió spans con privacidad por defecto y probó fallos OTLP en `OTELCOL-REAL-w17` y en la calificación del perfil GenAI v0.1.0 de la ola 25. Langfuse y Opik tienen aceptación para los perfiles históricos de la [etapa 2.x](../archive/2026-v2-development/design-history.md). |
| `Catalog` | `ADOPTION-w32` desplegó el candado y las definiciones exactas para varios tenants. `REPORT-catalog28-w28` y `REPORT-catalog29-w29` verificaron versiones, entrega de Oban y una ejecución por aprobación en PostgreSQL 17.4. |
| `Chat` y `Chat.Reader` | `ADOPTION-w32` y `ADOPTION-w34` usaron el chat Phoenix generado con Oban y PostgreSQL 17.4. F1.4 ejercitó el chat generado con proveedores reales. La regresión en `101382b` cubre el terminal tras restaurar una página activa. [Calificación F1.4](../development/roadmap.md#estado) |
| `Chat.InputForm` | `ADOPTION-w32` y `ADOPTION-w34` acreditan el consumidor LiveView generado. En esa aplicación de referencia, `REPORT-pauses30-w30` probó por separado la proyección revisada, su veto y la entrega de la respuesta por Oban con PostgreSQL 17.4. |
| `Guardrail` | `ADOPTION-w18` restauró la política C7 en PostgreSQL 17.4 y conservó el efecto confirmado tras un veto. `ADOPTION-w26` ejercitó la ventana de stream. `REPORT-g3w28-w28` verificó entrega y veto con Luna SSE. |
| `Continuation.DeferredCall` | `ADOPTION-w32` leyó la espera en la app y reanudó después de parar al dueño. `REPORT-pauses30-w30` verificó el formulario con Oban y PostgreSQL 17.4. Las pruebas de deferrals y borrado ejercitan la conciliación y retención de la llamada externa. |
| `Continuation.Recovery` y `Continuation.Recovery.Policy` | `ADOPTION-w26` y `ADOPTION-w28` ensayaron recuperación y reentrega desde otra réplica. `REPORT-recovery27-w27` verificó políticas, autorización y pérdida de nodo con Lifeline y PostgreSQL 17.4 inline y segmentado. `REPORT-g3w28-w28` probó la pérdida del dueño tras el envío HTTPS, con un solo despacho. |
| `Continuation.adopt/4` y `Continuation.census/2` | `ADOPTION-w28` reprodujo el problema al retirar una versión con trabajo guardado. `REPORT-catalog28-w28` probó la adopción autorizada en el chat generado con PostgreSQL y el censo sobre 2.000 cabeceras. `REPORT-catalog28merge-w28` repitió la matriz PostgreSQL 17.4 con caos de tres nodos. |
| `Continuation.reconcile_tool/4` | `ADOPTION-w26` ensayó la escritura no confirmada en el host de soporte. `REPORT-adoptfix26-w27` corrigió el enlace del reconciliador y la matriz de `REPORT-recovery27-w27` comprobó el resultado conciliado y el wake en PostgreSQL 17.4. |
| `UsageLimits.Budget`, `Budget.Adapter`, `Budget.ETS` y `Budget.Postgres` | `ADOPTION-w32` y `ADOPTION-w34` usaron el mismo contrato de adaptador y saldo por tenant con PostgreSQL 17.4. `REPORT-budget31-w31` verifica también el propietario ETS y sus recibos. `REPORT-g3w28-w28` cotejó la liquidación del adaptador SQL con el coste informado por OpenRouter. |
| `Retention.erase/3` e `inventory/2` | `ADOPTION-w32` inventarió y borró una familia en PostgreSQL 17.4. `ADOPTION-w34` comprobó también la baja de seguimientos. `REPORT-erase30-w30` probó la matriz inline y segmentada, el cerco desde otra réplica y el borrado durante una petición real de Haiku con Files API. |

### 2026-11-27 — Backfill de diarios 2.x y censo (ola 38, QA-w36b)

La migración unificada v1 deja las proyecciones de los diarios C7 de 2.x
pendientes de reconstrucción. `mix exagent.upgrade` recuerda el backfill y
su verificación por tabla tras el commit de la DDL. El backfill existente
acota las lecturas y bloquea una raíz por vez fuera de la transacción DDL.
[Migración](../guides/migration.md#postgresql-continuation-run-headers)

`Continuation.census/2` conserva el campo estable `:unclassified` para
resúmenes sin referencias de versión aceptados por el contrato de Store.
Doctor indica que el Store debe incluir esas referencias. Si falta la
cabecera entera, Doctor pide reconstruirla. Un Store de prueba que
delegó en ETS y entregó resúmenes ejercitó el censo y Doctor.

En PostgreSQL 17.4, una sonda con tres diarios producidos por el reductor y
el codec de 2.3.0 pasó el diagnóstico de esquema antes del backfill.
Recovery visitó cero candidatos antes y tres después. Recuperó un claim
vencido, dejó una escritura incierta bajo revisión y entregó una revisión
lista al callback. El backfill conservó bytes y timestamps de las raíces.

### 2026-11-27 — Formatos iniciales de 3.0 (ola 36, U4)

- **Problema.** Las versiones intermedias de desarrollo hacían permanentes
  varios pasos de DDL y lectores de formatos sin publicación en Hex. Se
  comprobó la presencia de los codecs y del DDL de los adaptadores en
  `v2.2.0`–`v2.2.4` y `v2.3.0` antes de decidir qué lectores retirar.
- **Decisión.** El esquema unificado v1 instala el conjunto completo. La
  instalación y el upgrade desde 2.x generan pins v1/0. Informe JSON,
  cassette, cabecera C7, marca de expiración de admisión y aviso de Job
  empiezan en v1. Los permisos por argumento usan v2 para globs y
  comparadores. El Store empieza en nivel 1 y conserva la vía de avance
  explícito para futuras versiones. La alternativa de mantener lectores y
  pasos intermedios multiplicaría los formatos exigidos a cada lector 3.x.
- **Migración.** Conservar las tablas y migraciones de 2.x. Siguen legibles
  los snapshots publicados, los registros C7 con Frame3, Frame10 y Frame11,
  las aprobaciones v1 y la política de reglas por nombre. Recrear los
  esquemas 3.0-dev, actualizar los pins y volver a generar los informes y
  cassettes de desarrollo.
  [Guía](../guides/migration.md#upgrade-postgresql-and-roll-out-a-store-format-level)
- **Evidencia.** En PostgreSQL 17.4 pasan 359 casos focales con el DDL
  de 2.2.x, datos publicados de 2.3.0 y la repetición del helper de Store.
  La CLI verifica instalación, upgrade y rollback a 0. Las pruebas
  comprueban el esquema completo, las guardas de rollback y el rechazo de
  los formatos intermedios.

### 2026-11-27 — Cuaderno de aprobación con caída del propietario (P8, ola 37)

- **Decisión.** Ampliar el cuaderno existente con un Server que se mata
  después de guardar la aprobación, una salida validada por esquema y un
  Budget ETS. El modelo programado fija los datos de uso y coste. La celda
  OpenAI se activa a mano y usa el códec de ReqLLM.
- **Distribución.** El compañero candidato `kino_exagent` tiene un perfil
  Hex con dependencia de ExAgent 3.0. La comprobación de CI ejecuta las
  celdas del TAR del núcleo e instala ambos paquetes desde sus TARs
  desempaquetados. ETS conserva el estado durante la caída del Server
  dentro de la VM.

### 2026-11-27 — Bifurcación y captura desde el inspector (ola 39, P3)

- **Decisión.** La página liga las acciones de una línea temporal guardada
  al Store resuelto, el turno y la revisión. La autorización del host
  identifica la conversación de origen y, al bifurcar, el ID de destino.
  Se usa `Conversations.fork/3` para guardar la rama sin arrancar un run.
  Los snapshots con retornos desconocidos solo ofrecen cortes previos.
  La captura usa el diagnóstico de la revisión autorizada, con el agente
  de prueba, el destino y el redactor que aporta el host.
- **Impacto y migración.** La opción candidata `:inspector_actions` es
  optativa y el historial conserva `content: false` por defecto.
  [Configuración](../guides/migration.md#enable-the-run-inspector)
- **Evidencia.** LiveViewTest compara los bytes de origen en ETS y
  PostgreSQL y carga la captura redactada en Eval. Incluye revocación,
  cambio de Store o run, estados inciertos y fallo de redacción. El
  consumidor aislado ejecuta la misma prueba desde ambos TARs.

### 2026-11-27 — Inspector de runs en LiveDashboard (ola 37, P3)

- **Problema.** La cabecera C7 acredita estado y revisión. Las lecturas de
  efectos y pendientes no traían el actor de una decisión cerrada ni el uso
  por intento. El censo agrega por configuración y estado.
- **Decisión.** `Continuation.get/3` añade la opción candidata `:timeline`.
  Proyecta los datos de la revisión leída sin acoplar al consumidor al
  cuerpo de diagnóstico. El dashboard abre la proyección bajo demanda desde
  el inventario autorizado. Lee el historial de los dueños con
  `Chat.Reader` y el de conversaciones guardadas mediante Store.
- **Impacto y migración.** Activar `inspector: true` en la configuración de
  la página. La autorización se repite al abrir y refrescar. La opción
  `:content` requiere un redactor para mostrar el historial. La
  reconciliación se muestra a nivel de run cuando el recibo no identifica el
  efecto. [Migración](../guides/migration.md#enable-the-run-inspector)
- **Evidencia.** LiveViewTest sobre ETS y PostgreSQL con un hijo, uso
  desconocido, aprobación y reconciliación después de parar el dueño.
  Negativos de marcadores, revocación y cambio de run. Prueba de consumo
  de ambos TARs en una aplicación Phoenix aislada.

### 2026-11-27 — Captura de incidentes de C7 para CI (ola 37, propuesta 6)

- **Problema.** El caso de regresión omitía el arnés, las decisiones de revisión
  y los sustitutos necesarios para grabar una cassette.
- **Decisión.** Leer una revisión C7 autorizada, ligar cada respuesta y retorno
  al diario, aplicar un redactor obligatorio y grabar el arnés con TestModel.
  Registrar en el caso la secuencia de revisión, sustitutos y uso cualificado.
  Publicar ambos archivos en un solo directorio para que la suite los descubra juntos.
- **Alternativas.** Copiar el historial sin pasar por el agente de prueba
  perdería la identidad de las peticiones y las comprobaciones del host.
- **Impacto y migración.** API y tarea candidatas. El host añade un callback
  opcional a su suite y revisa el par de archivos generado. Se usan los
  formatos de `Eval.Case` y `Fixture` vigentes.
  [Receta](../guides/testing.md#capture-a-persisted-turn-for-ci)
- **Evidencia.** ETS y PostgreSQL ejercitan tool, revisión, captura, replay
  verde y regresión roja con la misma cassette.

### 2026-11-27 — Reversión generada y validación de configuración (ola 35)

- **Problema.** La reversión generada desde 2.3.0 dejaba el ledger en v3.
  Los layouts actuales aceptaban la tabla de seguimientos. El diagnóstico
  de reglas URL omitía IDNA y Maintenance devolvía un error fuera de K1.
- **Decisión.** El instalador fija el destino de reversión desde las
  migraciones con versiones literales del Repo. El layout v4 reserva
  `exagent_follow_ups`. La regla URL identifica la dependencia ausente al
  construirse y Maintenance valida con `Options` antes de arrancar.
- **Alternativas.** Consultar el ledger de una base durante la generación
  ligaría un archivo reproducible a esa base. Reservar el nombre desde v1
  impediría reproducir layouts anteriores a los seguimientos.
- **Impacto y migración.** Una subida desde 2.3.0 fija `down(version: 0)`.
  Los hosts que usan la tabla reservada en v1–v3 conservan sus migraciones
  y requieren otro nombre para v4. Maintenance sigue siendo candidata.
  Admite un `:name` local y lanza `ArgumentError` con opciones inválidas.
  [Migración](../guides/migration.md#upgrade-postgresql-and-roll-out-a-store-format-level)
- **Evidencia.** PostgreSQL 17.4 revierte el archivo generado y conserva
  las filas de Store y Memory de 2.3.0. Las pruebas de Igniter comprueban
  los pines v2 y v3 y el nombre reservado. Un BEAM sin IDNA comprueba el
  diagnóstico. Las pruebas OTP cubren arranque, rechazo y registros locales.

### 2026-11-27 — Comprobación de release y candidatas (G4)

- **Problema.** El gate se detenía en el primer error y no comprobaba las
  notas, los requisitos de los compañeros ni los archivos dentro del TAR.
- **Decisión.** `--prepare` reúne los diagnósticos de documentación,
  proyectos Mix y paquete. Los compañeros conservan su versionado y
  comprueban su propio changelog. Mix valida la dependencia del núcleo
  para el checkout y el perfil Hex del dashboard. El gate inspecciona el
  TAR recién construido y devuelve los miembros excluidos por nombre.
- **Impacto.** El chequeo local requiere Elixir y Hex. El workflow conserva
  ese TAR y admite tags `-rc.N` con el flag de candidata. Los previews y las
  candidatas verifican los artefactos. La publicación automática sigue
  reservada a los eventos de release estable.
  [Procedimiento de publicación](../development/releasing.md#lanzar-la-versión-oficial)
- **Evidencia.** El fixture de `101382b` verifica la lista completa de
  bloqueos y un segundo chequeo con metadatos y empaquetado simulados.

### 2026-11-27 — División interna de Server (ola 35, U7)

- Las 70 cláusulas de llamada del dueño y sus operaciones ocupaban 4.262
  líneas en un archivo. Cada grupo de operaciones queda junto a sus
  validaciones y transiciones, ejecutadas en el mismo dueño.
- Los callbacks conservan la precedencia de las lecturas, los controles y
  la barrera de mutación. Un reintento con clave sigue comprobando el recibo
  antes de la barrera y la cancelación C7 pasa por el mismo CAS.
- La API y el formato de Store nivel 1 siguen vigentes. La comprobación
  regenera el manifiesto y ejercita los contratos existentes de Server, el
  Store PostgreSQL y el caos de clúster.

### 2026-11-27 — División interna de Writer y MCP.Client (ola 36, U7)

- Los dos GenServers conservan las cláusulas que arbitran los mensajes y
  ejecutan cada operación en el proceso dueño original. El Writer mantiene
  la precedencia de las consultas, la barrera de checkpoint y el enrutado
  por versión de frame. El cliente mantiene las barreras de sesión y de
  catálogo junto a los monitores de cada petición.
- La verificación focal regenera el manifiesto y ejecuta las pruebas
  existentes de continuación, MCP y PostgreSQL. El cierre en `main` incluye
  la suite particionada y el caos de clúster.

### 2026-11-27 — División interna de Transition y Frame (ola 38, U7)

- `Transition` conserva el orden de recibo, revisión, reducción, verificación
  y codificación. Los reductores de la bandeja Frame3 quedan junto a la
  pausa, la decisión y el suministro de resultados o input.
- `Frame` despacha la gramática por versión. Las comprobaciones del enlace
  del hijo y de su cursor son reutilizables desde la restauración. El
  certificado estructural de Frame10/11 sigue comprobando el árbol completo.
- La unidad cubre el refactor. La propagación de diferidas e input en
  delegados Frame3 se aborda en P2 sobre el recorrido de aprobación
  delegada que ya existe.

### 2026-11-27 — Correcciones de QA-w34a

- **Página de Chat.** Una página sin borrador tomada durante un run perdía
  su ID y el terminal dejaba la vista en `:running`. Todas las páginas
  `:chat` incluyen el ID del run activo. El reductor puede así correlacionar
  eventos de hijos y terminales. Inferir el ID al recibir un terminal
  dejaría sin identidad el replay previo al cierre. Con
  `include_draft: true` también se recuperan los borradores elegibles.
- **Actividad delegada.** El ID por intento dejaba un mensaje pausado
  y otro completado para el mismo hijo de C7. El reemplazo de AG-UI
  requiere un `messageId` común. Este campo candidato pasa de
  `<wireRunId>:child:<childRunId>` a `exagent:child:` seguido del ID del
  hijo codificado en Base64url sin relleno. Cada intento que observa al
  hijo empieza su actividad con un snapshot reemplazable. Los
  clientes que guardaron IDs por intento pueden recalcularlos a partir
  de `content.runId` y conservar la actividad más reciente de cada hijo.
  C7 recupera el ID del hijo del diario de nivel 1 al reanudar.
  [Migración](../guides/migration.md#render-ag-ui-activity-and-summaries)
- **Evidencia.** Regresiones del terminal exitoso y fallido con ambas
  variantes de página, y de la pausa y reanudación del hijo entre dos
  intentos AG-UI con un único efecto aprobado.

### 2026-11-27 — Adopción del chat durable (ola 34)

- El ensayo ADOPTION-w34 encontró actividad delegada ausente en Frame3,
  un constructor que rechazaba `agent(nil)`, una página de Chat que
  requería metadatos de borrador y seguimientos borrados sin IDs en el
  recibo. Las recetas muestran el descriptor, su entrada de catálogo,
  la entrega autorizada y la reconstrucción del chat.
- El ciclo candidato de los delegados se proyecta desde la ejecución
  observada con `child_events: :all`. Los resultados confirmados se
  recuperan del diario. Los lectores y escritores usan el formato 1
  existente. La construcción de tools conserva la huella y el callable
  comprueba el ámbito antes de acceder al Store.
- La barrera de borrado recoge los IDs realmente eliminados en ETS y
  PostgreSQL. El recibo candidato refleja esa confirmación incluso cuando
  el diario queda retenido. Las regresiones cubren reanudación, proyección
  AG-UI y borrado por sujeto en ambos Stores.
  [Migración](../guides/migration.md#render-ag-ui-activity-and-summaries) ·
  [Recibo](../guides/migration.md#erase-a-conversation-by-subject)

### 2026-11-27 — Correcciones de QA-w33a

- **Seguimientos.** QA reprodujo un ciclo a través de un Job y un
  seguimiento consumido que quedaba reclamado al agotar el Budget. Se
  exige `:allow_chaining` desde cualquier aviso de Job. El origen se lee
  del historial del turno, lo que evita guardar la genealogía de cada Job.
  C7 usa el cierre de turno fallido cuando faltó Budget y preserva los
  casos con efectos inciertos para recuperación explícita. La regresión
  comprueba ETS, PostgreSQL y el abandono dirigido de un modelo fallido.
- **Búsqueda y Eval.** Bridge aplica la selección de las capabilities
  antes de proyectar la lista fija. El reintento autorizado usa los
  descriptores y el orden del intent. La puerta explícita de pass^k evita
  el umbral implícito de 1,0. Las regresiones comparan ambos modos de
  búsqueda y verifican los códigos 0, 1 y 2 de Eval.
- **AG-UI.** Un guardrail de stream activa la misma protección de salida
  que un guardrail final. Un turno con solo stream publica texto revisado
  y omite los resúmenes. Las guías recogen los cambios de uso.
  [Migración](../guides/migration.md#render-ag-ui-activity-and-summaries)

### 2026-11-27 — Búsqueda de tools con declaraciones fijas (ola 33, propuesta 1)

- Cada hallazgo del modo de carga cambia las declaraciones enviadas. En
  modelos con razonamiento ligado al prefijo, ReqLLM retira los bloques
  afectados y una búsqueda puede perder la caché.
- `Tool.Search.new/1` añade el modo candidato `:bridge`. El modo `:load`
  sigue siendo el predeterminado. `describe_tool` expone el esquema
  seleccionado y `call_tool` resuelve la llamada antes del despacho.
- El historial guarda la identidad efectiva con un marcador del puente en
  los metadatos JSON de `ToolCall`. La petición reconstruye la llamada y su
  resultado por ID. Las aprobaciones y las diferidas se ligan al contrato
  de la tool interna. El intent de modelo conserva el array ordenado de
  nombres ofrecidos para el reintento autorizado. La extensión es aditiva
  en el nivel 1 del formato de Store.
- La prueba con Messages en loopback compara los bytes del array, conserva
  el thinking adaptativo firmado y reanuda una aprobación con un solo
  efecto. [Guía](../guides/tools-and-output.md#keep-tool-declarations-fixed-with-bridge-mode)

### 2026-11-27 — Fiabilidad, argumentos y simulación en Eval (ola 33)

- **Problema.** El resumen global de repeticiones no muestra cada caso.
  Contar llamadas no mide la calidad de sus argumentos. Un guion fijo
  tampoco adapta la pregunta siguiente a la respuesta.
- **Decisión.** Publicar pass@k y pass^k por caso y su media para `k`
  con intentos en todos los casos. El umbral usa el mayor `k` común.
  Las llamadas se emparejan por nombre y ocurrencia. Cada argumento es
  una observación con crédito exacto, normalizado o cero. El simulador usa
  el loop de agente sin tools y comparte cassette con el target mediante etiquetas.
- **Alternativas.** Una tasa simple oculta fallos intermitentes. Un juez
  para argumentos añadiría coste y variación a un cotejo determinista.
- **Impacto y migración.** Todo lo añadido es candidato. Report v4 lleva
  fiabilidad y contabilidad del usuario simulado. Los informes v1–v3
  siguen legibles. Cassettes y esquema SQL conservan su versión.
  [Migración](../guides/migration.md#read-reliability-and-simulated-turns-in-eval-reports)
- **Evidencia.** Las regresiones cubren distintos números de intentos,
  crédito por campo, topes, reproducción con TestModel y rechazo del
  umbral sobre proveedores en CI. Una ejecución Haiku 5.5 con target
  TestModel grabó dos peticiones y reprodujo los mismos intercambios
  y uso con el despacho vivo bloqueado. Coste estimado de 0,0000589 USD
  a tarifa publicada.

### 2026-11-27 — Seguimientos programados (ola 33, propuesta 3)

ADOPTION-w32 F2 constató que un temporizador C7 deja la conversación a la
espera del resultado del turno. La API candidata programa un Job separado en
el Store de la conversación. La receta con una cola del host conserva su
utilidad para aplicaciones que administran su propia programación. Usar
el mismo Store permite confirmar el inicio C7 y consumir el Job en una
escritura, así como borrarlo con su sujeto. La autoridad de entrega es
explícita y los intentos resueltos se deduplican por referencia.
[Migración](../guides/migration.md#enable-scheduled-follow-ups)

Las pruebas en ETS y PostgreSQL cubren un dueño restaurado, dos entregas
concurrentes, envíos durante el seguimiento, Budget, límites, borrado y
cancelación. `follow_ups_test.exs` usa un modelo local.

### 2026-11-27 — Pruebas del host y ejemplos del TAR (ola 35)

- **Problema.** La plantilla de 1.399 líneas copiaba regresiones del framework a cada host y garantizaba llamadas candidatas usadas solo por esas pruebas. Hex incluía todo `examples/`, con scripts de auditoría y dos recetas históricas.
- **Decisión.** Emitir pruebas de creación, envío, streaming, aprobación tras reiniciar al dueño, aislamiento por usuario y Doctor. `gen-live` ejecuta las regresiones originales contra las dos variantes que genera desde el paquete. Hex enumera las recetas y comprueba su inventario al construir el TAR.
- **Alternativas.** Mantener las regresiones en cada host amplía su código y el compromiso 3.x. Excluir archivos por patrón deja que un script interno nuevo entre por defecto.
- **Impacto y migración.** Se retiran de la garantía del generador nueve llamadas de Classifier, Guardrail, Continuation, Recovery y Retention. Conservan el nivel candidato. Las aplicaciones conservan las pruebas que hayan adaptado. Los consumidores de las recetas retiradas consultan la [migración](../guides/migration.md#update-a-generated-phoenix-chat).
- **Evidencia.** Las dos goldens de chat quedan por debajo de 350 líneas y sus llamadas coinciden con las 16 entradas del contrato. El consumidor Phoenix comprueba la entrega normal y las regresiones con PostgreSQL privado. El gate de contenidos rechaza el TAR anterior y exige las recetas vigentes. El arnés ejecuta las recetas de búsqueda externa y fallback de streaming con el aviso de fallo fijo y el uso parcial comprobado.

### 2026-11-27 — Estabilidad de la migración y del código generado (ola 33)

- **Problema.** El instalador escribe migraciones de host que se reproducen
  desde cero y el generador deja llamadas a APIs candidatas en código que
  mantiene la aplicación. Ambos dependen de contratos que deben perdurar
  tras publicar 3.0.
- **Decisión.** `Migration.up/1`, `down/1`, `current_version/0` y
  `migrated_version/1` son estables. La secuencia solo crece por adición.
  Una versión publicada conserva su DDL de subida y bajada. Las llamadas
  emitidas por las plantillas de 3.0 siguen funcionando en 3.x hasta un
  ciclo de deprecación o una reescritura mediante `mix exagent.upgrade`.
- **Alternativas.** Dejar candidata la migración obliga a cambiar archivos
  que el host reproduce al instalar. Estabilizar todas las APIs de Chat,
  catálogo y ramas sería más amplio que garantizar las llamadas emitidas.
- **Impacto y migración.** Los instaladores de Store y Memory de 2.x
  conservan el replay. Los helpers SQL autónomos documentados se
  deprecan hasta su retirada en 4.0. El primer esquema de Budget queda
  interno. Las tuplas conservan la numeración SQL de Store y Doctor indica
  también la versión unificada. En 3.0 el catálogo verifica el descriptor
  v2 y acepta referencias explícitas de 2.x. Los bindings y las huellas
  retirados se escribieron solo en candidatas posteriores a `v2.3.0`. El diseño
  detallado se consulta en el repositorio. [Migración](../guides/migration.md#upgrade-postgresql-and-roll-out-a-store-format-level)
- **Evidencia.** `migration_test.exs` reproduce el esquema de Store y
  Memory de 2.3.0 y las subidas unificadas desde v1 y v2 con PostgreSQL.
  `exagent_install_test.exs` coteja las goldens con el manifiesto y
  `exagent_catalog_lock_test.exs` comprueba el rechazo de la huella anterior.

### 2026-11-27 — Correcciones de QA-w32a

SQL Sandbox conserva locks de cuenta entre escrituras. El pool de propiedad
de Ecto omite la admisión local para que el dueño pueda operar mientras
otros esperan en PostgreSQL. Ante una transacción explícita de su Repo,
Budget comprueba al llamador antes de despachar la escritura a otra tarea
para conservar el acuse de commit. Un pool ordinario conserva las
cotas por cuenta y pool para llamadores sin checkout previo.

El diagnóstico del lock recorre los argumentos anidados y usa mensajes
explícitos acotados de tipos conocidos. La opción `:connect_on_start`
exige un pin solo si vale `true`. Recovery usa el recibo del vencimiento
para entregar otra vez la revisión lista con autorización `:resume`.
El CAS del claim y la unicidad de Oban delimitan la entrega duplicada.
La LiveView muestra primero la aprobación o el input de una bandeja mixta.
El [roadmap](../development/roadmap.md) recoge las regresiones.

### 2026-11-27 — Adopción de MCP, presupuesto y continuaciones (ola 32)

El ensayo de adopción encontró un error de callback enmascarado por el
mensaje de configuración del lock. La tarea candidata distingue validación
del objetivo, retorno inválido y excepción. Muestra el tipo y el mensaje
sin expandir argumentos ni traza. Para iterar antes del primer despliegue
basta borrar un lock de borrador. El refresco normal conserva las versiones
protegidas.

`:connect_on_start` verifica una conexión MCP fijada durante cada arranque
supervisado. La misma configuración fijada reproduce la definición sin
transporte para la tarea del lock. TestModel liquida cada estimación
completa declarada en `:usage` o en la respuesta explícita.

El barrido de un temporizador confirma una mutación y puede iniciar una
entrega. `:applied` cuenta el CAS nuevo. `:woken`, `:left` y `:rejected`
cuentan el desenlace de la entrega cuando se intenta. Actualiza dashboards
que sumaban los contadores como categorías excluyentes. El replay sigue
contando solo como `:replayed`.

`deftool/3` añade los controles candidatos `:effect` y `:requires_deferral`.
Para texto se indica el valor explícito `:text`. El patrón de permisos
por importe usa un enum con validación contra el umbral en la tool.
Los comparadores numéricos quedan para 3.x. Las regresiones cubren bloqueo
de versiones, inicio MCP y deriva, coste estimado, control de despacho y
el CAS de timer y su entrega en ETS y PostgreSQL. Se conserva el formato 1.
[Migración](../guides/migration.md#update-adoption-checks-and-fixtures)

### 2026-11-27 — Instalación y chat Phoenix nuevos (ADOPTION-w32)

La instalación generaba una referencia sin compilar, un rollback parcial
y código para versiones de chat nunca desplegadas. La secuencia omitía
el lock y la recuperación de temporizadores fallaba con el dueño parado.
Se mueve la llamada de input a la LiveView y se inicia el catálogo con un
binding. El lock se genera con la tarea existente sobre el host compilado.
Las actualizaciones conservan su catálogo y migración. Doctor abre el Repo
configurado para los dos chequeos SQL. La autoridad del sistema añade
`:wake_timer` dentro del ámbito validado. La vista presenta la pausa y el
plazo, con estados explícitos para la cola preexistente.
El consumidor Phoenix y los goldens comprueban la instalación. Las pruebas
de chat ejercitan el barrido y Oban. La regresión de catálogo retoma las
dos referencias heredadas y el perfil gen-live conserva las sondas de timeout.

### 2026-11-27 — Correcciones de QA-w31a

AG-UI verificaba toda la bandeja y exigía una respuesta hasta para los timers.
Ahora valida toda la bandeja y exige exactamente las respuestas que el
cliente puede enviar. Recovery y las señales del host cierran los otros
elementos por sus operaciones C7 autorizadas.

La regeneración comprueba el gestor de destino antes de crear la rama.
Una negativa confirmada permite descartar un snapshot inicial por generación
si la familia conserva otra copia de sus referencias. Se puede liberar ese
cupo explícitamente. La operación sella el ID descartado y el resto de la
familia sigue accesible. La UI identifica el agotamiento de las 64 plazas.
Un prefijo asentado sin C7 puede copiar la evidencia `:unknown` de un turno
anterior. La bifurcación conserva esa evidencia histórica y los cercos C7
de efectos abiertos.

Los timers requieren una declaración de tool diferible. PostgreSQL comprueba
el índice SQL 7 antes del despacho y antes de publicar un timer abierto.
`Migration.down/1` rechaza retirar el índice mientras haya esperas.
La comprobación de Doctor y los avisos del barrido detectan un índice
ausente con timers abiertos. La bajada a v1 requiere sustituir primero el
escritor Budget de 3.0. Se documentan ambos órdenes de las opciones del
timer y el error para una respuesta de formulario aplicada a una espera.

`:command` rechaza espacios y separadores ambiguos en cadenas y argv.
La guía alinea la invocación con el argv validado. Estas correcciones usan
el formato 1 y los esquemas existentes. Las regresiones cubren los cuatro
límites de autorización, retención, esquema y argumentos con un modelo
determinista y PostgreSQL privado.
[Migración](../guides/migration.md#apply-the-wave-31-qa-fixes)

### 2026-11-27 — Cierre de la ventana 3.0

El mismo catálogo requería claves distintas en el Server, operaciones de
efecto y Jobs. La validación de una edición en el Server pedía la tool antes
de consultar su catálogo. El chat generado omitía la referencia guardada
al fallar una búsqueda sin catálogo. La opción reservada de velocidad se
publicaba en el manifiesto aunque el encoder stock no podía enviarla.

`:catalog` identifica el valor de catálogo en opciones de arranque, decisión,
Judge, efectos de modelo y el macro de Jobs. La resolución explícita de la
hoja usa `:agent` y `:continuation`. Resume recibe el catálogo como argumento
y el worker puede implementarlo mediante `definition/1`. Conservar alias
habría mantenido varias formas de proporcionar el mismo valor. La edición
usa la tool de la definición guardada y el chat incluye la referencia en
el error de búsqueda.

El validador normal rechaza la opción reservada de velocidad. Las páginas
de recibos comparten la forma `:items` y `:cursor` de las otras lecturas.
Los eventos de gasto se agrupan bajo `[:exagent, :usage_limits, :budget]`.
`bin/check` verifica el registro Hex en caché y las entradas usadas del lock
en fases independientes. Los cambios de API se aplican al pasar de una
candidata anterior. Los registros siguen legibles en el nivel de formato 1.
[Migración](../guides/migration.md#update-the-final-30-candidate-contracts)

Las pruebas con ETS y PostgreSQL privado cubren el rechazo previo al IO,
la restauración de aprobaciones y recibos, las páginas y los eventos. El
arnés `gen-live` comprueba las plantillas con y sin autenticación y la
referencia guardada en el error de búsqueda de input. Hex devuelve error
con el registro local vacío y pasa con las entradas del lock en caché.

### 2026-11-27 — Lectura del libro de gasto (ola 31, propuesta 5)

- **Problema.** El listado de retenciones pendientes no permite mostrar
  el consumo de una cuenta ni atribuir el cargo a un intento.
- **Decisión.** Exponer el saldo comprometido con cobertura y añadir
  atribución acotada a la reserva. Paginar los recibos PostgreSQL por la
  clave existente. Emitir liquidaciones y reclamar avisos optativos por
  umbral con una clave única del backend.
- **Alternativa.** Agregar telemetría en el host pierde cargos si cae una
  réplica y no ofrece un snapshot de los importes que limitan la admisión.
- **Impacto.** APIs candidatas. Migración SQL unificada 2 con columna
  nullable y registro de avisos. Las filas previas exponen etiquetas
  vacías. Los recibos monetarios sobreviven al rollback de 2 a 1.
  [Migración](../guides/migration.md#read-the-spend-ledger)
- **Evidencia.** Pruebas de snapshot con el escritor o el lock bloqueados,
  paginación y aislamiento, subida desde v1, cruce concurrente entre
  réplicas y lectura de retenciones tras matar una VM en el arnés de caos.

### 2026-11-27 — Esperas temporizadas durables (ola 31, propuesta 9)

- **Problema.** Para despertar un turno a una hora fija el host debía
  mantener un temporizador aparte y arbitrar su carrera con el resultado.
- **Decisión.** Persistir la fecha UTC y hacer competir el suministro
  y el vencimiento en el Store. El vencimiento cierra la espera con una
  respuesta local y la misma revisión que autoriza reanudar.
- **Alternativas.** Una alarma de proceso se pierde con el nodo. Un
  callback con efecto propio requiere un acuse independiente del diario.
  Recovery entrega la referencia tras el acuse confirmado.
- **Impacto.** Variante candidata dentro del nivel de formato 1. La
  migración unificada 3 añade el índice SQL 7. Los lectores aceptan
  las cabeceras previas. Jobs, la bandeja de Chat y AG-UI muestran el plazo.
  [Migración](../guides/migration.md#schedule-durable-timer-deferrals)
- **Evidencia.** Pruebas de reloj desplazado y CAS en ETS y PostgreSQL
  inline y segmentado, y subida desde el esquema unificado 2. El historial
  de caos verifica hora, unicidad y acuse de la entrega bajo partición y
  caída del iniciador.

### 2026-11-27 — Bifurcación y regeneración de conversaciones (ola 31, propuesta 4)

- **Problema.** El override de historial delegaba el corte al consumidor
  y aplicaba el nuevo turno a la identidad y al uso existentes.
- **Decisión.** Instalar un snapshot acotado bajo un ID nuevo, con la
  procedencia y el sujeto de retención de origen. El prefijo confirmado
  fija el corte y el Store verifica sus efectos. La admisión existente
  controla el reenvío a la rama.
- **Alternativas.** Recortar mediante `:message_history` conserva el
  ledger y la identidad originales. Copiar el diario C7 arrastra
  autoridad de ejecución, el estado del proveedor y recibos ajenos.
- **Impacto y migración.** API candidata. ETS supervisado y PostgreSQL
  comparten la frontera de borrado del grupo sin cambios de esquema.
  Los lectores mantienen las formas anteriores del nivel 1.
  [Migración](../guides/migration.md#fork-and-regenerate-conversations)
- **Evidencia.** [Regresiones del runtime](../../test/exagent/conversation_fork_test.exs)
  en ETS y PostgreSQL inline y segmentado. Sonda de los prefijos con
  stock ReqLLM, Haiku 5.5 y GPT-6 Luna en el carril fork31.

### 2026-11-27 — Pausas de entrada visibles en Chat (ola 30, propuesta 3)

- **Problema.** Un formulario confirmado de MCP dejaba el chat sin control
  para responder. Cada host AG-UI implementaba su propia admisión.
- **Decisión.** Proyectar diferidas por tipo y conservar los formularios
  detrás de la lectura autorizada. Validar el hilo, el intento y las
  respuestas de AG-UI antes de entregar comandos C7 al host. Una tool de
  frontend usa una declaración del host y espera su recibo externo.
- **Alternativas.** Publicar el formulario en eventos expone contenido del
  peer y dificulta aplicar guardrails por definición. Un callback volátil
  permite responder en la misma llamada mientras el diario sigue siendo
  la frontera de autoridad para C7.
- **Impacto.** Nuevo campo candidato en Chat y tipo aditivo en el evento.
  El cursor, el formato persistido y el CAS de la bandeja se reutilizan.
  [Migración](../guides/migration.md#expose-paused-input-at-the-chat-boundary)
- **Evidencia.** Sonda de ronda MCP en loopback, pruebas de C7 y del
  decodificador, SDK oficial AG-UI 1.0.5 y gen-live sobre PostgreSQL
  con ambas variantes de autenticación.

### 2026-11-27 — Comparadores de permisos por argumento (ola 30, propuesta 8)

- **Problema.** Un prefijo de bytes admite operadores de shell. En una URL o
  ruta, un segmento posterior puede subir fuera del prefijo aparente. Los
  globs solo reciben texto y no alcanzan un argv validado.
- **Decisión.** Añadir `:command`, `:url` y `:path` como datos candidatos en
  `args:`. Comparar palabras, orígenes y componentes normalizados. Denegar
  operandos presentes mal formados. Exigir paths absolutos en la llamada para
  que reglas con distintos directorios evalúen el mismo destino en cada nodo.
- **Alternativas.** Los globs conservan sus usos de texto. Un callback de
  comparación impediría persistir la decisión como datos reproducibles.
- **Impacto y migración.** C7 guarda política v3 con al menos un comparador
  en el nivel 1 del Store.
  Las políticas de nombre y glob conservan sus formatos 1 y 2. La huella del
  catálogo y la referencia de regla usan los mismos datos canónicos.
  [Migración](../guides/migration.md#use-structured-permission-comparators)
- **Evidencia.** Propiedades de entradas adversarias y matriz de C7 en agente,
  Composition y Flow con ETS y PostgreSQL inline y segmentado. Cualificación
  buffered con GPT-6 Luna, Haiku 5.5 y Gemini 3.5 Flash-Lite sobre tools
  sintéticas. El callable del host conserva la responsabilidad de validar
  flags, destinos de red y contención real de archivos.

### 2026-11-27 — Recibo de borrado e inventario por sujeto (ola 30, propuesta 5)

- **Problema.** El mapa de borrado cubría solo agentes y no identificaba
  las copias en proveedor. El operador necesitaba un índice de Jobs y
  resultados incluso cuando el diario conservaba sus referencias.
- **Decisión.** Un recibo ordenado por almacén y una proyección paginada
  del diario. Añadir Session y los dos workflows con sus claves
  existentes. Eval usa la identidad de admisión de Jobs. La lápida
  opcional caduca solo tras confirmar la limpieza local. El nivel 1 del
  Store incluye la generación y la caducidad de la lápida.
- **Alternativas e impacto.** Mantener el mapa o duplicar ambos retornos
  perpetuaba dos formas para el mismo contrato. El cambio candidato
  actualiza destructuración, callback de Store y plantillas. PostgreSQL
  codifica los marcadores en la columna `data` del esquema unificado.
  Las copias de proveedor requieren el borrado autorizado del host.
  [Migración](../guides/migration.md#erase-a-conversation-by-subject)
- **Evidencia.** Matriz de ETS y PostgreSQL inline y segmentado,
  propiedad del orden del recibo, prueba de Eval durable y sonda
  de caos con borrado de Flow.
  [Arnés G3](../../test/support/live_qualification/README.md#erasure-while-a-provider-request-is-in-flight)

### 2026-11-27 — Cuotas, entrada MCP e identidad de intentos tras QA-w29a (ola 30)

- **Problema.** H1 reproducía la denegación a otros principales al llenar
  las 256 plazas del Plug. H2 aceptaba metadatos sin S256. H3 permitía al
  host atribuir al peer un resultado sin enviar la segunda ronda. H4
  distinguía ajustes de destinos de traspaso y omitía los mismos ajustes
  en una raíz sin traspasos. H5 repetía el ID AG-UI al reanudar.
- **Decisión.** El CAS de MRTR comparte una cuota de
  256 recibos por principal y un máximo de 1.024 por endpoint. Se usa el MAC
  del principal y se conserva la clave de cada recibo. Una saturación
  confirma el rechazo con `-32040`.
  OAuth exige metadatos que anuncien S256. C7 recibe respuestas de formulario
  o una denegación local, y deja el éxito y el fallo remoto al peer. La huella
  v2 incluye los ajustes raíz. Cada encoder AG-UI genera un ID opaco por defecto.
  [MCP Authorization Code Protection](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization/security-considerations#authorization-code-protection)
- **Alternativas.** Un cupo solo por endpoint reproduce H1 y separar el
  diario por principal dejaría crecer las filas raíz sin techo por endpoint.
  Dejar el chequeo S256 al host conservaría una receta insegura. Atestar
  un resultado ordinario desde `supply_result/4` confunde la decisión local
  con la evidencia remota. Una revisión manual no detecta el cambio de
  ajustes. Exigir siempre un ID AG-UI explícito complicaría la reanudación.
- **Impacto y migración.** Los recibos anteriores conservan su clave y cuentan
  para el techo global hasta caducar. La huella v1 verifica el candado
  anterior hasta refrescarlo y el catálogo conserva sus referencias exactas
  hasta el drenaje. Ambas huellas usan el mismo campo opaco en C7. El
  lector conserva también el binding previo al candado.
  [Migración QA-w29a](../guides/migration.md#apply-the-wave-29-qa-fixes)
- **Evidencia.** Regresiones de Plug con réplicas sobre ETS y PostgreSQL,
  bucle C7 con peer local, metadatos OAuth sintéticos, rotación de un lock
  de `bef9485` y pausa y reanudación de un Server con eventos AG-UI.

### 2026-11-27 — Elegibilidad Flex y retirada de niveles (ola 30)

- **Problema.** El adaptador aceptaba Flex para modelos sin ruta declarada y
  el fallo llegaba desde el proveedor. Doctor omitía una retirada conocida
  si no resolvía el perfil indicado.
- **Decisión.** Actualizar el catálogo de stock a LLMDB 2026.11.6 y usar la
  correspondencia de petición Flex de OpenAI en la admisión. Incluye
  entradas anteriores con la correspondencia de petición, sin indicador
  explícito de soporte. Doctor conserva la información del catálogo y avisa
  de la retirada regional de `fast` y `priority`.
- **Alternativas.** Inferir la elegibilidad a partir del precio confunde
  tarifas cacheadas con soporte. El rechazo del proveedor añade un
  intento a una configuración que el catálogo permite validar localmente.
- **Impacto y migración.** Una configuración Flex sin elegibilidad falla
  antes de IO. Elegir Standard o un modelo elegible. El binding y la forma
  persistida de C7 conservan la misma identidad al cambiar solo el nivel.
  [Migración](../guides/migration.md#check-flex-eligibility-and-eu-service-tiers)
- **Evidencia.** La prueba de precios ejercita las formas átomo y cadena,
  el 429 con el mismo binding en las dos ramas y el uso de Standard.
  Los dos casos Gemini del canario pasan en ReqLLM main. El catálogo declara
  Sonnet 4.5 deprecado con fecha y todavía identifica Opus 4.5 como activo.
  [Canario](../development/verification.md#canario-de-reqllm-main)

### 2026-11-27 — Declaraciones MCP fijadas (ola 30, propuesta 2)

- **Problema.** El mismo agente obtuvo tres referencias al variar la revisión
  y el texto remoto. C7 rechazó la aprobación abierta con
  `:continuation_tools_changed` antes de despachar.
- **Decisión.** Añadir el lock JSON canónico v1 con SHA-256 y usar la
  declaración revisada para reconstruir la definición offline. La conexión
  exige la revisión fijada y coteja el catálogo vivo. Los cambios de
  esquema o anotaciones y las eliminaciones impiden el despacho, incluidos
  callbacks retenidos. La Telemetry publica sus recuentos.
- **Alternativas.** El TTL caduca y depende de una sesión. Fijar solo la
  revisión deja el texto y los esquemas sujetos al peer. Mantener el lock
  del catálogo de agentes exige que su fuente pueda construir las tools.
- **Impacto y migración.** Opciones, Mix y diagnóstico candidatos.
  Mantener el binding y las declaraciones originales conserva las huellas
  C7 existentes. El lock de despliegue avisa de tools sin pin. Doctor verifica
  integridad y presencia offline. [Migración](../guides/migration.md#pin-mcp-declarations-before-locking-a-definition)
- **Evidencia.** Pruebas de catálogo, stdio y ambas revisiones HTTP.
  Reanudación de la aprobación en ETS y PostgreSQL privado tras editar
  el texto remoto. SDK TypeScript 2.4.0 en loopback con tres arranques.
  La comprobación observa el catálogo al conectar o refrescar.

### 2026-11-27 — Migración unificada y nivel de formato del Store (ola 29, propuesta 3)

- **Problema.** Las migraciones por adaptador dejaban SQL 6 y tablas de
  integración fuera del instalador. Un despliegue gradual de 3.x necesita
  controlar cuándo el Store empieza a guardar una forma que solo entienden
  los binarios recién desplegados.
- **Decisión.** Una migración transaccional del host registra un esquema
  común por search path. El nivel de formato se almacena por tabla y se
  eleva solo por CAS con recibo. Los lectores decodifican según su binario.
  `segments: true` selecciona la escritura de fragmentos. Ambos descriptores
  leen fragmentos conocidos y comprueban el checksum antes de usar sus bytes.
  El formato completo de 3.0.0 es el nivel 1. Las aprobaciones nuevas
  llevan v2 con la regla ganadora o un valor nulo si la pausa se debe al
  default o a la herramienta. Las versiones anteriores de la aprobación
  y la cabecera siguen siendo legibles. Una versión posterior del codec
  devuelve `{:unsupported_store_format, feature, required, known}`.
- **Alternativas.** Escalonar a mano cada codec deja el estado de escritura
  en la configuración de cada réplica. Una reescritura global de diarios
  podría alterar acuses o evidencia de efectos y exige una parada. El
  desdoble que modelaba el candidato interno `0e0efd8` carecía de
  consumidores publicados y restringía el alta nueva de 3.0.0.
- **Impacto y migración.** Los archivos Ecto aplicados conservan sus helpers
  históricos. Los nuevos usan la entrada unificada, el instalador incluye
  ResultStore y el upgrade genera la migración pendiente. Las tablas nuevas
  y las heredadas de los candidatos se inscriben en nivel 1. Cuando una
  versión 3.x añada N+1, su escritor comprobará el nivel antes de emitir
  ese formato. Volver a un binario que lee N es posible mientras N siga
  activo y pueda leer los datos ya presentes.
  [Migración](../guides/migration.md#upgrade-postgresql-and-roll-out-a-store-format-level)
- **Evidencia.** StreamData usa una característica sintética de nivel 2
  para comprobar el límite de escritura y el rechazo de un lector de
  nivel 1. Los codecs aceptan cabeceras v1 y v2 y diagnostican una revisión
  posterior. PostgreSQL privado comprueba la migración de una base nueva
  y de SQL 5 y 6, los segmentos y el CAS auditado con un avance sintético.

### 2026-11-27 — Manifiesto de la API estable de 3.0 (ola 28)

- **Problema.** Una ampliación dentro de un módulo estable heredaba SemVer
  aunque su recorrido aún careciera de ensayo o cualificación. El mapa de
  módulos tampoco detectaba cambios de aridad, defaults o callbacks.
- **Decisión.** Versionar el inventario generado desde los BEAM y cotejarlo
  en la suite. Declarar candidatas las partes pendientes en la función, campo,
  opción o variante correspondiente. El criterio exige evidencia del mismo
  recorrido. La anotación textual por módulo no cubría esa granularidad.
- **Impacto y migración.** Los contratos estables de §3 siguen SemVer
  estricto desde 3.0. Los candidatos pueden cambiar en un minor documentado.
  `Jobs.Durable.recovery/2` queda estable para su recorrido cualificado con
  Oban y Lifeline. El vocabulario de cents conserva sus dos formas de
  límite. [Migración](../guides/migration.md#check-the-api-stability-tier)
- **Evidencia.** La lane comparó `v2.3.0`, el corte anterior a ola 25 y el
  árbol integrado. La tabla de `REPORT-surface28.md` vincula cada decisión
  a los ensayos y a G3 o al backend externo correspondiente.

### 2026-11-27 — Actividad y resúmenes en AG-UI (ola 33, propuesta 2)

- **Problema.** Chat descartaba los eventos de los hijos y el encoder
  omitía los avisos de Jobs y los resúmenes aptos para mostrar.
- **Decisión.** Proyectar actividad de solo estado desde eventos del mismo
  árbol y ámbito. Publicar el resultado observado del hijo separado del
  terminal raíz. El encoder envía `ACTIVITY_SNAPSHOT` y `ACTIVITY_DELTA`.
  Para `REASONING_*` exige el opt-in con redactor y un resumen explícito
  de la respuesta admitida en un turno sin guardrail de salida o stream.
  Responses permite solicitar ese resumen. La
  reanudación C7 autorizada admite un mensaje final de razonamiento y usa
  el historial del Server.
- **Impacto.** Actividad, eventos y opciones candidatos. El Store conserva
  su formato. El host activa `child_events: :all` para ver la delegación
  que pasa por `run_child/4`.
  [Migración](../guides/migration.md#render-ag-ui-activity-and-summaries)
- **Evidencia.** Propiedades de secuencia y privacidad, cancelación durante el
  stream del hijo y error de hijo con recuperación de la raíz. ReqLLM stock
  sobre loopback entregó el resumen en modo buffer y SSE. El cliente AG-UI
  1.0.5 en Node 26 validó siete streams, aplicó los cambios de actividad y
  reprodujo la reanudación con el resumen al final del historial de cliente.

### 2026-11-27 — Codificador AG-UI 1.0 (ola 29, propuesta 10)

- **Problema.** El Server publica Event v2. Los clientes AG-UI precisan
  los límites y las formas de evento de su propio protocolo.
- **Decisión.** Añadir `Chat.AGUI` como API candidata. Declara la versión
  1.0 en `RUN_STARTED`. Cada intento tiene su propio ID de protocolo.
  Una pausa confirmada usa `RUN_FINISHED` con interrupt y emite
  `exagent.approval` para los detalles C7.
- **Alternativas.** Un Plug específico ligaría la admisión y la
  autorización de revisiones al transporte. Un evento propio como único
  cierre dejaría a los clientes AG-UI sin el outcome de interrupción.
- **Impacto y migración.** Integración aditiva a partir de una página
  autorizada y del cursor previo al intento. El Store conserva el
  formato vigente. [Migración](../guides/migration.md#adopt-the-ag-ui-encoder)
- **Evidencia.** Secuencias completas y propiedades de orden, clausura
  y privacidad, más un Server C7 local con TestModel. El cliente oficial
  1.0.5 en Node 26 leyó el SSE de la receta con éxito, pausa, reanudación
  y fallo protegido. [AG-UI 1.0](https://docs.ag-ui.com/spec/1.0)

### 2026-11-27 — Huella de definición y candado de despliegue (ola 29, propuesta 1)

- **Problema.** La huella del chat omitía salida, permisos y códec. Una
  aprobación quedó en la revisión original y un Job de 24 horas recibió
  otra vez `{:snooze, 15}` al desplegar sin la versión guardada.
- **Decisión.** Derivar las referencias en el catálogo a partir de los
  descriptores C7, conservar las entradas anteriores y verificar su
  disponibilidad y huella en el lock de despliegue. Acotar el
  aplazamiento de Oban y registrar el vencimiento.
- **Alternativas.** Una revisión manual deja cambios sin detectar.
  Aceptar solo la presencia de una clave permite asociarla a otra tool.
  Volver a intentar toda la entrega tras el plazo consume la cola.
- **Impacto y migración.** Los chats generados derivan referencias
  nuevas para las admisiones. Conservan las referencias y el códec
  antiguos para restaurar. El lock se incorpora antes de desplegar.
  El vencimiento del worker guarda el diagnóstico sin modificar C7.
  [Migración](../guides/migration.md#lock-durable-agent-definitions-before-deployment)
- **Evidencia.** Regresión del Job vencido, reanudación de la aprobación
  heredada, verificación de huellas y rotación de versiones protegidas.
  [Roadmap](../development/roadmap.md)

### 2026-11-27 — Negociación HTTP y rondas de entrada MCP en C7 (ola 29)

- **Problema.** El perfil por defecto empezaba en junio de 2025. Un
  `input_required` de julio de 2026 quedaba como escritura incierta, aunque
  el peer había confirmado la necesidad de una ronda adicional.
- **Decisión.** Iniciar HTTP con discovery de julio y usar `initialize`
  ante el rechazo de un peer legado. La revisión que acepta el peer se
  convierte en parte del binding C7. El formulario recibido abre una
  diferida `:input` confirmada. Al aportar respuestas, el CAS autoriza un
  intent enlazado con ID nuevo y estado opaco intacto. El servidor de julio
  emite un estado autenticado por el host y consume la aprobación por CAS
  antes del despacho. Los helpers de OAuth dejan la custodia en el host.
  [Versionado](https://modelcontextprotocol.io/specification/2026-07-28/basic/versioning) ·
  [MRTR](https://modelcontextprotocol.io/specification/2026-07-28/basic/patterns/mrtr) ·
  [OAuth](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization/authorization-server-discovery)
- **Alternativas.** Un perfil de julio solo por opt-in mantendría el
  arranque antiguo para cada integración nueva. Repetir un POST tras
  perder su acuse podría duplicar un efecto. Una aprobación guardada en
  la memoria de una réplica requeriría afinidad y perdería la protección
  al reiniciar esa réplica.
- **Impacto y migración.** Los clientes HTTP nuevos negocian al conectar.
  Los registros previos retienen la revisión original y las reanudaciones
  pueden fijarla explícitamente. Los hosts que reciben `:input` suministran
  respuestas mediante C7. Las réplicas que sirven ese flujo comparten la
  clave, el ID de endpoint y el ámbito del Store. El formato histórico de
  C7 sigue abriendo con el Store actual.
  [Migración](../guides/migration.md#migrate-mcp-http-negotiation-and-input)
- **Evidencia.** Las regresiones de loopback comprueban el downgrade, el
  cambio de réplica y de cliente, las rondas encadenadas, la pérdida de
  acuse y el consumo único con ETS y PostgreSQL privado. El SDK oficial
  TypeScript 2.4.0 ejercita las rondas en ambas direcciones.
  [Sondas](../../test/support/mcp_sdk_interop/README.md#input-rounds-on-july-2026) ·
  [SDK](https://github.com/modelcontextprotocol/typescript-sdk/releases/tag/v2.4.0)

### 2026-11-27 — Correcciones de QA-w28c

- **Borrado y finalización C7.** Un despacho externo con deferral abierta
  conserva el diario, el snapshot y los recibos bajo una lápida sellada.
  El recibo indica `:open_external_deferral`. Se puede entregar el resultado
  o cancelar y conciliar antes de repetir el borrado. Una espera de datos
  del host se puede borrar. Jobs durables comparten el reductor de
  elegibilidad. En Flow, Composition y delegación, los claims y efectos
  no confirmados protegen el diario padre. Un fallo fatal de tool confirmado
  cierra el turno raíz con el CAS de fallo existente cuando todas las
  operaciones están resueltas. La pérdida de dueño o de evidencia conserva
  la vía de recuperación.
- **Renovación y lápida en PostgreSQL.** Una renovación caliente de agente
  con ámbito usa cinco sentencias, excluidos `BEGIN` y `COMMIT`. El
  `FOR SHARE` del marcador precede al bloqueo de la raíz. Mantener ambos
  en la transacción ordena la renovación frente al bloqueo exclusivo del
  borrado. La sonda LOAD con 500 escritores registró 500 lecturas del marcador
  por ráfaga y p95 de 103,2 ms inline y 126,7 ms segmentado.
  [Mediciones](../guides/observability.md#continuation-lease-renewals)
- **Autoridad y catálogo.** Un cambio de la regla ganadora por edición
  devuelve `:permission_rule_changed` antes de confirmar la aprobación.
  El diagnóstico incluye la referencia de la regla para los argumentos
  editados. Volver a revisar automáticamente con otro responsable requeriría
  una solicitud nueva. La decisión no cambia el binding de la solicitud
  original. Judge admite `:catalog` en revisión y commit y Server usa el
  catálogo con el que arranca. Reabrir un registro adoptado exige
  `:catalog` y el diagnóstico lo nombra. Un replay de decisión
  confirma su recibo previo aunque el despliegue haya cambiado.
- **Admisión y HTTP.** Un contrato normalizado de tokens de Embeddings,
  rerank o Media se rechaza bajo un límite estricto de tokens antes de
  reservar o despachar. Finch conserva sus metadatos HTTP nativos. Su
  acumulador contiene una referencia y el worker retiene el contenido.
  Las credenciales usan `:headers_provider` con Mint directo. Se analiza
  cada campo `WWW-Authenticate` completo. Se toleran elementos vacíos de
  lista previstos por RFC 9110.
- **Evidencia y migración.** Regresiones de ETS y PostgreSQL privado,
  loopback HTTP y TestModel. No se exige una migración de datos para estos
  cambios. [Migración QA-w28c](../guides/migration.md#apply-the-wave-28-qa-fixes)

### 2026-11-27 — Tarifas por nivel y TTL, y contrato canario de Responses Background

- **Problema.** ExAgent vetaba opciones de precio que el codificador OpenAI
  ya puede enviar. El nivel pedido puede diferir del que procesó la petición.
  La API diferida aún cambia en la rama principal de ReqLLM.
- **Decisión.** Enviar el nivel y TTL por stock, fuera del binding. Usar la
  tarifa seleccionada por stock con el nivel devuelto. Conservar un coste
  parcial cuando falte un dato necesario de precio. Embeddings puede valorar
  tokens informados con una tarifa del host. Anthropic usa la versión
  cualificada del encoder.
- **Alternativas.** Usar el nivel pedido o la tarifa base podría liquidar
  un cargo equivocado. Anthropic requiere soporte en el codificador oficial.
  El contrato de Background se comprueba en la copia temporal del canario.
- **Impacto y migración.** El nivel se guarda en la clave contable
  opcional `accounting["service_tier"]`. El lector candidato
  `Usage.service_tier/1` devuelve `nil` en las historias anteriores. Los
  informes sin nivel conservan su representación para respetar los límites
  de retención. El perfil OTel exige opt-in para su atributo provisional.
  [Migración](../guides/migration.md#configure-provider-pricing-options)
- **Evidencia.** Los casos de loopback cubren divergencia de nivel,
  cobertura de precio, la versión Messages y la liquidación de embeddings.
  La cualificación G3 y el resultado del canario se registran en el
  [roadmap](../development/roadmap.md).

### 2026-11-26 — Schema vacío por defecto en tools ReqLLM (G3-w28)

- **Problema.** La cualificación con Luna, Haiku, Fable y Gemini encontró
  `{:unsupported, :tool_schema_root}` al ofrecer una tool con el schema
  vacío que construye `Tool.new/1`.
- **Decisión.** Representar `%{}` como un objeto abierto bajo `arguments`,
  igual que el schema booleano `true`. El core conserva el schema lógico
  original. El sobre R1.2 sigue siendo obligatorio.
- **Alternativas.** Un objeto cerrado rechazaría argumentos antes válidos
  en el core. Cambiar el default de Tool afectaría a definiciones persistidas.
- **Impacto y migración.** Las tools que rechazan claves adicionales
  declaran un schema de objeto cerrado.
  [Migración](../guides/migration.md#declare-closed-tools-explicitly)
- **Evidencia.** Seis regresiones en Messages y Responses, con JSON, SSE y SSE
  fragmentado, pasan tras la corrección. G3 ejercita la tool por defecto con
  Search y Skills en Fable y con aprobación, WrapUp y CodeMode en los otros
  perfiles. [Roadmap](../development/roadmap.md)

### 2026-11-26 — Desafíos HTTP de MCP y módulo candidato Tasks (ola 28)

- **Problema.** Los 401 y 403 perdían el desafío antes de leer las cabeceras.
  El Plug carecía de descubrimiento del recurso. Las tres operaciones
  candidatas de Tasks estaban expuestas por el módulo cliente estable.
  QA-w28a H1 reprodujo una deferral abierta tras perderse el ID en el peer.
- **Decisión.** El cliente proyecta `resource_metadata`, `scope` y `error`
  del desafío Bearer final. El Plug publica la URL well-known del recurso
  y construye el desafío a partir del verificador del host. Las operaciones
  de Tasks pasan a `MCP.Client.Tasks`. El rechazo del ID usa
  `:mcp_task_unknown` para llevar al operador a una conciliación explícita.
  [MCP 2026-07-28](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization) ·
  [RFC 9728](https://www.rfc-editor.org/rfc/rfc9728) ·
  [RFC 6750](https://www.rfc-editor.org/rfc/rfc6750#section-3) ·
  [RFC 9110](https://www.rfc-editor.org/rfc/rfc9110#section-11.3)
- **Alternativas.** Seguir OAuth dentro del transporte mezclaría
  credenciales, sesión y autorización del host. Etiquetar funciones de
  Tasks dentro de Client mantendría las dos superficies en el mismo módulo.
- **Impacto y migración.** Añadir el desafío tipado a los matches HTTP.
  El host rota el token y decide un único reintento tras un rechazo
  confirmado. C7 conserva la reconciliación y los formatos persistidos.
  Actualizar los tres nombres de módulo de Tasks y el match de `-32602`
  al consultar o cancelar una tarea.
  [Migración](../guides/migration.md#handle-mcp-authorization-challenges) ·
  [Tasks](../guides/migration.md#opt-in-to-mcp-tasks)
- **Evidencia.** Regresiones en Finch y Mint, metadatos y desafíos del Plug,
  rotación explícita y control SSE y Tasks sin replay. El SDK oficial de
  Python 2.2.0 sirve metadatos y los desafíos 401 y 403 en loopback. La
  sonda M2 comprueba que cancelar deja abierta la deferral y que el host
  puede cerrarla por CAS con evidencia independiente.

### 2026-11-26 — Permisos por argumento (ola 28, propuesta 5)

- **Problema.** El permiso por nombre daba la misma decisión a consultas
  de lectura y escritura ofrecidas por una misma tool. El aprobador no
  veía la regla que había provocado la solicitud.
- **Decisión.** Añadir condiciones de texto a la regla ordenada. Evaluar
  las claves JSON efectivas después de hooks y schema. Una revisión no
  supera una denegación ni sustituye una revisión que otra política
  exija sobre los argumentos editados. Si varias políticas piden
  revisión, se identifica la primera regla explícita en el orden de
  autoridad. El evento conserva la referencia sin copiar los patrones.
- **Alternativas.** Un callback por regla obligaría a restaurar código
  del host para comprobar el suelo. Guardar las condiciones en campos
  que no entiende el lector anterior permitiría perder restricciones.
  Los globs y sus rutas quedan como datos comparables.
- **Impacto y migración.** En Frame 3 el suelo guarda un mapa de permiso
  con `"version": 2` cuando hay condiciones. Frame 10 y 11 usan el mismo
  códec en `authority.policies`. Cada nueva regla guarda tool, acción y
  pares ordenados de ruta y glob. Los suelos anteriores se leen como
  triples de patrón, opciones y acción. `ApprovalRequest.permission_rule`
  es opcional. La aprobación v2 incluye la referencia en su hash.
  Los lectores anteriores dan un error de registro o frame ante los
  formatos nuevos. [Migración](../guides/migration.md#adopt-argument-based-permission-rules)
- **Evidencia.** Regresiones con shell, SQL y HTTP usan tools sintéticas.
  Cubren run, stream y MCP, edición revisada y eventos. La matriz de
  restauración incluye ETS, PostgreSQL inline y segmentado y dos nodos.

### 2026-11-26 — Contabilidad de embeddings y rerank (ola 28, propuesta 7)

- **Problema.** Llamar a stock directamente deja fuera la admisión compartida
  y la contabilidad del run. Stock puede dividir rerank en varias peticiones
  y exponer ceros redondeados o normalizados sin evidencia de un cargo cero.
- **Decisión.** Usar un lote por admisión, desactivar retries, compartir el
  ciclo de reserva con Media y proyectar los retornos públicos de stock.
  Registrar `rerank_search_units` y mantener su precio separado de los tokens.
  Exponer referencias acotadas desde tools ordinarias y trazar cada despacho.
- **Alternativas.** Exponer el batching automático pierde el vínculo entre
  una reserva y una petición. El host ya controla cómo agrupar entradas,
  ordenar otros resultados y almacenarlos.
- **Impacto y migración.** Añadir la API candidata y una clave opcional
  al códec de uso v1. Los registros históricos restauran con el mismo lector.
  [Migración](../guides/migration.md#adopt-accounted-embeddings-and-rerank)
- **Evidencia.** Loopback sobre peticiones de OpenAI, Google y Cohere,
  herramientas con TestModel, restauración C7 con ETS y PostgreSQL y métricas
  GenAI con el SDK local. G3 confirmó embeddings en OpenAI y Google.
  Rerank real queda pendiente de una credencial compatible.
  [Cualificación](../guides/models-and-limits.md#qualify-embeddings-and-rerank)
  [OTel GenAI v0.1.0](https://github.com/open-telemetry/semantic-conventions-genai/blob/v0.1.0/docs/gen-ai/client-embeddings.md)

### 2026-11-26 — Borrado por sujeto y lease huérfano (ola 28, propuesta 8 y QA H2)

- **Problema.** El borrado de snapshots y la poda por fecha dejaban contenido
  en otros almacenes. Una proyección de lease huérfana bloqueaba su página
  completa y Doctor seguía confirmando la cobertura.
- **Decisión.** Confirmar una lápida por sujeto, drenar el Server y borrar
  bajo la valla del Store con recibo por almacén. Conservar la incertidumbre
  C7 para resolverla explícitamente. Aislar y diagnosticar las proyecciones
  de lease inválidas por clave. El intento directo de borrar sólo la raíz
  SQL perdería garantías de efectos y dejaría referencias.
- **Impacto y migración.** API candidata, sin DDL adicional para el borrado.
  Los escritores con ámbito deben respetar la lápida. Los consumidores del
  sweep pueden leer `:issues` en la página. El operador repite el borrado
  tras la conciliación. [Migración](../guides/migration.md#erase-a-conversation-by-subject)
- **Evidencia.** Regresiones de drenaje, admisión tardía, conciliación y
  limpieza física en ETS y PostgreSQL inline y segmentado. La sonda H2
  comprueba el avance del cursor y el diagnóstico de Doctor en SQL 6.

### 2026-11-26 — Vigencia del catálogo en Doctor (ola 28, propuesta 9)

- **Problema.** La versión instalada puede preceder un anuncio del proveedor.
  La fecha de generación del catálogo separa ambos momentos.
- **Decisión.** Doctor muestra la versión y edad con un límite configurable.
  Reporta redirecciones documentadas en una fila separada del retiro de
  LLMDB. El canario periódico guarda ambos SHAs y el código de salida.
- **Impacto y evidencia.** Filas opcionales en JSON v1 y texto. Las pruebas
  cubren la configuración, los IDs de Google y el aislamiento de Vertex.
  [Receta del canario](../development/verification.md#canario-de-reqllm-main)

### 2026-11-26 — Frontera de un códec de contenido del host (ola 28, propuesta 10)

- **Problema.** SQL usa proyecciones de snapshots, cabeceras y leases para
  inventario, CAS y recuperación. Un códec aplicado a toda la columna
  impediría esas consultas.
- **Decisión e impacto.** El inventario de §8 fija el control que debe quedar
  consultable. El códec y la versión del frame se diseñarán en 3.x. La
  decisión actual es documentación, con los formatos existentes operativos.

### 2026-11-26 — Catálogo y censo de versiones (ola 28, propuesta 2)

- **Problema.** El consumidor Phoenix generado abrió una aprobación,
  reinició su propietario con otras tools y recibió
  `:continuation_tools_changed` al ejecutar el job. Resume, Recovery,
  Jobs, Composition y administración resolvían definiciones por separado.
- **Decisión.** Resolver versiones exactas en el catálogo del host y
  censar por estado desde la cabecera. El Server del chat reanuda con la
  definición guardada. La adopción autorizada de historia cerrada liga el
  próximo turno a la versión elegida. Una política de Recovery contiene su
  función y referencia.
- **Alternativas.** Eliminar la comprobación de versión permitiría que una
  aprobación antigua ejecutara otro contrato. Contar cuerpos exige
  materializar historias y argumentos. Los resolvers del host sirven
  para configuraciones que necesitan opciones o dependencias frescas.
- **Impacto y migración.** Actualizar lectores y escritores de cabeceras
  antes de reabrir admisiones. Reconstruir cabeceras y aplicar el SQL de
  Jobs antes de desplegar workers. Servir ambas versiones antes de activar
  admisiones nuevas y conservarlas durante un rollback. Migrar `:policy`
  y `:decide` a `Recovery.Policy.new/2`.
  [Migración](../guides/migration.md#deploy-versioned-definitions-and-recovery-policies)
- **Evidencia.** Regresión en el chat con reinicio, edición de la aprobación
  y retirada del binding. Pruebas de adopción autorizada, restauración de
  workflows por versión y entrega en réplicas con distinto catálogo. Censo
  con ETS y PostgreSQL inline y segmentado.

### 2026-11-26 — Fricciones de adopción de la ola 26

- **Problema.** El ensayo reprodujo un decodificador Jason sin soporte
  Decimal, escrituras Ash sin clave accesible, planes inmutables,
  reanudaciones sin dependencias y fallos confirmados que retenían el claim.
  Tampoco obtuvo ventanas de clasificación, bindings anidados ni la
  respuesta aceptada de un registro de evaluación. QA reprodujo también
  guards de tool que fallaban al convertir su valor y errores de programas
  que perdían la evidencia de una escritura previa.
- **Decisión.** Conservar la decodificación exacta y diagnosticar el build
  en Doctor y CodeMode. Propagar la clave a Ash y reutilizar el reconciliador
  de Tool. Cambiar el techo del plan con la política esperada y el lock de
  cuenta. Los generadores consultan al host en ambos caminos y antes de
  admitir prompts. El escritor del Server cierra por CAS un fallo con
  efectos asentados y conserva sólo el prefijo reutilizable. Classifier usa
  las ventanas existentes y exige proyectores para ventanas y tools.
  CodeMode conserva los acuses y expone los efectos confirmados en el error.
  Eval usa la proyección aceptada y un mapa JSON v1.
- **Alternativas.** Usar floats de Jason eliminaría la decisión explícita de
  precisión. Un lookup Ash sin ámbito fiable perdería el control del tenant.
  Abrir otra cuenta borraría el saldo vigente del plan. Reabrir un fallo como
  `:ready` permitiría repetir preparación. La decisión de admisión del chat
  se toma antes de abrir C7.
- **Impacto y migración.** Las aplicaciones regeneran o adaptan sus hooks.
  Los lectores comparten la nueva marca de cierre antes de cambiar escritores.
  El esquema SQL conserva su versión. Los nuevos motivos distinguen una
  política de gasto incompatible y una tool sin reconciliador.
  [Migración](../guides/migration.md#apply-the-wave-26-adoption-fixes)
- **Evidencia.** Regresiones con el decodificador Jason compilado en otra VM,
  Ash real sobre ETS, el chat generado y dos pools del presupuesto en
  PostgreSQL privado. El registro redactado conserva únicamente la salida
  aceptada. Las guías incluyen el replay HTTP, el drenaje y Livebook.

### 2026-11-26 — Admisión, uso y restauración tras el QA de la ola 26

- **Problema.** QA-w26a reprodujo un claim que fallaba con `:invalid_effect`
  tras despachar el padre, más un reintento sin slot admisible. QA-w26b
  observó que restaurar las claves de un resultado JSON alteraba la huella
  del prefijo. Perder la respuesta de un clasificador ocultaba su uso.
- **Decisión.** Validar guards de delegados estáticos al admitir Frame3 y
  registrar un rechazo predespacho para builders. Comprobar los slots
  persistidos antes de autorizar un nuevo intento. Al cerrar un dueño sin
  workers activos, un kill observado permite la transición de una
  escritura en curso a incertidumbre. Ordenar los resultados JSON en la
  proyección ReqLLM y atestiguar el orden al capturar una petición C7.
  El guard y la tool de clasificación viva admiten una petición en el
  mismo ámbito. El diario C7 conserva el uso sin medir como contribución
  parcial hasta y después de la conciliación.
- **Alternativas.** Comparar solo una huella normalizada permitiría reenviar
  bytes distintos al proveedor. Conservar el orden en la proyección
  evita esa diferencia. El margen explícito de WrapUp permite dimensionar
  el presupuesto de los ancestros y de las ramas concurrentes.
- **Impacto y migración.** Los consumidores pueden distinguir un prefijo
  protegido, la negativa temprana de un reintento y los nuevos avisos de
  Doctor. Las solicitudes legacy sin prueba del orden de resultados usan
  conciliación. [Migración](../guides/migration.md#apply-the-wave-26-qa-fixes)
- **Evidencia.** Regresiones de las sondas QA con ETS, PostgreSQL privado,
  loopback ReqLLM stock e historial JSON y Server. Broadway se verifica
  sobre la rama de errores de admisión de la receta.

### 2026-11-26 — Retirada de modelos en Doctor y canario de ReqLLM (ola 27)

- **Problema.** Doctor mostraba capacidades sin proyectar la evidencia de
  retirada. El pin estable tampoco detectaba divergencias futuras por sí solo.
- **Decisión.** Avisar por el modelo resuelto en el catálogo local. Usar
  `LLMDB.Model.retired?/1` para evaluar el estado efectivo y proyectar fechas
  ISO 8601. El canario copia las fuentes actuales y resuelve ReqLLM `main`
  en esa copia. Registra compilación, R1.2 y suite offline.
- **Alternativas.** El catálogo stock permite evitar una tabla de fechas
  propia y consultas a proveedores. La copia temporal permite seguir probando
  el grafo publicado en el checkout principal.
- **Impacto y migración.** El JSON v1 admite la fila opcional
  `model.lifecycle` con estado `warning`. El veredicto general sigue usando
  las comprobaciones obligatorias. El canario es una herramienta de desarrollo
  [con ejecución documentada](../development/verification.md#canario-de-reqllm-main).
- **Evidencia.** Doctor comprueba una retirada efectiva, un aviso por alias
  desde la config del host, el override CLI y la privacidad de IDs ajenos al
  catálogo. El resultado del canario consta en el
  [roadmap](../development/roadmap.md#estado).

### 2026-11-26 — Diseño de respuestas de modelo diferidas (ola 27, propuesta 5)

- **Problema.** Conciliar una petición diferida requiere preservar el acuse
  remoto y poder releer su desenlace después de reiniciar el worker.
- **Decisión.** Diseñar la espera como parte del intento de modelo C7,
  con consulta por referencia y `retry_at` durable. Queda pendiente la
  publicación y cualificación de las APIs stock.
- **Alternativas.** Un bucle dentro del worker perdería el acuse al reiniciar.
  Usar una tool diferida cambiaría la identidad y la contabilidad del intento.
- **Impacto y migración.** Diseño futuro. Los lectores de frames publicados
  serán un criterio de aceptación de la implementación.
- **Evidencia.** [OpenAI Responses #1303](https://github.com/agentjido/req_llm/pull/1303)
  y [Bedrock batch #1301](https://github.com/agentjido/req_llm/pull/1301)
  documentan dos formas de referencia y de recuperar el estado.

### 2026-11-26 — Veredicto común y revisión automática C7 (ola 27, propuesta 8)

- **Problema.** Judge, los guards de clasificador y Eval convertían juicios
  binarios de forma independiente. El aprobador vivo de Judge no escribe
  una decisión C7.
- **Decisión.** `Verdict` comparte las acciones. Las APIs conservan sus
  formas de respuesta. Judge interpreta el `Classifier.Result` con
  etiquetas de política. `Judge.Approval` liga una revisión autorizada a una
  solicitud persistida y usa el CAS de decisión existente. El identificador
  versionado del actor lleva la evidencia acotada.
- **Alternativas.** Un callback inline necesita un intent duradero para
  la inferencia y otro modo de reanudar. La bandeja existente permite al
  host autorizar la revisión y entregar la decisión después de confirmar
  su resultado.
- **Impacto y migración.** Opciones aditivas. Los actores manuales y los
  formatos C7 anteriores conservan su semántica. El host autoriza
  `:review` y la acción final. El coste de inferencia queda fuera del run
  pausado. Un caso incierto requiere resolución explícita.
  [Migración](../guides/migration.md#review-answers-and-persisted-approvals-with-a-classifier)
- **Evidencia.** Pruebas offline de presupuestos del validador, rechazo de
  bindings falsos, abstención, autorización, aprobación, denegación y
  reenvío del CAS tras perder su acuse.

### 2026-11-26 — Cierre al acercarse a un límite (ola 27, propuesta 10)

- **Problema.** Un run que usaba todas sus peticiones para ejecutar tools
  terminaba en un error aunque le quedara trabajo aprovechable.
- **Decisión.** Una capability opt-in mira los límites y medidas de cada
  ancestro antes de enviar una petición. Cuando cruza un margen consume
  ese paso para solicitar la salida. Quita las tools de función y proyecta
  un aviso al final. El diario C7 raíz acredita esa proyección.
- **Alternativas.** Sumar una petición tras el corte rompería los
  límites. Reservar una ayuda al acercarse al margen usa la admisión
  existente y deja el límite duro como autoridad.
- **Impacto y migración.** API candidata. Las policies requieren margen
  suficiente para el cierre. Composition y Flow durables rechazan la
  proyección con el guard vigente.
  [Migración](../guides/migration.md#close-before-a-run-limit)
- **Evidencia.** Modelos de prueba en sync, stream y C7. La conciliación de un
  cierre que no produce una salida válida impide una petición adicional.

### 2026-11-26 — Céntimos y admisión de gastos (ola 27, propuesta 3)

- **Problema.** La configuración pública mezclaba céntimos y microcéntimos.
  Un saldo agotado seguía permitiendo llamadas a Media y tools facturadas.
- **Decisión.** Las configuraciones y consultas usan céntimos. Reservas
  y liquidaciones redondean hacia arriba al microcéntimo y el techo
  PostgreSQL redondea hacia abajo. Los rechazos comparten el vocabulario
  de límites y falta de contabilidad. Media estima sobre unidades medidas.
  Las tools cotizan por llamada y liquidan el precio de su resultado.
  La reserva sin precio completo queda pendiente para conciliación.
  Una sentencia valida la política y reserva después del lock. Una
  liquidación que reduce saldo consumido usa el lock de la fila.
- **Alternativas.** Extender solo el límite retrospectivo mantendría la
  carrera entre réplicas. Cobrar automáticamente la cotización inventaría
  un precio para una llamada incierta. Un único snapshot tomado antes del
  lock de cuenta puede omitir el gasto que confirma otro cliente mientras
  se espera. Un cargo dentro de la reserva solo puede bajar el total.
- **Impacto y migración.** Convertir opciones y argumentos de la API
  candidata una vez. `max_budget_cents` y las tarifas de `CostGuard` ya
  usan céntimos. SQL, recibos anteriores y huellas C7 conservan su lectura.
  Las nuevas cotizaciones de tool son controles del host activo.
  [Migración](../guides/migration.md#enable-a-shared-spend-budget)
- **Evidencia.** Las pruebas cubren rutas directas, streaming, Media de
  loopback, ETS y PostgreSQL privado, incluidos recibos antiguos y
  rechazos de tools C7. En la sonda de la ola 26 con 256 intentos, el p95
  directo bajó de 405 a 218 ms. Un pool de cuatro conexiones acotó a cuatro
  los esperadores muestreados. El p95 de C7 con ese pool fue 2,65 s, con
  256/256 acuses. La factura real queda pendiente.

### 2026-11-26 — Prefijo del razonamiento preservado (ola 27)

- **Problema.** Cambiar instrucciones, tools o historial invalida thinking
  firmado. Haiku 5.5 devolvió 400 al editar el sistema. En GPT-6.2+, Responses
  puede retirar ítems con `prefix_mismatch`. Search, Gate, Summary y otros
  hooks pueden hacer esos cambios antes de llamar al modelo.
- **Decisión.** Declarar `ModelProfile.reasoning_binding: :prefix` y
  verificar en la frontera de ReqLLM. Comparar el contexto serializable de
  stock, las declaraciones en orden y la cadena de bloques. Omitir hasta el
  último bloque incompatible y conservar la cadena posterior si tiene un
  origen verificado. Informar las omisiones sin contenido. Summary fija el
  prefijo firmado por defecto.
- **Alternativas.** Congelar las tools impediría desbloquear el inventario.
  Las extensiones de proveedor para tools en línea no forman parte de los
  perfiles probados. Reintentar después de un 400 no detecta el caso Responses.
- **Impacto.** La huella vive en metadatos v5, sin cambiar los frames de
  C7. Una historia vieja sin huella conserva texto, llamadas y resultados.
  Su razonamiento ligado al prefijo se retira al reenviar. Un retry idempotente
  de modelo con bloques sin huella devuelve `:retry_model_request_changed`
  antes de reutilizar la clave.
  [Migración](../guides/migration.md#preserve-prefix-bound-reasoning)
- **Evidencia.** Loopback con ReqLLM 1.31.0 reproduce 400 y descarte.
  G3 en Haiku 5.5 obtuvo 400 antes, 200 y un reset después, y 200 al
  reenviar un prefijo intacto. Luna aceptó el cambio como control anterior
  a GPT-6.2. GPT-6.2 queda cualificado por loopback para este recorrido.
  [Anthropic](https://platform.claude.com/docs/en/build-with-claude/preserved-thinking/prefix-checks) · [OpenAI](https://developers.openai.com/api/docs/guides/keep-prefix-unchanged)

### 2026-11-26 — MCP Tasks sobre el efecto C7 (ola 27)

- **Problema.** Las llamadas MCP largas excedían el plazo de un POST. Un corte
  después del despacho dejaba el efecto incierto. El perfil de julio ya
  define creación por decisión del servidor, sondeo con resultado integrado
  y cancelación cooperativa. [SEP-2663](https://modelcontextprotocol.io/seps/2663-tasks-extension)
- **Decisión.** Cliente opt-in sobre la extensión vigente `2026-07-28`.
  Negocia la capacidad por petición y conserva el resultado síncrono cuando
  el peer lo entrega. C7 raíz persiste el ID remoto como deferral. El
  reconciliador recibe sus metadatos almacenados y consulta exclusivamente
  por ID con la misma identidad. El CAS liga el resultado y el hash de la
  deferral. Un corte antes del acuse persistido conserva incertidumbre.
- **Alternativas.** La revisión experimental de noviembre de 2025 usaba
  `tasks/result`; el perfil vigente integra la salida en `tasks/get`. La
  extensión asigna el ID en el servidor y no define una búsqueda por clave
  de cliente. La promoción al núcleo sigue en el roadmap. El borrador
  conserva el mismo ciclo y marzo tiene fecha objetivo de publicación.
  [Tasks de noviembre](https://modelcontextprotocol.io/specification/2025-11-25/basic/utilities/tasks) ·
  [Borrador de la extensión](https://tasks.extensions.modelcontextprotocol.io/specification/draft/tasks) ·
  [Roadmap MCP](https://modelcontextprotocol.io/development/roadmap) ·
  [Calendario 2027-03-30](https://voting.modelcontextprotocol.io/p/releases/2027-03-30)
- **Impacto y migración.** La capacidad es candidata y se habilita para runs
  nuevos. El modo contextual y el reconciliador participan en la huella.
  Se reutiliza el formato de deferral de Frame3. Las continuaciones previas
  usan su perfil de discovery original. Publicar Tasks requiere un backend
  de trabajos que confirme creación, custodia del ID y acceso por principal.
  [Migración](../guides/migration.md#opt-in-to-mcp-tasks)
- **Evidencia.** Loopback HTTP cubre fallback, negociación, cancelación y cortes
  en creación y sondeo. ETS y PostgreSQL privados comprueban la recuperación
  por ID tras reconstruir el cliente. La cualificación con un peer externo
  queda pendiente.

### 2026-11-26 — Asignaciones de C7 y guardrails de stream (LOAD-w26, 3 y 4)

- **Problema.** Abrir un claim pasaba el diario al worker para proyectar el
  ID del intento. El guard de stream procesaba un hash por delta y dividía
  el binario completo aunque cupiera en la ventana.
- **Decisión.** Proyectar el ID en el writer, reutilizar el uso vacío en el
  ámbito y evitar atributos de spans desactivados al preparar el turno.
  Usar los binarios que aprobó el guard para actualizar el hash por fase.
  Conservar los fragmentos y apartar de un buffer mayor cualquier resto
  que pueda quedar retenido al suspender la lectura.
- **Alternativas.** La recolección forzada añade trabajo a cada apertura.
  Cambiar el tamaño de la ventana alteraría el texto que valida el host.
- **Impacto.** Los recibos y los checks de plazo y lease conservan el orden
  de admisión. La huella diferencia fases, nunca certifica contenido vetado
  y cualquier terminal distinto vuelve a pasar por el guard.
- **Evidencia.** En 1.000 conversaciones C7, el worker mediano en la barrera
  bajó de 55,5 a 22,0 kB y el scope de 18,6 a 13,7 kB antes del GC del
  censo. Una regresión comprueba un cambio en la fase de narración que
  conserva la respuesta válida. [Carga](../guides/observability.md#reviewed-stream-load)

### 2026-11-26 — Política v1 y recuperación de Jobs tras pérdida de nodo (ola 27, propuesta 6)

- **Problema.** Tras rescatar una entrega, Lifeline volvía a leer el claim
  expirado y completaba la entrega en `:recovery_required`. Cada host
  tenía que escribir su propia política y volver a encolar el Job.
- **Decisión.** Añadir una política conservadora versionada. Usa un CAS
  autorizado para revocar, cerrar o preparar una resolución. La entrega
  persiste el siguiente paso con snooze del mismo trabajo de Oban.
- **Alternativas.** Encolar desde un barrido paralelo abre una ventana
  entre el CAS y la cola. La entrega persistida permite a Lifeline
  recuperar también esa frontera. El reloj del Store fija la valla
  independientemente de la edad que ve Oban.
- **Impacto y migración.** El host añade `recovery/2` para las definiciones
  que autoriza. Conserva los formatos C7, el esquema y el ID del Job.
  Los callbacks sin evidencia y entregas descartadas pasan al operador.
  [Migración](../guides/migration.md#enable-automatic-recovery-for-oban-jobs)
- **Evidencia.** ETS verifica cierre con intent retenido. Un peer ejecuta
  los Jobs y se detiene con entregas activas. Oban Lifeline en otro nodo
  recupera las mismas filas sobre PostgreSQL inline y segmentado.
  La matriz verifica lecturas, escrituras, consultas denegadas y casos
  que conservan incertidumbre.

### 2026-11-26 — Reanudación y ámbitos tras la adopción de Recovery (ADOPTION-w26 4, 5 y 9)

- **Problema.** Un rechazo inicial de gasto sin estimación completaba la
  entrega con el claim vivo. Los chats recuperados quedaban listos sin
  despertar y cada tenant exigía un worker propio.
- **Decisión.** Certificar el rechazo inicial y reprogramar la misma
  entrega según reloj, plazo y capacidad del diario. Rotar páginas entre
  ámbitos confiables. Una revisión lista cuyo recibo confirma recuperación
  puede solicitar una entrega tras autorizar `:resume`. Otro barrido
  puede repetir la entrega del mismo identificador y revisión.
- **Alternativas.** Una notificación emitida solo junto al CAS se pierde
  si cae el worker antes de encolarla. El barrido vuelve a observar la
  revisión y Oban deduplica el despertar generado.
- **Impacto y migración.** Actualizar lectores antes de escribir nuevos
  recibos de espera desconocida. El chat generado autoriza al actor
  `:system` con la fila y el ámbito de la conversación. La referencia
  sigue sujeta al claim. [Migración](../guides/migration.md#adopt-supervised-continuation-recovery)
- **Evidencia.** La entrega de Oban continúa sin un `wake/2` manual. Las
  matrices ETS, inline y segmentada prueban una pérdida de notificación y
  un reinicio de Recovery, y rechazan revisiones sin autorización.

### 2026-11-26 — Índice de candidatos para Recovery (LOAD-w26, hallazgo 1)

- **Problema.** El barrido abría los diarios de los claims vigentes.
  Con 10.000 claims y 100 vencidos, la sonda de tres réplicas observó
  más de 30.000 lecturas de diario.
- **Decisión.** Indexar por ámbito, horizonte efectivo y clave.
  La página usa el reloj del Store y busca cabeceras de claims vencidos
  o de estados inciertos. El CAS conserva la revisión y el recibo.
- **Alternativas.** Indexar el lease inicial del cuerpo pierde precisión
  tras la renovación. La fila pequeña permite indexar el horizonte vigente
  y mantiene el latido fuera de los fragmentos y el diario.
- **Impacto y migración.** La reconstrucción de cabeceras rellena las
  proyecciones que faltan en claims heredados. SQL 6 comprueba la cobertura
  bajo bloqueo de escritura y añade el índice. Los nuevos claims escriben
  la proyección en la misma transacción. Doctor comprueba el esquema y la
  cobertura con `--check-recovery`. [Migración](../guides/migration.md#index-postgresql-recovery-candidates)
- **Evidencia.** En 600 llamadas de la sonda LOAD-w26, las lecturas de
  diario bajaron de 30.267 a 563 y las sentencias por llamada de 55,6 a
  4,2. Ambas pasadas confirmaron un recibo por cada uno de los 100
  claims vencidos. El p95 incluye páginas vacías tras agotar candidatos.

### 2026-11-26 — Cualificación G3 de multimedia (ola 26)

- **Problema.** La matriz de la ola 25 usaba respuestas simuladas. TTS-1 real
  entregó WAV con longitudes RIFF y de datos abiertas.
- **Decisión.** Mantener los bytes recibidos en el artefacto de la tool.
  El arnés valida una copia con las dos longitudes completas y conserva el
  WAV original. Los IDs Files API se comparan en memoria y se borran al cerrar.
- **Alternativas.** Completar las longitudes en `Media` modificaría el payload
  de stock y requeriría mantener tratamiento específico de contenedores.
- **Impacto.** Los hosts que entreguen WAV a decodificadores estrictos
  pueden finalizar las longitudes en su copia.
- **Evidencia.** Cuatro casos contra OpenAI y Anthropic con ReqLLM 1.31.0,
  once peticiones de modelo y media. Files API confirma tres borrados.
  Vertex OCR requiere un proyecto regional habilitado.
  [Matriz](../guides/models-and-limits.md#qualify-media-providers)

### 2026-11-26 — Admisión por frame C7 (ola 26, riesgo 2)

- **Problema.** La definición, el runtime y la recuperación repetían el cruce
  de capacidades por frame. Los diagnósticos podían divergir al ampliar C7.
- **Decisión.** Compartir la disponibilidad y los motivos de rechazo en
  `Continuation.Capabilities`. Conservar los límites especiales de la raíz,
  los delegados y los workflows en sus fronteras de admisión.
- **Alternativas.** Unificar los reducers o el formato de frame mezclaría
  pruebas de diarios con estructuras y compatibilidad distintas.
- **Impacto.** Flow conserva el detalle `:composition` en los guardrails.
  Una escritura con consulta declarada conserva la vía de reconciliación.
  Los códigos, el formato persistido y las referencias v1 siguen vigentes.
- **Evidencia.** Propiedades reducibles con StreamData sobre ETS y una
  muestra en PostgreSQL privado inline y segmentado. Se comprueban
  revisión, valla, acuses, desenlaces, retry de lecturas, reconciliación
  de escrituras, uso cualificado y reanudación v1.

### 2026-11-26 — Bordes de la QA de la ola 25

- **Problema.** La conciliación podía publicar un terminal vetado. ETS y
  PostgreSQL discrepaban al renovar una época sustituida. La QA reprodujo
  narración duplicada, errores de turno invisibles, unidades mal proyectadas
  y rutas de Eval capaces de sobrescribir el baseline. G3 observó un WAV
  abierto. El guard y la tool del clasificador omitían el saldo heredado.
- **Decisión.** Leer el acuse de conciliación y revisar su respuesta como
  buffered antes de entregarla. El CAS de fallo conserva el resultado del
  proveedor y su contabilidad. La renovación coteja la época. Chat y SSE
  llevan el diagnóstico público y un ID estable para narración. Las
  razones distinguen fragmentos de bytes y usan `:requests` en vivo. La
  prueba persistida de admisión conserva el campo de límite `request_limit`.
  Las unidades parciales conservan evidencia. Eval coteja archivos y Media
  finaliza las longitudes RIFF abiertas. Cada inferencia del clasificador
  aplica el protocolo de reserva y liquidación común.
- **Alternativas.** Exigir un guard adicional de salida dejaría el contrato
  de ventanas incompleto. Deduplicar por texto confundiría deltas iguales.
  Comparar rutas como texto perdería alias del sistema de archivos.
  Registrar un WAV abierto mantiene el rechazo de lectores estrictos.
- **Impacto y migración.** Ajustar lectores de chat, razones de límite y
  cobertura. Los datos C7 existentes sirven para identificar la respuesta.
  La configuración del host conserva la autoridad de `:model_ref`.
  [Migración](../guides/migration.md#apply-the-wave-25-qa-fixes)
- **Evidencia.** Regresiones de conciliación y lease en ETS y PostgreSQL
  inline y segmentado. Sondas de QA, SDK 7, CLI, medios en loopback y
  estabilidad del mapa público.

### 2026-11-26 — Asignaciones de Telemetry y prefijos de stream (LOAD-w25, 2, 3 y 6)

- **Problema.** Los intentos de modelo añadían asignaciones antes del
  despacho. El progreso por demanda ensamblaba y enviaba todo el prefijo
  en cada fragmento.
- **Decisión.** Preparar la metadata del intento directamente y proyectar
  los atributos de traza cuando se configuran. Acusar deltas y uso en el
  guardián. Reutilizar la base si la contabilidad coincide y el progreso
  es independiente de Plan y del writer C7. Formar los binarios del
  parcial al reconstruir un fallo. En el callback público, extender el
  binario de la fase que cambió.
- **Alternativas.** Omitir eventos sin receptores activos haría depender
  la observación del momento de suscripción. Enviar la lista completa de
  fragmentos seguiría copiando el prefijo entre procesos.
- **Impacto.** El intento se correlaciona con el span GenAI v0.1.0 y el
  stop publica la cobertura de uso común. El ACK precede a la entrega.
  Las vistas públicas reciben binarios completos por fase y el parcial del
  guardián proyecta la cobertura mediante `UsageCoverage.incomplete/1`.
- **Evidencia.** En el censo de 1.000 chats, el worker mediano pasó de
  68,2 a 21,9 kB en dos muestras y a 55,4 kB en la tercera. Con 4.096 deltas
  por fases, la mediana por demanda pasó de 359 a 51 ms.
  [Mediciones](../guides/observability.md#model-attempt-and-stream-load)

### 2026-11-26 — Validación del CAS C7 bajo carga (ola 26, carga 1 y 5)

- **Problema.** Al ampliar un Flow, la validación recorría el ledger completo
  para cada rama. Una transición en PostgreSQL volvía a validar el diario
  que acababa de leer bajo el lock.
- **Decisión.** Proyectar los nodos desde un ledger validado y reutilizar
  los frames e historiales idénticos dentro del CAS. Calcular las reservas
  de cierre desde el candidato y el tamaño exacto de JSON. La restauración
  y el acuse conservan sus validadores.
- **Alternativas.** Una caché entre CAS tendría que invalidarse al cambiar
  de revisión, dueño o lease. Agrupar escrituras movería las fronteras
  donde se confirma el intent y el outcome de cada efecto.
- **Impacto y migración.** Los despliegues pueden actualizar los lectores y
  los escritores por separado con los formatos y el DDL de C7 vigentes.
- **Evidencia.** Trazas de los validadores, restauraciones de 2.3.0 y pruebas
  de pérdida de acuse y capacidad de cierre. La sonda ETS llena las 32
  plazas en 9,7 s frente a 40,1 s en la base. La de PostgreSQL inline
  registra siete UPDATE por turno y un p95 de 380 ms frente a 418 ms.
  [Mediciones](../guides/observability.md#continuation-transition-load)

### 2026-11-26 — Clasificadores de decisión (ola 26, propuesta 7)

- **Problema.** Una clasificación con `Judge` requiere un run de agente.
  ReqLLM stock ofrece protocolos de decisión con una salida tipada.
- **Decisión.** Admitir una clase acotada con uso cualificado. Compartir los
  límites del árbol en guards vivos y la contabilidad de Eval en grading.
- **Alternativas.** Clasificar en un guard C7 requeriría intents propios.
  Una tool usa los recibos existentes. El selector de Flow sigue siendo puro.
- **Impacto y migración.** API candidata aditiva. Los hosts versionan la
  configuración de la tool y preparan la etiqueta antes de iniciar Flow.
  [Migración](../guides/migration.md#adopt-decision-classifiers)
- **Evidencia.** `classifier_test.exs` cubre el transporte stock contra
  loopback, los límites del run, el veredicto y el efecto C7.

### 2026-11-26 — Recuperación supervisada y drenaje local (ola 26, propuesta 3)

- **Problema.** Los hosts debían recorrer y recuperar claims a mano. La
  parada de un dueño interrumpía su turno y podía dejar el claim pendiente.
- **Decisión.** Supervisar la recuperación por ámbito y aplicar las
  decisiones del host mediante los comandos C7 autorizados. Drenar
  los dueños locales cerrando la admisión y esperando sus checkpoints.
- **Alternativas.** Inferir el vencimiento del reloj local permite
  decisiones prematuras si los relojes divergen. Reejecutar desde el
  escáner duplicaría el camino de despacho del runtime.
- **Impacto y migración.** Añadir el recuperador como hijo del host y llamar
  al drenaje antes de parar el gestor. Ambos usan el diario y los acuses
  existentes. [Migración](../guides/migration.md#adopt-supervised-continuation-recovery)
- **Evidencia.** Las pruebas usan ETS y PostgreSQL privado con ambos
  layouts. Cubren el horizonte renovado, dos recuperadores, la conciliación
  de escrituras, el rechazo del replay y una adopción tras el drenaje.

### 2026-11-26 — Programas de tools y umbral de heap (ola 26, propuesta 12)

- **Problema.** Encadenar un retorno intermedio exigía otra petición de
  modelo. El timeout de una tool acotaba el tiempo de su tarea.
- **Decisión.** Una capability candidata ejecuta una secuencia JSON
  finita y resuelve bindings desde valores aceptados. Cada paso comparte
  la autoridad y el presupuesto de la petición. `max_heap_bytes` aplica
  el umbral de OTP, incluidos los binarios compartidos.
- **Alternativas.** Reservar los lenguajes generales para Sandbox reduce
  la superficie del intérprete embebido. El replay de un programa C7
  requiere identidad, reservas y evidencia persistida por paso.
- **Impacto y migración.** El host opta por CodeMode en agentes live y
  fija los umbrales en las tools que los necesitan. C7 lee los controles
  operativos de la definición activa. [Migración](../guides/migration.md#set-tool-heap-thresholds-and-adopt-code-mode)
- **Evidencia.** Las pruebas cubren uso y plazas, inventario ofrecido,
  guardrails, referencias y terminación de tareas. La matriz C7 verifica
  los acuses de agente, Composition y Flow con ETS y PostgreSQL.

### 2026-11-26 — Presupuesto monetario por tenant (ola 26, propuesta 8)

- **Problema.** Dos turnos paralelos pueden pasar sus límites locales
  retrospectivos y gastar el mismo saldo del tenant. Una respuesta perdida
  impide saber cuánto se facturó.
- **Decisión.** Un adaptador confirma una reserva por intento antes del
  despacho. PostgreSQL serializa por cuenta y conserva las reservas
  inciertas al renovar la ventana. Una conciliación autorizada puede
  cerrar una reserva con un importe verificado.
- **Alternativas.** El límite retrospectivo sigue acotando un árbol, pero
  no comparte reservas. El TTL de cuotas protege la concurrencia y los
  tokens por minuto. Dejar vencer un posible cargo perdería evidencia.
- **Impacto y migración.** Configuración optativa en la definición del
  agente. Las nuevas tablas de saldo pertenecen al host. C7 conserva su
  versión y los Jobs pueden retener un rechazo de saldo tipado.
  [Migración](../guides/migration.md#enable-a-shared-spend-budget)
- **Evidencia.** Pruebas de orden C7, acuse perdido, sync, stream, Fallback,
  liquidación parcial, pools concurrentes y aplazamiento Oban en
  PostgreSQL privado. La factura de cada proveedor queda fuera de esta
  cualificación.

### 2026-11-26 — Latidos C7 con PostgreSQL bajo carga (ola 25, carga 4)

- **Problema.** Una ráfaga de renovaciones sincronizadas ocupaba el pool
  mientras cada latido caliente ejecutaba siete sentencias.
- **Decisión.** Derivar los timeouts de una muestra del reloj de SQL.
  Tras bloquear la raíz, leer juntos la proyección, el esquema y el
  reloj en una sentencia nueva. Adelantar el primer latido por registro
  e intento y conservar la cadencia posterior de media ventana.
- **Alternativas.** Leer la proyección en la misma sentencia del bloqueo
  puede omitir el horizonte confirmado durante la espera. Escalonar cada
  latido por adelantado añadiría carga sostenida.
- **Impacto y migración.** La temporización se deriva del claim. La
  misma fila y el mismo protocolo CAS sirven para registros existentes.
- **Evidencia.** La sonda de 500 escritores con ambos layouts mide las
  ráfagas y toma la hora de llegada al Store. Las pruebas fuerzan
  un lock en disputa y el vencimiento tras adquirirlo.
  [Mediciones](../guides/observability.md#continuation-lease-renewals)

### 2026-11-26 — Ventanas de retención para el guardrail de stream (ola 25, propuesta 4)

- **Problema.** La revisión final permitía que los deltas llegaran a
  consumidores de eventos antes del veredicto. El chat con guard de salida
  ocultaba todo el borrador.
- **Decisión.** Añadir `:stream` con una ventana acotada de texto y
  narración. Publicar tras el check y marcar los deltas que la vista puede
  mostrar. Una divergencia del terminal se vuelve a revisar antes de
  cassettes, OTel e historial. El veto corta la petición y cierra su intent
  con uso cualificado. El guard de salida gobierna la entrega final.
- **Alternativas.** La revisión por delta deja el contexto sujeto a la
  fragmentación del proveedor. Esperar la respuesta completa impide mostrar
  progreso y alarga la retención. Las ventanas disjuntas acotan ambos costes.
- **Impacto y migración.** Opt-in. Frame3 añade límites a las reglas de
  stream y una variante de cierre. Los lectores nuevos aceptan inventarios
  anteriores. Actualizar los lectores antes de habilitar la etapa.
  [Migración](../guides/migration.md#enable-reviewed-stream-drafts)
- **Evidencia.** Tests con fragmentos UTF-8, narración, corte en un socket
  local, cassettes, OTel opt-in, reanudación en ETS y PostgreSQL privado,
  goldens del generador y remount en LiveView.

### 2026-11-26 — Niveles de estabilidad de la API (ola 25, punto 2)

- **Problema.** El mapa declaraba estables todas las APIs públicas aunque
  la cualificación solo cubre parte de la superficie. El contrato de
  coordinación llamaba experimentales a Composition y Flow.
- **Decisión.** Estable aplica SemVer estricto. Candidata admite rupturas
  en una versión menor con migración. Interna identifica la implementación
  oculta. Un ensayo de adopción y una cualificación real del contrato
  sustentan la promoción.
- **Alternativas.** Una sola categoría pública exigiría congelar
  integraciones que aún tienen evidencia parcial. Ocultar esas APIs
  impediría documentar y ensayar su adopción.
- **Impacto y migración.** Los consumidores pueden fijar el minor cuando
  usan una API candidata y revisar su migración al subirlo. El cambio se
  limita a la política de compatibilidad y la referencia de API.
  [Migración](../guides/migration.md#check-the-api-stability-tier)
- **Evidencia.** `ADOPTION-w*.md`, `EVIDENCE-w*.txt` y G3 sustentan el mapa
  de §3. El test comprueba las etiquetas públicas a partir de los módulos
  compilados y ExDoc forma los grupos con esos metadatos.

### 2026-11-26 — Admisión y desenlaces tras el QA de la ola 24

- **Problema.** El presupuesto del diario rechazaba lotes pequeños por el
  factor de escape. Un dueño directo devolvía conflicto tras un cancel
  confirmado. Logger se reinstalaba sobre stdout al arrancar el host. El QA
  encontró huecos en CAS de Session, descriptores Store, etiquetas y Jobs.
- **Decisión.** Medir las proyecciones del resultado JSON canónico con su cota
  real de escape y mantener las reservas. Compartir la comprobación del
  recibo de cancelación. Redirigir la consola también al arrancar. Cotejar
  los descriptores y usar el mismo diagnóstico de esquema en Doctor y Jobs.
- **Alternativas.** Un límite por número de llamadas ignora su retención.
  Traducir todo conflicto a cancelación perdería la causa de otros rechazos.
  Redirigir Logger tras el arranque deja escapar los avisos de inicio.
- **Impacto y migración.** Cambian el diagnóstico de lotes y el resultado
  de cancelación confirmado. Ajustar el presupuesto o la retención de la
  hoja. La etiqueta inválida de modelo pasa a `"other"`. Los adaptadores
  de cabeceras pueden usar el predicado público del Store.
  [Migración](../guides/migration.md#handle-durable-workflow-tool-batches-and-cancellation)
- **Evidencia.** Regresiones de lotes, cancelación viva, CAS y namespaces,
  arranque en un proceso Mix nuevo, etiquetas y DDL de Jobs.

### 2026-11-26 — Casos de regresión desde terminales de agente (ola 25, punto 10)

- Los casos se escribían a mano y la copia del resultado podía arrastrar
  contenido sensible, el estado del modelo y datos provisionales.
- `Eval.Case.from_run/2` requiere un redactor antes de extraer datos. El
  resultado conserva el estado del terminal, el origen y los campos
  redactados. Los resultados provisionales y efectos no asentados quedan
  fuera de la captura. `ExAgent.Case` usa la evidencia existente de Eval
  y admite guiones deterministas.
- Inferir un cassette del terminal perdería la configuración del modelo,
  los parámetros efectivos y la secuencia de peticiones. El harness
  redactado graba el v4 vigente. El lector C7 y el informe Eval conservan
  sus formatos.
- El cambio es aditivo. Para un nuevo caso, autoriza la entrada, redacta y
  graba desde el harness de prueba. [Migración](../guides/migration.md#turn-a-production-incident-into-a-regression)
- Las regresiones cubren privacidad, resultados de run y stream, una
  muestra Online y lectura C7. La sonda de guía reproduce la respuesta
  incorrecta y el arreglo de aplicación con el mismo cassette v4.

### 2026-11-26 — Reductor de chat y streaming HTTP (ola 25, propuesta 5)

- **Problema.** Cada host generado copiaba la lógica del cursor, del
  historial y de los acuses. El remontaje solo recuperaba la respuesta
  provisional. La receta SSE exigía escribir el transporte en cada host.
- **Decisión.** `ExAgent.Chat` reduce páginas y eventos por ámbito y emisor.
  `Chat.Reader` aplica las lecturas del dueño. Server conserva respuesta
  y narración por separado. Cada delta lleva su política de salida. La vista
  guarda el cursor y entrega operaciones de filas. El Plug SSE opcional
  usa demanda y el encoder AI SDK v7 emite UI Message Stream v1.
- **Alternativas.** Mantener la proyección copiada obliga a regenerar para
  cada corrección. Consumir eventos crudos abre contenido de tools y de
  candidatos protegidos. La recuperación usa páginas y acuses existentes.
- **Impacto y migración.** Regenerar `ChatLive.Show` desde el mismo host y
  portar sus personalizaciones. Las páginas y deltas ganan campos
  aditivos. El formato persistido de la conversación sigue vigente.
  [Migración](../guides/migration.md#adopt-the-shared-chat-view)
- **Evidencia.** Particiones de replay, proyección de privados, desconexión
  y cancelación con recibos en las pruebas de chat. Consumidores generados
  con y sin auth en `gen-live` con PostgreSQL privado y TestModel.

### 2026-11-26 — Perfil OpenTelemetry GenAI v0.1.0 (ola 25, propuesta 6)

- **Problema.** El pin K5 ya incluía convenciones de workflow, compactación,
  Memory, Plan y separación de histogramas que ExAgent todavía no aplicaba.
  La etiqueta publicada está 22 commits por delante. Entre ambos puntos
  cambian el requisito de atributos estructurados, la invocación remota y
  el estado JSON-RPC de MCP. Los spans de petición directa carecían del ID
  del despacho.
- **Decisión.** Fijar el perfil a `d0e74ba6c48bcc4ded473b1828a8212f06b23753`.
  Flow y Composition usan `invoke_workflow`. Cada despacho se correlaciona
  con Telemetry. Solo una proyección con compactación demostrada lleva el
  indicador GenAI. Memory y Plan instrumentan sus operaciones reconocibles.
  La opción `metrics` usa listas cerradas de nombres. El bridge traduce los
  instrumentos stock y evita volver a medir un despacho ya instrumentado.
- **Alternativas.** La doble emisión duplicaría series durante la migración.
  La API Erlang 1.5 valida atributos escalares y listas homogéneas. El
  contenido opt-in conserva su JSON acotado en atributos de ExAgent.
  El uso sin evidencia permanece ausente.
- **Impacto y migración.** Actualizar selectores de panel, métricas y redactores
  de exportación. Se conservan los formatos persistidos.
  [Migración](../guides/migration.md#move-dashboards-to-genai-v0-1-0)
- **Evidencia.** La comparación parte de la etiqueta publicada y sus
  definiciones YAML. Las pruebas recorren el SDK y el transporte OTLP local.
  [Etiqueta v0.1.0](https://github.com/open-telemetry/semantic-conventions-genai/releases/tag/v0.1.0)

### 2026-11-26 — Admisión de recuperación C7 (auditoría de la ola 25, puntos 1–4)

- **Problema.** El retry retiraba un intent aunque el adaptador rechazara
  la clave. El agente admitía referencias abreviadas y confundía una
  revisión pendiente con una obsoleta. Fallback podía persistir una hoja
  sin lector. Para consultar el lease se exponía el diario completo.
- **Decisión.** Tras autorizar un retry de modelo, validar la petición
  capturada y el códec de la hoja usando la proyección del comando. El Store
  arbitra el CAS y el tiempo. Compartir la validación y el cotejo v1 con
  Server, Flow y Composition. Proyectar el horizonte del Store en
  `:lease_until` y comprobar ambas aridades al grabar cada hoja de Fallback.
- **Alternativas.** Validar al reanudar deja retirado el intent ante un
  rechazo. Deducir el run actual de una referencia abreviada pierde el
  vínculo con la decisión original. Leer el cuerpo interno del diario acopla
  al operador a su formato.
- **Impacto y migración.** Resolver las referencias abreviadas contra la
  decisión autorizada. Proporcionar la hoja confiable en los retries nuevos
  y un lector compatible para diarios de Fallback existentes. Los planes y
  acuses anteriores siguen siendo utilizables.
  [Migración](../guides/migration.md#migrate-continuation-recovery-calls)
- **Evidencia.** Regresiones de rechazo, conciliación del intent, revisión de
  aprobación, codec anidado y horizonte desplazado en ETS y PostgreSQL 17.4
  privado inline y segmentado. La entrega de Jobs se prueba con Oban.

### 2026-11-26 — Unidades de uso y multimedia sobre ReqLLM (ola 25, propuesta 9)

- **Problema.** La gramática de uso solo cubría tokens. Stock ya expone
  duración, artefactos y OCR, y codifica los IDs Files API de Anthropic.
  Una duración inferida de segmentos tiene procedencia distinta de
  los caracteres que cuenta el host.
- **Decisión.** Mapa opcional con cinco claves y evidencia por unidad.
  Los milisegundos enteros permiten sumar sin depender del orden.
  Las tools escriben un sobre UTF-8 versionado en el ResultStore bajo el
  run. La transcripción de adjuntos se invoca explícitamente. Anthropic usa
  el constructor y los guards de referencias existentes.
- **Alternativas.** Incluir estas medidas en `details` perdería procedencia
  y cobertura al sumar, persistir o publicar eventos. Un mapa abierto
  permitiría dimensiones sin unidad ni cardinalidad compartidas.
- **Impacto y migración.** Los lectores con esquemas exhaustivos aceptan
  `units` opcional. Los registros históricos conservan su forma y restauran
  con mapa vacío. Los límites de tokens y coste conservan su semántica.
  [Migración](../guides/migration.md#preserve-non-token-media-usage)
- **Evidencia.** Audio binario y multipart, imágenes, OCR y referencias
  Anthropic por loopback. Pruebas de uso en cassettes, restauración C7 y
  control de cuota. La cualificación real de la ola 26 consta en la misma
  [matriz](../guides/models-and-limits.md#qualify-media-providers).
  [ReqLLM](https://req-llm.hexdocs.pm/ReqLLM.html) ·
  [Files API](https://platform.claude.com/docs/en/build-with-claude/files)

### 2026-11-26 — Cobertura, cancelación y límites de uso por ejecución (ola 25, puntos 5–7)

- **Problema.** El mismo uso vacío producía `:partial` en el run y
  `:unknown` en intento y Job. Una respuesta sin uso podía parecer
  reportada. Al restaurar el dueño se perdía el parcial de una cancelación
  confirmada. Solo Server aceptaba un límite por ejecución.
- **Decisión.** Proyectar uso y coste con las mismas reglas de evidencia
  en cada superficie. El marcador de uso parcial exige un subtotal.
  Usar el scope del frame para los parciales confirmados de C7. Compartir
  con Server la validación y el estrechamiento de límites de la llamada.
- **Alternativas.** Completar los vacíos con ceros altera la liquidación.
  Derivar uso de la historia de conversación mezcla turnos y pierde las
  admisiones sin respuesta. Exigir un agente distinto por turno delega
  al host la aplicación de los mínimos.
- **Impacto y migración.** Admitir `:unknown` en reductores y conservar
  subtotales y ceros acreditados. Esto incluye el resultado de OpenAI Chat
  buffered sin `usage`, que pasa de `:partial` y calidad `"normalized"` a
  `:unknown` y calidad `"unknown"`. Las cancelaciones restauradas incluyen
  `payload.partial` cuando hay evidencia del turno. Los formatos C7, de
  mensajes y de Eval conservan sus lectores.
  [Migración](../guides/migration.md#read-qualified-usage-and-tighten-run-limits)
- **Evidencia.** Pruebas de sync, stream, Job, Event v2 y Telemetry para uso
  ausente, subtotal, total y precio. El dueño original y el restaurado
  cancelan por el mismo ID de su respectivo turno en ETS y los dos
  layouts PostgreSQL. Se ejecutan las barreras de cancel y finish.

### 2026-11-26 — Contrato de efecto de las tools (ola 25, punto 1)

- **Problema.** Una consulta con un intent sin desenlace exigía la misma
  aceptación de duplicados que una escritura. La clave de idempotencia
  llegaba después del primer intento, cuando ya era tarde para registrar
  esa identidad en el servicio.
- **Decisión.** Ligar la clase de efecto y la clave al despacho. Una lectura
  incierta admite otro intento autorizado. Una escritura puede aportar una
  consulta de conciliación por clave. El Store conserva la evidencia y
  arbitra la revisión. La autoridad del host se mantiene.
- **Alternativas.** La deduplicación depende del servicio. Las pistas MCP
  describen el catálogo y requieren la confianza del host para decidir
  una recuperación. Una lista de excepciones por adaptador repetiría
  el caso de Sandbox.
- **Impacto y migración.** Las tools y los intents históricos se restauran
  como escrituras. La clave ya está disponible en el primer despacho.
  [Migración](../guides/migration.md#declare-tool-effects-and-recover-by-key)
- **Evidencia.** La base falla al leer la clave inicial, la clase o la
  anotación MCP. Las regresiones cubren intents interrumpidos, autorización
  y uso desconocido en agente, Composition y Flow. Las falsaciones
  comprueban también la huella de la clase y la conciliación incierta.

### 2026-11-26 — Referencia de decisión para reanudaciones del Server (ola 24, punto 1)

- **Problema.** Un trabajo de Oban de la aprobación A ejecutó la tool de B.
  Las dos aprobaciones pertenecían a la misma conversación.
- **Decisión.** `Server.resume(server, reference, opts)` recibe la referencia
  v1 de la decisión y la coteja antes de admitir la ejecución. La transacción
  del chat encola esa referencia. El claim conserva vida, run y revisión.
- **Alternativas.** Consultar la pausa vigente o deduplicar por conversación
  pierde el vínculo con la aprobación que encoló el job. Hacer opcional
  la referencia conserva ese riesgo para otros hosts con entrega diferida.
- **Impacto y migración.** Pasar `:continuation` al Server y reemplazar
  productores y workers del chat antes de reactivar la cola. El worker
  cancela los jobs sin referencia. Recuperar cada entrega antigua con
  evidencia de su decisión original o conciliación explícita. Los registros
  y comandos C7 históricos siguen siendo legibles.
  [Migración](../guides/migration.md#bind-queued-chat-resumes-to-their-approval)
- **Evidencia.** La carrera ejecuta B en la base en ETS y PostgreSQL inline
  y segmentado. La regresión rechaza A y una revisión anterior del mismo
  run. La prueba del claim conserva vida y revisión y cambia solo el run.
  Gen-live prueba las dos variantes en un Repo privado con Oban y TestModel.

### 2026-11-26 — Suite de contrato de snapshots para Stores propios (ola 24, punto 8)

- **Problema.** Un adaptador que anunciaba `snapshot_cas: true` sobrescribió
  la revisión 2 con la 1. Las pruebas de aislamiento y páginas requerían
  fixtures internas del repositorio.
- **Decisión.** Distribuir `ExAgent.Store.ContractCase` en `lib/`. La macro
  registra pruebas ExUnit sobre la API pública con un descriptor por test.
  CAS respeta el anuncio de `Store.capabilities/1`. Session y cabeceras
  usan los callbacks disponibles. La limpieza cubre el borrado explícito.
- **Alternativas.** Copiar casos de ETS y PostgreSQL obliga al consumidor a
  mantener fixtures de ambos backends. Exigir una interfaz de reloj para la
  suite añadiría un contrato de caducidad que el Store de snapshots no ofrece.
- **Impacto y migración.** API aditiva. El autor aporta su descriptor de prueba
  en el setup de ExUnit. La cualificación de C7 corresponde a los integrados.
- **Evidencia.** La suite se ejecuta con ETS, PostgreSQL 17.4 privado y un
  Store mínimo sin CAS. La sonda con CAS anunciado falla en revisión obsoleta
  y colisión concurrente.
  [Guía](../guides/durability-and-approvals.md#test-a-custom-store)

### 2026-11-26 — Desenlace y recuperación visibles (QA de la ola 23)

- **Problema.** Un abort podía esconder el finish confirmado. Un cierre
  externo y un latido fallido dejaban al dueño y al chat bloqueados. Un
  modelo despachado salía con cero admisiones. Stdio ignoraba peticiones
  MCP con `params` o ID inválidos.
- **Decisión.** Ordenar finish y cancel en el CAS y publicar el recibo
  ganador. Adoptar el cierre externo de la misma ejecución. Tomar el
  contador del ledger. Reintentar rechazos de latido confirmados dentro
  del lease. Exponer el bloqueo en el chat y responder `-32600` por stdio.
- **Alternativas.** Parar primero pierde el resultado que aún tiene el
  worker. Prohibir `decide(:cancel)` sobre claims vivos restringiría la
  operación existente. Un timeout de pool de 1 ms corta la conexión.
- **Impacto y migración.** `:run_not_active` también cubre un finish
  confirmado anterior al abort. Los consumidores de `Protocol.decode/1`
  pueden recibir `{:invalid_request, id}`. Portar la vista de recuperación
  al host. Los formatos persistidos se conservan.
  [Cancelación](../guides/migration.md#cancel-an-agent-turn-with-a-lost-model-response) ·
  [Lease](../guides/migration.md#use-independent-continuation-deadlines) ·
  [MCP](../guides/migration.md#handle-malformed-mcp-stdio-requests)
- **Evidencia.** Barreras de ACK en ETS y PostgreSQL inline y segmentado.
  Fallos de latido, reconexión del chat y peticiones stdio junto a una
  llamada pendiente.

### 2026-11-26 — Flow con manifiesto de elementos (ola 24)

- **Problema.** Flow fija todas las ramas en la definición y les pasa la misma
  entrada. Un lote de documentos variable requiere una definición por lote,
  aunque todos los elementos ejecuten el mismo agente.
- **Decisión.** `Flow.new(kind: :map, template: step, max_items: n, ...)` usa
  un descriptor de rama de Composition sin mapper. Sus referencias versionadas
  ligan el agente, la política, el modelo y la salida. `Flow.run/3` recibe
  `[%{id: id, input: json}]` en orden de ejecución. También acepta las claves
  JSON equivalentes. Los IDs son cadenas UTF-8 únicas de 1 a 512 bytes.
  `max_items` acepta 1..32 y vale 32 por defecto. Se admite un lote vacío.
  Una lista inválida devuelve `{:invalid_flow_manifest, cause}`. Rebasar el
  conteo devuelve `{:flow_manifest_limit, n}`. El manifiesto entero tiene
  un tope de 65 536 bytes JSON, con el error `{:flow_manifest_bytes_limit, n}`.
  Los elementos con entrada de texto se pasan tal cual. Los demás se pasan
  como texto JSON canónico. `:step_options` usa el ID de la plantilla y se
  aplica a todos los elementos. El modo `:collect` es el predeterminado.
  El merge opcional recibe los outcomes por ID de elemento y en el orden del
  manifiesto. Sin merge, `Result.output` es esa lista. `Result.steps` sigue
  el mismo orden y muestra el prompt de las ramas ya admitidas.
- **Alternativas.** Un callback que descompone la entrada introduciría otra
  fase de host con recuperación incierta. El host entrega la lista explícita.
  El CAS de creación la confirma junto con la identidad de la plantilla y el
  orden de admisión, antes de reclamar y despachar. En adelante se lee del
  frame. La entrada raíz del frame es `nil`. Cada rama coteja su índice, ID,
  prompt y referencias con el manifiesto y la plantilla. Se reutilizan el
  scheduler, el veto y la cancelación de Flow. Cada elemento usa su ID en la
  ruta de cassette v4. `retry_effect` reenvía una petición de su propia hoja
  con aceptación explícita del riesgo. Las ramas confirmadas se conservan.
- **Impacto y migración.** La definición portable v2 identifica `kind: "map"`
  y añade la plantilla y el tope al fingerprint. Frame11 con binding v1
  conserva su gramática. Frame11 con binding v2 incluye el manifiesto. Actualizar
  los lectores antes de escribir esta variante en un Store compartido.
- **Evidencia.** `flow_manifest_test.exs` cubre la pérdida del ACK de creación,
  el enlace de entrada y orden, los límites, el veto y las rutas de cassette.
  `workflow_model_recovery_test.exs` mata al dueño en ETS y PostgreSQL 17.4
  privado inline y segmentado. Comprueba el reintento por hoja y la cancelación.
  `published_continuation_restore_test.exs` restaura Frame11 previo.

### 2026-11-26 — Telemetry por intento de modelo (ola 24, punto 6)

- **Problema.** Con un 429 en el primario y éxito en el respaldo, el par
  de la petición lógica solo mostraba la identidad configurada del primario.
- **Decisión.** Emitir inicio y cierre por hoja desde `ModelAttempt`, junto
  al marcador de despacho de la traza. El cierre recoge el uso propio y su
  cobertura. El cassette reproducido solo cuenta en la petición lógica.
- **Alternativas.** Derivar intentos de los eventos de reintento pierde el
  primer despacho y los rechazos previos al callback. Derivarlos del bridge
  excluye otros modelos y cuenta otra frontera.
- **Impacto y migración.** Eventos y series aditivos. Los nombres
  `exagent.model.request.*`, `exagent.model.attempt.*` y `gen_ai.client.*`
  tienen un origen cada uno. Una muerte del worker sin cleanup puede impedir
  el stop. [Migración](../guides/migration.md#measure-model-attempts)
- **Evidencia.** Pruebas de Telemetry y del reader OTel local con uso parcial,
  cancelación de stream, reintentos de Fallback, redacción y cassette.

### 2026-11-26 — Fases de asistente en OpenAI Responses (ola 24, prioridad 3)

- **Problema.** JSON y SSE de loopback con ReqLLM 1.31.0 devolvieron
  las fases. El run concatenaba ambas y podía finalizar tras una
  narración sola. SSE publicaba ambas como texto de respuesta.
- **Decisión.** Tipar la fase en `Part.Text`. Enviar narración por
  `:commentary_delta` y reservar el texto de respuesta para output,
  validación y previews. Solo el terminal completo puede avanzar el paso.
  Los frames estructurales consumen el terminal confirmado con un CAS
  sin añadir un prompt. El replay nativo usa el encoder de stock.
- **Alternativas.** Separar solo los deltas dejaría contaminado el
  terminal, incluso al restaurar C7. Interpretar el wire duplicaría la
  autoridad de ReqLLM y la evidencia de R1.2.
- **Impacto y migración.** Las vistas de texto filtran la fase. Los registros
  sin el campo JSON conservan su interpretación. C7 conserva sus formatos.
  Cassette v4 registra el nuevo delta. Stock aplana las anotaciones y solo
  etiqueta deltas cuando conoce la fase a tiempo.
  [Migración](../guides/migration.md#consume-assistant-narration-separately)
- **Evidencia.** Regresiones JSON y SSE de loopback, schema native, replay
  de cassette v4, restauración C7 en ETS y PostgreSQL 17.4 privado inline
  y segmentado, y remontaje del LiveView generado. El runner G3 verifica
  por loopback el replay nativo y el avance de un terminal de solo narración
  en buffered y SSE. La aceptación de fases con `openai:gpt-6-luna` real
  sigue pendiente.

### 2026-11-26 — Acuses de tool con contenido vetado (ola 24)

- **Problema.** Una tool volátil ejecutaba el efecto y mostraba su retorno
  en progreso antes del veredicto. El retorno vetado seguía en el parcial,
  el evento de cierre y la traza con contenido.
- **Decisión.** Proyectar el acuse con `content_withheld: true` hasta confirmar
  el veredicto. Se conserva el estado del efecto y el uso disponible.
  Frame3 mantiene la evidencia privada y el valor pendiente de conciliación.
- **Alternativas.** Ocultarlo solo en el evento dejaba abiertas las lecturas
  del parcial. Cambiar el estado a `:tool_error` perdía el estado original.
- **Impacto y migración.** Event v2 añade `content_withheld` y `usage` al cierre.
  Los consumidores muestran el aviso como acuse. Los registros anteriores
  conservan su estado persistido. No se requiere migrar el Store.
- **Evidencia.** TestModel con veredicto bloqueado, fichero de cassette,
  exportación de eventos, Runtime y capturador OTel activado. ETS y SQL
  cubren el cierre con evidencia durable.

### 2026-11-26 — Límite de tools paralelas por grupo (ola 24)

- **Problema.** La cantidad de efectos simultáneos dependía del scheduler
  del BEAM y el host carecía de una opción por run.
- **Decisión.** Configurar `:max_concurrent_tools` antes de abrir las plazas
  del grupo. El run gana al agente. La espera usa el plazo existente.
  Las exclusivas siguen siendo barreras y cada intent precede al efecto.
- **Alternativas.** Cambiar `+S` afectaba al resto del nodo. Un tope global
  mezclaría lotes independientes.
- **Impacto y migración.** Opción positiva y aditiva. C7 guarda el override
  en los límites opcionales del frame. Un registro histórico usa el
  agente o las opciones actuales.
- **Evidencia.** Pruebas de plazas con `+S 2:2` y `+S 8:8`, orden,
  deadline y revisión del intent antes y después de liberar una plaza.

### 2026-11-26 — Operación de Jobs y adopción HTTP (ola 24, ensayo 9)

- **Problema.** El ensayo perdió el acuse de un modelo y el worker de
  Oban quedó ejecutando. Faltaba un diagnóstico SQL de la tabla de Jobs.
  El gasto por tenant dependía de lecturas del diario. TestModel anunciaba
  contadores ficticios. El informe de Eval mezclaba logs y XML.
- **Decisión.** Proyectar contabilidad cualificada al Job y dar
  `:namespace` a la telemetría con bytes acotados y sin etiquetas por tenant.
  Aceptar `:usage_limits` adicionales por turno y conservar el límite en C7.
  El host reserva saldo por tenant y registra terminales por ID. Dar a Doctor
  una sonda de Jobs, a Fallback un codec compuesto, a la salida un diagnóstico
  con rutas y a Eval un destino explícito y stderr para diagnósticos.
  La clave de admisión tiene una proyección opaca para HTTP/SSE.
- **Alternativas.** Un contador de tenant dentro del Server no comparte
  saldo entre conversaciones o Jobs. Un rescate de Oban por tiempo
  no aporta evidencia para reconciliar un efecto. El ledger del host y
  el runbook conservan el límite de autoridad del diario.
- **Impacto y migración.** TestModel requiere uso explícito para tests
  que afirman contadores. Los lectores de Jobs y Telemetry pueden aceptar
  campos nuevos. Las claves de admisión en Elixir y los diarios existentes
  mantienen su representación. [Migración](../guides/migration.md#operate-tenant-jobs-and-http-turns)
- **Evidencia.** Regresiones con TestModel, ETS, PostgreSQL 17.4 privado y
  la tarea Mix en los escenarios del noveno ensayo.

### 2026-11-26 — Correcciones de QA de la ola 22

- **Problema.** Perder el uso liquidado rebajaba el cargo a la estimación.
  Una columna `settled` con un default ausente permitía omitir permisos en
  el conteo de concurrencia. El MIME de un perfil podía diferir solo en
  mayúsculas. El cliente stdio dejaba peticiones válidas sin respuesta.
- **Decisión.** SQL 1 usa `NaN` para retener el TPM del cargo vivo si se
  perdió su conteo. La consulta de esquema exige `settled NOT NULL DEFAULT false`.
  El perfil publica el MIME en minúsculas. Stdio comparte con HTTP de junio
  la respuesta `-32601` para métodos sin implementar.
- **Alternativas.** Escribir `settled = false` al insertar solo cubriría
  los permisos nuevos. Exigir MIME en minúsculas a cada adaptador duplica
  la normalización del core. En julio, las llamadas RPC se originan en el
  cliente. [Transporte de MCP 2026-07-28](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports#messages)
- **Impacto y migración.** Reaplicar SQL 1 para reparar el esquema. Los
  transportes personalizados pueden recibir `{:unsupported_request, id}`.
  La guía aclara que los frames sin `memory_preload` conservan su validación
  original. [Cuota](../guides/migration.md#share-provider-quotas-in-postgresql) ·
  [MCP](../guides/migration.md#use-mcp-tool-catalogue-caching) ·
  [Memory](../guides/migration.md#preload-memory-at-user-authority)
- **Evidencia.** Las regresiones cubren cargos TPM y permisos en
  PostgreSQL 17.4 privado, modelos propios y Fallback en dos modos, y
  respuestas MCP que comparten un ID con una llamada pendiente.

### 2026-11-26 — Cancelación por turno en el chat generado (ola 23, adopción 4)

- **Problema.** Al remontar el chat se perdía la identidad de la cola.
- **Decisión.** Leer los IDs y estados del dueño por `Server.turns/2`.
  El chat usa `abort_run/3` con ese ID y confirma el resultado con
  eventos, recibos o la lectura del run C7 por identidad.
- **Alternativas.** Una lista derivada de eventos pierde turnos al vencer
  el cursor. `abort/2` puede apuntar a otro turno después del desencolado.
- **Impacto y migración.** Portar el control y el hook al chat del host.
  El contrato es aditivo y la cola conserva su ámbito local.
  [Migración](../guides/migration.md#phoenix-chat-and-job-integrations)
- **Evidencia.** Proyección acotada, orden de cola y cancelación
  sin acuse. Consume eventos en curso y prueba recibos en PostgreSQL
  privado tras reactivar la conversación.

### 2026-11-26 — Fixture heredado e identidad de TestModel (ola 23, adopción 6–7)

- **Problema.** Una tool necesitaba leer el scope interno para etiquetar
  hijos. Dos TestModels compartían la misma identidad de cuota.
- **Decisión.** `RunContext.fixture/1` devuelve el arnés heredado.
  Los campos de identidad del modelo son optativos.
- **Alternativas.** Capturar el fixture en el target o escribir otro
  adaptador deja esas operaciones fuera de la API de prueba.
- **Impacto y migración.** Los defaults y formatos de cassette se conservan.
  [Etiquetas](../guides/migration.md#use-stable-cassette-paths) ·
  [TestModel](../guides/migration.md#declare-a-testmodel-profile)
- **Evidencia.** Una tool reproduce hermanos en orden inverso.
  Dos hojas de prueba consumen buckets distintos en buffered y stream.

### 2026-11-26 — Diagnóstico de referencias de archivos (ola 23, adopción 5)

- **Problema.** El error de un Fallback mixto omitía la hoja y un MIME
  inválido producía el mismo mensaje que un tamaño no válido.
- **Decisión.** Exponer el índice de hoja y el proveedor bajo
  `RequestError.details`. Nombrar la clave inválida en el constructor.
- **Alternativas.** Reemplazar la razón rompería los patrones que ya
  identifican el rechazo. El detalle permite conservarlos.
- **Impacto y migración.** Los motivos existentes y el historial portable
  se conservan. [Migración](../guides/migration.md#use-gemini-provider-file-references)
- **Evidencia.** Fallback anidado, buffered y stream, con cero peticiones
  y validación de los cuatro campos en el constructor.

### 2026-11-26 — Cancelación de modelo en agente y reintento de Flow (ola 23)

- **Problema.** Cancelar el chat durante una petición bloqueaba la cola.
  Flow no ofrecía salida para reintentar una rama si se perdía su respuesta.
- **Decisión.** Cancelar con incertidumbre solo de modelo cierra el
  turno. El CAS retira el turno provisional. Flow aplica a sus hojas
  el vínculo de reintento existente, con aceptación expresa de doble cargo.
- **Alternativas.** Reiniciar el chat borraba el historial aceptado.
  Ejecutar otro Flow repetía los pasos confirmados. Conciliar requiere la
  respuesta completa, que no siempre está disponible.
- **Impacto y migración.** El evento de Server lleva `:cancelled` al cerrar
  el turno. Flow expone el binding de la rama tras recuperar. Actualizar
  lectores antes de generar esos estados y evidencias.
  [Cancelación](../guides/migration.md#cancel-an-agent-turn-with-a-lost-model-response) ·
  [Reintento](../guides/migration.md#retry-a-lost-flow-branch-request)
- **Evidencia.** Regresiones de cola, historia y la carrera con el outcome
  de modelo en ETS y PostgreSQL 17.4 privado inline y segmentado. Reintento
  de petición proyectada con Plan y conservación del asiento incierto.

### 2026-11-26 — Renovación del claim C7 (ola 23)

- **Problema.** Un modelo ocupado durante más de `lease_ms` agotaba el
  intento de agente o Flow aunque su dueño siguiera vivo.
- **Decisión.** El writer renueva una vez por media ventana. El Store
  conserva la valla de época y el mínimo de plazo y caducidad.
- **Alternativas.** Un lease inicial más largo aumenta la espera de
  recuperación. Un checkpoint por latido reescribe datos y agota
  recibos. La actualización del horizonte preserva revisión y recibos.
- **Impacto y migración.** Configurar plazos de ejecución por separado y
  reconocer el diagnóstico del lease. PostgreSQL usa la tabla existente.
  El corte se hace con los escritores previos drenados.
  [Migración](../guides/migration.md#use-independent-continuation-deadlines)
- **Evidencia.** Regresiones de peticiones largas, vencimiento, valla y ACK
  perdido. ETS y PostgreSQL inline y segmentado cubren agente y workflows.
  PostgreSQL y Oban cubren la entrega durable. En PostgreSQL 17.4 local,
  100 latidos por caso escribieron 132 B de JSON por latido. Con diarios
  de 1.760 y 268.428 B, el WAL medio fue de 229 a 240 B por latido y el
  p95 fue de 3,9 a 7,1 ms. La raíz conservó sus bytes y su revisión MVCC.

### 2026-11-26 — Reloj del Store para el lease C7 (ola 24, punto 4)

- **Problema.** Tres segundos de desfase rechazaban un claim de dos
  segundos si el Store iba adelantado. Si iba atrasado, el lease duraba
  cinco segundos. El heartbeat también comparaba UTC con el reloj BEAM.
- **Decisión.** Enviar una duración y devolver el horizonte y la vigencia
  bajo el reloj del CAS. Usar la vigencia desde el envío para acotar las
  operaciones locales. El Store arbitra también los topes UTC y el
  vencimiento durante las esperas de renovación.
- **Alternativas.** Un lease más largo deja el mismo error de duración y
  aumenta la espera de recuperación. Medir desde el acuse concedería
  tiempo local adicional si el lock o la entrega tardan.
- **Impacto y migración.** Drenar los dueños al actualizar. Los comandos
  históricos con `lease_until` conservan sus acuses y su restauración.
  Usar el esquema existente. Los adaptadores C7 confirman también
  `lease_remaining_ms` al conceder una ventana nueva.
  [Migración](../guides/migration.md#use-independent-continuation-deadlines)
- **Evidencia.** `continuation_lease_test.exs` cubre desfase de ambos
  signos, topes, acuses tardíos, fence y replay histórico. ETS y
  PostgreSQL 17.4 privado ejercen agente y workflows. La prueba SQL
  comprueba el modo inline y la escritura de fragmentos.

### 2026-11-26 — Recibos indexados y recorte C7 bajo el CAS (ola 22, carga 3–4)

- **Problema.** El coste de lectura y escritura crecía con todo el diario
  de admisión. Cancelar un turno de Frame 3 volvía a decodificar la historia.
- **Decisión.** Una fila por recibo y un watermark por conversación.
  PostgreSQL los confirma en la misma transacción. El reductor reutiliza
  la historia validada para retirar el sufijo provisional.
- **Alternativas.** Un diario en la fila raíz arrastra el coste proporcional
  a todos los recibos. Separar el sufijo en el snapshot requiere una
  representación nueva. El recorte dentro del CAS usa el snapshot vigente.
- **Impacto y migración.** Aplicar SQL 5 antes del corte de escritores.
  Los diarios v1/v2 se leen y se convierten en su primera mutación.
  La cancelación conserva el historial previo y el acuse de los efectos.
  [Migración](../guides/migration.md#postgresql-turn-admission-receipts)
- **Evidencia.** PostgreSQL 17.4 privado y ETS cubren el CAS y los recibos
  legados. La sonda de 32 conversaciones mide 398 B de JSON por
  cancelación con 1 o 128 recibos vivos. La sonda C7 aísla el decode repetido
  y mide el CAS inline y segmentado con 200 mensajes aceptados.

### 2026-11-26 — Plazo y saturación de activación (ola 22, auditoría 6)

- **Problema.** Un registro de 100 ms agotaba un plazo de 10 ms antes de
  que `ensure/3` o `call/4` devolvieran el control. El reintento podía
  iniciar otro plazo. El cupo de claves devolvía el recibo de gestor ausente.
- **Decisión.** Compartir un solo plazo para consulta, activación y
  reintento. Comunicar el cupo de claves con `:activation_capacity`
  dentro de `:start_failed`.
- **Alternativas.** Un plazo por fase acumula esperas en el llamante.
  Resolver consultas de host de forma cancelable conserva el contrato
  de los adaptadores. Un motivo de saturación permite aplicar backoff
  cuando el gestor sigue disponible.
- **Impacto y migración.** Ajustar los patrones que trataban
  `:unavailable` como saturación. El cambio afecta a los acuses y
  plazos del gestor en memoria.
  [Migración](../guides/migration.md#handle-conversation-activation-limits-and-deadlines)
- **Evidencia.** Una consulta bloqueada verifica la caducidad y limpieza.
  Una restauración detenida permite comprobar el plazo del reintento.
  Las pruebas de cupos distinguen la saturación y el gestor ausente.

### 2026-11-26 — Admisión de referencias y despacho en Fallback (ola 22)

- **Problema.** Un modelo propio de Google rechazaba PDFs por referencia.
  La admisión rechazaba el MIME con mayúsculas. Un redactor podía agotar
  el plazo y dejar un span cliente sin llamada. La cuota local podía
  bloquear un Fallback con la política de rechazo activa.
- **Decisión.** Declarar pares en `ModelProfile.file_references` y
  comprobar proveedor y MIME en todas las hojas antes del intent.
  Canonicalizar el MIME del prompt a minúsculas. Marcar el cruce al
  adaptador después del redactor y su guard de plazo. Con el opt-in,
  pedir permiso inmediato sin adelantar a la cola FIFO existente.
- **Alternativas.** Un registro de adaptadores en el core acopla la
  capacidad al transporte. Abrir el span después del redactor pierde
  la duración observada. Exigir un plazo para saltar cuota deja la
  selección sujeta al retraso configurado de cada hoja.
- **Impacto y migración.** Se mantienen la parte v1, el códec stock y
  los preflights C7. Los errores del control común se consultan por
  `RequestError.reason`. Las consultas cuentan hojas con el atributo
  de despacho en true. Una negativa de demora desconocida mantiene
  el claim de un Job y usa el diagnóstico existente sin `retry_at`.
  [Referencias](../guides/migration.md#use-gemini-provider-file-references) ·
  [Trazas](../guides/migration.md#query-fallback-traces-by-request-or-attempt) ·
  [Cuota](../guides/migration.md#route-fallback-around-quota-refusals)
- **Evidencia.** Regresiones de admisión y wire stock en HTTP/SSE.
  Exportador OTel local con redactor y bridge. Pruebas de FIFO y
  negativa sin plazo. ETS y PostgreSQL privado cubren el C7 existente
  y el claim sin espera certificada.

### 2026-11-26 — Etiquetas de hijos en cassettes (ola 22, auditoría 5)

- **Problema.** Dos hijos con la misma petición colisionaban aunque sus
  vistas del mismo arnés tuvieran etiquetas diferentes.
- **Decisión.** Cassette v4 añade segmentos de hijo a la ruta heredada.
  El arnés y su intento y sección siguen siendo los del padre.
- **Alternativas.** Usar la etiqueta como raíz perdería la identidad del
  padre. Un ordinal compartido por hermanos dependería del orden de llegada.
- **Impacto y migración.** Se leen v1–v3 y las rutas anteriores. Grabar
  los casos que incorporan etiquetas de hijos. [Migración](../guides/migration.md#use-stable-cassette-paths)
- **Evidencia.** TestModel reproduce hermanos en orden inverso y verifica
  descendencia, un arnés ajeno, ordinales v3 y restauración de Flow.

### 2026-11-26 — Gramática de notificaciones y lectura en frío MCP (ola 22, auditoría 9 y QA B)

- **Problema.** El códec admitía parámetros de distintos tipos según el
  método. Veinte llamadas directas concurrentes repetían el mismo listado.
- **Decisión.** Una gramática para todas las notificaciones. Las lecturas
  en frío de la misma identidad esperan un listado completo cacheable.
  La pérdida del dueño permite a los lectores pendientes descubrir.
- **Alternativas.** Compartir páginas por separado podría mezclar vistas.
  Agrupar antes de resolver credenciales compartiría declaraciones entre
  identidades.
- **Impacto y migración.** Usar mensajes JSON-RPC 2.0 sin ID para notificar.
  El servidor mantiene la autorización de cada llamada y sus hints de TTL.
  [Migración](../guides/migration.md#use-mcp-tool-catalogue-caching)
- **Evidencia.** Loopback completa veinte llamadas con una sola lectura
  paginada. Pruebas de rotación en curso, muerte del dueño, stdio y códec.

### 2026-11-26 — Cota de precarga y política vacía C7 (ola 22, auditoría 10 y QA A)

- **Problema.** La API del host podía superar el límite con el marco.
  Un Frame3 nuevo sin Memory se interpretaba como uno anterior a la política.
- **Decisión.** Ambos renderizadores cuentan el bloque completo. Al crear
  un Frame3 de agente se sella también la política vacía con una huella v1.
- **Alternativas.** Cortar el texto después de renderizar puede dejar
  markup o UTF-8 incompletos. Inferir la política anterior a partir de las
  tools actuales permite deriva tras una aprobación.
- **Impacto y migración.** La API del host puede devolver texto vacío.
  Con una política sellada, usar la misma configuración al reanudar.
  Los registros previos conservan sus intents y restauración.
  [Migración](../guides/migration.md#preload-memory-at-user-authority)
- **Evidencia.** Se prueban bytes completos, UTF-8, restauración publicada
  y el rechazo antes de la tool aprobada en ETS y PostgreSQL 17.4 privado.

### 2026-11-26 — Estado de cancelación y acuse de parada (ola 22)

- **Problema.** Un abort activo C7 podía dejar efectos inciertos mientras el
  evento llevaba solo el estado local del parcial. Una parada con un CAS
  ambiguo devolvía `:ok` y omitía el evento del turno descartado.
- **Decisión.** Todos los eventos de cancelación publican `payload.status`.
  C7 usa el estado y la revisión que acredita el diario. El parcial sigue
  registrando contabilidad. La parada comprueba el acuse del dueño y su
  salida. Publica persistencia `:unconfirmed` si falta evidencia de una clave.
- **Alternativas.** El parcial describe la interrupción local y puede
  contradecir el diario. La señal OTP solo acredita la salida. El acuse de
  aplicación conserva esa prioridad OTP y exige la confirmación del Store.
- **Impacto y migración.** Las interfaces leen `payload.status` y
  `payload.persistence`. Eval Online califica eventos asentados. Los
  hosts consultan la clave después de una parada no confirmada.
  Event v2, el diario C7 y los lectores de recibos v1/v2 conservan su formato.
  [Migración](../guides/migration.md#read-cancellation-and-orderly-stop-acknowledgements)
- **Evidencia.** Las regresiones comparan evento y diario durante un efecto
  activo y comprueban la parada con y sin commit, la consulta al reabrir,
  el chat generado y el filtrado de Eval Online.

### 2026-11-26 — Identidad de hoja y lectura terminal C7 (ola 22, auditoría 3)

- **Problema.** El operador recibía un ID opaco y el binding raíz al
  buscar el códec de una hoja. Para leer un terminal debía construir la
  referencia desde campos sueltos.
- **Decisión.** Proyectar la ruta y las referencias de la hoja desde el
  diario en el efecto y en el destino del autorizador. `get/2` ofrece
  la referencia de lectura que ya aceptan Composition y Flow.
- **Alternativas.** Leer directamente el diario expone su gramática.
  Guardar una segunda identidad del nodo duplicaría sus bindings.
- **Impacto y migración.** La selección del códec usa `:leaf` y la
  consulta terminal usa `:continuation`. Las validaciones y recibos
  de revisión y los frames 10/11 conservan su contrato.
  [Migración](../guides/migration.md#recover-or-close-a-lost-workflow-model-request)
- **Evidencia.** ETS y PostgreSQL privado inline y segmentado cubren
  recuperación de una hoja, autorización, lectura terminal y poda.
  La prueba de delegación comprueba la ruta del paso a su descendiente.

### 2026-11-26 — Diagnóstico de cuota de Jobs y reparación SQL 1 (ola 22, auditoría 4 y QA B P3)

- **Problema.** Un Job retenía el claim sin registrar la falta de SQL 1.
  El host leía el rechazo como texto. La reparación no reponía
  `charged_until` y Doctor seguía señalando un esquema ausente.
- **Decisión.** El CAS del writer guarda el rechazo de esquema con la
  misma valla de los rechazos retenidos. Solo las esperas certificadas
  se agendan por cuota. La migración repone los objetos de cuota ausentes
  y conserva evidencia superviviente.
- **Alternativas.** Una espera automática tras un error de esquema
  repetiría preparación sin autorización. Reiniciar el esquema perdería
  cargos y cooldowns. Inferir una estimación nula permitiría consumir
  cuota sin evidencia.
- **Impacto y migración.** `Job.diagnostic` tipa el rechazo y
  `Job.retry_at` expone la hora UTC de un aplazamiento. Actualizar los
  lectores C7 antes de escribir la causa nueva. Los lectores aceptan
  el `job_refusal` previo. Aplicar SQL 1 con los limitadores actualizados
  cuando Doctor detecte un objeto ausente.
  [Jobs](../guides/migration.md#defer-durable-jobs-on-provider-quota) ·
  [Cuota](../guides/migration.md#share-provider-quotas-in-postgresql)
- **Evidencia.** ETS comprueba el rechazo antes del primer intent.
  PostgreSQL 17.4 privado y Oban verifican lease, reanudación, espera
  y reparación repetida con Doctor, índices y datos parciales.

### 2026-11-26 — Admisión de cuota y heap temporal de C7 (ola 22)

- **Problema.** Los buckets calientes encadenan consultas bajo el lock.
  Los escritores C7 retienen el heap de la proyección mientras esperan al modelo.
- **Decisión.** Agrupar la ocupación y la inserción después de obtener el
  lock. Contar el ancho de los IDs de limpieza y compactar el Writer al
  concluir la reserva y la escritura del intent.
- **Alternativas.** Meter el lock en la misma sentencia fijaría el snapshot
  antes de esperar al dueño previo. Compactar justo tras la proyección
  dejó 201 MB en 1.000 escritores por las asignaciones del intent real.
- **Impacto y migración.** La concesión exige un commit en READ COMMITTED.
  La migración de cuota 1 y los codecs C7 vigentes aplican. El reductor
  sigue certificando byte a byte los límites de token y registro.
- **Evidencia.** PostgreSQL 17.4 privado, 200 runs por escenario y censo de
  1.000 escritores. [Cuota](../guides/models-and-limits.md#offline-limiter-measurements)
  · [Memoria C7](../guides/observability.md#optional-segmented-store)

### 2026-11-26 — Cancelación recuperable de un turno en cola (ola 21)

- **Problema.** C7 podía publicar una cancelación en cola confirmada con
  revisión nula. Al reabrir el Server, caducaba el cursor y el recibo
  seguía admitido.
- **Decisión.** Confirmar por CAS el terminal del recibo antes de retirar
  el turno. Cotejar una escritura incierta con la identidad que reservó
  el run. Mantener el turno fuera del despacho hasta resolverla.
- **Alternativas.** Guardar el terminal en el diario C7 alteraría el registro
  del turno activo. Una lectura de admisión puede adelantarse a un commit
  tardío. El recibo y el bloqueo de despacho preservan ambas garantías.
- **Impacto y migración.** `receipt/3` y los reintentos por clave devuelven
  `:cancelled_before_start` durante la caducidad original. Se lee v1 y se
  escribe v2 al cancelar. LiveView y Eval Online consumen el recibo.
  [Migración](../guides/migration.md#recover-a-queued-cancellation-by-its-admission-key)
- **Evidencia.** ETS y PostgreSQL privado cubren la reapertura, el cursor
  caducado, el diario intacto y ambos órdenes de cancelar y arrancar.
  Una escritura tardía comprueba la retención fuera del despacho.

### 2026-11-26 — Esperas de activación acotadas (ola 21)

- **Problema.** Con una sola plaza y una factoría bloqueada, una clave
  retuvo 257 llamantes y 258 monitores. Un worker podía morir después de
  enviar el arranque OTP y liberar la plaza antes del resultado.
- **Decisión.** Limitar esperas por clave y separar el plazo de preparación
  del arranque supervisado. Acotar la incertidumbre al PID de partición y
  cotejar el dueño registrado antes de admitir un nuevo arranque.
- **Alternativas.** Un cupo de claves solo deja crecer las esperas de la
  misma clave. Matar al llamante de OTP deja su solicitud en el supervisor.
- **Impacto y migración.** Manejar dos motivos tipados de `:start_failed`
  y ajustar los cupos y el plazo en el child spec cuando corresponda.
  [Migración](../guides/migration.md#cancel-turns-by-receipt-and-bound-cold-activation)
- **Evidencia.** Barreras de factoría y restore, expiración de llamantes,
  pérdida de acuse en cola y en ejecución, y recuperación del dueño
  registrado entre peers conectados.

### 2026-11-26 — Identidad de petición en cassette v3 (ola 21)

- **Problema.** Dos ramas con la misma huella recibían la salida y los
  deltas de la otra al invertir el orden de terminación.
- **Decisión.** Ligar cada entrada al tipo, ID y versión del workflow
  y al ID del paso. Reservar un ordinal local por huella al solicitar.
  Admitir una etiqueta del arnés para raíces independientes.
- **Alternativas.** Ordenar por inicio conserva la dependencia del
  scheduler. Incluir el ID aleatorio de la ejecución impide el replay.
- **Impacto y migración.** Escribir v3 y leer v1/v2 con huellas únicas.
  Grabar de nuevo los casos ambiguos. Eval sale con 2 ante
  `:fixture_ambiguous`, incluso si el target o grader absorbe el error.
  Las rutas se reconstruyen del binding y los enlaces de paso de C7.
- **Evidencia.** Flow y streams raíz terminan B→A al grabar y A→B
  al reproducir. Las pruebas cubren Composition, ordinales, v1/v2,
  el gate de Eval y la ruta al restaurar una rama tras aprobación.

### 2026-11-26 — Cuota y trazas por hoja de Fallback (ola 21)

- **Problema.** Un rechazo de cuota previo al IO impedía elegir el respaldo.
  En OTel, el proveedor primario aparecía con el uso de otra hoja.
- **Decisión.** El opt-in recorre hojas compatibles tras rechazos confirmados.
  Solo autoriza un primer permiso antes del intent. Cada intento posterior
  reserva el suyo. El padre interno de OTel refleja el ledger y cada
  cliente `chat` refleja solo su despacho.
- **Alternativas.** Reutilizar reintentos HTTP no distingue la denegación
  previa del acuse incierto. Cambiar la etiqueta del span al final perdería
  la identidad y el uso de los intentos anteriores.
- **Impacto y migración.** Opción aditiva con scope por subárbol. El prefijo
  de intent y los formatos C7 siguen vigentes. Las consultas de OTel usan el
  padre para el total y los hijos para el proveedor.
  [Cuota](../guides/migration.md#route-fallback-around-quota-refusals) ·
  [Trazas](../guides/migration.md#query-fallback-traces-by-request-or-attempt)
- **Evidencia.** Limitadores local y compartido, acuses en ETS, Jobs con
  Oban en PostgreSQL privado, exportador OTel local, ReqLLM stock por
  loopback y enlaces de reanudación C7.

### 2026-11-26 — Autoridad y presupuesto de la precarga de memoria (ola 21, punto 4)

- **Problema.** TestModel recibe un texto escrito por la tool `memory` como
  `Part.System` en el siguiente turno con `preload: true`.
- **Decisión.** Mantener `false` por defecto. `true` y las opciones sin modo
  proyectan un bloque acotado y con origen explícito como `Part.User`.
  El modo `:system` exige un ámbito del operador y una tool de solo lectura.
  Summary protege las entradas activas aunque haya un recordatorio de Plan.
- **Alternativas.** La precarga automática añade lecturas y tokens a todos los
  runs. El aviso en texto dentro de `Part.System` mantiene la autoridad que
  causó el fallo. Los workflows estructurales necesitarían un certificado de
  proyección distinto para notas ajenas al journal.
- **Impacto y migración.** Frame3 guarda `memory_preload` v1 cuando el agente
  o un destino instala la capability. La huella cubre modo, presupuesto y
  prioridades por fase. El host versiona el selector y la configuración del
  backend. Un frame previo conserva su forma y sus intents. Una petición
  nueva tras restaurar usa el modo actual. Las tools mantienen su huella.
  [Migración](../guides/migration.md#preload-memory-at-user-authority)
- **Evidencia.** TestModel comprueba roles y orden, bytes UTF-8, compactación,
  fixtures y traspasos. ETS y PostgreSQL comprueban aprobación, deriva de
  política y restauración. Un retry autorizado conserva la petición exacta.

### 2026-11-26 — Caché de declaraciones MCP (ola 21, punto 7)

- **Problema.** Dos llamadas directas de julio vuelven a leer las tres
  páginas para resolver las cabeceras declaradas, aunque el catálogo
  anuncie 60 s de frescura privada.
- **Decisión.** Guardar el catálogo completo con el menor TTL por página.
  Aislarlo por cliente, endpoint, versión, sesión y credencial. Confirmar
  la credencial al usar una ruta cacheada. Invalidar con cambios recibidos
  por stdio o SSE, rechazos protocolarios confirmados y fin de sesión.
- **Alternativas.** Una caché por página puede combinar declaraciones de
  distintos listados. Una caché compartida por principal no distingue dos
  credenciales con el mismo identificador del host.
- **Impacto y migración.** Los hints positivos permiten reducir los
  `tools/list`. El binding C7 exige redescubrimiento en vivo para obtener
  nuevas definiciones. El `tools/call` conserva su autorización y su acuse.
  [Migración](../guides/migration.md#use-mcp-tool-catalogue-caching)
- **Evidencia.** Loopback HTTP y un proceso stdio cubren el TTL,
  los límites, la rotación, el cambio de sesión y la invalidación. ETS
  y PostgreSQL privado ejercen la detección de cambios de esquema en C7.

### 2026-11-26 — PDF por referencia de proveedor (ola 21, punto 8)

- **Problema.** ReqLLM stock 1.31.0 codifica un PDF alojado con `fileData`.
  La forma anterior con `file_id` se rechazaba en la admisión del prompt.
- **Decisión.** Una parte `file_reference` v1 guarda el ID opaco y su
  dueño, MIME y tamaño declarado. El control precede a la petición y
  cubre el modelo efectivo y todas las hojas de Fallback. Cada destino
  tiene su permiso y C7 certifica la vista admitida. La exportación sin
  contenido omite la referencia.
- **Alternativas.** Base64 obliga a materializar el archivo en cada historial.
  Un ID sin dueño no permite validar el modelo o el traspaso antes del IO.
- **Impacto y migración.** El host emite la referencia y verifica vigencia
  y acceso bajo las credenciales activas. Los registros anteriores conservan
  sus lectores y los catálogos sin el permiso nuevo conservan su huella.
  [Migración](../guides/migration.md#use-gemini-provider-file-references)
- **Evidencia.** Regresiones de HTTP y SSE contra el encoder stock,
  admisión, privacidad y restauración con ETS y PostgreSQL privado.
  El caso de Gemini real queda opt-in.

### 2026-11-26 — Cancelación reanudada y diagnóstico de cuota (QA ola 20)

- **Problema.** Cancelar entre la reanudación y la tool dejaba un lote
  abierto en la conversación. La conciliación de la deferral quedaba
  sin terminal por PubSub. Una columna usada solo al liquidar escondía
  el fallo de esquema detrás de un rechazo de cuota. Un Job con instrucciones
  dinámicas quedaba en recuperación sin causa.
- **Decisión.** El CAS dirigido al turno usa la revisión lista o el intento
  propio y retira la historia provisional. Conserva los efectos en el
  diario y exige conciliación de los inciertos. El suministro final de una
  deferral publica el terminal. La consulta de admisión incluye el catálogo
  que usa Doctor. El writer guarda la negativa de un Job que conserva el claim.
- **Alternativas.** Reiniciar borraría turnos aceptados. Añadir retornos
  sintéticos no acredita un resultado externo. Diagnosticar el esquema al
  liquidar permitiría despachar y ocupar capacidad con un permiso incompleto.
  Reprogramar un callback de preparación podría repetir efectos.
- **Impacto y migración.** Los lectores consumen el mismo evento para pausas,
  reanudaciones y el cierre por una deferral. SQL 1 vuelve a crear la columna
  nullable de liquidación mediante la migración del host. `Job.error`
  incluye la causa acotada de un claim que exige recuperación explícita.
  [Migración](../guides/migration.md#cancel-turns-by-receipt-and-bound-cold-activation)
- **Evidencia.** Regresiones en ETS y PostgreSQL 17.4 privado inline y
  segmentado. Prueban el límite de admisión de la tool, el acuse perdido,
  la revisión del terminal, el rechazo previo al permiso y la reparación
  repetida. Oban mantiene el claim con instrucciones dinámicas y publica
  el diagnóstico tras el lease.

### 2026-11-26 — Diagnóstico de cuota y controles OTP (ola 20)

- **Problema.** Una tabla de cuota ausente daba un fallo genérico de admisión
  y un reset incierto. Stop podía esperar indefinidamente. Una búsqueda
  `:via` bloqueada escapaba al plazo del ACK. El nombre de cassette y las
  opciones requeridas del manager fallaban con excepciones tardías.
- **Decisión.** Una consulta de catálogo tras el rollback confirma el error
  de migración 1. Los controles comparten un plazo relativo para localizar
  al dueño y esperar confirmación. Las opciones inválidas fallan en el
  llamante mediante `ArgumentError`.
- **Alternativas.** Un SQLSTATE por sí solo también puede venir de una
  tabla ajena usada por un trigger. Un plazo nuevo tras resolver al dueño
  aumenta la espera total. Un argumento posicional adicional para stop
  impediría usar `timeout:` como en el ACK.
- **Impacto y migración.** Usar `reason:` para una salida de stop personalizada.
  Pasar una cadena UTF-8 como `:case`. Instalar SQL de cuota 1 en el search
  path del Repo. Doctor comprueba ese esquema con `:quota_repo` y
  `--check-quota`. La admisión fallida sigue precediendo al primer intent
  C7. La migración genera el DDL de cuota SQL 1. Los cassettes v1 y v2
  se leen con nombres textuales.
- **Evidencia.** Regresiones de lookup y entrega, fallo en el llamante,
  cassettes v1/v2 y C7 antes del intent. PostgreSQL privado prueba tablas
  y columnas ausentes, fallos en triggers y políticas SQL, y Doctor tras migrar.

### 2026-11-26 — Evidencia de Eval, ramas terminales y categorías de métricas (ola 20)

- **Problema.** El cero de un fallo de calificación contaba en cobertura y
  producía un par inconcluso. Server perdía la rama que conocía el resultado.
  Los contadores agrupaban diagnósticos tipados de Store y traspaso.
- **Decisión.** Contar notas emitidas. Excluir del pareado intentos con error
  de calificación y mantener los fallos del target. Proyectar la rama con
  la validación del nombre de tool de salida. Mantener una lista fija de
  categorías de métricas y documentar el emisor como interno.
- **Alternativas.** El cero sintético sigue describiendo un fallo en JUnit
  y en el resumen por evaluador. Usarlo como evidencia sesgaría el pareado.
  Derivar la rama del contenido obligaría al reductor a leer el resultado.
  Etiquetar cada error del host abriría la cardinalidad.
- **Impacto y migración.** El gate sale 2 si carece de pares con evidencia.
  JSON v1–v3 derivan la cobertura de los flags. Event v2 añade un campo
  opcional. Los paneles pueden filtrar las categorías nuevas.
  [Eval](../guides/migration.md#evaluation-baselines) ·
  [Event v2](../guides/migration.md#typed-streams-and-event-v2) ·
  [Métricas](../guides/migration.md#telemetry-and-traces-without-content)
- **Evidencia.** Regresiones de cobertura, pareado mixto, CLI y JSON v1–v3.
  Server entrega el mismo nombre a PubSub y al búfer con ETS y PostgreSQL
  privado. Las pruebas ejercen el filtro de nombres y los contadores.

### 2026-11-26 — Grabaciones ausentes en Eval (adopción ola 20)

- **Problema.** Un replay sin coincidencia salía 2 con un error genérico
  de proveedor. Un grader que absorbía el fallo podía dar un pase.
- **Decisión.** Los informes proyectan `fixture_miss` a partir del primer
  fallo confirmado de replay. Si ocurrió en calificación, su nota registra
  un fallo de grader. Los mensajes guían al operador a `--record-missing`.
- **Alternativas.** Exportar la razón interna puede divulgar rutas del
  contenido. Reutilizar el error del target para un grader mezclaría los
  recuentos. Se usa el diagnóstico fijo en el campo propio de cada origen.
- **Impacto y migración.** JSON v3 admite `scores[].diagnostic` como campo
  opcional. Los exports v1 y v2 conservan el flag de calificación. Los
  lectores y escritores de cassettes usan sus formatos vigentes.
  [Migración](../guides/migration.md#replay-misses-in-evaluation-reports)
- **Evidencia.** Una cassette TestModel con entrada incompatible falla en
  interacción y en calificación. CLI en los tres formatos, stderr y
  round-trip verificados. `--record-missing` recupera el replay.

### 2026-11-26 — Cancelación observable y referencia de reanudación C7 (ola 20)

- **Problema.** Una pausa cancelada conservaba `:run_paused` como última
  señal y dejaba un lote abierto que bloqueaba el siguiente turno.
  La lectura de una aprobación obligaba a reconstruir la referencia con
  campos del diario.
- **Decisión.** Publicar `:server_request_cancelled` al confirmar el CAS
  de pausa, incluso por `checkpoint/2`. Usar la revisión y el estado del
  recibo. Cerrar el turno en el diario y retirar su historia provisional
  del snapshot en el mismo CAS. Compartir el constructor de `:continuation`
  entre la lectura y el acuse administrativo.
- **Alternativas.** Consultar el diario tras cada abort deja fuera a
  consumidores de eventos. Completar la historia con retornos sintéticos
  puede atribuir desenlaces a efectos pendientes o exceder la cota de
  historial. Derivar la referencia duplica el contrato en los workers.
- **Impacto y migración.** Los consumidores renderizan `:uncertain` como
  pendiente de conciliación. Eliminar el reset posterior para conservar
  la historia aceptada. Los workers pasan `:continuation` a resume con la
  configuración correspondiente. Se conservan Event v2 y los formatos
  de Store. [Cancelación](../guides/migration.md#cancel-turns-by-receipt-and-bound-cold-activation) ·
  [Reanudación](../guides/migration.md#resume-jobs-queued-by-23)
- **Evidencia.** Regresiones de PubSub, demanda, Eval Online, cola y ACK perdido.
  La lectura coincide con los acuses en `:ready` y `:approved`.
  El CAS y la conciliación se prueban en ETS y PostgreSQL privado,
  con registros inline y segmentados.

### 2026-11-26 — Recuperar o cerrar una petición de modelo de un workflow (ola 20)

- **Problema.** En el ensayo de adopción, una caída durante una petición de
  Flow dejó el ID en `:uncertain`. El operador carecía de transición para
  reconciliar la respuesta o cerrar y leer las ramas confirmadas.
- **Decisión.** Frame10/11 acepta `reconcile_model/5` sobre la intención
  de la hoja después de recuperar el lease. El CAS confirma la respuesta y el
  uso en el intento existente. El cierre administrativo admite incertidumbre
  solo de modelo. El diario conserva los intents y las ramas confirmadas.
- **Alternativas.** Un reintento haría otra petición y podría repetir el
  coste. Marcar la petición como fallida inventaría un resultado ausente.
  Un cierre genérico ocultaría tools o callbacks aún inciertos.
- **Impacto y migración.** El formato y el esquema SQL se mantienen. Los
  lectores nuevos aceptan las versiones publicadas. Actualizar los lectores
  antes de escribir terminales con intents de modelo abiertos.
  [Migración](../guides/migration.md#recover-or-close-a-lost-workflow-model-request)
- **Evidencia.** `workflow_model_recovery_test.exs` mata el proceso dueño
  durante la petición y prueba ambos workflows en ETS y PostgreSQL inline
  y segmentado. Comprueba autoridad, recibo, uso, falta de replay, cierre
  y poda. Los intents de tool siguen bloqueando el cierre.

### 2026-11-26 — Rechazo de cuota en Jobs y ergonomía del séptimo ensayo

- **Problema.** Un rechazo antes del primer intent dejaba el Job reclamado.
  Oban completaba la entrega sin resultado de negocio. TestModel no podía
  declarar audio y el error de preflight omitía el callback requerido.
- **Decisión.** El Writer certifica el rechazo de cuota o plazo de un Job
  antes del primer intent con preparación repetible. El mismo CAS libera
  la reclamación, liquida el presupuesto activo y fija la espera o caducidad.
  TestModel admite `:profile` y el error nombra `validate_resume/4`.
  La referencia de Flow explica las opciones y la guía recoge
  `{:retry, message}` para un validador puro.
- **Alternativas.** Aplazar solo en Oban pierde el estado tras un reinicio
  o una entrega duplicada. Liberar cualquier Frame3 sin efectos no permite
  descartar IO previo en la preparación del host.
- **Impacto y migración.** `Job.error` muestra una causa acotada. Oban
  aplaza el mismo ID y conserva el contrato de avisos. Se leen los diarios
  previos. Una reclamación antigua aún requiere recuperación autorizada.
  [Migración de Jobs](../guides/migration.md#defer-durable-jobs-on-provider-quota) ·
  [Perfiles de prueba](../guides/migration.md#declare-a-testmodel-profile)
- **Evidencia.** Regresiones con Oban y PostgreSQL 17.4 privado cubren cuota
  compartida y local, duplicados, expiración y preparación con efectos.
  El traspaso C7 de audio usa TestModel con perfil explícito.

### 2026-11-26 — Verificación particionada estable (ola 19)

- **Problema.** El fixture ReqLLM podía vencer antes de la pasada de
  mantenimiento. Eval usaba el plazo de recepción de 100 ms. Hex volcaba
  el orden de lectura del directorio al TAR y al inventario de archivos.
- **Decisión.** Sincronizar los fixtures por mensajes, monitores y estados
  observados de GenServer. Mantener como oráculo los plazos de runtime
  que se prueban. En el gate Hex, validar el checksum interno de cada
  archivo al comparar sus miembros y su inventario sin orden.
- **Evidencia.** Las sondas de demora fallan sobre los fixtures previos.
  Dos builds Hex en tmpfs reproducen el falso negativo. Las regresiones
  rechazan cambios de contenido, cabecera, metadatos y checksum.

### 2026-11-26 — Correcciones de QA de la ola 19

- **Problema.** Un fallo de liquidación retenía el cupo hasta que vencía
  el permiso. Flow omitía la causa de un veto sin certificar. Dos pasadas
  de MCP sobre la misma base podían compartir el namespace.
- **Decisión.** Reintentar la liquidación en segundo plano con backoff
  acotado y el mismo ID. Dar a Flow un diagnóstico con la declaración
  necesaria. Usar namespaces aleatorios en las pruebas de Store reutilizado.
- **Alternativas.** Esperar los reintentos en el run demoraría la entrega.
  Cambiar el motivo de Flow rompería patrones de error de los consumidores.
- **Impacto y migración.** La telemetría nueva cuenta reintentos por clave.
  `RunError.hint` conserva el motivo del validador y el contrato del diario.
  [Cuota](../guides/migration.md#share-provider-quotas-in-postgresql) ·
  [Veto de salida](../guides/migration.md#certify-flow-output-vetoes)
- **Evidencia.** Regresiones de cuota y Flow reproducidas en la base.
  PostgreSQL 17.4 privado comprueba el mismo cargo tras un acuse perdido
  y la reapertura de cupo desde otro pool. Pasan 34 pruebas focales y dos
  pasadas de 16 casos PostgreSQL sobre la misma base.

### 2026-11-26 — Audio autorizado en traspasos (ola 19, punto 8)

- **Problema.** El especialista recibía solo texto con el nombre del archivo
  pese a admitir audio. El WAV ya estaba en el historial canónico.
- **Decisión.** Añadir `:share_audio` con default `false` por destino.
  Seleccionar clips del último input tras descontar imágenes de la
  reserva común. Redactar nombres y comprobar el perfil efectivo antes de
  enviar. El intent de la tool y la huella de destino ligan el permiso.
  El certificado de entrada usa el hash de la vista íntegra.
- **Alternativas.** Autorizar por perfil mezclaría capacidad y permiso.
  Seleccionar audio del historial completo ampliaría la divulgación.
  Comprobar solo el primer candidato dejaría rutas Fallback incompatibles.
- **Impacto y migración.** Activar el permiso en un turno nuevo con todos
  los lectores actualizados. Los catálogos sin permiso conservan su
  huella y los registros anteriores se leen como denegados. El host
  retiene los originales y el diario C7 retiene la vista admitida.
  [Migración](../guides/migration.md#grant-audio-on-a-handoff)
- **Evidencia.** La regresión WAV falla en la base en HTTP, SSE y SSE
  fragmentado. Pasa en stock 1.31.0 con identidad de bytes. ETS y
  PostgreSQL privado inline y segmentado comprueban grant, aprobación,
  vista e historial. Se cubren cambios de modelo, límites y acuse perdido.
  El caso real `:gemini_audio_handoff` queda opt-in.

### 2026-11-26 — Cancelación dirigida y activación en frío (ola 19, puntos 3 y 4)

- **Problema.** `abort_run/3` rechazaba turnos en cola y C7 pausados.
  En un remonte simultáneo, varios llamantes ejecutaban el mismo factory.
- **Decisión.** Usar el ID reservado para retirar el turno en el callback
  que también arbitra su arranque. En pausa, el CAS compara lifetime,
  revisión y run. Compartir la activación local por clave, con esperas
  individuales y un cupo para claves nuevas.
- **Alternativas.** Leer el activo y lanzar `abort/2` abre una carrera
  con el siguiente turno. El registro del Server arbitra demasiado tarde
  para ahorrar el factory. Un cerrojo distribuido duplicaría el CAS del Store.
- **Impacto y migración.** Correlacionar la cancelación con el ID del recibo.
  Tratar `:continuation_abort_conflict` como conflicto confirmado y
  `:unavailable` al arrancar como posible saturación. Los formatos de Store
  conservan su versión. [Migración](../guides/migration.md#cancel-turns-by-receipt-and-bound-cold-activation)
- **Evidencia.** Pruebas de ambos órdenes entre cancelación y desencolado,
  de revisión rival y ACK perdido en C7, de PostgreSQL inline y segmentado,
  y de 24 esperas concurrentes sobre un solo factory.

### 2026-11-26 — Veto confirmado de una rama de Flow (ola 19)

- **Problema.** Una salida válida con `{:error, :business_rule}` dejó A en
  `running` y el registro en `claimed`. B no arrancó con concurrencia 1.
  El único efecto de modelo ya estaba confirmado.
- **Decisión.** Declarar la cadena pura y ligarla a `:output_ref`. Validar
  el veto en la resolución de la petición confirmada. Cerrar por el CAS
  de Flow después del drenaje, incluso después de recuperar el lease.
- **Alternativas.** Un error arbitrario no demuestra que terminó la
  validación. Reejecutar el callback al reclamar descartaría el veto
  ya confirmado y dependería de cargar de nuevo la rama.
- **Impacto y migración.** Variante `veto` en la resolución de salida
  v1. Se conservan Record2 y Frame11. Actualizar lectores antes de
  habilitar el veto y versionar cualquier cambio de comportamiento.
  [Migración](../guides/migration.md#certify-flow-output-vetoes)
- **Evidencia.** ETS cubre políticas, drenaje, versiones y descarte de
  evidencia alterada. Reinicio antes de cierre en ETS y PostgreSQL
  privado inline y segmentado.

### 2026-11-26 — Catálogo MCP autorizado por principal (ola 19)

- **Problema.** Dos actores autenticados recibían las mismas entradas.
  El cotejo de cabeceras de julio consultaba el mapa global antes
  de resolver la tool para el actor.
- **Decisión.** Añadir una política optativa y acotada que devuelve
  selectores visibles por actor y tipo. Usar esa vista para listar, leer,
  cotejar cabeceras de parámetros y despachar. Ligar el cursor a la vista
  ordenada y responder igual para un destino oculto o ausente.
- **Alternativas.** Filtrar en el cliente deja accesible el RPC directo.
  Fijar permisos en la sesión hace que una revocación dependa de reiniciar
  la sesión y deja a julio sin fuente de autoridad.
- **Impacto y migración.** Usar cursores opacos y volver a la primera página
  tras desplegar. Mantener el ID del actor cuando rote su credencial. El
  diario C7 conserva el binding original. Un rechazo confirmado consume
  la aprobación. Una pérdida de respuesta requiere conciliación.
- **Evidencia.** Los dos perfiles reproducen el defecto en la base.
  Las pruebas del Plug cubren dos principales, páginas en dos réplicas,
  cambios de permiso, cancelación y plazo. C7 comprueba rechazo y
  conciliación con ETS y PostgreSQL 17.4 privado.

### 2026-11-26 — Cuota de proveedor entre réplicas (ola 19)

- **Problema.** Dos limitadores con concurrencia 1 despacharon a la misma
  cuenta simulada mientras el primer intento seguía activo.
- **Decisión.** Una transacción en el Repo del host reserva por ámbito y clave.
  Usa un ID distinto por intento y el reloj SQL para caducar. El primer acuse
  autoriza el intent C7. La liquidación idempotente conserva uso cualificado,
  uso desconocido o prueba de permiso sin despacho. La ruta local conserva FIFO.
- **Alternativas.** Registrar un PID remoto liga despacho y recuperación a un
  nodo. Un contador compartido sin permisos caducables retiene cupo tras caer
  un dueño. Reintentar la adquisición tras perder su acuse arriesga dos permisos.
- **Impacto y migración.** Opt-in con migración SQL propia y el mismo nombre
  local para los agentes. El presupuesto relativo acota el backend y la vida
  del permiso acota el intento. Se reutilizan los errores de disponibilidad,
  plazo y cuota, y el formato C7. Las réplicas comparten política y base.
  [Migración](../guides/migration.md#share-provider-quotas-in-postgresql)
- **Evidencia.** `rate_limiter_shared_test.exs` comprueba dos pools y dos
  limitadores Registry en PostgreSQL 17.4 privado, C7 con ETS y PostgreSQL,
  expiración, ACK y liquidación. Fallback usa un permiso por intento en ambos modos.

### 2026-11-26 — Cassettes v2 para reproducir streams en CI

- **Problema.** La grabación entregó `"alp"` y `"ha beta"`. El replay v1
  entregó `"alpha "` y `"beta"` y perdió los eventos intercalados.
- **Decisión.** Grabar de forma optativa los eventos normalizados en orden.
  Acotar eventos y bytes, exigir una política para su contenido y conservar
  un único terminal completo y validado por petición. La captura falla
  cerrada ante un evento inválido. C7 confirma el terminal con su CAS habitual.
- **Alternativas.** Los chunks por palabras pierden los límites y los
  argumentos. Guardar el transporte ampliaría el formato y la superficie
  de contenido fuera del contrato Model.
- **Impacto y migración.** Mantener el lector v1 y el modo de grabación
  predeterminado. Regrabar de forma explícita los casos de stream exacto y
  elegir su redacción. Los registros del Store conservan su formato.
  [Migración](../guides/migration.md#replay-exact-stream-sequences)
- **Evidencia.** Las pruebas verifican secuencia, previews en modo estricto,
  redacción, versiones, límites y autoridad del terminal en ETS y PostgreSQL.
  El arnés Phoenix comprueba el borrador y la restauración del chat generado.

### 2026-11-26 — Enlaces de traza entre intentos C7 (ola 19)

- **Problema.** Tras una pausa, la reanudación tuvo el mismo `run_id` y una
  traza distinta. El backend necesitaba consultar atributos para unirlas.
- **Decisión.** El host activa `link_continuations: true` en su configuración
  OTel. El CAS de pausa incluye solo los IDs del span de intento. Al
  reanudar, el span usa el nuevo contexto padre y un Link al intento anterior.
- **Alternativas.** Los atributos siguen sirviendo para consultas.
  Reusar el contexto anterior perdería la paternidad del worker nuevo y
  ampliaría el alcance de la información persistida.
- **Impacto y migración.** El Store sigue leyendo registros sin el par
  opcional. Actualizar los lectores y escritores compartidos antes de
  activarlo. Una pausa sin span grabado o espacio sigue siendo válida.
  [Migración](../guides/migration.md#link-paused-and-resumed-traces)
- **Evidencia.** La base exportaba dos spans sin enlace. Las regresiones
  comprueban el CAS y los enlaces con ETS, PostgreSQL inline y segmentado,
  el SDK local y el receptor OTLP controlado.

### 2026-11-26 — Correcciones de QA de la ola 18

- **Problema.** Eval perdía la muestra al fallar el reclamo de exportación.
  Un backend lento dejaba una consulta Sandbox en ejecución en C7.
  El generador duplicaba el árbol del host cuando app y módulo diferían.
  Doctor daba verde con SQL 4 ausente.
- **Decisión.** Emitir un descarte acotado y recordar la identidad localmente.
  Acotar la consulta Sandbox dentro del plazo de la tool para confirmar el error.
  Usar las rutas localizadas de la aplicación, `Agents` y el router para
  generar archivos. Comprobar SQL 4 con la consulta de catálogo existente.
- **Alternativas.** Reintentar el reclamo sin acuse puede repetir trabajo.
  Ampliar el plazo de la tool cambia el presupuesto del host.
  Forzar las rutas por módulo vuelve a separar los archivos del host.
- **Impacto y migración.** Contar los reclamos no confirmados en `:discard`.
  Ajustar los backends de consulta al plazo documentado. Conservar las
  ubicaciones de módulos ya generados. Aplicar SQL 4 para que el chequeo
  de esquema pase. Se aclaran las abstenciones de Eval y la política
  por defecto de destinos anidados.
- **Evidencia.** Regresiones de timeout y rechazo en Eval con PostgreSQL
  privado, C7 con Sandbox suspendido, generadores y catálogo de SQL 4.

### 2026-11-26 — Reutilización de bytes en C7 protegido (ola 18)

- **Problema.** Añadir las filas aceptadas desplazaba el corte anterior al
  primer mensaje del snapshot. Esa escritura repetía más de 4 KiB de
  historial intacto. El CAS volvía a codificar el documento validado.
- **Decisión.** Reiniciar los cortes en el primer objeto de arrays JSON
  serializados y reutilizar el binario que devuelve la validación del CAS.
- **Alternativas.** Cortar cada certificado por separado ahorró unos 50 B
  en la muestra y añadió referencias. Separar cada texto largo duplicó
  casi todas las referencias de la página de fragmentos.
- **Impacto.** Se verifica el documento completo. Los dos esquemas de
  cortes comparten manifiesto v3, digest y cabecera SQL 4.
- **Evidencia.** Tres pares en PostgreSQL 17.4, reutilización del fragmento
  por `ctid`, reloj posterior al alta, lectura de v3 en ambos sentidos y
  verificación y rebuild con Doctor. [Medición](../guides/observability.md#optional-segmented-store)

### 2026-11-26 — Índice de páginas tras 32 eventos (ola 18)

- **Problema.** El árbol por conversación elevó el tamaño del heap en la
  barrera con siete eventos retenidos.
- **Decisión.** Guardar una lista compacta por secuencia descendente. Promover
  al árbol después de expulsar y superar los 32 eventos. Tomar el tamaño del
  binario cuando coincide con el presupuesto ETF calculado.
- **Alternativas.** La compactación del árbol por sí sola y la lista que
  guardaba un entero de tamaño por evento mantuvieron el salto de heap.
- **Evidencia.** Tres pares con 1.000 conversaciones. La VM en la barrera pasó
  de 206,4 a 186,0 kB por conversación. La página profunda de ocho pasó de
  106,7 a 105,0 reducciones. [Medición](../guides/observability.md#offline-load-measurements)

### 2026-11-26 — Admisión saturada y publicación de Eval (ola 18)

- **Problema.** Rechazar 1.024 ofertas con 256 plazas llenas hacía 262.144
  intentos de inserción ETS. Publicar el acuse OTLP en otra tarea elevaba
  el tiempo de drenaje con el callback local.
- **Decisión.** Indexar las plazas libres con una marca por generación.
  Reservar plaza, clave y muestra en la misma inserción condicional.
  Publicar resultado y acuse en la tarea acotada de exportación.
- **Alternativas.** Quitar la plaza del índice antes de insertar deja una
  reserva parcial si muere el productor. Dar un plazo propio a cada evento
  requiere otra tarea en el camino habitual.
- **Impacto.** La saturación consulta el índice local y devuelve `:full`
  para claves nuevas. La confirmación duradera del envío precede al acuse
  de entrega. Una salida antes del acuse usa un aviso de incertidumbre acotado.
- **Evidencia.** Sonda offline en tres pares y perfil de 1.024 rechazos.
  Las regresiones cubren la reutilización de plazas, los acuses bloqueados
  y el exportador durable. [Medición](../guides/observability.md#online-evaluation-under-load)

### 2026-11-26 — Guardrails en destinos C7 (ola 18)

- **Problema.** C7 rechazaba destinos con guardrails antes de arrancar el run.
  Los acuses del origen y del destino necesitan conservar su propia política.
- **Decisión.** Guardar las políticas ordenadas por ruta en el catálogo.
  Sellar la del sucesor y el veredicto de entrada con el CAS del traspaso.
  Validar los certificados de tool contra la fase de cada petición.
- **Alternativas.** Un binding global cambiaría la autoridad de certificados
  ya asentados. Comprobar la entrada después del CAS dejaría una ventana
  de reanudación sin veredicto confirmado.
- **Impacto y migración.** `Handoff.new/1` acepta una referencia `:policy`.
  El lector admite Frame3 sin campos de destino. Server reabre un registro
  terminal con cambios de política en el catálogo del siguiente run.
  `Continuation.get/2` expone las referencias para elegir la configuración
  en un catálogo del host. Las referencias de destino se proyectan por ruta.
  Siguen los rechazos tipados de tool guards con delegación durable y
  rehidratación personalizada.
- **Evidencia.** Pruebas de ETS y PostgreSQL inline y segmentado. Cubren
  los vetos, la deriva antes del códec, la pérdida del acuse, la restauración
  de Frame3 y las filas aceptadas tras reiniciar Server.

### 2026-11-26 — Diagnóstico del esquema C7 y extensión pública de Store (ola 18)

- **Problema.** PostgreSQL devolvía `:undefined_column` sin la columna de SQL 4.
  Sin su índice aceptaba escrituras y Doctor daba verde. El verificador no
  identificaba el diario sin cabecera. HexDocs exponía el reducer de Store
  y el constructor de snapshots desde el estado de Session. El grupo de
  demanda omitía el ACK.
- **Decisión.** Comprobar columna e índice en el catálogo de la tabla activa.
  Devolver `{:store_migration_required, 4}` en la transición, página y
  verificación. El verificador devuelve el ámbito e ID validado del primer
  diario sin cabecera. Mostrar las acciones correspondientes en el panel,
  Doctor y Server. Documentar los codecs de snapshot, la lectura pública C7
  y el ACK; ocultar las primitivas que dependen de esquemas internos.
- **Alternativas.** Clasificar solo SQLSTATE deja invisible el índice ausente
  y confunde columnas de otras migraciones. Mostrar cuerpos o claves
  físicas para identificar el fallo expone datos que el operador no necesita.
- **Impacto y migración.** Aplicar SQL 4 y reconstruir las cabeceras existentes.
  Los verificadores ETS y PostgreSQL añaden identidad al motivo de fila
  sin proyección. Los codecs públicos y los lectores legados conservan sus
  formatos. Tras reparar SQL, reintentar el mismo checkpoint.
  [Migración](../guides/migration.md#postgresql-continuation-run-headers)
- **Evidencia.** Regresiones de columna, índice y backfill en PostgreSQL
  privado. Restauración ETS de 2.3, diagnóstico de Server y Doctor,
  errores accionables del panel y sonda de la frontera publicada.

### 2026-11-26 — Acuses y proyección de llamadas MCP (ola 18)

- **Problema.** El acuse directo de un efecto incierto variaba por transporte.
  `MCP.Server` salía ante un dueño ausente. El retorno directo variaba según
  el descubrimiento. El span terminaba antes de validar el esquema de salida.
- **Decisión.** Unificar los acuses directos y fijar el dueño antes de despachar
  los comandos del servidor. Proyectar texto o imágenes por nombre. El callback
  que descubre un esquema valida el valor en el llamante y registra una causa
  fija en su span. Julio descubre la ruta por separado del esquema de salida.
- **Alternativas.** Precargar el catálogo con cada llamada por nombre añadiría
  IO y haría depender la proyección de anuncios ajenos. Validar en el dueño
  del transporte retrasaría sus otras peticiones y sus plazos.
- **Impacto y migración.** Cambian los patrones del acuse directo y del
  resultado por nombre. Los códigos de wire y las causas previas a la subida
  se conservan, al igual que los registros, huellas y conciliación C7.
  [Migración](../guides/migration.md#handle-process-and-mcp-acknowledgements)
- **Evidencia.** Sondas antes y después con stdio y ambas revisiones HTTP.
  Las regresiones cubren dueño perdido, proyección, trazas sin contenido y
  conciliación con un solo efecto en ETS y PostgreSQL privado.

### 2026-11-26 — Identidad durable y evidencia de Eval (ola 18)

- **Problema.** La caducidad creaba varios Jobs para una evaluación. El
  resolver aceptaba una versión distinta. Un tenant común no permitía usar
  la partición C7 de su worker de origen. Las abstenciones contaban como
  pases y el lector JSON admitía intentos duplicados.
- **Decisión.** La versión efectiva se comprueba al admitir y resolver.
  `:grading_backend` configura el cómputo y `:delivery` informa del despacho.
  La reserva existente fija el vencimiento. El descriptor autorizado fija
  la partición C7. El gate absoluto mide pases demostrados, con cobertura
  explícita. La estadística pareada usa notas y fallos de target.
- **Alternativas.** Una tabla de reservas obligaría a copiar claves y
  conciliar marcas con los Jobs existentes. El índice reutiliza el nonce
  de su ID y reconoce sus lápidas. Una abstención como fallo pareado
  aportaría evidencia que el evaluador no observó.
- **Impacto y migración.** Reaplicar la DDL de Jobs, actualizar colectores
  juntos y configurar la misma versión efectiva en el resolver. Se
  conservan filas, marcas y el diario C7. JSON v1–v3 derivan los pases
  de sus notas y rechazan claves de intento duplicadas.
- **Evidencia.** Pruebas de Eval, CLI y ETS en la suite offline. PostgreSQL
  17.4 privado verificó reservas con plazos distintos, marcas heredadas
  y terminales de dos workers del mismo tenant.

### 2026-11-26 — Rutas del chat y persistencia offline en el generador (ola 18)

- **Problema.** Igniter colocó `SupportSaaS.Agents` según el módulo. El
  generador buscó en la ruta de `:support_saas` y salió con código cero
  después del diagnóstico. El codec de ReqLLM rechazó el TestModel del chat.
- **Decisión.** Resolver `Agents` y Router mediante Igniter. Dar código 1 a
  issues y cambios rechazados en ambas tasks directas. Elegir un codec de
  índice para TestModel y conservar la configuración explícita del host.
- **Alternativas.** Buscar una segunda ruta fija seguiría excluyendo módulos
  movidos por el host. Un codec elegido al generar quedaría desfasado
  cuando el host cambia el modelo en su configuración.
- **Impacto y migración.** La CLI falla si se interrumpe la generación.
  Portar el codec a las apps que ya copiaron el chat y usan TestModel.
  Los registros conservan sus formatos y las copias sus rutas.
  [Migración](../guides/migration.md#phoenix-chat-and-job-integrations)
- **Evidencia.** Goldens de ambos modos, módulos en rutas personalizadas y
  `gen-live` con salida de CLI y restauración del chat con PostgreSQL.

### 2026-11-26 — Consultas de Sandbox (ola 18, punto 3)

- **Problema.** La lectura de un backend ausente o una ejecución incierta
  dejaba la propia consulta como efecto incierto.
- **Decisión.** Confirmar un `:tool_error` acotado en ambas tools de consulta.
  Conservar los errores etiquetados de la fachada para la operación original.
- **Alternativas.** Un tratamiento genérico de intents de lectura en C7
  duplicaría reglas de recuperación fuera de la frontera que conoce el acuse.
- **Impacto y migración.** El modelo recibe el error y puede continuar.
  Los bindings y los incidentes previos siguen restaurando. Conciliar las
  entradas inciertas ya registradas mediante el flujo existente.
- **Evidencia.** `sandbox_test.exs` cubre stream, confirmación C7 en ETS y
  PostgreSQL, conciliación de una consulta legada y huella fija de candidata.

### 2026-11-26 — Consultas de Jobs (ola 18, punto 8)

- **Problema.** Cada backend producía JSON distinto y `wait/3` con cero
  consultaba el proceso volátil pero omitía SQL.
- **Decisión.** Compartir proyección y validación de espera. `status/2` lee
  una vez. El código del error se proyecta junto al ID consultado.
- **Alternativas.** Aceptar cero como alias obligaría a elegir entre una
  consulta SQL fuera del presupuesto y resultados distintos por backend.
- **Impacto y migración.** Llamar a `status/2` para observar sin esperar.
  Consumir `code` y `message` en fallos de consulta. Los estados del diario y
  los recibos de aviso conservan su formato.
- **Evidencia.** `jobs_test.exs`, `durable_jobs_test.exs` y
  `postgres_segments_test.exs` cubren presupuesto, ID y código, diagnóstico
  de segmentos, Repo detenido y entrega observacional.

### 2026-11-26 — Plazos de control OTP (ola 18, punto 9)

- **Problema.** Admisión y recibo tenían un plazo fijo. Un limitador
  suspendido podía retener indefinidamente a un operador que reseteaba cuota.
- **Decisión.** Aceptar `:timeout` de control con 5 s por defecto. Extraerlo
  antes del despacho. Distinguir ausencia y acuse perdido en el reset.
- **Alternativas.** Reutilizar `:deadline` haría depender la ejecución
  del plazo de un llamante y cambiaría la identidad del reenvío.
- **Impacto y migración.** Ajustar `timeout:` al reenviar la misma admisión.
  El reset puede devolver `:result_unconfirmed`. La consulta del recibo
  devuelve `:unavailable` si falta respuesta.
- **Evidencia.** `server_admission_test.exs`, `server_test.exs` y
  `rate_limiter_test.exs` cubren ausencia, dueño suspendido, acuse perdido
  y recuperación del mismo recibo.

### 2026-11-26 — Capacidad de entrada de audio (ola 18, punto 10)

- **Problema.** El host carecía de una consulta de capacidad de audio.
- **Decisión.** Exponer `supports_audio_input` con default `false`. Compartir
  la condición de transporte y catálogo con el codec de ReqLLM. Fallback
  intersecta el campo entre sus hojas.
- **Alternativas.** Inferir desde el catálogo solo habilitaría perfiles que
  rechazan audio en el transporte. Usar la unión dejaría candidatos sin soporte.
- **Impacto y migración.** La UI consulta el perfil. Los adaptadores propios
  declaran soporte explícito. El historial y C7 conservan las partes portables
  y el catálogo de traspasos conserva su huella.
- **Evidencia.** `req_llm_gemini_test.exs` y `fallback_model_test.exs` cubren
  perfil, catálogo de entrada, default, grupos anidados, validación por
  adjunto y una huella de traspaso de la candidata anterior.

### 2026-11-26 — Cola, vencimientos y páginas por secuencia (ola 18)

- **Problema.** El perfil de 10.000 muertes cargaba el 84 % del tiempo en el barrido posterior a `:DOWN`. El llenado de 1.024 esperas hacía 6,65 M de reducciones. Las lecturas por demanda recorrían el prefijo del buffer.
- **Decisión.** Consumir `:DOWN` una vez. Indexar los turnos de espera y las fechas límite por separado. Un temporizador VM sigue el vencimiento mínimo y el marcador atómico arbitra el despacho. Server y Session buscan por secuencia en el buffer acotado.
- **Alternativas.** La cola con eliminaciones diferidas conservaría entradas o requeriría recorrerlas para purgar plazos. Buscar por posición no representa los huecos de secuencia.
- **Impacto y migración.** El lector conserva el cursor de emisor y secuencia y acusa el aviso al avanzar. Un plazo agotado da `:deadline_exceeded`.
- **Evidencia.** Carreras de liquidación, vencimiento de un seguidor, espera FIFO, temporizador obsoleto y límites del buffer. Tres pares offline de las sondas de cuota y Server. [Carga offline](../guides/observability.md#offline-load-measurements)

### 2026-11-26 — Nombres via para cuotas por tenant (ola 18)

- **Problema.** El ensayo de adopción requería un átomo nuevo por tenant con limitador dinámico.
- **Decisión.** Usar el registro OTP vía nombre, con PID local en la definición y reset. Una referencia ausente informa `:rate_limiter_unavailable`. El catálogo de traspaso C7 conserva el vínculo de los átomos y liga los nuevos nombres a su identidad.
- **Alternativas.** Un despachador propio duplicaría el registro y el ciclo de vida de OTP.
- **Impacto y migración.** Los hosts pueden elegir un nombre via estable para seguir un reemplazo del limitador. Conservan la referencia configurada de un traspaso pendiente hasta resolverlo.
- **Evidencia.** Pruebas de aislamiento entre tenants, caída y sustitución del dueño, reset por nombre y PID y reapertura C7. [Receta](../guides/models-and-limits.md#allocate-a-limiter-per-tenant)

### 2026-11-26 — Correcciones de QA de la ola 16 (ola 17)

- **Problema.** Un C7 directo perdía la salida validada al abrirse en Server.
  El listado ETS esperaba al escritor. La admisión decodificaba audio antes
  de la cota de Gemini. MCP podía marcar la subida tras vencer el plazo.
- **Decisión.** Derivar la protección de la definición raíz y confirmar la
  fila en `finish`. Leer la cabecera de ETS sin copiar el diario. Validar la
  gramática Base64 sin generar bytes decodificados. Comprobar el plazo antes
  de reclamar la subida y usar esa marca para clasificar cualquier timeout.
- **Alternativas.** Revalidar un candidato al restaurar perdería su procedencia.
  Serializar la lectura con las escrituras retendría el dashboard. Decodificar
  para validar reservaría el búfer que queremos evitar.
- **Impacto y migración.** Los registros legados conservan su regla de
  presentación. La cota exacta de audio y los formatos persistidos se conservan.
  En MCP, una expiración previa se confirma sin cancelación. Un fallo de
  credenciales tras el claim C7 requiere una ejecución y aprobación nuevas.
- **Evidencia.** Restauración C7, lectura ETS con el dueño suspendido, traza
  de decodificación y acuses MCP de junio y julio con el POST bloqueado.

### 2026-11-26 — Guardrails de tools y de salida en C7 (ola 16)

- **Problema.** Frame3 rechazaba los tres stages tras la entrada. Composition y Flow ya certificaban los de tool.
- **Decisión.** Usar la referencia `:policy` y la cadena de reglas como binding de Frame3. Ligar el intent a los argumentos aprobados. Certificar el retorno después del acuse. Confirmar la salida con `finish` y las filas aceptadas.
- **Alternativas.** Persistir el cuerpo vetado como salida aceptada dejaría contenido disponible tras un restart. Repetir result hooks para comprobar un raw podría repetir sus efectos. El diario conserva el acuse y cierra con una proyección segura.
- **Impacto y migración.** Campos opcionales en Frame3. Los registros anteriores conservan su política. Un cambio de binding da `:continuation_guardrail_policy_changed`. Rechazo tipado para destinos con reglas y para tool guards con delegación o rehidratación propia.
- **Evidencia.** `continuation_guardrail_test.exs` cubre edición, veto, pérdida de acuse, pérdida de dueño, chat restaurado, traspaso y reconciliación.

### 2026-11-26 — Plazo de los acuses de cuota (ola 16)

- **Problema.** Un limitador suspendido retuvo un run de 75 ms hasta que volvió
  a procesar mensajes. Reserva, autorización y liquidación esperaban sin plazo.
- **Decisión.** Los tres usan el plazo monotónico del scope. OTP abandona el
  acuse tardío. El permiso no despachado caduca por referencia. Una marca
  compartida ordena el inicio frente a la caducidad y preserva el cobro.
- **Alternativa.** Un timeout de la llamada por sí solo dejaría cupo reservado
  tras perder el acuse. Un nuevo acuse de inicio después del intent abriría
  otra espera antes del IO.
- **Impacto y migración.** El vencimiento devuelve `:deadline_exceeded`, incluso
  para una espera antes tipada como `{:rate_limited, key, :unknown}`. Un reporte
  terminal conocido conserva su uso. Un intent C7 abierto requiere reconciliación.
  El formato persistido se conserva.
- **Evidencia.** Tests de reserva, autorización y liquidación demoradas,
  caducidad, Fallback con varios intentos, stream, runtimes y recuperación C7.

### 2026-11-26 — Historial de chat aceptado después de reiniciar (ola 16)

- **Problema.** ETS y C7 perdían el texto publicado por el validador al reabrir. La página devolvía `nil` en la misma posición.
- **Decisión.** Añadir `accepted_rows` al snapshot v4 protegido. Los pares de posición y texto UTF-8 siguen el mismo checkpoint y la valla de C7. Solo se publica con acuse o al restaurar una revisión confirmada.
- **Alternativas.** Reconstruir desde la respuesta bruta revela candidatos. Reejecutar la validación puede repetir efectos. Otro almacén separaría las dos confirmaciones.
- **Impacto y migración.** Los lectores conservan los cursores existentes. Los snaps sin evidencia siguen la política registrada o la regla conservadora si se desconoce. Un Store propio debe conservar el campo opcional. PostgreSQL v3 usa su manifiesto actual.
- **Evidencia.** Pruebas de checkpoint exacto, retención, candidatos, traspaso, snapshot 2.3.0, SQL segmentado y recuperación por demanda en `gen-live`.

### 2026-11-26 — Recibos tras reemplazar el dueño de Server (ola 16)

- **Problema.** El segundo ensayo restauró la historia de un snapshot SQL.
  La consulta devolvió `:not_found` y el reenvío con la misma clave duplicó el
  turno. El constructor de claves describía el TTL como una opción.
- **Decisión.** `receipt/2` identifica una ausencia local con
  `:receipt_not_durable`. `new_admission_key/1` indica que espera un TTL entero.
- **Alternativas.** Bloquear toda admisión con clave impediría deduplicar
  solicitudes en el mismo proceso. Persistir un índice con CAS en el modo
  snapshot cambiaría ese contrato y duplicaría el registro C7.
- **Impacto y migración.** Ante una ausencia local, conciliar el primer turno
  antes de reenviar. Para deduplicar tras reinicios, configurar C7 con el
  mismo Store atómico retenido.
- **Evidencia.** `server_admission_test.exs` cubre ausencia local, restauración
  y deduplicación C7. La sonda de la guía ejecuta el envío y la reanudación
  desde la vista pública de `Continuation.get/2`.

### 2026-11-26 — Audio inline en Gemini por turnos (ola 16)

- **Problema.** El perfil rechazaba WAV antes del transporte. El catálogo de
  Gemini 3.5 Flash Lite y el encoder de ReqLLM 1.31.0 ya lo admitían.
- **Decisión.** Usar la parte `file` y admitir MIME exactos verificados
  en ambos transportes. Exigir `:audio` de entrada y acotar cada archivo
  a 1 MiB decodificado.
- **Alternativa.** Un comodín `audio/*` aceptaría etiquetas por la mera
  capacidad de stock de reenviarlas. Las referencias de Files API
  necesitarían un contrato de propiedad y caducidad.
- **Impacto y migración.** Pasar Base64 más `media_type` en una parte `file`
  con `:gemini_v1`. Los mismos codecs conservan la parte en los mensajes,
  snapshots y frames C7. El destino de un handoff recibe la vista acotada
  de texto e imágenes.
- **Evidencia.** Loopback buffered y SSE, replay de firmas y sobre R1.2,
  presupuesto de historial y aprobación y conciliación C7. El caso real
  `:gemini_audio` queda opt-in.

### 2026-11-26 — Comparabilidad del baseline Eval (ola 16)

- **Problema.** Diez intentos podían dar `:regressed` tras cambiar solo
  la respuesta esperada o reemplazar un evaluador bajo el mismo nombre.
- **Decisión.** JSON v3 identifica cada caso por la huella de sus entradas y
  evaluadores versionados. El juicio pareado y el gate usan los pares con
  huellas verificadas e iguales. El host versiona datos y callbacks opacos.
- **Alternativa.** Avisar mediante `changed_cases` dejaba esos casos dentro
  de la estadística. El nombre y el umbral del evaluador no fijaban su conducta.
- **Impacto y migración.** Leer v1 y v2 para estadísticas descriptivas.
  Reejecutar el baseline con la suite versionada. La CLI sale 2 cuando el
  gate carece de pares. `Eval.Online` admite la versión del evaluador.
- **Evidencia.** `eval_statistics_test.exs` cubre cambios de expectativa,
  evaluador y contexto, pares mixtos y procedencia heredada. Las pruebas de
  fixture distinguen errores de comparabilidad, replay y regresiones reales.

### 2026-11-26 — Cabeceras para páginas C7 (ola 16)

- **Problema.** Una página de 100 con vistazo puede transferir hasta
  808 MiB de JSON de registros C7 y ensamblar segmentos antes de resumir.
- **Decisión.** Derivar la cabecera C7 v1 al confirmar la revisión. Usar la
  tupla del dueño en ETS y la misma fila raíz en SQL. Reutilizar consulta
  y cursores. La autoridad de ejecución sigue en el diario.
- **Alternativas.** Limitar filas conserva el coste por cuerpo. Una tabla
  auxiliar exige otra escritura y coordinación al borrar.
- **Impacto y migración.** SQL 4 tras 2 para escrituras C7 y páginas. Backfill
  verificado para las filas existentes. El error `:run_header_missing`
  identifica una cabecera pendiente. El formato del diario se conserva.
- **Evidencia.** Las pruebas comparan las cabeceras con `get/2`, restauran
  2.3.0 y una candidata v3, y comprueban CAS, replay, rollback y poda.
  [Medición](../guides/durability-and-approvals.md#find-work-across-runs)

### 2026-11-26 — Credenciales rotables y contexto de traza en MCP (ola 16)

- **Problema.** Rotar un token requería otro cliente. El salto al GenServer
  perdía el contexto de la llamada. Finch publica sus cabeceras en telemetría.
- **Decisión.** Resolver y validar cabeceras por intercambio con el plazo
  del worker en una conexión Mint directa. Verificar la referencia del
  principal si hay binding. Propagar W3C Trace Context en `params._meta`
  con opt-in en el cliente y una política del actor autenticado en el Plug.
- **Alternativas.** El callback encima de Finch exponía credenciales.
  Propagar solo en HTTP no enlazaba mensajes MCP individuales o stdio.
- **Impacto y migración.** Sustituir pool y cabeceras estáticas por
  `:headers_provider` cuando se requiere rotación. Preservar el binding
  para el mismo principal. Adoptar trazas con `:trace`. El formato C7 se
  conserva. [Migración](../guides/migration.md#rotate-mcp-credentials-and-propagate-trace-context)
- **Evidencia.** Loopback ejecuta la receta en ambos perfiles. C7 prueba
  el rechazo del principal cambiado y la reconciliación de un acuse perdido.
  Los tests cubren plazos, confidencialidad y confianza remota. La sonda
  TypeScript 2.4.0 verifica W3C mediante su API de metadata.

### 2026-11-26 — Informes de texto Eval sin contenido por defecto (ola 15)

- **Problema.** El ejemplo de puntuación imprimía el texto del revisor. Los mapas
  y la CLI ya exigían opt-in.
- **Decisión.** `Report.format/1` muestra nombres de evaluador y diagnósticos
  portables. `Report.format/2` acepta `include_content: true`.
- **Alternativa.** Cambiar solo el ejemplo dejaría la fuga en otros consumidores.
- **Impacto y migración.** Pedir detalle explícitamente. Los informes
  guardados conservan su formato.
- **Evidencia.** `eval_test.exs` ejecuta el bloque literal y comprueba ambas
  opciones. Conserva la prueba de texto inválido al pedir detalle.

### 2026-11-26 — Recuperación del chat antes del acuse de admisión (ola 15)

- **Problema.** Si el navegador perdía el primer LiveView, la URL podía
  quedarse sin la clave de una admisión ya despachada.
- **Decisión.** El servidor prepara la clave. El hook guarda nonce y caducidad
  por conversación en la pestaña antes del envío. El remonte consulta el
  recibo o el terminal raíz correlacionado antes de habilitar Send.
- **Alternativa.** Esperar al error para escribir la URL deja ese intervalo
  sin evidencia en el navegador.
- **Impacto y migración.** Portar el hook y sus handlers al chat generado.
  El presupuesto de entrada sigue aplicándose al reenvío con clave.
  Consultar `Server.receipt/2` evita reenviar los bytes de la petición.
- **Evidencia.** `gen-live` corta el LiveView antes del acuse y comprueba un
  único turno. La sonda del hook comprueba la escritura previa al envío.
  `server_admission_test.exs` contrasta el reenvío y la consulta.

### 2026-11-26 — Barreras de admisión y drenaje de Flow (ola 15)

- **Problema.** Retener dos comandos de claim hasta expirar sus leases
  reproduce cero ganadores. El Store rechaza los dos y conserva la revisión.
- **Decisión.** Ambos resumidores leen la misma revisión antes de emitir el
  lease. El drenaje espera la salida de A antes de liberar B. La fixture
  simula la caducidad al probar la recuperación de un escritor detenido.
- **Alternativa.** Aumentar la espera de las barreras no establece causalidad.
- **Impacto y migración.** Cambia la sincronización de la suite offline.
- **Evidencia.** Las pruebas exigen un éxito, un conflicto CAS y una sola
  serie de callbacks. En drenaje comprueban el terminal y el cierre de A.

### 2026-11-26 — Guías del quinto ensayo de adopción

- **Problema.** El ensayo encontró nueve fricciones en las recetas de
  correlación, Jobs, Sandbox, MCP, terminales de modelos y Eval.
- **Decisión.** Documentar `seconds` como argumento entero de `wait_job`.
  `max_wait_seconds` fija el máximo. `Durable.wait/3` toma milisegundos.
  Para Docker, comprobar socket, controladores e imagen por separado.
- **Alternativas.** Un alias en `wait_job` duplicaría el esquema de consulta.
  Un código de salida de Docker tampoco distingue de forma fiable una imagen
  ausente de un fallo de inspección.
- **Impacto y migración.** Las guías usan los contratos existentes.
- **Evidencia.** Los tests ejecutan los bloques publicados. La sonda usa un
  span nativo. Las pruebas de adaptador usan PostgreSQL privado y Docker local.

### 2026-11-25 — Sincronización de las pruebas de drenaje de Flow

- **Problema.** Bajo contención de CPU, la rama A seguía confirmando transiciones
  al vencer la espera de cinco segundos. La barrera de B caducaba y el runtime
  absorbía la excepción lanzada por el callback de progreso.
- **Decisión.** Las ramas esperan señales explícitas. La fixture caduca el
  lease después de verificar el reintento exacto del checkpoint.
- **Alternativas.** Un plazo fijo más largo seguiría dependiendo de la carga.
- **Impacto y migración.** El cambio se aplica a la suite offline.
- **Evidencia.** Un scheduler y tres procesos de carga en una CPU reprodujeron
  el timeout. La traza registró la suspensión y la notificación tardías.

### 2026-11-26 — Identidad de invocación por petición (ola 14)

- **Problema.** Dos peticiones de un run que reutilizaban el ID del proveedor producían el mismo `call_ref`.
- **Decisión.** Derivar `call_v2_…` del run, la petición al modelo y la llamada. La referencia persiste entre intentos de ejecutar la misma invocación. Una nueva petición obtiene otra referencia.
- **Alternativa.** Un contador de pasos requiere más contexto para reconstruir proyecciones parciales. C7 ya conserva el ID de petición y lo vincula a los IDs de aprobación y de efecto.
- **Impacto y migración.** Los consumidores correlacionan por el valor completo. C7 proyecta la referencia nueva a partir de intents y vínculos verificables. Sin evidencia de petición, conserva la referencia heredada `call_…`. Los IDs de proveedor y de efectos conservan su significado y sus valores.
- **Evidencia.** Peticiones con ID repetido en eventos, telemetría, spans de salida, Eval durable y dashboard. Las fixtures 2.3.0 verifican la reconstrucción al leer y restaurar.

### 2026-11-25 — Espera y aviso de Jobs (ola 14)

- **Problema.** Un lector volátil activo podía suprimir el callback de otro consumidor. Las consultas durables devolvían un mapa y las volátiles devolvían un struct.
- **Decisión.** Las dos esperas observan el Job y el host configura su aviso al elegir el callback o el destino. Las consultas devuelven `Jobs.Job` con extensiones identificadas por backend.
- **Alternativas.** Un selector de supresión en la espera mantendría la entrega bajo control de un lector. Las interfaces separadas obligarían a los hosts a adaptar campos comunes.
- **Impacto y migración.** Configurar `notify: nil` o un destino durable `nil` para recibir el resultado solo por consulta. Los patrones de mapa siguen leyendo los mismos campos. Cambia la vista pública durable. Se conservan la definición de `wait_job`, los registros persistidos y la reserva del aviso.
- **Evidencia.** `jobs_test.exs` cruza esperas del host y de la tool con un aviso único. `durable_jobs_test.exs` cubre lectura de recibos y reintento de la entrega con PostgreSQL 17.4. El arnés `gen-live` cubre la actividad del aviso en el chat.

### 2026-11-26 — Terminales y entrega de Eval Online (ola 14)

- **Problema.** Session ya devuelve un terminal confirmado que Eval rechazaba. La cola cancelada tiene ID reservado y carece de parcial. HTTP 503 contaba un resultado y un descarte para la misma evaluación.
- **Decisión.** Admitir el acuse nativo de Session. Server certifica la cancelación previa al arranque en el evento. Emitir `:delivery` con el ID del resultado y estado de despacho. Telemetría y LogRecord llevan la versión de proyección 1.
- **Alternativas.** Emparejar siempre dos acuses de Session duplicaría trabajo del host. Deducir la fase por ausencia de parcial admitiría una parada incierta. Reutilizar el descarte contabilizaría mal las evaluaciones.
- **Impacto y migración.** Usar namespace y scope iguales en lecturas que los cotejan. Leer el nuevo estado `:cancelled_before_start` y observar `:delivery` para fallos OTLP. Los registros y la reserva de exportación conservan su formato. Eval sigue cotejando las referencias C7 exactas.
- **Evidencia.** `eval_online_test.exs` cubre Session, cola, HTTP 200/503, plazo y versión. `eval_online_durable_test.exs` verifica el marcador y una sola entrega ante reinicio o pérdida de acuse.

### 2026-11-26 — Contenido explícito en informes Eval (ola 14)

- **Problema.** El códec incluía extractos y razones que la CLI ocultaba. Los alias de candidata hablaban de JSON y recibían mapas.
- **Decisión.** Aplicar `include_content: true` en `Report.to_map/2` y compartirlo con `--include-content`. Retirar los alias.
- **Alternativa.** Mantener defaults distintos deja el contenido expuesto en exportadores programáticos. Los alias duplican el contrato de mapa.
- **Impacto y migración.** Los escritores que necesitan contenido lo habilitan. Usar `to_map/2` y `from_map/1` con Jason en la frontera de archivo. Los formatos v1 y v2 siguen siendo legibles.
- **Evidencia.** Las pruebas de codec y CLI verifican contenido por defecto y opt-in, lectura en una VM limpia y baselines v1/v2.

### 2026-11-26 — Cuota y acuses públicos de Sandbox (ola 14)

- **Problema.** `:cpu_millis` nombraba tiempo donde se medía capacidad. El host debía fabricar IDs. La reserva existente se confundía con un resultado incierto.
- **Decisión.** Usar `:cpu_millicores` y generar IDs con `Sandbox.new_id/0`. La fachada devuelve errores etiquetados para reserva existente, lectura indisponible y resultado incierto. La tool conserva la razón en `{:unknown, reason}`.
- **Alternativas.** Aceptar ambas grafías deja dos claves para una cuota. Confirmar una reserva duplicada como fallo definitivo impediría conciliar un efecto previo.
- **Impacto y migración.** Renombrar la clave en configuración y backends. Cotejar los nuevos tags al consultar el ID original. La huella de política C7 conserva su clave canónica y el ID de efecto sigue compartido.
- **Evidencia.** `sandbox_test.exs` cubre los acuses, el ID, una huella fija de candidata y la conciliación sin replay. La suite Docker coteja la cuota de milinúcleos en cgroup v2.

### 2026-11-26 — Lecturas de operador C7 y validación de descriptores v3 (ola 14)

- **Problema.** `get/2` exponía el cuerpo. Las páginas C7 podían devolver una posición ajena. Un descriptor inválido llegaba a restauración y Jobs ocultaba el error de layout.
- **Decisión.** Proyectar metadatos tipados y exigir `diagnostics: true` para el cuerpo. Usar keywords y `%{items, cursor}`. Ligar el cursor a Store, ámbito y parámetros de consulta. Acotar el rango SQL antes del límite. Validar los descriptores al configurar el runtime y conservar el motivo de lectura en Jobs.
- **Alternativas.** Filtrar al recibir la página SQL dejaba claves ajenas en la paginación. Una comprobación de DDL por arranque exigiría el Repo activo y no comprobaría qué cuerpos leerá cada réplica.
- **Impacto y migración.** Migrar los llamantes a `:items`, reiniciar las páginas C7 y usar diagnósticos explícitos para leer `:record`. Los formatos persistidos, el DDL y los CAS conservan su contrato.
- **Evidencia.** Pruebas de cursores y privacidad en ETS, validación previa a IO con Repo guionado, y perfiles reales de paginación y Jobs en PostgreSQL 17.4.

### 2026-11-26 — Resultado estructurado MCP (ola 14)

- **Problema.** El cliente descartaba `outputSchema`. Una sonda descubrió una tool con `result_schema: nil` aunque el servidor publicaba un esquema válido.
- **Decisión.** Importar esquemas de objeto y devolver el mapa validado tras correlacionar el resultado. Señalar un incumplimiento como `:tool_error` confirmado. Conservar las causas de falta de acuse.
- **Alternativa.** Decodificar el texto duplicado haría depender la validación del contenido de compatibilidad.
- **Impacto y migración.** Leer el mapa directamente. Usar `tools/1` para cargar el esquema antes de una llamada directa en los perfiles con inicialización. Las huellas de nuevas vinculaciones incluyen el esquema. Una vinculación anterior conserva su proyección al cotejar la huella y toda la identidad.
- **Evidencia.** Regresiones en stdio y los dos perfiles HTTP. Verifican preferencia estructurada, mismatch confirmado, timeout incierto y restauración C7 con esquema ausente o nulo.

### 2026-11-26 — Frontera pública de herramientas y módulos (ola 14)

- **Problema.** ExDoc anunciaba una implementación de transporte. `Tool.new/1` admitía cachés y bindings internos.
- **Decisión.** Agrupar las rutas documentadas de demanda, handoff, Sandbox, Eval.Online y PostgreSQL. Reservar preparación, delegación y bindings a sus constructores internos.
- **Alternativa.** Mantener opciones para cachés o bindings permitiría eludir sus constructores y volvería estable su representación.
- **Impacto y migración.** Usar `Tool.new/1` con los campos públicos y los constructores de cada integración. Usar las validaciones públicas para comprobar valores.
- **Evidencia.** Validación de opciones, generación ExDoc estricta y material de descubrimiento alineado con las guías.

### 2026-11-26 — Admisión de turnos y acuse de demanda (ola 14)

- **Problema.** La clave hacía que `chat/3` devolviera un recibo inmediato. El tipo de éxito de `send_message/3` también dependía de la clave. La sonda bloqueó el turno 65 con la configuración por defecto. Una lectura de demanda expirada podía consumir su aviso.
- **Decisión.** `chat/3` siempre espera el resultado tras admitir. `send_message/3` y `steer/3` devuelven el mismo recibo. `queue: false` conserva la admisión en reposo. La incertidumbre de admisión lleva el ID de petición. El límite común de 256 recibos cubre chat y avisos. Las claves de chat nuevas duran 15 minutos por defecto. El lector acusa aviso y cursor después de aplicar el lote.
- **Alternativas.** Cachear resultados de `chat/3` exigiría otro registro de terminales y reglas de retención. Evictar claves vigentes permitiría repetir efectos. Confirmar al servir la lectura pierde el aviso si el lector agota su espera.
- **Impacto y migración.** Portar el chat con clave a `send_message/3` con `queue: false`. Leer con `notice:` y acusar explícitamente con `ack_events/4`. Los recibos ya escritos conservan caducidad y huella, incluidos los avisos de Jobs y el modo `chat`. El aviso y el cursor son propios del dueño en ejecución.
- **Evidencia.** `server_admission_test.exs` cubre 65 pares de turnos y avisos, un recibo histórico y un commit sin acuse. `server_demand_test.exs` comprueba reintentos sin perder aviso, ACK repetido y recuperación por página. El arnés de LiveView comprueba la recuperación sin actividad nueva.

### 2026-11-25 — Descriptores de lectura PostgreSQL v3 (adopción ola 13)

- **Problema.** Un lector inline pasaba un manifiesto v3 al códec y recibía `{:unsupported_snapshot_version, 0}`. Doctor podía confirmar el DDL con ese descriptor.
- **Decisión.** Reconocer el manifiesto en el Store. Devolver `{:error, {:store_option_required, :segments, true}}` en lecturas de cuerpo y accesos bajo bloqueo.
- **Alternativas.** Leer fragmentos automáticamente haría que el descriptor inline dependiera del esquema v3. La comprobación de DDL no valida los descriptores desplegados por réplica.
- **Impacto y migración.** Activar `segments: true` en todos los lectores y escritores afectados. Verificar una escritura segmentada y la lectura de su cuerpo por réplica. Las cabeceras siguen disponibles sin leer cuerpos. Se conservan los formatos persistidos.
- **Evidencia.** `postgres_segments_test.exs` verifica lectura, listados, mutaciones, cabeceras, C7 publicado y restauración con ambos descriptores.

### 2026-11-25 — Diagnóstico de publicación MCP (adopción ola 13)

- **Problema.** Publicar un resultado escalar daba un error genérico. Una ruta de cabecera inválida ocultaba la tool en el catálogo de julio.
- **Decisión.** Identificar la tool y el esquema inválido. Rechazar las declaraciones de ruta inválidas al arrancar el catálogo compartido.
- **Alternativas.** Validar solo en cada Plug requeriría conocer el catálogo activo durante `init/1`. Con el filtro de publicación una errata simulaba una tool ausente.
- **Impacto y migración.** Corregir las anotaciones `x-mcp-header` de los catálogos existentes. Publicar resultados con raíz de objeto explícita. Los clientes siguen rechazando llamadas con rutas inválidas procedentes de otros servidores.
- **Evidencia.** `server_test.exs` cubre el escalar. `modern_http_test.exs` comprueba diagnósticos de arranque, dos réplicas, cotejo de cabeceras y el catálogo remoto. La sonda de documentación compila el `forward` real.

### 2026-11-25 — Acuse explícito para Eval OTLP (adopción ola 13)

- **Problema.** Un `{:ok, response}` de Req con HTTP 503 marcaba la exportación como despachada.
- **Decisión.** El callback del host devuelve `:ok` para confirmar el despacho o `{:error, reason}`. Un retorno sin acuse emite `:delivery_unconfirmed`. Una reserva durable se conserva.
- **Alternativas.** Interpretar un mapa de estado HTTP acoplaría el callback al transporte y dejaría ambiguos otros acuses. El host conoce su criterio de confirmación.
- **Impacto y migración.** Traducir la respuesta del transporte a un acuse explícito. El job y su reserva conservan su formato.
- **Evidencia.** `eval_online_test.exs` ejecuta la receta con HTTP 200 y 503 por loopback. `eval_online_durable_test.exs` comprueba `sending` ante un retorno sin acuse y ausencia de reenvío.

### 2026-11-25 — Acuses y proyecciones verificadas tras el QA de la ola 12

- **Problema.** Un fallo de contabilidad de Composition o Flow exponía un retorno anterior al esquema. Frame3 recuperaba valores sin aplicar `OutputLimit`. Dos propuestas rechazadas compartían recibo. Un texto de dominio podía saltarse los guards. El chat quedaba bloqueado cuando vencía el recibo aunque conservaba el terminal.
- **Decisión.** Reservar el valor sin comprobar al proyectar fallos. Reutilizar `OutputLimit` al recuperar. Ligar el recibo a la propuesta normalizada y a su resultado. Distinguir el rechazo interno por su origen. Aceptar el terminal raíz retenido del mismo emisor, conversación y solicitud para resolver el chat.
- **Alternativas.** Reejecutar hooks en recuperación arriesga repetir efectos del host. Una huella del aviso fija solo la salida proyectada. La historia del chat no aporta identidad de solicitud.
- **Impacto y migración.** Los registros publicados conservan su formato. Actualizar los hosts que copiaron el generador y pasar `finish_reason: :stop` en `skip` y `recover`. Un intento de reproducir un antiguo recibo de reconciliación sin el hash de la propuesta puede devolver `:operation_conflict`.
- **Evidencia.** Regresiones de esquema, demanda y Jobs en `tool_result_schema_test.exs`, `server_demand_test.exs`, `jobs_test.exs` y `durable_jobs_test.exs`. El arnés `gen-live` comprueba la vista generada en PostgreSQL privado.

### 2026-11-25 — Exportación de evaluaciones durables (QA ola 12)

- **Problema.** Reofertar un job confirmado tras reiniciar duplicaba telemetría y OTLP con el mismo ID.
- **Decisión.** Reservar el despacho en la fila de admisión y confirmarlo tras la emisión local. Conservar la reserva si se pierde el acuse.
- **Alternativas.** Una marca tras la emisión deja una ventana de duplicación. Deduplicar en el receptor exige un consumidor idempotente para cada señal.
- **Impacto y migración.** Reejecutar el DDL de Jobs para agregar `result_export`. La reserva permite un solo intento de despacho. El host confirma la aceptación en el Collector. Los jobs previos conservan sus datos.
- **Evidencia.** `eval_online_durable_test.exs` comprueba la actualización de filas existentes, dos reinicios, competencia de colas y el fallo del callback tras la reserva.

### 2026-11-25 — Tipos de segmentos y revisiones inline (QA ola 12)

- **Problema.** Doctor aceptaba columnas v3 incompatibles. El CAS inline rechazaba NUL escapado al convertir a `jsonb`.
- **Decisión.** Leer tipos en `pg_attribute` desde Doctor y la migración v3. Unificar la comparación de snapshots con el lector portable bajo bloqueo.
- **Alternativas.** Convertir columnas automáticamente requeriría decidir cómo conservar sus datos. La proyección SQL de cabeceras exige v2, mientras el CAS también admite tablas v1.
- **Impacto y migración.** Corregir los tipos incompatibles antes de habilitar segmentos. Los valores JSON y formatos publicados conservan su lectura.
- **Evidencia.** PostgreSQL 17.4 prueba tipos incorrectos con FK válida, NUL escapado, escritor rival y restauración de C7 publicado.

### 2026-11-25 — Persistir traspasos en C7

- **Problema.** Frame3 podía guardar un lote con efectos confirmados.
  Faltaba un cursor que identificara al sucesor. QA reprodujo diagnósticos
  de argumentos en la vista y una salida estructurada que aceptaba dos
  transferencias en su lote.
- **Decisión.** El CAS `handoff` liga catálogo, destino, argumentos
  autorizados y los resultados del lote. Guarda la vista portable y deja
  un cursor de petición en el sucesor. Comprueba el lote completo antes
  de priorizar la salida. Proyecta avisos fijos para errores de tools.
- **Alternativas.** Repetir el modelo de origen perdería la decisión
  confirmada. Un Frame nuevo duplicaría lectores y transiciones. El
  campo opcional, validado por Frame3, basta para conservar la frontera.
- **Impacto y migración.** Se leen los registros anteriores. Los lectores
  de un catálogo con C7 deben entender el nuevo campo. El mismo códec
  atiende a los modelos de origen y destino. La versión del host liga la
  semántica de callbacks y configuración opaca. Se conservan los rechazos
  donde falta una frontera durable.
  [Migración](../guides/migration.md#conversation-lifecycle).
- **Evidencia.** `continuation_handoff_test.exs` cubre catálogos, revisión,
  pérdidas del dueño y del acuse, encadenamiento y reconciliación.
  `postgres_segments_test.exs` cubre Jobs con aprobación del sucesor en
  PostgreSQL 17.4. `handoff_test.exs` reproduce los dos hallazgos de QA.

### 2026-11-25 — Ejecución aislada optativa (ola 13)

- **Problema.** Workspace ofrece almacenamiento. Las tools que evaluaban
  código mediante un callback ejecutaban en el host y carecían de un
  acuse consultable por ámbito.
- **Decisión.** Usar un backend pequeño con una operación por llamada. Las
  tools heredan aprobación, validación y retención. El adaptador Docker
  instala límites en el contenedor y el runner. El mismo ID liga los
  acuses de C7, Sandbox y, cuando se usa, Jobs.
- **Alternativas.** Evaluación en la BEAM deja el código en el dominio del
  host. Workspace y el almacenamiento de resultados carecen de una
  frontera de ejecución.
- **Impacto y migración.** API aditiva. La aplicación elige el adaptador y
  versiona sus políticas e identidad. Los intentos Frame 3 de ejecución y
  admisión añaden la marca `reconcile_only`. Se conserva el formato de
  registros publicados. La conciliación exitosa coteja el ID de operación.
- **Evidencia.** Pruebas de aprobación, retención, Jobs, ámbito y acuse
  perdido. Docker local verifica las restricciones y la limpieza. Las
  fixtures HTTP de Responses, Messages y Gemini 3 prueban capturas
  sin credenciales de proveedor.

### 2026-11-25 — Evaluación de terminales de producción

- **Problema.** `Eval.run/3` vuelve a ejecutar el objetivo. Un evaluador en `after_run` ocupa el plazo de observación del terminal.
- **Decisión.** Admitir el acuse del host en una cola acotada por ámbito y versión. El worker coteja el cierre de C7, evalúa evidencia proyectada y emite un resultado sin texto.
- **Alternativas.** Un hook del loop observa intentos antes del acuse de Server y Session. Un cast por terminal acumula mensajes si se detiene el dueño. Una plaza ETS y una clave atómicas limitan la admisión.
- **Impacto y migración.** Integración optativa. El host ofrece resultados de su ruta de confirmación. La autorización de texto se da por oferta. Con Jobs, la caducidad de admisión forma parte de la configuración versionada.
- **Evidencia.** `eval_online_test.exs` prueba los cuatro orígenes, saturación, presupuesto y exportación OTLP/HTTP por loopback. `eval_online_durable_test.exs` prueba recuperación sin otro intento de juez sobre PostgreSQL 17.4. La receta se ejecuta desde el Markdown.

### 2026-11-25 — Traspaso solicitado por el modelo

- **Problema.** La delegación entrega el resultado al agente padre. Un
  traspaso de Session solo podía iniciarlo el host. El modelo de entrada
  no podía elegir qué especialista respondería directamente.
- **Decisión.** Declarar destinos del host y publicar tools de transferencia
  sujetas a permisos y guardrails. Aplicar una sola transferencia al cerrar
  el lote, con un historial portable y un único ledger, plazo e identidad
  de run. Mantener las firmas de cada fase en la historia del host.
- **Alternativas.** El SDK de OpenAI también publica una tool por destino.
  Admite esquemas y callbacks propios, y por defecto entrega el historial
  previo al especialista salvo filtrado del host. ExAgent fija el esquema y
  proyecta el contexto en el núcleo, porque el cambio de proveedor y los
  adjuntos requieren un límite y una autorización comunes. La tool generada
  usa la misma admisión que las tools del host. [OpenAI Agents SDK](https://openai.github.io/openai-agents-python/handoffs/)
- **Alternativas.** Google ADK permite `transfer_to_agent` según la
  jerarquía y desde las acciones de una tool. ExAgent exige una arista
  declarada para que los permisos puedan nombrar cada destino y para que
  el resultado del lote preceda a la transferencia. En Session se aplica
  también la política del actor. [Google ADK](https://adk.dev/agents/custom-agents/#llm-delegation-and-agent-transfer) ·
  [Acciones de tools](https://adk.dev/tools-custom/#controlling-agent-flow)
- **Impacto y migración.** Opción aditiva, eventos y campo terminal
  `handoff_target`. C7 requiere una transición persistida ligada a destino,
  argumentos autorizados y resultados confirmados. En esta ola devolvía
  `{:unsupported, :continuation_handoff}`. Se conservaron los formatos
  publicados. Detalle en la [migración](../guides/migration.md#conversation-lifecycle).
- **Evidencia.** `handoff_test.exs` cubre decisiones, efectos inciertos,
  límites, imágenes, stock ReqLLM por HTTP local y superficies públicas.
  Ejemplo offline `examples/model_handoff.exs`.

### 2026-11-25 — Segmentos optativos en el Store PostgreSQL

- **Problema.** La sonda de 42.000 transiciones llegó a 1.341 MB físicos y 1.502 MB de WAL para unos 68 MB de JSON C7 vivo.
- **Decisión.** Reutilizar segmentos de bytes inmutables dentro de la clave física. Confirmar referencias, recibo y revisión bajo el CAS existente. Reconstruir el JSON antes de los validadores de snapshots y C7.
- **Alternativas.** La compresión LZ4 reduce la reescritura, con una ganancia menor en la sonda. Llevar el ledger y los recibos a otro reducer de SQL duplicaría su validación y control de replay.
- **Impacto y migración.** Aplicar DDL v3 y activar `segments: true` por tabla, incluidos sus workers de Jobs. El lector admite registros inline de 2.x y de las candidatas. La reversión del DDL requiere retirar los documentos segmentados.
- **Evidencia.** La [sonda PostgreSQL](../guides/observability.md#postgresql-load-measurements) mide tamaño, WAL y p95. `postgres_segments_test.exs` verifica C7 y snapshots con PostgreSQL, incluido un acuse perdido tras confirmar el Job.

### 2026-11-25 — Perfil HTTP sin sesión de MCP (ola 12)

- **Problema.** La ruta MCP con sesión exige afinidad de réplica. Una llamada que llega a un dueño distinto recibe 404.
- **Decisión.** Añadir la revisión de julio en una ruta explícita. El cliente comprueba la revisión con `server/discover`. Cada POST autentica al actor y verifica la revisión y las cabeceras de enrutamiento. Publicar resultados completos con TTL cero en las respuestas cacheables.
- **Alternativas.** Compartir sesiones mantiene un protocolo con dueño y exige replicar su estado de aprobación. Un cambio automático de revisión tras discovery rompe la identidad que C7 liga al efecto.
- **Impacto y migración.** Los consumidores activan `protocol_version: "2026-07-28"` en el cliente y el Plug. Las aprobaciones pendientes usan su perfil y principal originales. La ruta de julio admite tools síncronas. Tasks exige un identificador recuperable antes de la admisión y cancelación confirmada.
- **Evidencia.** `modern_http_test.exs` cubre autenticación, dos réplicas, errores de protocolo y cabeceras. `continuation_binding_test.exs` verifica el rechazo al cambiar versión o principal y la pérdida de acuse. La sonda local usa TypeScript SDK 2.4.0 en ambas direcciones. [Especificación](https://modelcontextprotocol.io/specification/2026-07-28) · [SDK](https://github.com/modelcontextprotocol/typescript-sdk/releases/tag/v2.4.0)

### 2026-11-25 — Entrega por demanda y recuperación del chat

- **Problema.** Un lector PubSub detenido acumuló 4.101 mensajes con 4.096 deltas, aunque el buffer retenía ocho eventos.
- **Decisión.** Gestionar los avisos y los lotes en el dueño del cursor. Recuperar un hueco con historial, borrador raíz, bandeja y recibo.
- **Alternativas.** Acotar solo el buffer deja intacto el buzón del lector. Coalescer después de recibir del bus desplaza la cola. Cambiar el behaviour PubSub afecta a consumidores por topic, Session, Jobs y datos transitorios.
- **Impacto y migración.** El chat generado usa `attach/3` y `events_since/3`. Los hosts que ya lo generaron migran su `ChatLive.Show`. La adjunción sin demanda y las integraciones de PubSub conservan su contrato. Los formatos persistidos se leen tal cual.
- **Evidencia.** `server_demand_test.exs` somete un lector a la misma ráfaga con un aviso pendiente. El arnés `gen-live` comprueba borrador activo, terminal, aviso de Jobs y consulta del recibo después de caducar el cursor.

### 2026-11-25 — Admisión de terminales de modelo (ola 12)

- **Problema.** Un terminal `:cancelled` con una tool ejecutaba el callback. Un `nil` también podía cerrar el run con éxito. ReqLLM stock puede sintetizar `:stop` al recibir `[DONE]` sin finish.
- **Decisión.** Aplicar una lista de éxito común. Comprobar el finish de los chunks públicos en SSE y el estado público de Responses y Gemini. Contabilizar el uso disponible aun cuando la proyección del parcial falle.
- **Alternativas.** Ampliar la lista de rechazos dejaría pasar valores nuevos. Inferir a partir de texto o tools convertiría un parcial en autorización.
- **Impacto y migración.** Declarar el finish en modelos, guiones y evidencias nuevas de C7. Grabar de nuevo los cassettes sin terminal. Snapshots y C7 conservan el lector de `nil` histórico. Una respuesta incompleta deja el intent C7 sin confirmación.
- **Evidencia.** Matriz offline en `model_terminal_contract_test.exs`, fixtures ReqLLM HTTP y SSE, `continuation_model_recovery_test.exs` y restauraciones publicadas 2.3. Verificación de ReqLLM mediante [fuente publicada 1.31](https://hex.pm/packages/req_llm/1.31.0/files/lib/req_llm/stream_response.ex).

### 2026-11-25 — Validación del retorno de herramientas

- **Problema.** El loop aceptaba retornos que el servidor MCP rechazaba con `-32603` por el mismo `result_schema`.
- **Decisión.** JSV comprueba el valor tras los hooks. El runtime proyecta referencias después de validar. El rechazo deja un aviso fijo y un resultado `:tool_error` confirmado.
- **Alternativas.** Validar la vista previa rechaza referencias válidas. Marcar el efecto como desconocido pierde un acuse que ya existe.
- **Impacto y migración.** Ajustar tools y hooks a su esquema, leer `isError` en MCP y ligar las nuevas aprobaciones C7 al esquema. Las definiciones anteriores restauran con su huella original. Jobs valida el trabajo, y la tool de admisión devuelve su recibo.
- **Evidencia.** Regresiones de run, stream, Server, delegación, Jobs, MCP, deferrals, imágenes y Frame3/10/11, con pérdida del dueño tras confirmar el efecto.

### 2026-11-25 — Privacidad de informes Eval en la CLI

- **Problema.** Un baseline de `mix exagent.eval --save` podía guardar citas y razones que los redactores de cassette de la suite no filtraban.
- **Decisión.** Omitir extractos y razones al guardar o imprimir JSON. Mostrar diagnósticos portables en texto y habilitar los detalles con `--include-content`.
- **Alternativas.** Una opción de privacidad por suite obliga a recordar la protección en cada pipeline. Los redactores de cassette operan en la respuesta grabada y el informe puede incluir motivos creados por evaluadores del host.
- **Impacto y migración.** Añadir `--include-content` a los comandos que consumen extractos o razones. El lector admite ambos informes en v1/v2. Regenerar los archivos previos para aplicarles la política.
- **Evidencia.** `eval_fixture_test.exs` verifica una cassette redactada, los reportes por defecto, el opt-in y la lectura del baseline en replay.

### 2026-11-25 — Diagnóstico de uso calificado en la construcción de respuestas

- **Problema.** Un mapa abreviado de `Usage.accounting` solo daba `expected nil or valid usage`.
- **Decisión.** Una validación compartida identifica el primer campo inválido o ausente usando la ruta y la expectativa. Los valores de entrada quedan fuera de la excepción.
- **Alternativas.** Una segunda validación en el constructor duplicaría las reglas del ledger. Completar el mapa con defaults ocultaría la evidencia que falta.
- **Impacto y migración.** Los manejadores que comparaban el texto anterior pueden capturar `ArgumentError` por clase. El ledger usa `:invalid_model_usage` y el historial admite la misma representación.
- **Evidencia.** `custom_usage_contract_test.exs` comprueba contadores, campos requeridos, disponibilidad y coste. La guía ejecuta un mapa v1 con subtotal.

### 2026-11-25 — Identidad de tools y lecturas del dashboard

- **Problema.** Un stream rechazado filtraba texto en el nombre de una tool y los pendientes mostraban IDs del proveedor. La sesión firmada incluía argumentos del redactor. La revisión reprodujo además acceso revocado, cursores cruzados, ocho segundos para un refresco, una salida prematura de ExUnit tratada como éxito y pérdida de procedencia de tokens.
- **Decisión.** Proyectar `tool` en origen y derivar `call_ref` del run y de la llamada. La LiveView resuelve una configuración nombrada en el servidor, revalida el namespace en cada lectura y vincula el cursor a su Store y namespace. Un plazo compartido limita el refresco. La vista de uso etiqueta las fuentes y el gate exige un recibo de Mix.
- **Alternativas.** Filtrar en el dashboard deja expuestos otros consumidores y el salto de nodo. El hash de un ID sin ámbito correlacionaría llamadas de distintos runs. Cambiar el ID del proveedor en los mensajes exigiría migrar la identidad usada por el proveedor, C7 y la evidencia persistida.
- **Impacto y migración.** Las observaciones exponen `tool` y `call_ref` según el tipo. Los eventos antiguos pierden sus campos ambiguos al exportarse. Los procedimientos de aprobación conservan sus objetos y registros. Los hosts pasan `config: :nombre` desde el router y mantienen los callbacks en `:exagent_dashboard, :pages`.
- **Evidencia.** Regresiones offline de exportación, telemetría, OTel, restauración de 2.3, sesión firmada, revocación, cambio de Store, una muestra con 501 dueños y salida prematura de Mix. La prueba distribuida usa dos nodos locales.

### 2026-11-25 — Dashboard frente a los contratos de la candidata 3.0

- **Problema.** Un redactor configurado para el dashboard podía mostrar candidatos de un run a través de `Runtime.info/2`. La exploración de conversaciones solo cubría a los dueños activos y el chequeo local omitía el paquete hermano.
- **Decisión.** Consultar eventos con `content: false` y mantener los argumentos de pendientes bajo la política opt-in del host. Mostrar acuses inciertos y estados de reconciliación, conservar la contabilidad cualificada y leer conversaciones guardadas por cabeceras paginadas en un ámbito configurado expresamente.
- **Alternativas.** Redactar tras recibir eventos permite que el contenido cruce el nodo. Cargar snapshots para mostrar sus atributos incluye historiales y sube el coste por fila.
- **Impacto y migración.** El ajuste de `:content` afecta a los argumentos de pendientes. Los hosts habilitan el inventario guardado con `:conversations` y preparan sus dependencias para la etapa del dashboard en `bin/check`.
- **Evidencia.** Las pruebas LiveView cubren un candidato rechazado con redactor activo, avisos de Jobs con admisión idempotente, errores de lectura, cabeceras de ETS por cursor y un efecto cuyo acuse se pierde antes de la reconciliación.

### 2026-11-25 — Diagnóstico de opciones para cabeceras y migración 2.3

- **Problema.** El ensayo de una app 2.3 devolvió `:invalid_scan` al pasar `[limit: 10]` a `Store.list_agent_headers/2`. Con el mapa correcto, PostgreSQL v1 falló por la columna derivada. El ensayo también encontró cambios de autorización y telemetría y un ejecutable stdio sin resolver.
- **Decisión.** Conservar el mapa de consulta que usa el Store y devolver `{:error, {:invalid_scan, :expected_map}}` para otros tipos en la lectura de cabeceras. La guía muestra el cambio de política C7, el handler de uso, la consulta antes y después del DDL y la resolución del ejecutable.
- **Alternativas.** Aceptar también keywords en las cabeceras introduciría otro formato para la misma consulta que `Store.scan_records/2`. Un mensaje solo en la guía deja sin diagnóstico al llamante.
- **Impacto y migración.** Usar `%{limit: n, after: cursor}` y reconocer el nuevo detalle del error si se consumía `:invalid_scan` con otro tipo. Las opciones de mapa y los cursores conservan sus errores. El DDL v2 mantiene los registros existentes.
- **Evidencia.** El ensayo obtuvo 9/9 en 2.3 y en la candidata migrada y restauró registros publicados. La sonda ejecuta los ejemplos de autorización y métricas. Las pruebas locales ejecutan la consulta y el DDL en PostgreSQL 17.4 y el ejemplo de lanzamiento stdio.

### 2026-11-25 — Privacidad de la salida proyectada y procedencia de citas

- **Problema.** El dump de un embed omitía su encoder y podía publicar campos privados. Un encoder expansivo rebasaba el límite del terminal. Una cita inválida cambiaba un terminal facturado en un error recuperable. Responses podía anclar una cita a otra ocurrencia del enlace, y la reescritura de cassette heredaba rangos y extractos.
- **Decisión.** Compartir la proyección de eventos e historial visible, respetar los encoders anidados y acotar el JSON del encoder o del dump antes de materializar el valor publicado. Descartar citas inválidas en la frontera de Model antes de grabar. Mantener las referencias de Responses sin rangos de respuesta. Registrar la vía efectiva en `Result.output_mode` y conservar rangos de respuesta solo en texto idéntico finalizado como `:text`. Dar al redactor de cassette referencias con extractos y rangos limpios, y aceptar los que suministre para la respuesta depurada.
- **Alternativas.** Volcar todo el esquema antes de examinar sus embeds pierde el contrato de cada encoder. Buscar un enlace coincidente en el texto concatenado no identifica la parte anotada. Comparar numéricamente rangos devueltos por un redactor no prueba su procedencia.
- **Impacto y migración.** Las vistas con un JSON demasiado grande muestran un terminal con error de serialización o una fila oculta. Declarar encoders para los campos públicos y presentar citas de Responses como referencias, sin resaltado. Los redactores pueden asignar sus propios campos seguros. Regrabar los cassettes previos si guardaron contenido heredado. El formato de historial, snapshots y C7 conserva su lector.
- **Evidencia.** `structured_output_projection_test.exs`, `citation_test.exs` y `req_llm_citations_test.exs` cubren el delta offline. Las restauraciones publicadas y R1.2 se verifican en sus regresiones. La asignación de memoria de callbacks de host depende de su propia implementación, y la cualificación de citas con proveedores queda pendiente.

### 2026-11-25 — Citas tipadas para respuestas de modelos

- **Problema.** Los consumidores necesitaban inspeccionar metadata del proveedor y podían aplicar al resultado aceptado un rango del texto anterior.
- **Decisión.** Proyectar los canales públicos de ReqLLM stock a `Message.Citation` con referencias y rangos acotados. Verificar el enlace de Responses o el segmento de Gemini antes de anclarlo. Conservar el rango de fuente cuando cambia el texto visible. La evidencia de R1.2 y el registro C7 se validan en sus fronteras actuales.
- **Alternativas.** Una parte nueva cambiaría los codecs de roles y la reproducción de herramientas. Copiar mensajes completos del proveedor multiplicaría adjuntos, datos privados y formatos persistidos.
- **Impacto y migración.** Leer las citas del modelo en `Message.Response` y las del valor aceptado con `Result.citations/1`. El campo JSON opcional admite historiales anteriores sin migración de Store. `Event.strip_content/1` elimina identificadores, títulos, extractos y rangos del payload exportado.
- **Evidencia.** Fixtures HTTP y SSE de Responses, Gemini y la pérdida de citas en Anthropic Messages stock 1.31. Pruebas de rangos UTF-8, reescrituras, redacción, snapshots, C7 sin repetición de efectos y PDF e imágenes sin copias adicionales. La cualificación real queda pendiente por perfil.

### 2026-11-25 — Cabeceras, poda de resultados y retención de notas en PostgreSQL

- **Problema.** La página sin namespace descartaba las cabeceras de todos los ámbitos dentro del prefijo reservado. La poda de resultados podía escanear la tabla completa en ambos lados del borrado. Una nota de 128 bytes retenía el JSON completo de su ámbito.
- **Decisión.** Acotar las dos porciones del índice de cabeceras con colación C y fusionarlas. Calcular la cuota por ámbito y borrar las víctimas por sus claves primarias. Decodificar cada cadena de memoria en almacenamiento propio.
- **Alternativas.** La condición de exclusión aplicada después del recorrido del índice mantiene el coste proporcional a los ámbitos ajenos. Añadir el ámbito al lado de borrado del join conservó los dos escaneos en la sonda. Copiar únicamente en el comando `view` dejaba el problema en `Memory.files/2`.
- **Impacto y migración.** Se reutilizan las tablas e índices actuales y se conservan los cursores, cuotas, acuses y formatos persistidos.
- **Evidencia.** Tres regresiones de PostgreSQL real acotan bloques tocados y bytes referenciados. La sonda carga Conversations con C7 y admisión idempotente, Jobs con Oban, ResultStore, Memory y 40.065 cabeceras. [Medidas antes y después](../guides/observability.md#postgresql-load-measurements).

### 2026-11-25 — Doctor y despliegue de conversaciones y Jobs en Phoenix

- **Problema.** El ensayo Phoenix con PostgreSQL obtuvo un falso negativo de Repo en una VM fría y un falso positivo de Store sobre la tabla v1. Un Job admitido con una tabla de chat personalizada devolvió un error genérico. Los chats C7 faltaban del listado de snapshots y la entrega a un dueño desalojado quedaba pendiente.
- **Decisión.** Cargar las rutas compiladas y comprobar los campos v2 con una lectura sin filas en el Repo activo. Mantener una tabla C7 fija por Repo para Jobs y nombrarla en el error de tabla ausente. Documentar el inventario de chats del host y la reactivación explícita de un destino existente.
- **Alternativas.** Un selector de tabla tendría que ligar la misma elección al alta, al worker y a todas las lecturas de recuperación para evitar que diverjan. Unir cabeceras y sobres exigiría una proyección distinta y mezclaría chats con otros runs. Reactivar en el lookup de avisos trasladaría al worker la política de ciclo de vida del host.
- **Impacto y migración.** Doctor exige poder leer la proyección v2 para confirmar `--check-store`. Aplicar la migración en cada tabla que se verifique. Ante `:missing_exagent_snapshots_table`, migrar el Repo de Oban y usar `Durable.wake/2` con el ID admitido. El host conserva sus propios cursores e identidad de chat. Los registros y recibos conservan su formato.
- **Evidencia.** `exagent_doctor_test.exs` verifica la CLI compilada y el cambio de v1 a v2. `durable_jobs_test.exs` admite un Job con tabla de chat propia, instala la tabla C7 y entrega una sola vez. PostgreSQL 17.4 privado.

### 2026-11-25 — Ventana de admisión y correlación de turnos en cola

- **Problema.** Una caducidad a diez años agotaba un slot. Una clave vencida en una consulta podía admitirse tras un retroceso del reloj. Los eventos del turno en cola perdían su run reservado y la admisión C7 fallaba con el identificador de una tabla ETS supervisada.
- **Decisión.** Aplicar a las altas el máximo de `new_admission_key/1` más un día, medido con el reloj de admisión. Confirmar conjuntamente la marca de reloj y la poda antes de responder que una clave venció. Mostrar el run reservado en los eventos de cola y resolver el propietario de ETS como en `transition/4`.
- **Alternativas.** Un límite por cantidad sigue permitiendo retener un slot durante años. Confiar en el prefijo de la clave para ampliar la ventana permitiría que un cliente se hiciera pasar por Jobs. Guardar la marca solo al admitir dejaba sin persistir vencimientos observados.
- **Impacto y migración.** Generar claves nuevas con `Server.new_admission_key/1` o la función de Jobs, y manejar `:idempotency_expiry_out_of_range` al construirlas manualmente. Los recibos guardados restauran con su formato anterior, y los consumidores pueden correlacionar turnos en cola por el run del recibo. La plantilla valida la caducidad antes de restaurar una clave desde la URL.
- **Evidencia.** Regresiones de Server y PostgreSQL 17.4 privado con carreras de admisión, reinicio del propietario y poda confirmada. El chat generado vuelve a consultar el recibo desde la URL. Los avisos restaurados pasan por los encoders stock de Anthropic, Gemini, OpenAI Responses y OpenRouter con respuestas offline.

### 2026-11-25 — Salida Ecto en eventos y diagnóstico del códec de Server

- **Problema.** `chat/3` devolvía el struct aceptado. Sin encoder propio, el terminal solo publicaba un fallo de serialización. Un `:model_codec` incompleto producía un diagnóstico genérico.
- **Decisión.** Usar `OutputSchema.Adapter.dump/1` para la salida aceptada, como en el historial. Acotar los bytes del nuevo JSON antes de materializarlo. Nombrar la clave del códec ausente con un mensaje fijo de `ArgumentError`.
- **Alternativas.** Pedir un encoder por aplicación duplicaría la política de proyección del historial. Generalizar el error del Writer a una tupla afectaría las APIs directas y Jobs.
- **Impacto y migración.** Leer el objeto de `payload.output` en `:run_finished`. La redacción de eventos sigue limpiando ese campo. Si se parseaba el texto del error de arranque, reconocer el nuevo mensaje o manejar la excepción por su clase. Se conserva el sobre v2 y el formato de C7.
- **Evidencia.** `server_history_page_test.exs` contrasta el struct, la página y JSON en ambas vías de exportación. `event_test.exs` cubre el límite. `continuation_server_test.exs` verifica los dos diagnósticos. El harness ejecuta las guías y `examples/supervised_approval.exs` offline.

### 2026-11-25 — Cierre del stream sin informe de la petición

- **Problema.** En ReqLLM 1.31 stock, el informe OTP provocado por la muerte con `:killed` del productor enlazado contiene credenciales y mensajes. Ocurre incluso antes de tener el StreamResponse.
- **Decisión.** Al agotar la gracia del productor, el guardian suspende su ejecución y localiza el StreamServer enlazado mediante su llamada inicial de OTP. Lo detiene con `:shutdown` y espera su salida antes de matar el productor. Si el StreamServer supera su propia gracia, el kill directo evita su callback de error y termina el transporte enlazado.
- **Alternativas.** Un filtro de Logger dependería de la configuración del host. El cierre vía StreamResponse necesita que la apertura haya terminado. El cambio de orden cubre también la apertura con ReqLLM stock.
- **Impacto y migración.** El cierre forzado puede consumir una gracia adicional de 100 ms. Las aplicaciones conservan su configuración de Logger. Los fallos internos del backend y el logging explícito tienen sus propias rutas.
- **Evidencia.** `req_llm_stream_test.exs` comprueba los marcadores sintéticos, los DOWN y la liberación del socket en timeout, caída del dueño antes y durante registro y StreamServer suspendido.

### 2026-11-25 — Procedencia de la vista aceptada y confirmación de snapshots

- **Problema.** La validación implícita de esquema dejaba visible el candidato. El retry de un snapshot fallido confirmaba la historia sin publicar el valor validado, y una definición sin validador podía revelar candidatos de una definición anterior.
- **Decisión.** Proteger toda salida estructurada. Registrar el booleano opcional `output_guarded` en snapshots v4, también en el Writer de Server. Restaurar con protección si la procedencia es protegida o desconocida. Si un retry confirma el snapshot, publicar el resultado ya validado del `CheckpointError` e invalidar cursores si se actualiza una fila.
- **Alternativas.** Cambiar la historia canónica alteraría futuras peticiones. Persistir los valores validados extendería su retención. Repetir la validación al restaurar ejecutaría callbacks del host.
- **Impacto y migración.** Los snapshots anteriores y los registros publicados se leen con el mismo codec. Las páginas ocultan el historial de respuesta sin política registrada. Los clientes recargan el último tramo con `:cursor_expired` y sus chats manejan `:server_request_cancelled` solo para la raíz.
- **Evidencia.** Pruebas de salida prompted y tool, persistencia ETS/C7, retry del snapshot exacto y cancelación en el LiveView generado.

### 2026-11-25 — Borrado privado y rangos de cabeceras en PostgreSQL

- **Problema.** El DELETE de un snapshot con un NUL escapado falla al convertirlo a JSONB y el error SQL incluye contenido. Una página sin ámbito recorría claves reservadas de todas las conversaciones.
- **Decisión.** Borrar por texto exacto validado bajo bloqueo mediante consulta privada. Usar dos rangos de índice con colación C y límite por rama en una consulta para la página sin ámbito.
- **Alternativas.** Ocultar la consulta sin cambiar el predicado conservaría el fallo con el NUL. Filtrar después del seek conservaría el recorrido de claves reservadas.
- **Impacto y migración.** La migración v2 existente basta. Un alta concurrente no se borra con la validación de una lectura vacía.
- **Evidencia.** PostgreSQL 17.4 con observador SQL, prueba de registro concurrente y `EXPLAIN (ANALYZE, BUFFERS)` sobre 12.000 claves reservadas.

### 2026-11-25 — Timeouts sin evidencia de uso en guiones

- **Problema.** `usage: :unknown` fabricaba un parcial vacío en un timeout temprano. Fallback trataba ese error de forma distinta al timeout de transporte de ReqLLM.
- **Decisión.** Emitir el evento de uso desconocido en streaming y conservar un terminal sin parcial cuando el error carece de evidencia. Un parcial explícito o un contador disponible se conserva.
- **Impacto y migración.** Un guion que requiera un parcial vacío puede declararlo en `RequestError.partial_response`.
- **Evidencia.** `test_model_stream_test.exs` verifica el error buffered, el salto a la reserva, un contador medido en cero y un parcial explícito.

### 2026-11-25 — Valor aceptado en la vista pública del Server

- **Problema.** Un validador devolvía un texto distinto y el chat mostraba los deltas y la respuesta original. Una función de salida podía rechazar una respuesta que también contenía texto.
- **Decisión.** El Server aplica la misma política de presentación a validadores, funciones y guardrails de salida. Toda rama espera al éxito. La página y el chat usan el resultado confirmado por el dueño.
- **Alternativas.** Cambiar los mensajes alteraría el contexto del siguiente turno y los registros C7. Reejecutar un callback al restaurar podría repetir un efecto o producir otro valor.
- **Impacto y migración.** Las vistas existentes deben respetar `output_guarded?` tanto al recibir eventos como al reconstruir el borrador. Los asistentes históricos sin evidencia de aceptación quedan ocultos en esas vistas. El host puede conservar el valor aceptado para una transcripción permanente.
- **Evidencia.** Participante Session, reintentos y restauración en `server_history_page_test.exs` y `output_function_test.exs`. El chat generado contrasta dos lectores con los deltas brutos y con el HTML tras reconectar, con y sin autenticación.

### 2026-11-25 — Privacidad SQL y procedencia de las notas de memoria

- **Problema.** Ecto entregaba parámetros y resultados con el árbol de notas a los observadores de consultas. Una nota editable llegaba como `Part.System` al siguiente turno aunque el host solo hubiese habilitado memoria.
- **Decisión.** Desactivar ambos canales de consulta de Ecto para los datos de memoria. Por defecto la capability aporta la tool y `view` entrega una `Part.ToolReturn` sujeta a los permisos y límites del run. La precarga requiere `true` o una lista de opciones explícita.
- **Alternativas.** Escapar el texto, etiquetarlo o truncarlo conserva el rol de sistema. Un nuevo tipo de parte exigiría adaptar los proveedores y el codec. La lectura ordinaria ya conserva la procedencia.
- **Impacto y migración.** Un agente puede necesitar otra petición al modelo. Fijar la política anterior en la versión del host que restaura C7 y adoptar el cambio con otra versión. La política de instrucciones pertenece a esa definición. La huella de la tool y los registros publicados siguen siendo válidos. Medir operaciones mediante el evento de Memory.
- **Evidencia.** `memory_postgres_test.exs` observa el log y los eventos de un Repo real durante lecturas y escrituras. `memory_capability_test.exs` verifica roles y contadores en sync, stream y Frame3/10/11, y reanuda una aprobación capturada con el default anterior. `published_continuation_restore_test.exs` ejercita los registros 2.3.

### 2026-11-25 — Fallos de streaming reproducibles en el modelo de prueba

- **Problema.** El consumidor podía simular respuestas completas, pero carecía de
  control sobre el punto donde fallaba un stream o se interrumpía una tool.
- **Decisión.** Una entrada de `script` reúne eventos normalizados y un terminal
  explícito. Las previas se entregan bajo demanda. Solo la respuesta final
  autoriza el despacho de tools. El error conserva el estado vivo para el retry.
- **Alternativas.** Grabar fallos requería versionar el cassette. Reconstruir
  llamadas desde fragmentos duplicaría el trabajo del adaptador de producción.
- **Impacto y migración.** API aditiva. Los scripts existentes conservan su formato.
- **Evidencia.** Pruebas offline de fallback, parciales, contabilidad, steering,
  aborto de Server y limpieza del borrador en el LiveView generado.

### 2026-11-25 — Retención del historial y cierre del ledger delegado

- **Problema.** Un progreso terminal bloqueado conservaba una transformación de hook rechazada. Un recibo pequeño podía fijar un búfer de varios MiB, y los hijos cerrados conservaban cursores, IDs abiertos o callbacks hasta el cierre de la raíz.
- **Decisión.** Comprobar el candidato y la reserva de tools antes de actualizar el índice de historial. Desacoplar las porciones al recibir o restaurar uso. Compartir la liquidación entre el fin de petición y el cierre de su nodo, conservando los precios de cada ancestro y la cobertura parcial.
- **Alternativas.** Recalcular todo el ledger al cerrar un hijo recorrería operaciones ajenas. Descartar sus recibos impediría exportar el uso de una petición interrumpida.
- **Impacto y migración.** Corrección interna. El consumidor conserva el mismo formato C7 y puede leer el uso conocido del hijo tras su muerte.
- **Evidencia.** `run_retention_lifecycle_test.exs` mide bytes referenciados tras GC y contrasta el uso con el fold de la exportación. `incremental_totals_test.exs` verifica los precios históricos y seis fixtures publicados.

### 2026-11-25 — Procedencia del aviso terminal de Jobs

- **Problema.** Un resultado con texto arbitrario se insertaba en el historial como `Part.User`. Las etiquetas escapadas impedían distinguir con certeza una intervención de usuario de un aviso anterior.
- **Decisión.** Conservar solo el ID, el nombre y el estado observado en `Part.JobNotice`. Para conocer el resultado, el modelo invoca `job_status` o `wait_job` del ámbito de origen. Esto permite aplicar permisos de lectura y la política de retención al consultar. ReqLLM representa el aviso como entrada de turno con el nombre `exagent_host` y una descripción fija que identifica al host incluso si el perfil omite el nombre.
- **Alternativas.** Incluir un extracto seguiría transfiriendo contenido sin pasar por la tool. Un retorno de tool espontáneo carecería de llamada correlacionada. Usar instrucciones de sistema elevaría los nombres libres de los Jobs a contexto privilegiado.
- **Impacto y migración.** El codec añade el discriminador `job_notice_v1`. Los lectores existentes se actualizan antes de escribir nuevas entradas. Los textos 2.x conservan su autoría registrada. El evento `run_started` lleva metadatos tipados en `prompt` y la página `:chat` proyecta el aviso como actividad. La reserva durable, su acuse y la reconciliación siguen ligados a la misma fila.
- **Evidencia.** Jobs volátiles y PostgreSQL, entrega repetida e incierta, ida y vuelta del historial, restauración C7 y chat Phoenix generado. La compatibilidad ante endpoints reales queda fuera de la prueba offline.

### 2026-11-25 — Acuses explícitos durante la parada y en las respuestas MCP

- **Problema.** Una parada elegida por el host con `{:shutdown, :idle}` repetía una tool del chat activo. Un fragmento stdio aparecía en el informe OTP y respuestas malformadas confirmaban efectos.
- **Decisión.** Fijar el PID antes del despacho, reconocer expresamente las llamadas sin leer y conservar la incertidumbre del turno activo con cualquier motivo de parada. Ambos transportes validan las respuestas y ocultan el diagnóstico privado. Los 5xx desconocidos y el código directo `-32004` dejan el efecto reconciliable.
- **Alternativas.** El motivo de salida también lo elige el caller. Una lista cerrada de errores de intermediario interpreta códigos nuevos como rechazo. Ninguno constituye evidencia de no ejecución.
- **Impacto y migración.** Conservar el ID de entrega al reconectar la vista y reenviar solo tras comprobar el resultado. Regenerar o adaptar el chat existente. Las revisiones persistidas y huellas MCP conservan su formato.
- **Evidencia.** Tests de parada con contador de efectos y buzón suspendido, pares BEAM con partición, caída con frame fragmentado, C7 con ambas vías MCP y remonte de la LiveView generada.

### 2026-11-25 — Recibo de admisión de un turno

- **Problema.** Tras perder el acuse, repetir un chat con el mismo `request_id` abría un segundo run.
- **Decisión.** La clave del cliente incluye una caducidad inmutable. Por conversación se reserva atómicamente su huella y un único `run_id`. El Server comprueba la reserva antes del despacho y al desencolar utiliza el mismo ID. Bajo C7, una fila separada de la misma tabla permite admitir avisos durante una ejecución sin cambiar la revisión de su writer.
- **Alternativas.** Hacer único `request_id` cambiaría un contrato de correlación existente. Borrar por antigüedad una clave arbitraria permitiría repetirla. El vencimiento absoluto y una marca de reloj persistida permiten reclamar espacio sin perder la exclusión.
- **Impacto y migración.** API optativa. Fuera de C7 la garantía dura la vida del proceso. Los avisos Jobs con identidad temporal usan la clave por defecto. Se conserva el formato C7 de 2.x. Un alta confirmada cuyo worker no llegó a ejecutar requiere conciliación.
- **Evidencia.** `server_admission_test.exs` cubre concurrencia, acuse perdido del Store y del Server, clave caducada, ámbito, límite y reinicio con ETS y PostgreSQL. Jobs y Conversations prueban el mismo contrato en sus puntos de entrada.

### 2026-11-25 — Páginas de metadatos de conversación

- **Problema.** Abrir el inventario exigía transferir y decodificar todos los historiales del ámbito, incluso sus imágenes.
- **Decisión.** Callback opcional para cabeceras con avance por clave física. Scope valida orden, límite y cursor, y devuelve IDs lógicos. El índice del propietario ETS y la columna generada SQL se actualizan al escribir. Los registros C7 se excluyen.
- **Alternativas.** Un límite aplicado después de la lectura no reduce la transferencia. Una fecha como cursor puede saltar una conversación actualizada entre dos páginas. El inventario completo conserva la verificación de integridad.
- **Impacto y migración.** Aplicar la migración SQL v2 bajo bloqueo. Conserva los bytes y la fecha de las filas existentes. El timestamp indica la actualización del Store. Los stores sin la lectura opcional devuelven un error de capacidad.
- **Evidencia.** `store/headers_test.exs` contrasta ámbitos y mutaciones en ETS y PostgreSQL, migra filas anteriores y mide memoria y campos SQL con imágenes. [Medidas y límites](../guides/durability-and-approvals.md#browse-conversation-headers).

### 2026-11-25 — Validación y privacidad de contratos públicos

- **Problema.** Una etiqueta de uso, un inventario ajeno y un ID compuesto llegaron íntegros a observadores. Un historial manual completó un turno que el Server no podía guardar. Una lectura SQL bloqueada excedió una espera de 10 ms.
- **Decisión.** Proyectar el uso y los IDs al exportar, cerrar las etiquetas de operación y omitir respuestas malformadas en errores de adaptador. Validar campos y unicidad de claves antes del despacho y al leer. El informe Eval comparte el esquema entre escritor y lector. Igniter comprueba el Repo y la aridad antes de generar. Cada lectura de Jobs abre una conexión con el plazo absoluto común para el recibo y C7.
- **Alternativas.** Truncar el texto de errores todavía expone contenido. Validar solo en el checkpoint deja ejecutar el modelo. Un timeout independiente por consulta permite exceder el total, y el plazo de checkout por sí solo deja fuera la cola del pool.
- **Impacto y migración.** Adoptar motivos atómicos al recibir respuestas malformadas, corregir tipos y claves ambiguas del historial y usar IDs escalares para correlación exportada. Al agotar la espera se devuelve la última lectura confirmada o `{:error, :timeout}`. Para una única lectura usar `status/2`. Se conservan formatos publicados 2.x.
- **Evidencia.** Regresiones en `public_values_test.exs`, `store_test.exs`, `exagent_install_test.exs` y `durable_jobs_test.exs`. PostgreSQL mantiene bloqueada cada una de las dos tablas hasta que regresa el solicitante. Restauración en `published_continuation_restore_test.exs`.

### 2026-11-25 — Acumular uso con la misma representación publicada

- **Problema.** En 800 pasos, cada consulta del ledger volvía a valorar operaciones ya cerradas. Las comprobaciones del historial también recorrían prefijos confirmados.
- **Decisión.** Mantener por ancestro el uso cerrado y los IDs abiertos. Para importes no negativos, probar exactitud sobre una rejilla binaria común. Si la suma supera la precisión garantizada, reproducir el subtotal en el orden histórico, con una entrada de caché por proceso y revisión. La omisión y la identidad por la izquierda preservan el fold completo. La restauración reconstruye los índices desde las operaciones validadas.
- **Alternativas.** Decimal, suma compensada o redondeo a céntimos pueden producir un resultado distinto del fold IEEE publicado. La lista cronológica sigue siendo necesaria para modelos y hooks.
- **Impacto y migración.** Optimización interna. La serialización C7 y los importes públicos mantienen su representación y no requieren migración.
- **Evidencia.** Igualdad de bytes en 200 peticiones con precios exactos, decimales, magnitudes mixtas y cero con signo, y restauración de seis ledgers 2.3. El índice de historial se contrasta con el tamaño ETF completo. Sonda offline en 50, 200 y 800 pasos.

### 2026-11-25 — Liberación de estado por paso y petición

- **Problema.** En el paso 201 quedaban 6.295 palabras de pila y 13,05 MB de binarios referenciados por el ledger, incluidos cursores pasados del modelo. Cada confirmación del lote también calculaba el progreso aunque nadie lo leyera.
- **Decisión.** Devolver el siguiente paso al driver, materializar al cierre el uso ya valorado de cada ancestro y construir el progreso del lote cuando hay sink. Se conserva la evidencia para duplicados y exportación.
- **Alternativas.** Cambiar el orden interno del historial exigiría materializar listas para modelos y hooks. Acumular los totales por inserción cambiaría el orden de suma de importes de coma flotante.
- **Impacto y migración.** Cambio interno sin migración de datos ni de API.
- **Evidencia.** `run_load_test.exs` comprueba las dos rutas al siguiente paso, los binarios del ledger y el número de proyecciones. La sonda incluye runs largos, carga concurrente, consumidores lentos y Frame3 con ETS.

### 2026-11-25 — Consultas de Jobs y unidad de espera

- **Problema.** Un consumidor tenía que cambiar de verbo para consultar Oban, y `max_wait: 2` producía una espera de dos segundos aunque ambas esperas Elixir reciben milisegundos.
- **Decisión.** Ambos módulos exponen `status/2` y `wait/3`. El límite de la tool es `:max_wait_seconds` y corresponde directamente al máximo entero de su argumento JSON `seconds`.
- **Alternativas.** Un límite en ms exigiría redondear al construir el esquema. Los alias conservarían dos grafías para la misma lectura.
- **Impacto y migración.** Sustituir los nombres y la opción manteniendo los valores. Los nombres de tools y sus esquemas, los recibos Oban y los registros C7 conservan su representación.
- **Evidencia.** `jobs_test.exs` y `durable_jobs_test.exs` comprueban los nombres, el timeout con margen y los límites. La receta usa las claves de texto que el modelo de la tool ya extrae del JSON.

### 2026-11-25 — Unidades de reintento y categorías de error en telemetría

- **Problema.** El handler de reintento recibía `delay` en ms frente a `wait_ms` del limitador. El contador asignaba a `other` causas públicas como el rechazo de deferral previo al efecto.
- **Decisión.** Fallback emite `delay_ms`. Los contadores de excepciones admiten un conjunto explícito de categorías de run, con una serie distinta para `tool_requires_deferral` y `deferral_unsupported`.
- **Alternativas.** Duplicar la medida mantendría la ambigüedad. Etiquetar cualquier razón permitiría crear series por identidad de aplicación.
- **Impacto y migración.** Renombrar la clave al consumir el evento y revisar filtros históricos de `other`. El valor sigue en milisegundos y las duraciones de eventos usan unidades nativas.
- **Evidencia.** `fallback_model_test.exs` y `req_llm_timeout_test.exs` observan el evento real. `telemetry_metrics_test.exs` verifica las etiquetas y el agrupamiento de causas ajenas.

### 2026-11-25 — Opciones singulares y ayuda de las tasks Mix

- **Problema.** Eval aplicaba el último `--repeat` repetido, al igual que el instalador con `--repo` y el generador con `--auth --no-auth`. La ayuda pedía un nombre libre pese a que el único chat admitido es `Chat`.
- **Decisión.** Rechazar opciones ExAgent repetidas antes de descubrir suites o generar código, como ya hacía Doctor. La ayuda y el error de argumento ausente muestran el literal `Chat`.
- **Alternativas.** Aceptar la última aparición permite sobrescribir por accidente el modo de evaluación o la autenticación del chat.
- **Impacto y migración.** Pasar cada opción una vez, incluida su negación. Eval devuelve el código de configuración 2. Invocar el generador con `mix exagent.gen.live Chat`.
- **Evidencia.** `eval_fixture_test.exs` compara con una suite reproducible y `exagent_install_test.exs` comprueba ambas tasks Igniter y la ayuda.

### 2026-11-25 — Inventario confirmado de snapshots

- **Problema.** Un Repo caído y una fila ETS ilegible daban el mismo listado vacío que un almacén sin snapshots. El listado ETS lanzaba una excepción si desaparecía la tabla.
- **Decisión.** El callback y la fachada devuelven `{:ok, [snapshot]} | {:error, motivo}`. El listado completo exige verificar cada fila del ámbito. Los registros de continuación válidos siguen perteneciendo a su propia API.
- **Alternativas.** Mantener la lista sin etiquetar obligaría a lanzar excepciones o dejar al consumidor sin forma de distinguir una lectura fallida.
- **Impacto y migración.** Adaptar el callback de almacenes propios y desenvolver la lista en consumidores. Los IDs y los formatos de snapshot y continuación conservan su codificación.
- **Evidencia.** `store_test.exs`, `store_repo_contract_test.exs` y `runtime_namespace_test.exs` cubren ausencia, corrupción, fallos de backend, identidad y aislamiento entre ámbitos.

### 2026-11-25 — Identidad de propietarios ETS supervisados

- **Problema.** Store ignoraba `:name` y asignaba un mismo ID a dos hijos con tablas distintas. Memory aceptaba el nombre y producía IDs distintos, pero ambos propietarios ignoraban opciones desconocidas.
- **Decisión.** Documentar `start_link/1`, aceptar solo `:name` como átomo registrable y usar `{módulo, nombre}` como ID del hijo. Cada proceso crea y posee su tabla.
- **Alternativas.** Sobrescribir cada ID en el supervisor deja sin resolver el nombre ignorado. Mantener dos opciones para el mismo nombre introduce ambigüedad.
- **Impacto y migración.** Sustituir `table:` por `name:` al arrancar Store ETS y actualizar referencias explícitas al ID del hijo. Memory conserva sus nombres e IDs.
- **Evidencia.** `store_test.exs` inicia dos hijos por adaptador en un supervisor y verifica el registro, el propietario de la tabla y el rechazo de opciones y nombres inválidos.

### 2026-11-25 — Una validación para ModelSettings

- **Problema.** `max_tokens: 0` atravesaba la definición y el run al pasar una struct.
- **Decisión.** La definición, las opciones del run y la admisión de hojas validan por `ModelSettings.new/1`. Los cuatro ajustes de muestreo y penalización admiten `number()`.
- **Alternativa.** Validar solo el keyword deja un segundo camino público con garantías distintas.
- **Impacto y migración.** Corregir el valor en el host antes de definir el agente o iniciar un run.
- **Evidencia.** `public_values_test.exs` prueba las tres representaciones y una definición alterada antes del stream.

### 2026-11-25 — Mensajes portables y admisión del historial

- **Problema.** Una petición con partes de respuesta se construía y su lector fallaba. Una imagen de 1.120.000 bytes entraba por historial en memoria. Un dato restaurado de 92 bytes retenía más de 2 MB del origen.
- **Decisión.** El constructor comprueba el rol y la representación legible. La admisión común y el lector validan los resultados multimodales y su estado. El lector copia las cadenas retenidas y devuelve `:invalid_json` para bytes inválidos o `:invalid_history` para una estructura inválida.
- **Alternativa.** Validar solo al leer deja pasar al modelo un historial inválido en memoria.
- **Impacto y migración.** Usar partes del rol correcto y tratar las dos causas etiquetadas. Los formatos anteriores conservan su lector.
- **Evidencia.** `public_values_test.exs` cubre construcción, run, Server y tamaño referenciado. `published_continuation_restore_test.exs` verifica la restauración publicada.

### 2026-11-25 — Snapshots del host legibles al construir

- **Problema.** `Snapshot.new(agent_id: 7)` construía un checkpoint ilegible.
- **Decisión.** Usar el lector de campos de v4 al construir, incluidos historial, uso, metadata, estado de proveedor y revisión.
- **Alternativa.** Posponer el error al Store permite circular checkpoints inválidos.
- **Impacto y migración.** Entregar ID textual y objetos portables. Metadata y estado de proveedor se materializan con claves JSON. Un valor inválido lanza `ArgumentError`.
- **Evidencia.** `public_values_test.exs` y `server/snapshot_test.exs` ejercitan ambas fronteras y los lectores históricos.

### 2026-11-25 — Sobre, cursor y proyección de eventos

- **Problema.** Un evento manual podía tener secuencia negativa o metadata ilegible. El cursor fallaba sin emisor. Tras decodificar JSON, el delta exportado conservaba el texto. Etiquetas del modelo en `usage.details` llegaban al evento y a la consulta de operador.
- **Decisión.** Validar el sobre, devolver `nil` sin emisor y exportar una lista explícita de campos por tipo, también para claves textuales y contenedores anidados. Reutilizar las dimensiones conocidas de uso y su disponibilidad en terminales, parciales y `Runtime.info/2`.
- **Alternativa.** Borrar solo claves sensibles deja pasar extensiones privadas y exige anticipar cada forma nueva.
- **Impacto y migración.** Consumir los campos exportables del tipo. Reservar las extensiones privadas para el canal de aplicación. La selección de metadata sigue siendo explícita.
- **Evidencia.** `event_stream_contract_test.exs` y `public_values_test.exs` comparan datos nativos, datos JSON y la inspección de un Server.

### 2026-11-25 — Representación explícita de informes Eval

- **Problema.** La grafía `to_json` designaba bytes en Message y un mapa en Report.
- **Decisión.** `Report.to_map/2` y `from_map/1` operan sobre la representación versionada con claves de texto. Las grafías previas delegan para los consumidores 2.x y pueden retirarse en la siguiente major.
- **Alternativa.** Cambiar el retorno a bytes bajo la grafía previa rompería los escritores de baselines.
- **Impacto y migración.** Usar Jason en la frontera de fichero y las funciones de mapa en la de informe. Se conservan las versiones v1/v2.
- **Evidencia.** `public_values_test.exs`, `eval_fixture_test.exs` y `eval_scenario_test.exs` comprueban lecturas, versiones y round trip.

### 2026-11-25 — Acuses de comandos de proceso y de herramientas MCP

- **Problema.** Un PID muerto y un nombre ausente daban respuestas distintas en MCP. El attach del montaje LiveView lanzaba una salida a los cinco segundos con el propietario ocupado. Una respuesta MCP ilegible perdía su etiqueta de incertidumbre en la llamada directa.
- **Decisión.** Reservar `:unavailable` para ausencia comprobada o lectura sin respuesta. Los comandos sin acuse devuelven `:result_unconfirmed`. Con evidencia MCP se conserva `{:result_unconfirmed, causa}`. La tool traduce el mismo acuse a `{:unknown, causa}`. Solo el Server de conversaciones certifica solicitudes sin leer al terminar ordenadamente. `Conversations.call/4` nunca repite un comando incierto. La interfaz HTTP es `MCP.Client`.
- **Alternativas.** Capturar cualquier `:noproc` como ausencia permite reenviar después de que un propietario vivo reciba el comando y termine con ese motivo. Un catálogo de causas en cada consumidor pierde distinciones como fallo de transporte antes o después de iniciar el envío.
- **Impacto y migración.** Sustituir manejadores de exit, `:client_not_running` y ausencia en stop por `:unavailable`. Para MCP, extraer la causa de la tupla y reconciliar antes de emitir otra llamada. Usar las opciones HTTP de `Client.start_link/1`. La firma de las tools y los registros 2.x se conservan.
- **Evidencia.** `conversations_test.exs` suspende el propietario y cuenta invocaciones. Los tests MCP contrastan muerte antes y después del envío, códigos confirmados, stdio y HTTP por loopback, con estados durables de incertidumbre. La prueba generada verifica el aviso de montaje y el botón deshabilitado.

### 2026-11-25 — Entrega, caducidad y retirada de IDs de Jobs durables

- **Problema.** Un rollback tras avisar al Server permitió repetir el turno. La
  unicidad Oban absorbía entregas de IDs distintos y reactivaciones. Ecto exponía
  contenido en consultas de Jobs y C7. Un reinicio podía cambiar el Repo entre la
  reserva y la inserción. La espera podía superar el plazo efectivo de aprobación.
- **Decisión.** El worker rehúsa efectos en transacciones externas. El alta consulta
  su recibo incluso con Oban parado y las inserciones usan la configuración
  verificada del Repo y prefijo, con unicidad desactivada. C7 y el recibo
  arbitran las entregas concurrentes. Las consultas con contenido suprimen log y
  telemetría. La espera usa el menor plazo. Un rechazo explícito del Server
  permite reintentar y una opción incompatible bloquea antes de gastar el arranque.
  MCP verifica el requisito de bandeja antes de solicitar aprobación.
- **Alternativas.** Exigir que el reloj PostgreSQL jamás retroceda tras podar
  deja una vía para readmitir el ID. Se conserva una fila por clave retirada,
  con el payload y el token vacíos, en la PK existente. Una tabla adicional
  requeriría coordinar exclusiones entre tablas y una migración.
- **Impacto y migración.** El host ejecuta el worker tras commit y conserva las
  filas retiradas. El estado público de un ID podado sigue siendo `:not_found`.
  Actualizar todos los workers antes de podar. No se pueden reconstruir marcas
  para las filas eliminadas en previews anteriores sin un registro del host.
- **Evidencia.** `durable_jobs_test.exs` comprueba rollback, entrega real,
  pérdida de worker/acuse, rechazo, poda y plazos con PostgreSQL 17.4 local y
  Oban manual. `mcp/server_test.exs` observa el rechazo antes del callback.

### 2026-11-25 — Capacidades de Fallback, sustitución de salida y contenido de imagen

- **Problema.** Una hoja compatible ocultaba la pérdida de capacidades de otra y permitía ejecutar un lote aprobado antes del fallo. El replay estricto podía llamar a la función de salida real. Un resultado MCP conservaba el binario completo mediante el base64 y admitía texto etiquetado como PNG.
- **Decisión.** El preflight y el despacho de Fallback exigen el perfil común antes de seleccionar la hoja. C7 contrasta también el binding de todas las hojas antes del claim. Las funciones de salida se sustituyen por nombre tras los validadores. El resultado tipado comprueba la firma de los bytes y MCP desliga las cadenas aceptadas del cuerpo JSON.
- **Alternativas.** Validar solo la hoja seleccionada permite efectos que impiden continuar con el grupo. Cambiar el binding persistido no cubriría el despacho directo. Descodificar los píxeles ampliaría el coste y la superficie del lector.
- **Impacto y migración.** Configurar hojas compatibles, registrar los sustitutos de salida e identificar correctamente las imágenes. Los registros 2.x conservan su lector y el binding existente.
- **Evidencia.** Tests offline de Fallback directo, reanudación sin cambio del registro, replay, firmas cruzadas y tamaño del binario referenciado mediante MCP. Cualificación de endpoints reales pendiente.

### 2026-11-25 — Retención y linaje de las lecturas de conversación

- **Problema.** Una porción de 96 bytes retenía un respaldo de 16 KiB en páginas y replay. Un hijo con guard podía aparecer en el borrador de su raíz y un resultado Ecto aceptado desaparecía de la página. Una lectura de un propietario remoto suspendido lanzaba `ArgumentError`.
- **Decisión.** Desacoplar los binarios al integrar mensajes y eventos admitidos. Filtrar el borrador y sus transiciones por linaje raíz en vivo y al remontar. Codificar el valor aceptado tras `OutputSchema.Adapter.dump/1` y comprobar el tamaño antes de materializar su JSON. Usar el monitor existente para distinguir una caída confirmada de un plazo vencido.
- **Alternativas.** Copiar en cada lectura repetiría el coste y dejaría al propietario reteniendo el respaldo. Descartar eventos hijos en origen quitaría información a otros consumidores.
- **Impacto y migración.** Trasladar el filtro de linaje a las vistas ya generadas. Se conservan cursores, presupuestos, formatos persistidos y eventos de hijos.
- **Evidencia.** Pruebas de referencias binarias y JSON en `server_history_page_test.exs`, lectura entre dos nodos en `conversations_cluster_test.exs` y prueba de dos lectores HTML con guard de hijo en el chat generado.

### 2026-11-25 — Rechazo del perfil Bedrock Converse con tools

- **Problema.** En Claude 3 Haiku, dos `toolUseId` distintos con nombre e input iguales aparecen como una sola llamada. El JSON con dos claves `arguments` llega como un sobre válido. Un bloque `server_tool_use` y su equivalente local dan la misma llamada pública, también al iniciar un bloque en ConverseStream.
- **Decisión.** Mantener Bedrock Converse en `:text_v1` y explicar el rechazo al definir tools. Una solicitud con tools, incluida la prevalidación C7, falla antes del transporte. El HTTP 400 con el mensaje de longitud documentado se clasifica como `:context_overflow`. Los ceros de input/output sin evidencia de presencia se exponen como desconocidos.
- **Alternativas.** Limitar a una tool declarada no impide dos llamadas al mismo nombre. Un parser privado requeriría una segunda implementación del wire.
- **Impacto y migración.** Los hosts deben admitir el motivo de longitud y métricas nil. El binding de texto conserva su valor nil. La habilitación de tools requiere resolver estas pérdidas upstream y probar región, ruta y modelo en C7.
- **Evidencia.** `req_llm_bedrock_test.exs` ejercita solicitudes SigV4 con credenciales ficticias, una ida y vuelta de tool, las colisiones, los motivos terminales y los rechazos. Evaluación offline, pendiente de cualificación real.

### 2026-11-25 — Metadatos de exportación y claves de construcción explícitas

- **Problema.** Un evento proyectado para un bus externo incluía la metadata libre del host. Una respuesta construida con `finish_reasn: :stop` perdía el motivo de fin y varios constructores aceptaban claves repetidas.
- **Decisión.** Vaciar la metadata del sobre al exportar, también en eventos futuros y terminales. El host puede seleccionar claves exactas con `:metadata_keys`. Validar las opciones de mensajes, participantes, eventos, contextos de run, snapshots de Server y construcción de skills con `Options.validate!/4`.
- **Alternativas.** Una lista de exclusión tendría que anticipar las claves privadas de cada host. Validar solo en el consumidor dejaría que una errata alterase el valor construido.
- **Impacto y migración.** Declarar los campos necesarios para cada destino y revisar el valor completo de cada campo. Corregir opciones desconocidas o repetidas en origen. El contrato de lectura de históricos C7 y 2.x conserva el formato publicado.
- **Evidencia.** `event_test.exs` comprueba el JSON exportado, las claves de distinto tipo y los terminales. `configuration_boundary_test.exs` y `skills_test.exs` ejercitan los constructores y `published_continuation_restore_test.exs` restaura las fixtures publicadas.

### 2026-11-25 — Declarar la necesidad de diferir una tool

- **Problema.** Un callback podía encolar trabajo y descubrir al devolver
  `{:defer, meta}` que su run carecía de bandeja de continuación.
- **Decisión.** `requires_deferral: true` condiciona la admisión de la llamada.
  El descriptor persistido incluye el flag solo cuando está activo. Frame10/11
  certifican el rechazo contra el descriptor ofrecido y los bytes del resultado.
- **Alternativas.** Rechazar todo el catálogo impediría usar herramientas
  independientes. Inspeccionar el retorno llega después del efecto.
- **Impacto y migración.** El valor inicial `false` conserva fingerprints
  publicados. Activarlo cambia la identidad de la tool. Terminar las
  continuaciones abiertas con su definición original antes de adoptar el flag.
- **Evidencia.** `continuation_deferral_test.exs`, `flow_runtime_test.exs` y
  `mcp/server_test.exs` observan callbacks, recibos y errores mediante las API públicas.

### 2026-11-25 — Imágenes en el resultado de una herramienta

- **Problema.** El codec convertía cualquier resultado en texto, incluso una captura que el siguiente turno necesitaba examinar.
- **Decisión.** Declaración en la tool y capacidad independiente por perfil. Un retorno etiquetado contiene partes de texto e imagen inline validadas y acotadas. ReqLLM stock codifica los bloques en el resultado original. El servidor MCP exporta ImageContent y el cliente elige por nombre. ResultStore conserva su contrato UTF-8 y el límite blando sustituye el resultado grande por un aviso.
- **Alternativas.** Inferir imágenes de mapas JSON cambiaría datos de aplicaciones. Añadir un turno de usuario perdería la asociación con la llamada y alteraría su procedencia.
- **Impacto y migración.** El historial añade `tool_return_content_v1` y solo la tool multimodal añade `result_mode` a su huella C7. Al desplegar, actualizar lectores antes de activar productores. Los formatos de 2.x y sus huellas ordinarias siguen siendo legibles. Un futuro perfil de Bedrock requiere su propia cualificación antes de activar la capacidad.
- **Evidencia.** Fixtures HTTP de dos turnos para OpenAI Responses, Anthropic Messages y Gemini, JSON y SSE, límite de retención, eventos, guardrails, MCP y restauración Frame3/10/11 con un solo efecto. Pendiente aceptación en servicios reales.

### 2026-11-25 — Trabajos durables con Oban opcional

- **Problema.** Reiniciar el proceso Jobs pierde closures y resultados. Una entrega duplicada después del efecto o del aviso puede repetir trabajo externo.
- **Decisión.** `Jobs.Durable` reserva el ID con caducidad inmutable y la primera entrega en la misma transacción. El worker resuelve la definición del host y consulta Frame3 antes de actuar. La reserva de arranque se consume una sola vez, el ID de petición liga C7 a ese recibo y solo el registro fresco autoriza reanudar. Un campo optativo de progreso conserva hasta 64 KiB de salida con el commit final. El protocolo de notificación conserva la incertidumbre de su propio envío.
- **Alternativas.** La unicidad de Oban desaparece al podar su tabla. Frame10 conserva resultados, pero la reconciliación individual de herramientas y modelos corresponde a Frame3. Serializar callbacks fijaría código y credenciales dentro del mensaje.
- **Impacto y migración.** Integración aditiva. El host instala Oban, aplica las migraciones y conserva worker, versiones y namespace. El instalador general sigue siendo optativo respecto de la cola. Se mantienen los lectores de registros previos.
- **Evidencia.** `durable_jobs_test.exs` usa PostgreSQL y Oban manual para concurrencia, reinicio, muerte durante una tool, reconciliación, presupuesto, resultado, acuse del Server, aislamiento y poda. `without_ecto.exs` compila sin Oban ni Ecto.

### 2026-11-25 — Sustitutos estrictos de tools por ejecución

- **Problema.** Reproducir una petición de modelo desde cassette podía invocar la tool de producción.
- **Decisión.** Una fixture estricta exige un sustituto por nombre admitido después de los controles de entrada y autorización. El scope transmite el inventario a hijos y workflows. C7 admite el intent con el mismo protocolo y reserva el ID de política `exagent.strict_tools` para impedir un cambio accidental a ejecución viva.
- **Alternativas.** Reescribir la respuesta del modelo eludiría los controles de tools. Un registro global mezclaría pruebas concurrentes. Un resultado simulado en lugar de un hijo durable eliminaría la evidencia del hijo.
- **Impacto y migración.** Opción explícita. Para usarla, el host aporta callbacks de prueba, Store aislado y política versionada propia. Las cassettes y los registros publicados conservan sus formatos.
- **Evidencia.** `strict_tool_fixture_test.exs` comprueba por contador el aislamiento en record/replay, stream, aprobación/reanudación, delegación y hojas de Composition/Flow.

### 2026-11-25 — Lecturas de runtime y transcript paginado con salida aceptada

- **Problema.** Un lector podía salir por `:noproc`; el chat copiaba toda la historia y exponía candidatos antes de la revisión.
- **Decisión.** Resultado etiquetado y plazo en las lecturas de Server y Session. Ventanas por posición y bytes con revisión del prefijo y cursor de eventos atómico. El chat usa una proyección que muestra solo salidas finales aceptadas cuando hay un guardrail de salida.
- **Alternativas.** El número de mensajes no detecta reemplazos del mismo tamaño. Ocultar solo los deltas deja expuestas respuestas intermedias y valores previos al validador.
- **Impacto y migración.** Adaptar patrones de lectura, replay y vistas generadas. La evidencia de salida aceptada vive en el propietario y caduca al reiniciarlo; no hay cambio de snapshot.
- **Evidencia.** `server_history_page_test.exs`, pruebas de HTML del chat generado y `history_remount_probe.exs` cubren desaparición, plazo, paginación y remonte.

### 2026-11-25 — Rechazo de admisión tras callbacks y contabilidad del desbordamiento

- **Problema.** Un hook previo a cuota se ejecutaba dos veces al liberar Frame3. Un segundo paso incompatible podía dejar efectos en el primero. El rechazo de ventana perdía uso de Gemini, bloqueaba Fallback y podía ocultar texto entregado.
- **Decisión.** Mantener el claim de Frame3 para recuperación explícita. El Writer de Frame10/11 exige el intento vigente y el propietario del nodo para certificar un rechazo. Comprobar las hojas declaradas antes de reclamar. Clasificar con el código o patrón del proveedor y conservar el uso por intento.
- **Alternativas.** El journal vacío tampoco acredita pureza de instrucciones, codecs, preflight del modelo u observadores. Persistir el resultado de cada callback requeriría un nuevo protocolo de preparación.
- **Impacto y migración.** Ante `:claimed`, reconciliar la preparación del host antes de recuperar el lease. Los registros 2.x y los terminales de workflows conservan sus formatos.
- **Evidencia.** `continuation_runtime_test.exs`, `flow_runtime_test.exs` y `context_overflow_test.exs` cubren la negativa antes de IO, identidad del propietario, uso disperso, cuota, streaming y steering. Verificación offline.

### 2026-11-25 — Validación uniforme del esquema de salida y del checklist aprobado

- **Problema.** Un mapa podía eludir restricciones de cardinalidad, tipo, tamaño o precisión por la vía de entrada elegida. Un hook podía retirar la instrucción prompted antes del rechazo estructural o quedar eludido al editar un checklist ya preparado.
- **Decisión.** El aplicador 2020-12 entrega ambos límites a la misma validación de `contains` que registra los índices evaluados. El presupuesto de esquema se carga por miembro antes de JSV, también en las hojas. La salida pública exige datos objeto y la decodificación compara los decimales con el valor que devolvería el float. Responses cualifica el sobre completo, con cierre explícito y límites agregados. Frame10/11 decide el modo prompted por la definición y restringe la aprobación a los argumentos preparados si hay guardrail de entrada o hook de preparación.
- **Alternativas.** Rechazar ambos keywords descartaría esquemas que JSV ya sabe evaluar. Serializar primero todo el esquema desplazaría el coste antes de la comprobación. Repetir un hook al despachar una edición introduciría otro efecto sin fase de confirmación.
- **Impacto y migración.** Enviar decimales de precisión arbitraria como cadenas, cerrar los objetos para optar a strict y usar modo tool para resultados de mapa estructurales. Presentar las decisiones permitidas por la revisión persistida. Una política de Plan distinta de la registrada en la candidata previa requiere su definición original. Se conserva el formato 2.x y el sobre R1.2.
- **Evidencia.** `json_schema_output_test.exs`, `output_preview_test.exs`, `prompted_output_test.exs`, `workspace_and_plan_test.exs` y `req_llm_profiles_test.exs` reproducen los límites en local. Las fixtures publicadas cubren restauración y el gate R1.2 cubre el sobre. La aceptación por proveedores reales sigue pendiente.

### 2026-11-25 — Fronteras de aprobación, contabilidad y diagnóstico de la ola 5

- **Problema.** Un hook podía exponer valores privados o cambiar claves después de presentar su equivalente JSON. Un resultado ordinario de 70 kB excedía la línea SSE. Eval podía decidir otra pausa, perder turnos ya medidos o emitir filas incompatibles bajo la versión publicada. Doctor exponía IDs ausentes y un duplicado SQL invalidaba la transacción del host.
- **Decisión.** Exigir identidad exacta de argumentos en MCP, proyectar errores privados y reservar SSE para llamadas que lo necesitan. Desacoplar los binarios de catálogos y contestar al listado de plantillas estáticas. Eval conserva el lote y sus identidades hasta reanudar y guarda contadores fuera de la tarea interrumpible. Un rechazo lógico SQL previo a modificar filas vuelve como dato. Doctor consulta el catálogo local.
- **Alternativas.** Normalizar claves cambia las cláusulas ejecutables. Aumentar el límite de línea debilita un guard de transporte. Extender v1 con claves nuevas impide usar su lector estricto. Releer selectores después de cada decisión permite sustituir el lote.
- **Impacto y migración.** El cliente HTTP lee Content-Type. El host puede recoger diagnósticos con `:on_validation_error`. Los informes de conversación usan v2. Para un lector v1, `Report.to_json(report, version: 1)` omite los campos de turno y los contadores parciales de peticiones y tools. El lector admite también filas de la prepublicación con `turn_count`. Los registros C7 conservan sus versiones.
- **Evidencia.** Pruebas de privacidad y tipos, catálogo y loopback MCP, carrera sincronizada sobre ETS, timeout multi-turno, lectura estricta y transacción PostgreSQL local. Doctor se comprueba en una VM activa y en una consumidora fría.

### 2026-11-25 — Progreso y aprobación en el POST de MCP

- **Problema.** Una tool larga solo respondía al terminar y el endpoint rechazaba toda revisión humana.
- **Decisión.** El POST de llamada admitida usa SSE con progreso numérico y respuesta final. El host puede delegar aprobación al humano del cliente con una decisión por desafío, actor y sesión. La petición original conserva el plazo, la cuota y el trabajador. Recursos y prompts se publican con texto estático declarado por el host.
- **Alternativas.** Un GET persistente requeriría determinar qué conexión recibe cada decisión. Un callback de lectura o una raíz de filesystem añadirían autoridad y ejecución variable al catálogo.
- **Impacto y migración.** Los consumidores HTTP deben leer el tipo de respuesta. El núcleo síncrono conserva su respuesta directa. La elicitación requiere activación explícita. Las decisiones viven hasta el cierre de la llamada, sin reanudación durable.
- **Evidencia.** `server_exchange_test.exs` y `server_plug_test.exs` cubren aislamiento, cancelación, plazos, progreso y límites. El cliente Python oficial verifica el POST de aprobación durante la llamada, el resultado SSE y ambos catálogos por loopback.

### 2026-11-25 — Recuperación de ventana de contexto

- **Problema.** Un rechazo de entrada por longitud terminaba como fallo HTTP genérico aun cuando un resultado de tool ya confirmado se podía abreviar.
- **Decisión.** Tipar el rechazo, respetar primero la política de Fallback y ofrecer una reproyección con ahorro estimado positivo por run vivo. Cada despacho tiene cuota y contabilidad propias. El primer fragmento de contenido compromete el stream.
- **Alternativas.** Reiniciar el paso ejecutaría otra vez hooks con efectos. Reescribir la historia perdería el resultado original. Frame3 registra el intento de modelo y su respuesta confirmada, pero carece de transición atómica entre rechazo y reproyección. Frame10/11 exigen proyección canónica. Los tres rechazan la opción antes del despacho.
- **Impacto y migración.** Clasificar `:context_overflow` dentro del error estructurado. El reintento requiere `context_overflow: {compactador, opciones}`. Event v2 añade `:context_compacted`. Las continuaciones conservan su formato.
- **Evidencia.** `context_overflow_test.exs` atraviesa ReqLLM stock con fixtures HTTP de cuatro proveedores, observa los dos despachos y comprueba uso parcial, cuota y efecto único. `flow_runtime_test.exs` prueba el rechazo en ambos workflows. Sin cualificación de proveedor real.

### 2026-11-25 — Resultados de tools recuperables desde PostgreSQL

- **Problema.** Al reiniciar el dueño de ETS podía sobrevivir la referencia en C7 y perderse el contenido antes de su TTL.
- **Decisión.** Adaptador opcional sobre el Repo del host, con clave derivada de ámbito, run y referencia. Un bloqueo transaccional por ámbito protege la cuota concurrente y la expulsión FIFO. La fila contiene el texto en `bytea` para admitir el carácter nulo.
- **Alternativas.** Incluir el contenido en el diario duplicaría datos privados y ampliaría la retención de C7. El TTL permite recoger huérfanos incluso cuando el host no conserva el registro que los originó.
- **Impacto y migración.** Migración SQL versión 1 optativa y barrido periódico a cargo del host. No cambia el formato de la referencia. La lectura de un resultado carga su contenido completo.
- **Evidencia.** `tool_result_postgres_test.exs` contrasta aislamiento, carreras, caducidad y limpieza por lotes. `tool_result_restore_test.exs` reanuda Frame3/10/11 en procesos nuevos y cuenta las llamadas a la tool.

### 2026-11-25 — Conversaciones guionizadas en Eval

- **Problema.** Evaluar una corrección seguida de aprobación exigía implementar historial, decisiones, reanudación y medición en un target propio.
- **Decisión.** Un escenario finito constituye un intento. El límite se valida antes de abrir el Store. Cada turno conserva su modelo e historial y obtiene un ID C7 nuevo. El guion solo reanuda con la referencia lista entregada por una decisión autorizada.
- **Alternativas.** Una fila por turno alteraría pass^k y los pares. Contar tanto la pausa como el resultado reanudado duplicaría peticiones y tools.
- **Impacto y migración.** Entrada aditiva y campo JSON v1 opcional `turn_count`; los lectores estrictos de terceros deben admitirlo. La trayectoria queda en memoria para el evaluador. Las filas anteriores siguen siendo legibles.
- **Evidencia.** `eval_scenario_test.exs` cubre aprobación por ID, edición, rechazo, replay con juez, fallos y uso parcial. `examples/conversation_eval.exs` comprueba una escritura real en ETS por intento tras corregir la instrucción.

### 2026-11-25 — Checklist verificable en Composition y Flow

- **Problema.** Frame10/11 exigían igualdad con el historial y rechazaban incluso el primer paso de un agente con Plan. Una aprobación estructural solo podía aceptar o denegar los argumentos preparados.
- **Decisión.** RequestData2 admite `plan_projection` en cada intento de un nodo con Plan, incluido el primero. El SHA-256 cubre la petición, la política del checklist y el ID del efecto fuente (nulo antes de la primera escritura). El verificador reconstruye el prefijo y el recordatorio desde los argumentos efectivos de despachos confirmados, por nodo, paso y posición en el lote. La aprobación retiene la propuesta original y el intent guarda la edición autorizada. Un guardrail de entrada de tool conserva aprobación simple o denegación para evitar volver a ejecutar un callback sin fase propia en el journal.
- **Alternativas.** Aceptar un hash de mensajes sin reconstrucción permitiría justificar contenido arbitrario. ClearToolResults depende también de las opciones del compactor, los esquemas anunciados en su punto de la cadena de hooks y el prefijo firmado. El journal de escrituras de Plan no certifica esas entradas.
- **Impacto y migración.** Opt-in en el mismo Frame10/11 y RequestData2. Sin el campo se exige la igualdad canónica de 2.x. La comparación de política al restaurar precede a los callbacks y efectos del paso. Una petición con compactación activa conserva el rechazo antes de la admisión del modelo.
- **Evidencia.** `workspace_and_plan_test.exs` ejerce ambos motores con aprobación editada, dos reanudaciones, huellas recalculadas sobre evidencia falsa e incertidumbre de modelo. `published_continuation_restore_test.exs` conserva las fixtures publicadas.

### 2026-11-25 — Mapas JSON Schema como salida

- **Problema.** Una aplicación con esquema JSON necesitaba traducirlo a Ecto para validar la salida final, aun disponiendo de JSV en el núcleo.
- **Decisión.** Admitir un mapa de esquema en la API existente y reutilizar el validador local, el presupuesto de corrección y las funciones y uniones de salida. El descriptor v2 usa `json_tool` y `json_function` para ramas de mapa. Los modos native y prompted incluyen la representación en la huella.
- **Alternativas.** Un constructor o tupla adicional duplicaría la configuración de `Output.tool/2` y `Output.function/4`. Un esquema reflejado idéntico puede producir estructuras y aplicar reglas Ecto diferentes, de ahí que la huella distinga la representación.
- **Impacto y migración.** Aditivo. Los descriptores ya publicados conservan sus huellas. Reanudar con un esquema o representación diferente falla con `:continuation_output_changed`. El límite por esquema es de 65.536 bytes JSON y se mantienen los límites de retención, de previews y de proyección en flujos durables.
- **Evidencia.** `json_schema_output_test.exs`, fixtures ReqLLM, `output_preview_test.exs`, `output_function_test.exs`, `prompted_output_test.exs`, `mcp/server_test.exs` y sonda `without_ecto.exs`. Verificación offline.
- **Límite durable.** Frame3 admite los tres modos. Frame10/11 exige certificado de tool para salidas de mapa. El modo native y las uniones mapa/texto se rechazan antes de pedir el modelo con `{:unsupported, :composition_json_output_without_tool}`; prompted aplica el rechazo existente de proyección.

### 2026-11-25 — Correcciones en el siguiente paso del run

- **Problema.** Una instrucción nueva durante una tool solo podía arrancar otro turno al terminar.
- **Decisión.** Buzón por run con acuse después de integrar las correcciones al historial y emitir sus eventos. Los hooks, Plan y compactación reciben la entrada en el paso correspondiente. Padre e hijo tienen destinos independientes.
- **Alternativas.** Interrumpir una petición o una tanda de tools arriesga perder una respuesta o separar un efecto de su resultado. Un índice global por ID daría acceso fuera del Server o del handle entregado al host.
- **Impacto y migración.** API aditiva. Para corregir el trabajo en marcha usar `steer_run/3`. Para un turno nuevo con prioridad usar `steer/3`. C7 rechaza la corrección volátil porque su acuse y su posición requerirían una operación journalada.
- **Evidencia.** `test/exagent/steering_test.exs` bloquea modelo, tool y guardrail para verificar los dos lados de la frontera de aplicación, los límites y la limpieza al terminar.

### 2026-11-25 — Cierre de pasos por rechazo de admisión

- **Problema.** Un paso sin presupuesto antes del intento de modelo podía conservar el claim e impedir que un Flow con `:collect` terminara otras ramas.
- **Decisión.** El punto de admisión atestigua la causa. El Writer comprueba el drenaje y el Store certifica el cursor, los efectos de la rama y el vocabulario en el CAS. Una secuencia drenada confirma también el fallo terminal en ese CAS. Flow conserva el drenaje de los workers y sus políticas existentes.
- **Alternativas.** Clasificar cualquier `RunError` por su texto confundiría el rechazo con un fallo después del envío. Reintentar la cuota al restaurar ejecutaría una rama que el host ya vio fallar.
- **Impacto y migración.** Frame10/11 usan el campo de error existente. `details.reason` admite `usage_limit_exceeded` (con `limit`), `deadline_exceeded`, `rate_limited` y el previo `max_steps_exceeded`. Frame3 permite devolver a `ready` un claim intacto sin intentos ni hijos, o a `expired` tras su plazo lógico. Se conserva la autoridad original y el coste temporal del claim. Los registros publicados siguen siendo legibles.
- **Evidencia.** `flow_runtime_test.exs`, `sequence_run_test.exs`, `continuation_runtime_test.exs` y `published_continuation_restore_test.exs` cubren el cierre, la relectura, el ACK perdido, la negativa con un intento abierto y la reanudación del agente.

### 2026-11-25 — Diagnóstico de instalación y aprobación ejecutable

- **Problema.** Desde un consumidor era difícil distinguir incompatibilidad de perfil, configuración de transporte y ausencia de un proceso en la VM de Mix. El ejemplo de aprobación con base de datos requería infraestructura.
- **Decisión.** La tarea consulta el catálogo y diagnósticos Finch de stock, los módulos opcionales y los propietarios locales. Expone resultados por punto con acción y salida JSON v1. La lectura de una tabla PostgreSQL es explícita. El Livebook usa la API de C7 con un Store ETS y cuenta las invocaciones de la tool en otro proceso.
- **Alternativas.** Arrancar la aplicación del consumidor podría iniciar trabajos. Una llamada real de modelo consumiría cuota. El cuaderno ejecuta la aprobación sin esos efectos.
- **Impacto y migración.** Aditivo. El host puede identificar sus recursos en `:exagent_doctor`. Mantiene los formatos de C7 y los requisitos de admisión de modelos.
- **Evidencia.** `exagent_doctor_test.exs` invoca la CLI en un proyecto consumidor y comprueba diagnóstico en una VM activa. `durable_approval_notebook_test.exs` evalúa las celdas en orden y verifica el título editado y una sola publicación.

### 2026-11-25 — Ecto opcional para schemas de salida

- **Problema.** El núcleo de texto instalaba Ecto y la expansión de structs de Ecto impedía compilar sin sus BEAM. La auditoría contó 102 BEAM (2,1 MiB) en su copia.
- **Decisión.** Compilar el soporte de schemas cuando el consumidor aporta Ecto. La frontera de definición detecta una petición de salida Ecto antes de ejecutar el modelo. Los schemas JSON de las tools siguen usando JSV.
- **Alternativas.** Otro paquete obligaría a coordinar versiones. Aceptar un mapa como `:output` exige definir la forma del resultado y su validación en todos los modos y en la restauración. Se aplaza a 3.x.
- **Impacto y migración.** El host que usa schemas Ecto declara `{:ecto, "~> 3.14 and >= 3.14.3"}` y recompila ExAgent. Conserva sus changesets, los valores de salida y el formato de las continuaciones.
- **Evidencia.** `test/support/without_ecto.exs` compila las fuentes en una VM limpia y ejercita texto, tools, MCP y Frame3. Con Ecto, `output_schema_test.exs` y `mcp/server_test.exs` cubren la validación y la serialización del resultado.

### 2026-11-25 — Entrega del terminal, límite de la preview y proyección del plan

- **Problema.** Un observador bloqueado retenía el terminal. Una muerte durante el inicio podía perderlo. Un decimal ampliaba el evento ya medido y un fragmento pequeño retenía su búfer de origen. El recordatorio de Plan modificaba el primer mensaje de intercambios con thinking.
- **Decisión.** Antes de instrumentar un intento admitido, el guardián recibe su parcial. Cada observador corre en un proceso monitorizado con 250 ms, en orden inverso. Recibe el terminal y la cadena de callers. La preview castea los campos virtuales anunciados, separa los fragmentos de sus búferes y comprueba también el tamaño JSON antes de emitir. Server publica esa misma proyección. Plan añade datos de usuario tras los retornos. Scratch, Memory y Plan separan sus datos admitidos de los búferes externos. El inventario cuenta los subárboles ocultos y grep limita cada lectura al saldo.
- **Alternativas.** Lanzar observadores asíncronos permitiría solaparlos y perder el orden de finalización. Un plazo fijo evita exponer otra opción de configuración. Insertar una instrucción inicial cambia los mensajes protegidos y otorga autoridad de sistema al texto de una tool.
- **Impacto y migración.** Pasar contexto en la capability y usar el terminal recibido. Adaptar los hooks que buscan el plan en partes de sistema. Una muestra demasiado grande se omite. Las cuotas pueden rechazar escrituras antes aceptadas. Los formatos de restauración 2.x se conservan.
- **Evidencia.** `after_run_test.exs` sincroniza la muerte al admitir el intento y bloquea el callback en ambos modos. `output_preview_test.exs` mide el búfer referenciado y el JSON. `workspace_and_plan_test.exs` contrasta el intercambio firmado, las lecturas y las cuotas.

### 2026-11-25 — El dueño del transporte supervisa su pool Finch

- **Problema.** Cada nodo arrancaba `ExAgent.Finch`. ReqLLM supervisa su propio Finch y MCP usa el nombre que recibe del host. Solo la prueba de arranque consumía el nombre de ExAgent.
- **Decisión.** Retirar el hijo y la configuración `:exagent, :finch_pools`. Finch sigue siendo una dependencia directa del transporte MCP.
- **Alternativas.** Mantener el hijo duplicaría recursos. Compartir el pool de ReqLLM con MCP acoplaría transportes con configuraciones independientes de HTTP y concurrencia.
- **Impacto y migración.** Los consumidores directos supervisan su pool y pasan su nombre a MCP y a sus otros clientes. El pool del proveedor se ajusta con `:req_llm, :finch`. La retirada solo afecta al arranque y la configuración.
- **Evidencia.** `beam_hardening_test.exs` comprueba el arranque, `req_llm_none_test.exs` ejercita peticiones locales con y sin streaming y `mcp/streamable_http_test.exs` negocia la sesión HTTP/1 con el pool del host.

### 2026-11-25 — Historial aceptado y resultados MCP inciertos

- **Problema.** Un turno rechazado llegaba al contexto y snapshot siguientes. Los clientes clasificaban efectos diferidos como fallos confirmados. Una edición del host podía presentar al guardrail claves distintas de las del esquema. Un retry podía ocultar el fallo de un hook.
- **Decisión.** En un Server vivo con guardrails, todo error conserva el último historial aceptado aunque la causa dominante sea otra. Un error de guardrail propagado por un delegado también descarta el turno. El resultado parcial conserva el intento y su uso. El owner del lote decide el ACK contra el mismo estado atómico que cierra el tripwire, preservando concesiones anteriores. El check recibe una copia JSON y solo se exporta un retry tras finalizar sus hooks.
- **MCP.** El código de servidor JSON-RPC `-32004` identifica un efecto incierto por resultado desconocido, deferral, caída del worker o vencimiento. La tool descubierta lo convierte en `{:unknown, :result_unconfirmed}`. Los listados cobran el envelope completo. La tasa por sesión usa un contador y un plazo monotónico por ventana de 60 segundos. Los diagnósticos OTP conservan solo contadores.
- **Alternativas.** Filtrar partes aisladas rompe los pares de llamadas y retornos. Buscar solo el motivo terminal perdería tripwires en lotes con varios errores. Inferir incertidumbre a partir del texto del servidor requeriría interpretar diagnósticos no confiables. Una cuota por identidad entre nodos exige coordinación que corresponde al host.
- **Impacto y migración.** Leer errores y efectos del parcial. Reconciliar `-32004` antes de repetir una acción. Configurar `:max_calls_per_minute` (120 por defecto) y un presupuesto que admita cada descriptor. Los registros publicados 2.x conservan su formato. Las snapshots creadas por la candidata anterior carecen de una marca que permita depurar retrospectivamente el historial.
- **Evidencia.** `guardrail_test.exs` comprueba restauración, cola, edición, hook y ACK. `mcp/server_test.exs` y `server_plug_test.exs` comprueban paginación, sesiones, incertidumbre, cuota y diagnóstico sobre OTP y HTTP local.

### 2026-11-25 — Admisión previa al intent, vistas acotadas y referencias de cassette

- **Problema.** La espera del ACK de cuota podía vencer el plazo o perder la reserva después del intent. Una vista previa podía crecer al escapar JSON. El cassette identificaba una proyección determinista por referencias aleatorias.
- **Decisión.** Completar la admisión de cuota de la primera hoja antes de contar la petición y escribir su intent. Comprobar el plazo al conceder, tras el ACK y antes del adaptador. El proveedor sigue esperando el ACK durable. Frame10/11 comprueban la proyección antes de la cola y vuelven a certificarla en el escritor. Los errores de selección pasan al hook de fallo. Un cooldown mayor que el máximo de un temporizador rechaza hasta un reset explícito de la clave.
- **Decisión de contenido.** Comprobar la representación final de la vista antes de publicar o certificar. Si solo cabe la cabecera, esta permite recuperar el contenido. El cassette asigna índices locales al primer encabezado de cada referencia y resuelve los lectores en el run actual. La estimación incluye los bloques reenviados y el ID de Responses por sí solo permite editar el prefijo sin firmas.
- **Alternativas.** Un CAS compensatorio tras perder el limitador requería distinguir un fallo anterior al IO de la pérdida de un ACK de efecto. Truncar un plazo desbordado permitiría despachar antes de lo solicitado por el proveedor. Reutilizar referencias del cassette en el almacén rompería el aislamiento por run.
- **Impacto y migración.** `RateLimiter.reset_cooldown/2` conserva los contadores y las reservas. Regrabar cassettes antiguos con referencias. Sin migración de registros durables ni cambios del sobre de argumentos.
- **Evidencia.** Pruebas de pérdida sincronizada del ACK, plazo y cooldown en `continuation_runtime_test.exs` y `rate_limiter_test.exs`. `tool_result_store_test.exs` y `tool_result_restore_test.exs` comprueban progreso y evidencia raw en los slots. `eval_fixture_test.exs` ejecuta los dos lectores durante replay. `compaction_test.exs` distingue contenido opaco, firmado y reenviado.

### 2026-11-25 — Métricas del runtime, observación de intentos y previews estructuradas

- **Problema.** Los reporters repetían definiciones, la persistencia del host carecía de un callback terminal y una UI estructurada debía esperar a la validación final.
- **Decisión.** Métricas opcionales con etiquetas acotadas y uso por petición. `after_run(cap, terminal)` recibe el resultado o error después del cierre, una vez por intento admitido, incluidas pausas y hojas delegadas. Corre en orden inverso, ignora retornos y registra fallos sin sus datos. En el stream, el consumidor observa el terminal tras el cleanup. El JSON de los deltas normalizados se muestrea con el decoder de OTP y se castea por esquema sin validadores. Cada petición tiene un máximo de 32 emisiones, 64 KiB y 4096 fragmentos.
- **Alternativas.** Fallar por un observador descartaría un resultado ya confirmado. Sumar tokens del stop del run duplicaría el acumulado al reanudar. Emitir un struct por delta multiplicaría CPU y retención de contenido. La validación y el envelope obligatorio continúan en el camino final.
- **Impacto y migración.** API aditiva. Los consumidores de streams mantienen su cláusula catch-all, y la exportación de Event v2 elimina el campo `output` de los parciales. Un intento rechazado antes de admisión o un stream abandonado carece de observación terminal. El host conserva la responsabilidad de la entrega durable de sus efectos. Sin cambios de formato persistido.
- **Evidencia.** `telemetry_metrics_test.exs` contrasta los nombres con el AST de los emisores reales. `after_run_test.exs` cubre orden, fallos, terminación del worker, delegación y reanudación. `output_preview_test.exs` cubre casts parciales, límites, redacción y aislamiento de la validación. Fixtures stock offline en `req_llm_profiles_test.exs` y `req_llm_gemini_test.exs`.

### 2026-11-25 — Plan y workspace por run

- **Problema.** Las notas persistentes de Memory se comparten por ámbito. Un
  run necesita una lista de tareas actual, ficheros temporales aislados y
  acceso limitado a fuentes externas sin duplicar sus almacenes.
- **Decisión.** Dos capabilities opcionales. Cada nodo usa una tabla ETS
  privada con vida ligada al execution scope. El host recibe el plan en el
  resultado y el modelo recibe su proyección acotada. La continuación
  reconstruye sólo el estado local desde argumentos efectivos de efectos
  confirmados en orden de paso y posición. Un cambio pendiente anterior a
  uno ya aplicado al mismo estado se rechaza. Memory comparte su CAS y la
  distinción entre conflicto y ACK incierto. ResultStore conserva ámbito y
  caducidad. El adaptador POSIX valida los componentes con `File.lstat/2` y
  revalida dispositivo e inodo de la raíz. Un directorio de lock creado de
  forma exclusiva serializa comprobación, cuotas y rename del temporal.
- **Alternativas.** Un nuevo frame duplicaría los datos del diario. Reejecutar
  callbacks durante restore podría repetir escrituras externas. Una tabla ETS
  global por run precisaría recolección independiente. Un prefijo de ruta
  absoluta tras `Path.expand` tampoco confina enlaces simbólicos.
- **Impacto y migración.** Aditivo, sin nueva versión persistida. Los errores
  corregibles son `:tool_error`; una escritura sin ACK usa la causa existente
  `{:tool_execution_failed, name, :result_unconfirmed}`. Las proyecciones de
  plan mantienen la restricción `:composition_request_projection` de Frame10/11.
  El backend opcional de directorio usa sólo Elixir/OTP. Requiere control del
  árbol por el host frente a la ventana TOCTOU entre validación y acceso.
- **Evidencia.** `workspace_and_plan_test.exs` comprueba aislamiento, proyección,
  límites, edición única, permisos, resultados por referencia, enlaces del
  sistema de ficheros, sustitución de raíz, contención del lock, aprobación,
  restore de argumentos efectivos e incertidumbre.

### 2026-11-25 — Guardrails bloqueantes en las fronteras del run

- **Problema.** Un validador puede reintentar o sustituir la salida. Una
  denegación de tool vuelve al modelo. Ninguno permite detener el run con un
  motivo de política tipado sobre el valor efectivo en las cuatro etapas.
- **Decisión.** `Guardrail.input/2`, `output/2`, `tool_input/2` y
  `tool_output/2` devuelven capabilities. Un paquete puede declarar varias
  reglas con `guardrails/1`. Los checks reciben únicamente el valor y deciden
  con `:ok`, `{:tripwire, info}` o un fallo de capability. Nombre y código
  opcional de hasta 64 bytes ASCII. El tripwire falla sin consumir reintentos.
  Event v2 y telemetría omiten el código y el contenido evaluado.
- **Alternativas.** La entrada especulativa podría consumir una petición que
  luego se cancela. Los hooks mutables pueden cambiar argumentos y contenido
  después de un check intercalado. La comprobación bloqueante tras cada cadena
  evita los dos problemas. Los deltas del stream siguen siendo provisionales.
- **Impacto y migración.** Aditivo. Frame3 admite entrada raíz antes de crear
  el registro. Carece de terminal fallido y de controles de lote que distingan
  un resultado confirmado de un resultado confirmado pero bloqueado. Los
  demás stages y los guardrails de hijos Frame3 dan `{:unsupported, ...}`.
  En Frame10/11, `call_reject` atestigua la entrada de tool antes del efecto,
  y `call_settle` la salida después del efecto. Se conserva la versión y se
  añade el código portable `guardrail_tripped`. La proyección del paso causante
  usa la llamada fatal confirmada. Los stages de entrada y salida del agente
  no tienen certificado K8 y se rechazan antes de abrir el workflow. Los
  lectores antiguos rechazan los registros con el nuevo código.
- **Evidencia.** `guardrail_test.exs` cubre el orden, los efectos, las
  ediciones del aprobador, errores, proyecciones, stream, delegación, Frame3,
  Composition y Flow. `published_continuation_restore_test.exs` comprueba los
  registros publicados.

### 2026-11-25 — Exponer tools y agentes por MCP

- **Problema.** El cliente podía consumir tools MCP, pero otro cliente no podía descubrir ni invocar una tool de ExAgent con sus validadores y permisos.
- **Decisión.** Reabrir el no-goal de servidor solo para tools de función y agentes one-shot. Un GenServer supervisado posee sesiones ligadas a un actor y tareas cancelables. El transporte HTTP usa Plug opcional y JSON. La negociación comparte el validador de handshake del cliente. Las tools comparten JSV, hooks, guardrails de tool, normalización y retención con el run; los guardrails de entrada y salida del agente se rechazan al arrancar porque el endpoint no tiene prompt ni salida final. El schema de salida opcional de publicación se valida después de los hooks. Un resultado diferido termina con error de resultado no confirmado. Una aprobación pendiente impide el despacho.
- **Alternativas.** Una llamada directa al callable omitiría las garantías de tool. Un servidor HTTP incluido duplicaría la infraestructura de Plug del host. SSE y elicitación requerirían nuevas conversaciones bidireccionales y una política de aprobación.
- **Impacto y migración.** Superficie aditiva y optativa. El host monta el Plug y autentica cada operación. Un cliente que recibe un resultado incierto debe reconciliar el efecto; el servidor nunca lo reintenta. No hay cambio de formato persistido.
- **Evidencia.** `server_test.exs` y `server_plug_test.exs` cubren la revisión, schemas, hooks, permisos, retención, cancelación, aislamiento y el cliente HTTP ExAgent. `test/support/mcp_sdk_interop/server_probe.exs` ejercita el cliente Python oficial en loopback; `no_plug.exs` compila e inicia el núcleo sin Plug.

### 2026-11-25 — Cuota compartida por proveedor antes del IO

- **Problema.** El presupuesto de un árbol no protege una cuenta compartida por conversaciones, jobs o ramas independientes. Gemini puede señalar la espera de un 429 en `google.rpc.RetryInfo`.
- **Decisión.** El host supervisa un GenServer nombrado que serializa reservas, cola FIFO acotada, ventana móvil de un minuto y cooldown por proveedor o por modelo. La definición del agente lo vincula al scope y sus descendientes. Fallback preselecciona una hoja compatible y consume su ruta una sola vez. Las cuotas se aplican a los intentos físicos y la contabilidad lógica del grupo conserva su significado.
- **Alternativas.** Contadores ETS independientes no hacen atómica la decisión conjunta sobre RPM, TPM y concurrencia. Un limitador por run no agrega cuota entre conversaciones. La coordinación distribuida necesitaría una política propia de disponibilidad y particiones.
- **Impacto y migración.** Opt-in sin cambios en los registros. La espera inicial precede al intent. Rechazo y proceso ausente se distinguen en RunError. Las reservas se reconcilian con uso completo, y una reserva ya concedida puede terminar mientras empieza un cooldown. El estado se pierde al reiniciar el proceso.
- **Evidencia.** Reloj manual, carreras de runs, muerte de propietarios, Fallback anidado, sync/stream, delegación, reanudación y 429 de Gemini por HTTP loopback. Sin cualificación en vivo adicional.

### 2026-11-25 — Resultados grandes por referencia y edición de contexto

- **Problema.** Un log recortado era irrecuperable sin infraestructura del host. Resumir lecturas antiguas exige otra llamada aunque un marcador sea suficiente.
- **Decisión.** Referencia aleatoria de 128 bits y autoridad por run. El almacén se configura en OutputLimit. En una callable ordinaria se aplica tras la reserva y antes de certificar su resultado. Las lecturas paginan bytes UTF-8 o buscan literales con cursor. ClearToolResults edita solo la proyección y mide el ahorro con Estimate.
- **Alternativas.** Compartir por conversación o raíz ampliaba el acceso de hijos y turnos. Guardar el cuerpo en el checkpoint anulaba la cuota de ETS. Grep admite literales y un subconjunto de regex (hasta 16 alternativas literales) sin ejecutar PCRE del modelo. Encadenar las capabilities existentes permite aplicar Summary solo si aún se supera el presupuesto.
- **Impacto y migración.** Opt-in; sin cambio de frame ni de defaults. Los hooks posteriores de una callable descargada reciben la vista previa. Raw y final siguen certificados por los verificadores existentes. Un resultado suministrado externamente o un terminal de hijo conserva su propio origen persistido. Una referencia sin contenido devuelve una respuesta corregible. Frame10/11 mantienen el rechazo de proyecciones de petición modificadas.
- **Evidencia.** Tests de alcance, cuotas, expiración, rangos y búsqueda; pausa y restauración en Frame3, Composition y Flow con un almacén vacío; proyección, prefijos firmados y telemetría en `compaction_test.exs`. Recuperar automáticamente un overflow del proveedor queda pendiente de clasificación y contabilidad.

### 2026-11-25 — Corrección de tool desconocida en workflows durables (K8)
- **Problema:** una tool no ofrecida daba una corrección en un run normal y terminaba el run al primer intento en Composition y Flow durables (frame 10/11), porque el lote persistía y validaba un presupuesto 0 para nombres sin descriptor. El mismo agente se comportaba distinto según dónde corría.
- **Decisión:** el lote de frame 10/11 persiste para un nombre no ofrecido el presupuesto por defecto de `Tool` (1), igual que un run. El validador admite en cada lote un único presupuesto para los nombres no ofrecidos: 0 (lote abierto por 2.x) o 1; cualquier otro valor, o 0 y 1 mezclados, es `:invalid_record`. El run vivo lee los límites del lote persistido a través del Writer (`Writer.limits/2`), así que un lote de 2.x reanudado en 3.0 sigue siendo fatal al primer nombre desconocido y nunca se concede un reintento que su registro no recoge.
- **Alternativas:** dejarlo fatal en 3.0 (asimetría visible con el run normal, y era el punto 7 de K8 diferido a 3.1); una versión de frame nueva (el campo `max_retries` ya existe y solo cambia su valor); calcular el presupuesto en vivo (un lote de 2.x ganaría un reintento que su registro no autoriza); admitir cualquier presupuesto (un registro manipulado podría dar reintentos ilimitados).
- **Impacto y migración:** formato persistido: un lote escrito por 3.0 con un nombre no ofrecido guarda `max_retries: 1`, y los lectores 2.x rechazan ese registro (compatibilidad direccional, como K6 §2.6); no mezclar versiones durante un despliegue. Los registros de 2.x se siguen leyendo y conservan su 0. Un workflow durable que contaba con el fallo inmediato ahora ve un `:validation_error` con `{:unknown_tool, name}` y, si el modelo repite el nombre, `{:tool_retries_exhausted, name, _}`.
- **Evidencia:** `durable_unknown_tool_test.exs`, en Composition y Flow: un nombre no ofrecido vuelve al modelo como `:validation_error` con "Unknown tool" y el run termina bien; el lote persiste 1 y el registro valida; una segunda llamada agota el presupuesto. Un registro pausado con 0 en el lote valida, con 2 es `:invalid_record`, y al reanudarlo con 0 el run falla con `tool_retries_exhausted`. Cuatro sondas (abrir el lote con 0, calcular los límites en vivo, rechazar el 0 de 2.x y admitir cualquier presupuesto) hacen fallar sus pruebas. `bin/check --partitions 9`: 2565 pruebas, 73 exclusiones, todos los pasos en verde.

### 2026-11-25 — Uso del juez, aviso de modelo compartido y calibración (F4 E5)
- **Problema:** el informe no contaba el uso de `judge/1` (el revisor podía costar tanto como el target), no avisaba cuando el juez calificaba con el modelo del target, y no había forma de medir cuánto se acerca el juez a un humano.
- **Decisión:** un evaluador puede devolver un tercer elemento con su uso (`%ExAgent.Result{}`, `%RunError{}` con su parcial, `%Message.Usage{}` o una lista); `judge/1` devuelve las runs del revisor (`Judge.review/5`, interno). `Result.grading` y `summary.grading` suman con la misma regla que el target: un recuento solo suma con cobertura `:complete` o `:partial`, `cost_cents` solo existe si todas las partes lo tienen y `known_cost_cents` suma lo conocido; `nil` cuando no hubo uso de calificación. `Eval.evaluator/3` gana `:model`: un evaluador con modelo que no reporta, lanza o agota el plazo deja su parte `:unknown`. `summary.warnings` añade `{:judge_same_model, evaluador}` comparando `{system, name}` (todos los modelos de un `Fallback`). `Eval.calibration/3` devuelve la matriz de confusión con `tpr`, `tnr`, `balanced_accuracy` e intervalos `Beta(1 + aciertos, 1 + fallos)` del 95 % (método `beta_uniform_v1`, CDF exacta para parámetros enteros), con etiquetas por caso o por intento y la lista de desacuerdos. El agente revisor de Eval se llama `"exagent.eval.judge"` para separarlo en telemetría y trazas.
- **Alternativas:** sumar el grading a los totales del target (mezclaría el coste del sistema medido con el de medirlo); `observability_operation: "eval.grade"` (es una opción interna que transporta una operación del Server, no una etiqueta pública; el nombre del agente ya separa los spans); tratar como desconocido todo evaluador que no reporta (cada `contains/1` dejaría el grading parcial para siempre); intervalos de Wilson o normales (Beta coincide con E4 y es exacto con enteros); `calibration/4` con opciones (ninguna tiene consumidor; se puede añadir sin romper).
- **Impacto y migración:** aditivo en memoria (`Result.grading`, `summary.grading`, `summary.warnings`, `Evaluator.model`). El formato `exagent.eval_report` v1, nuevo en 3.0, exige ahora `grading` en cada fila (objeto o `null`) y `warnings` en la raíz: un informe guardado por una candidata anterior de 3.0 se vuelve a generar. Los evaluadores que devolvían un trío por error ahora lo ven como uso o como error de calificación.
- **Evidencia:** `eval_judge_test.exs`: el juez con recordatorio de formato da 2 peticiones y 2/2 tokens en `grading`, fuera de los tokens del target; evaluadores deterministas dan `grading: nil`; un `Usage` tasado, un evaluador con `:model` que no reporta y un `RunError` sin parcial dan tokens 5/2 `:partial`, peticiones `:unknown`, `cost_cents` nil y `known_cost_cents` 1.0; un revisor sin uso da tokens `:unknown`; un juez que agota el plazo da un grading desconocido; un uso inválido es error de calificación; aviso con el mismo modelo y con un `Fallback` que lo contiene, sin aviso con otro modelo o con un target función; el JSON conserva grading y avisos y rechaza claves extra; calibración con 7 casos (matriz 1/1/1/1, una abstención, un error, un no puntuado, desacuerdos con razón) e intervalos contra las CDF cerradas de Beta(2, 2) y Beta(3, 1); una etiqueta por intento prevalece; evaluador o etiquetas desconocidas y etiquetas inválidas. Nueve sondas (evaluador con modelo sin uso como ninguno, cobertura sin parcial, coste nulo como cero, solo la última revisión, solo el primer modelo del `Fallback`, `fp`/`fn` cruzados, Beta sin prior, JSON sin grading y etiqueta de caso por encima de la de intento) hacen fallar sus pruebas. `bin/check --partitions 9`: 2561 pruebas, 73 exclusiones, todos los pasos en verde.

### 2026-11-25 — Estadística pareada y pass^k en Eval (F4 E4)
- **Problema:** `compare/2` y el gate de `mix exagent.eval --baseline` trataban cualquier bajada puntual como regresión: con un intento por caso, el ruido del modelo hacía fallar CI. `repeat` solo promediaba y no había `pass^k`.
- **Decisión:** método `beta_paired_v1` sobre los resultados (no sobre `summary`), así un informe de `from_json/1` da el mismo juicio. Por caso común, posterior `Beta(1 + c, 1 + n − c)`; `pass_rate_delta_interval` es el intervalo del 95 % de la media de las diferencias de medias posteriores (aproximación normal, casos independientes, recortado a [−1, 1]); `verdict` es `:regressed` si el intervalo queda bajo cero, `:improved` si queda sobre cero, `:no_common_cases` sin casos comunes y `:inconclusive` en otro caso. `significant_regressions` lista `{name, before, after, probability}` con `P(p_cand < p_base) ≥ 0.95`, calculada exacta con fracciones enteras (forma cerrada de Evan Miller con una recurrencia por término). `changed_cases` nombra los casos comunes con distinto digest. `summary.reliability` da `pass_at_k` y `pass_hat_k` (τ-bench) medios por caso para `k` de 1 al menor número de intentos. Un run fallido es un intento fallido. El gate de baseline falla con `verdict` `:regressed` o alguna regresión significativa; `regressed`/`improved` siguen siendo cambios puntuales.
- **Alternativas:** IC t o CLT sobre tasas (falla en 0/1 con n pequeño); bootstrap o Monte Carlo (no deterministas sin semilla); seguir con el gate puntual (el problema de partida); un gate por un único caso con un umbral configurable (sin consumidor; `--min-pass-rate` cubre el nivel absoluto).
- **Impacto y migración:** `compare/2` y `summary` ganan claves (mapas aditivos en memoria; el formato `exagent.eval_report` v1 no cambia, porque `summary` se recalcula al leer). Cambia el gate de `mix exagent.eval`, nuevo en 3.0: un 1→0 con un intento ya no da salida 1 por sí solo; la guía recomienda `--repeat 3` o más para un gate sensible a un caso. `format/1` añade una línea de fiabilidad con más de un intento.
- **Evidencia:** `eval_statistics_test.exs`: 5/6, 69/70 y 1/6 exactos; 1→0 con n = 1 es `:inconclusive` con el intervalo exacto; 20 casos 5/5→0/5 dan `:regressed` y lo inverso `:improved`; un único caso 3/3→0/3 entre 30 estables se nombra significativo con un `verdict` inconcluso; `changed_cases`; tabla de `pass_at_k`/`pass_hat_k` con un error como fallo. `eval_fixture_test.exs`: el runner sale con 1 ante 5/5→0/5 y con 0 ante 1/1→0/1. Siete sondas (un término de más, gate puntual, sin la varianza del candidato, fórmulas cruzadas, sin `changed_cases`, veredicto por la media y error como acierto) hacen fallar sus pruebas. `bin/check --partitions 9`: 2556 pruebas, 73 exclusiones, todos los pasos en verde.

### 2026-11-25 — Salida prompted (K7)
- **Problema:** un struct Ecto exigía tools (`:tool`) o decodificación restringida (`:native`). Gemini no tiene native en 3.0, OpenRouter tampoco, y `:text_v1` no tiene ni tools ni native: esos modelos no podían devolver salida estructurada. K7 dejaba `:prompted` para 3.x.
- **Decisión:** `output_mode: :prompted` con un único módulo Ecto. El run conserva `:prompted` y el esquema (descriptor C7 legado con `"mode" => "prompted"`), pero el modelo recibe `ModelRequestParameters` con `output_mode: :text` y sin `output_object` en la petición, el stream, el fixture y el preflight de continuación: ningún adapter ni modelo propio ve el modo nuevo. El esquema viaja en un `Part.System` de la proyección (tras las instrucciones de función y de capabilities, recalculado en cada intento y fuera del historial), con el texto fijo «Respond only with a JSON object that matches this JSON Schema, with no text or Markdown fences before or after it:» y el esquema en JSON canónico (claves ordenadas), para que el mismo esquema sea la misma instrucción byte a byte. Se acepta la respuesta entera o un único fence Markdown que la envuelva; el texto alrededor pide corrección con el presupuesto `output_retries`. Luego JSV y el changeset, como native.
- **Alternativas:** extraer un bloque JSON de entre el texto (lo hace pydantic-ai; perdería en silencio el texto alrededor y podría elegir otro objeto); poner la instrucción en el historial (reaparecería en conversaciones siguientes y duplicaría la del run siguiente); pasar `:prompted` a los modelos (obligaría a cada adapter y modelo propio a tratar un modo que para ellos es texto); plantilla configurable (sin consumidor; las instrucciones del agente ya pueden añadir contexto).
- **Impacto y migración:** aditivo. Tipo de `ExAgent.t()` y de `ModelRequest.output.mode` con `:prompted`; `ModelRequestParameters.output_mode` no cambia. Los `ArgumentError` de native sugieren `use :tool or :prompted`. Límites: nada restringe la decodificación, así que una respuesta mal formada cuesta una corrección; las composiciones durables (frames 10/11) rechazan la instrucción de la proyección con `{:unsupported, :composition_request_projection}`, como las instrucciones de función.
- **Evidencia:** `prompted_output_test.exs`: buffered y stream reciben `:text` sin `output_object` y las instrucciones en orden, sin la del esquema en `Result.messages`; texto alrededor, esquema y changeset piden corrección y un fence se acepta, con la instrucción en cada petición; construcción; un resume con `:native` o `:tool` en lugar de `:prompted` (o al revés) da `:continuation_output_changed`, y el reanudado vuelve a llevar la instrucción; composición durable rechazada. ReqLLM: Anthropic en buffered, stream y fragmentado y Gemini (`:gemini_v1` en los tres modos, con un thought que no entra en el JSON, y `:text_v1`) mandan una petición sin tools ni formato con el esquema en el system; un run C7 en Chat reanuda por el preflight del adapter. Siete sondas (sin convertir los parámetros, sin convertir el preflight, sin convertir el stream, descriptor que confunde prompted con native, sin fence, texto alrededor tolerado y sin instrucción) hacen fallar sus pruebas. `bin/check --partitions 9`: 2550 pruebas, 73 exclusiones, todos los pasos en verde.

### 2026-11-25 — Salida native en Anthropic; Gemini sin native (K7)
- **Problema:** `:anthropic_messages_v1` rechazaba `output_mode: :native` aunque la API ya restringe la decodificación con `output_config.format` y el catálogo lo declara (`json.schema` en Sonnet 4.5, Haiku 4.5, Opus 5.5…). Gemini tampoco tenía native, y K7 dejaba ambos para 3.x.
- **Decisión:** Anthropic native cuando el perfil admite tools y el catálogo declara `json.schema`. Va por la opción stock `output_config` (`%{format: %{type: "json_schema", schema: s}}`), que stock pasa al cuerpo y en la que suma el `effort`; sin cabecera beta. Como la API responde 400 a lo que no expresa, el schema del cable es una copia reducida: objetos con propiedades cerrados, `oneOf` → `anyOf` y fuera cotas numéricas y de longitud, `pattern`, `maxItems`, `minItems` > 1, `not`, condicionales y formatos fuera de su lista. Lo que solo relaja se comprueba en local con JSV y el changeset, que piden corrección. Lo que no tiene forma (claves dinámicas, objetos libres, `prefixItems`, `anyOf` junto a `type`, valores sin tipo) falla en `new/1` o, si el struct se cambió después, antes del IO con `{:unsupported, {:native_schema, palabra}}`. Gemini sigue sin native.
- **Alternativas:** la opción beta `output_format` de stock (forma beta retirada de los SDK); `strict_json_schema/1` de stock (marca todas las propiedades como obligatorias y cambia el contrato de los campos opcionales); mandar el schema completo (400 con cualquier cota); en Gemini, la operación `:object` de stock: su decodificación (`convert_google_json_mode_to_openai_format`) concatena todo texto, también el de los thoughts, en el JSON, no produce los reasoning details firmados que reenvía `:gemini_v1` y lee como stop un prompt bloqueado sin candidatos, justo los huecos que K7.5 cerró; leer la respuesta nosotros sería un parser de cable propio.
- **Impacto y migración:** aditivo. Un agente Anthropic con `output_mode: :native`, antes `ArgumentError`, ahora corre si el catálogo lo declara; sin catálogo `json.schema` sigue el `ArgumentError`. El descriptor C7 de native no cambia (la copia reducida se deriva del perfil). Límite: el schema reducido no garantiza las cotas, y una salida fuera de cota cuesta una petición de corrección.
- **Evidencia:** `req_llm_profiles_test.exs`: en buffered, stream y fragmentado, con y sin reasoning, el cuerpo lleva `output_config.format` con el schema cerrado y sin cotas, sin tools ni `output_format`, y la segunda petición reenvía la respuesta con su thinking firmado; con Opus 5.5 `effort` y `format` comparten `output_config`; una salida fuera de cota pide corrección y la siguiente se acepta. `req_llm_profile_contract_test.exs`: sin `json.schema` en el catálogo o con un mapa de claves dinámicas, `ArgumentError`; OpenAI acepta ese mismo schema. Seis sondas (sin cerrar objetos, sin reducir, native sin el catálogo, `response_format` en Anthropic, sin el control en `new/1` y con claves dinámicas admitidas) hacen fallar sus pruebas. `bin/check --partitions 9`: 2542 pruebas, 73 exclusiones, todos los pasos en verde.

### 2026-11-25 — Funciones de salida (K7.6b)
- **Problema:** la salida tipada devolvía siempre el struct que rellena el modelo. Convertirlo en el valor que usa el host (un presupuesto, una consulta) exigía otra petición o un validador que reemplaza la salida sin nombre propio, y un validador que reemplaza no avisa a la continuación de que el valor ya no sale del schema.
- **Decisión:** `ExAgent.Output.function(name, schema, fun, opts)` con la API fijada en K7 §2.5. Orden: JSV, changeset, `:output_validators` y la función una vez; su valor es la salida y `output_name` el nombre de su tool, libre también con una sola salida. `{:retry, msg}` y `ModelRetry` comparten el camino y el presupuesto de los validadores; los fallos son `{:output_function_failed, name, r}`. Con continuación el valor debe ser JSON exacto o `{:output_not_persistable, name}`, antes de persistir la resolución. `ModelRequestParameters.output_functions` lleva los nombres al descriptor, que pasa a v2 y marca `"kind" => "function"`; `OutputResolution` acepta ese tipo.
- **Alternativas:** validadores después de la función, como pydantic-ai (la función correría también sobre salidas que un validador rechaza, y K7 dice «una vez al aceptar la salida»); marcar la función en el `%Tool{}` de salida (`call` o un `kind` nuevo cambiarían la huella de la tool y lo que ve el modelo); aceptar cualquier término y guardar un marcador de omisión (el paso duradero acabaría en un fallo de retención menos claro); huella del código de la función (no es estable entre nodos ni versiones).
- **Impacto y migración:** aditivo. Sin funciones, descriptores, huellas y registros no cambian. Un registro con una rama `"function"` no lo lee un ExAgent anterior, que nunca la escribió. Reanudar cambiando una salida normal por una función, o al revés, da `:continuation_output_changed`. Native no admite funciones (`ArgumentError` en `new/1`).
- **Evidencia:** `output_function_test.exs`: la función corre una vez tras un validador que reemplaza la salida y recibe el reemplazo; los reintentos por `{:retry, _}` y `ModelRetry` cuentan y se agotan; error, excepción, `throw` y retornos inválidos fallan con su nombre y dejan el return `:failed`; construcción inválida; con continuación solo pasa JSON exacto (claves atom, tuplas y structs fallan) y sin ella cualquier término; al reanudar no se cruzan función y salida normal, ni con una sola salida ni en una unión; un paso de composición durable persiste el valor JSON y rechaza el que no lo es. Ocho sondas (tipo siempre `"tool"`, sin forzar v2, sin comprobar JSON, JSON con normalización laxa, función antes de los validadores, retry como fallo, restore sin `output_functions` y `OutputResolution` sin el tipo `"function"`) hacen fallar sus pruebas. `bin/check --partitions 9` (2.539 pruebas, 73 exclusiones).

### 2026-11-24 — Página `exagent_dashboard` (F2.3)
- **Problema:** `ExAgent.Runtime` daba al operador listados y resúmenes sin contenido, pero cada host tenía que montar su propia vista, y una vista ingenua copia la historia, guarda cursores en el navegador o suma un uso desconocido como cero.
- **Decisión:** paquete aparte `exagent_dashboard` 0.1.0 en `dashboard/`, con versión, lock y CI propios. `ExAgent.Dashboard` es una página de LiveDashboard de solo lectura con pestañas de conversaciones, sesiones, jobs, continuaciones (si se configuran `scope` y `namespaces` como MFA) y uso. Lee solo por `Runtime.list/1`, `info/2`, `pending/2` y `Continuation.list_runs/2`, en el nodo del proceso. `content: false` por defecto; `{:redact, mfa}` pasa tal cual a `Runtime`, y una función lanza `ArgumentError` en `init/1`. Las filas se resumen siempre sin contenido. El detalle sigue los eventos por cursor, avisa de los perdidos y reinicia; los pendientes se leen al pulsar. El cursor de `list_runs/2` se queda en el servidor. Un uso desconocido sale «—» y una suma con partes desconocidas, «≥ x».
- **Alternativas:** LiveDashboard opcional dentro del core (compilación condicional de HEEx y Phoenix en sus tests); una macro de router propia (LiveDashboard ya da pipeline, nodos y refresco); acciones desde la UI (quedan para 3.x tras un `authorize` obligatorio).
- **Impacto y migración:** aditivo; el core no gana dependencias ni cambia contratos, y `package-isolation` no cambia. Publicarlo en Hex es un paso aparte con autorización del autor; la build de Hex usa `EXAGENT_DASHBOARD_HEX=1` para depender de `exagent ~> 3.0` en vez de la ruta local.
- **Evidencia:** `dashboard/test/exagent/dashboard_test.exs` con LiveViewTest: lista un Server, el detalle sigue sus eventos y avisa de los perdidos; el enlace del menú se desactiva sin `ExAgent.Runtime`; con `content: false` ni el prompt, ni la respuesta, ni los argumentos de la aprobación, ni la metadata llegan al HTML; la pestaña de continuaciones solo existe configurada y pagina `list_runs` con `limit: 2`; uso desconocido no suma cero; sesiones, jobs y un proceso suspendido («no reply»). Ocho sondas hacen fallar sus casos. `bin/check-dashboard` y, en la raíz, `bin/check --partitions 9` sin cambios (2.532 pruebas, 73 exclusiones).

### 2026-11-24 — Registro de Conversations en el clúster (F3.4)
- **Problema:** Conversations solo nombraba dueños en el nodo local. En un clúster, cada nodo activaba su propio dueño de la misma conversación y el host tenía que montar el enrutado; con `:global` a pelo, la resolución por defecto mata uno de los dos al sanar una partición, quizá a mitad de un turno con efectos.
- **Decisión:** opción `registry: :local | :global | {módulo, opts}`, con el behaviour público `ExAgent.Conversations.Registry` (`child_specs/2`, `via/2`, `whereis/2`, `scope/0`). `:local` es el Registry particionado de siempre; `:global` registra con `:global.register_name/3` y una resolución propia que conserva el dueño del nodo de nombre menor y avisa al otro. La configuración sigue en el Registry local del gestor en todos los modos. Un registro `:cluster` exige continuación `durability: :durable` sobre un Store `%{continuation: :atomic, durability: :durable}` y `ensure/3` lanza `ArgumentError` si no, porque el registro es best effort y solo la valla del Store (F3.2) impide confirmar dos veces un turno. El Server avisado para enseguida si no tiene run; si lo tiene, lo termina, cancela la cola con `"superseded"` y para con `{:shutdown, :superseded}`, que `call/4` ya trata como no entrega. `whereis/2` comprueba en el nodo del dueño que sigue vivo e inicializado.
- **Alternativas:** la resolución por defecto de `:global` (mata a mitad de un efecto); elegir el dueño por revisión del Store (IO dentro del lock de `:global`, y la valla ya rechaza al atrasado en su siguiente turno); recargar en sitio al superado (la spec F3 ya decidió parar); Horde o `:syn` como dependencia (caben como adaptador del host).
- **Impacto y migración:** aditivo. `Conversations.via/2` lanza `ArgumentError` con un gestor que no está arrancado, y `whereis/2` deja de devolver un dueño ya salido. Sin cambios en formatos persistidos. Límites: el dueño arranca en el nodo que llama; sin colocación, recuperación automática ni Jobs distribuidos.
- **Evidencia:** `conversations_cluster_test.exs`, con tres peers (un nodo Store oculto y dos dueños que lo usan por `:erpc`): `ensure` concurrente en ambos nodos da un dueño; el otro nodo enruta al dueño remoto; partido, cada lado activa el suyo, uno confirma y el otro queda `:superseded` sin llamadas al modelo; al sanar queda el de A, el de B termina su turno, cancela el encolado y para; la siguiente llamada en A reintenta sobre un dueño restaurado con los cuatro turnos. Además, el aviso en un Server ocioso y en uno con run, y opciones inválidas o un clúster sin continuación durable. Las sondas sin aviso, drenando la cola, matando en la resolución y sin el requisito hacen fallar sus pruebas. `bin/check --partitions 9` (2.529 pruebas, 73 exclusiones).

### 2026-11-24 — Datos desde tools y eventos de hijos (K4/K5 corte 11)
- **Problema:** una tool no tenía canal para progreso o datos de UI (filas parciales, estado de una búsqueda) sin meterlos en su resultado, que entra en la historia; y un subagente de `run_child/4` corría a oscuras: su texto, tools y pasos no llegaban al stream ni a los suscriptores del Server.
- **Decisión:** `RunContext.emit(ctx, name, data, opts)` entrega `{:tool_data, %{step tool_call_id tool_name part_id name data transient}}` al sink del run desde la tarea de la tool (o un `before_tool_call`), de forma síncrona. `name` y `id:` son etiquetas de 1–128 bytes UTF-8; `data` es un objeto JSON normalizado de ≤64 KiB; sin `id:` cada emisión tiene un `part_id` nuevo. El contador de 256 emisiones es un `:atomics` por call que comparten sus hooks y la tool. Sin stream devuelve `:ok` tras validar y contar, así el comportamiento no depende de que haya consumidor. Nunca entra en la historia, los resultados ni los registros. La opción de run y de petición de Server `child_events: :none | :all` hace que `run_child/4` dé al hijo un sink que envuelve sus eventos como `:child` (sin volver a envolver los de un nieto) y que herede `stream_text`, `tool_call_deltas` y `child_events` salvo que se pasen. El Server publica un elemento hijo como un Event de su tipo con el linaje del hijo, y no guarda en el buffer los `tool_data` transitorios.
- **Alternativas:** descartar y contar ante un consumidor lento (riesgo 5 de la propuesta; se mantiene la entrega síncrona por la cota de memoria y se documenta que consume el timeout de la tool); errores con `ArgumentError` para opciones inválidas (una tool fallaría por un dato de UI; el retorno tipado no altera el outcome); anidar `{:child, _, {:child, _, _}}` por nivel (el linaje ya identifica al nieto).
- **Impacto y migración:** aditivo. Nuevo campo privado `events` en `RunContext`, tipo de elemento y de Event `:tool_data` (contenido `data`, que `Event.strip_content/1` anula) y elemento `{:child, linaje, elemento}`. `child_events` no se admite en hojas durables (igual que `stream_text`), y `run_child/4` ya rechaza los runs durables. Sin cambios en formatos persistidos.
- **Evidencia:** `tool_data_test.exs` (orden y `part_id` de dos emisiones, la 257 da `:tool_data_limit` y el outcome no cambia; datos inválidos con y sin stream; `:not_in_tool_call` fuera de una tool; hijo con linaje y elementos con `:all` y nada con `:none`; nieto una sola vez con su padre y la raíz; Server con eventos del hijo y buffer sin el transitorio), el catálogo de `strip_content` en `event_stream_contract_test.exs` y `bin/check --partitions 9` (2.524 pruebas, 73 exclusiones).

### 2026-11-24 — Una capability responde por el modelo o deniega una tool (K4/K5 corte 10)
- **Problema:** una capability solo podía transformar o fallar. Una caché de respuestas, un fallback ante un proveedor caído o una sesión de solo lectura tenían que envolver el modelo o la tool del host, o usar `Permissions`, que es autoridad persistida y no depende del contexto de la capability.
- **Decisión:** `before_model_request` puede devolver `{:skip, response}`, `on_model_request_error` `{:recover, response}` y `before_tool_call` `{:skip, {:deny, msg}}`; los tres cortan la cadena de su fase. La respuesta aportada se valida como respuesta final del modelo (texto y thinking, finish `nil`/`:stop`, sin continuación de proveedor) y el uso lo fija el runtime: cero explícito en el skip, que no admite petición, y `nil` en el recover, cuya petición conserva lo registrado. Los hooks de error pasan a correr tras cerrar la petición fallida, como los `after_model_request` tras una aceptada, para que la recuperación no continúe el run dentro del span y la telemetría de esa petición. El deny no consulta la autoridad: solo puede restar. En frames 10/11 se registra como `call_reject` con la razón nueva `"capability_denied"` (fuente host sin preparar); la verificación reconstruye el return denegado desde el mensaje y lo compara byte a byte. `skip` y `recover` fallan en un run durable con `{:unsupported, {:capability_skip | :capability_recover, :continuation}}`.
- **Alternativas:** permitir tool calls en una respuesta aportada (el lote necesita un `model_request_id` admitido en `ExecutionScope` y una fase de modelo en el journal); persistir skip/recover en runs durables (exige una fase nueva de respuesta sin petición en el journal; queda para 3.x, como dice la propuesta); un deny que pase por `Permissions` (dependería del orden de la lista y concedería una autoridad persistida que la capability no tiene); guardar el mensaje en `control.error` (el vocabulario de errores portables limita a 512 bytes y un deny no es un error).
- **Impacto y migración:** aditivo para las capabilities. Cambia cuándo corre `on_model_request_error`: tras cerrar el span y la telemetría de la petición, cuyo `reason` de `[:exagent, :model, :request, :exception]` es ahora siempre el fallo de la petición y no el resultado del hook. Formato persistido: valor nuevo `"capability_denied"` en `reason` de `call_reject` y en la fuente host sin preparar de frames 10/11 (ningún release publicado lo leía). Detalle en `[Unreleased]` y en la guía de migración.
- **Evidencia:** `capability_answers_test.exs` (skip sin llamada al modelo, sin peticiones ni telemetría, con uso cero y `after_model_request`; respuestas inválidas sin IO; skip y recover durables `:unsupported`; recover con `:partial`, `request_count: 1` y la excepción de la petición; plazo sin hook; deny sin aprobador, efecto ni hooks posteriores; mensaje vacío, de 4097 bytes o no binario; run durable y composición con `"capability_denied"` verificado, que falla con `:invalid_record` si se altera el contenido) y `bin/check --partitions 9`.
- **Seguimiento tras la revisión independiente (2026-11-24):** tres hallazgos confirmados con sondas. (1) El recover descartaba la contabilidad de la petición fallida: con contabilidad estricta y sin uso, o con uso inválido en la respuesta parcial, el run acababa `{:ok, _}` donde una respuesta correcta falla. Ahora la petición fallida conserva su resultado de contabilidad, que solo decide si se recupera, y el run falla igual que con la respuesta del modelo. (2) La regla de «sin lote de tools» solo se validaba antes de `after_model_request`, que podía añadir una llamada: con skip daba un error interno y con recover la tool corría bajo la admisión ya cerrada. (3) Un thinking aportado no tiene la continuación del proveedor y es historia ajena que la siguiente petición de ReqLLM rechaza con `foreign_history: :reject`. La respuesta aportada es ahora solo texto, también tras los hooks posteriores, que fallan con `{:capability_failed, mod, :after_model_request, {:invalid_field, :parts}}`. Evidencia: los casos nuevos de `capability_answers_test.exs` (uso estricto e inválido, hooks que añaden una llamada o thinking a un skip y a un recover sin efecto, thinking rechazado sin IO y un texto aportado que la siguiente petición de ReqLLM envía como historia) y `bin/check --partitions 9` (2.532 pruebas, 73 exclusiones).

### 2026-11-24 — `Memory.capability/2` con preload por intento (K4)
- **Problema:** el preload era un texto que el host concatenaba en `:instructions`. En un `Server` quedaba fijado en el primer turno: el modelo editaba la memoria y en el turno siguiente leía la versión vieja bajo el encabezado «as of the start of this conversation», y podía repetir una inserción. Montarlo con una función de instrucciones obligaba a cada host a resolver el ámbito, degradar el fallo de backend y medirlo por su cuenta.
- **Decisión:** `Memory.capability(memory, opts)` acepta las opciones de `tool/2` y `:preload` (`true` por defecto, `false` o las opciones de `preload/3`), validadas al construir con la misma frontera de opciones. `tools/1` devuelve la tool que construiría `tool/2` (misma definición y huella), e `instructions/2` resuelve el ámbito con el `ctx` y renderiza la memoria una vez por intento, con un encabezado que dice que incluye las ediciones de turnos anteriores. Un ámbito irresoluble lanza la razón de la tool como throw, que el runtime convierte en `{:capability_failed, ExAgent.Memory.Capability, :instructions, {:throw, reason}}`; un fallo de `load` degrada a un aviso y se emite `[:exagent, :memory, :command]` con `command: :preload`. El struct es privado.
- **Alternativas:** una opción `:preload` en `tool/2` (una tool no aporta instrucciones); renderizar en `before_model_request` (cambiaría el texto dentro del run y rompería el prefijo de la caché); devolver un error tipado desde `instructions/2` (el callback no admite errores y añadirlo cambiaría el contrato de todas las capabilities).
- **Impacto y migración:** aditivo. `tool/2` y `preload/3` no cambian. Quien concatenaba `preload/3` en `:instructions` puede pasar a `capabilities: [Memory.capability(memory, scope: ...)]` y quitar la tool de `:tools` (otra tool con el mismo nombre lanza `ArgumentError`). Nuevo valor `:preload` en el metadato `command` de la telemetría. Sin cambios en formatos persistidos.
- **Evidencia:** `memory_capability_test.exs` (opciones desconocidas, también dentro de `:preload`; misma definición que `tool/2`; segundo run con historia que ve la edición entre turnos y sin `<memory>` en la historia; presupuesto y prioridad; `preload: false`; ámbito irresoluble sin petición; backend caído con aviso y telemetría) y `bin/check --partitions 9`.

### 2026-11-24 — Plazo propio de la admisión de una tool (K3 C4)
- **Problema:** el hook before, la validación, los permisos y el `:approve` síncrono corrían en la tarea de la tool bajo su mismo timeout. Una aprobación lenta consumía el plazo del efecto, y matar la tarea dejaba `:unknown` aunque la tool no hubiera empezado: el host tenía que reconciliar un efecto que nunca ocurrió.
- **Decisión:** la admisión tiene un presupuesto igual al timeout de la tool, dentro del deadline del run, y el timeout del efecto cuenta desde su despacho. Justo antes del efecto la tarea avisa al owner del lote y espera su acuse; después rearma su temporizador. El owner clasifica una tarea parada: con resultado confirmado, su parte; despachada, `:unknown`; sin despachar, `:not_executed` con `{:tool_admission_timeout, name}` si fue el plazo (otra salida conserva `{:tool_execution_failed, name, {:exit, r}}`). Cada tarea arma siempre sus temporizadores; el timeout de `Task.async_stream` pasa a `min(deadline, 2 × el mayor)` y solo los respalda. Un resultado aportado de una diferida cuenta como despachado. Frames 10/11 no cambian.
- **Alternativas:** un aviso sin acuse (el owner podría leer la salida de la tarea antes que el aviso y declarar `:not_executed` un efecto empezado); una opción `:approval_timeout` (sin consumidor; una revisión larga va por la aprobación persistida, C7).
- **Impacto y migración:** una llamada puede tardar hasta dos veces su timeout. Lo que antes era `:unknown` con `{:tool_execution_failed, name, {:exit, :timeout}}` durante la admisión pasa a `:not_executed` con `{:tool_admission_timeout, name}`; nunca al revés. Sin cambios en formatos persistidos. Detalle en `[Unreleased]` y en la guía de migración.
- **Evidencia:** `tool_admission_test.exs` (aprobación más lenta que el timeout sin efecto; 0,6× de admisión y 0,6× de efecto con éxito; efecto que se pasa tras aprobarse, `:unknown`; hook before lento; deadline del run) y `bin/check --partitions 9`.

### 2026-11-24 — Firmas de Gemini ligadas a su contenido (K7.5, revisión)
- **Problema:** la revisión independiente de `cc7f160` reprodujo tres defectos de firma y uno de opciones. Un thought firmado con el texto editado se reenviaba con la firma original (el item solo guardaba índice y firma). Las firmas se emparejaban con los thoughts por conteo sobre el contenido que muestra stock, que en stream une los thoughts, en buffered quita los vacíos del contenido y en stream los descarta: una firma podía acabar en otro thought, y la misma respuesta se aceptaba o rechazaba según el transporte. `reasoning_effort` `max`/`xhigh`/`none` se aceptaba y stock lo remapeaba.
- **Decisión:** el item `gemini_signature` lleva `content_sha256` (hex del SHA-256 del texto en thought y texto; nil en una llamada, cuyos argumentos son la historia canónica como en todos los perfiles). Al reenviar, una parte cuyo hash ya no coincide viaja sin firma. Los thoughts se construyen desde los reasoning details de stock, que conservan texto y firma por parte (buffered) o por fragmento (stream); en stream, una firma cierra el thought que acumulan los fragmentos anteriores. El texto de thinking que muestra stock debe ser el de los details. El esfuerzo se limita a los niveles que stock envía tal cual según el catálogo.
- **Alternativas:** fallar con `:invalid_history` ante contenido editado (rompería conversaciones con capabilities que redactan partes legítimamente; Gemini solo exige de vuelta la firma de la llamada); reenviar el thought desde un texto guardado en el item, como Anthropic (duplica el texto en la continuación sin ganar nada: Gemini no exige reenviar thoughts); parsear el SSE crudo para conservar los límites de parte (parser privado, prohibido).
- **Impacto y migración:** el formato del item cambia dentro de la ventana 3.0 (ningún release publicó `:gemini_v1`); un item sin `content_sha256` no es un item v5 válido. Límite que queda: stock descarta en stream un thought vacío con su firma, sin rastro. Detalle en `[Unreleased]` y en known-limits.
- **Evidencia:** `req_llm_gemini_test.exs` (thought y texto editados: el thought no se reenvía y el texto va sin firma, la llamada conserva la suya; hash ausente, hash en una llamada y campo ausente fallan cerrado; en `:stream` y `:fragmented` la firma cierra «A.B.» con el texto intercalado; buffered conserva un thought vacío firmado y lo reenvía; esfuerzos rechazados y `minimal` del catálogo), 34 pruebas, y `bin/check --partitions 9`.

### 2026-11-24 — Perfil `:gemini_v1` en 3.0 (K7.5)
- **Problema:** Google solo tenía `:text_v1` (texto buffered, sin tools ni stream) y K7 aplazaba `:gemini_v1` a 3.1. El titular lo pidió en 3.0. Stock ReqLLM 1.31.0 codifica la Gemini API (`generateContent`, `streamGenerateContent?alt=sse`), pero las sondas sobre fixtures muestran seis huecos: un tool_choice `%{type: "tool"}` se manda como `AUTO`; las penalties se aceptan y no se envían; un candidato sin `finishReason` (o un prompt bloqueado sin candidatos) se lee como stop; una firma perdida se sustituye en silencio por el placeholder que salta la validación; el reenvío nativo genérico perdería la firma del texto y de las partes thought; y `message_metadata` guarda una copia cruda del turno (`google_tool_history`).
- **Decisión:** `:auto` resuelve `:google` (wire nil) a `:gemini_v1`, con tools, stream y ambos modos, y sin native. La continuación v5 guarda un item `gemini_signature` por parte firmada; la petición exige que cada parte conserve su firma y que no falte ninguna antes del IO (`:invalid_history`), y con reasoning una respuesta con la primera llamada sin firmar se rechaza sin efectos. El adapter traduce la forma del tool_choice a la que stock lee, rechaza las penalties y solo deja autorizar a `STOP`. Las partes thought van delante, como las reenvía stock, y `google_tool_history` no se persiste.
- **Alternativas:** dejar Gemini en 3.1 (decisión revocada por el titular); confiar en stock (ejecutaría tools con un terminal truncado y perdería firmas); escribir el cuerpo propio (prohibido: solo stock).
- **Impacto y migración:** una conversación Google guardada con 3.0-candidate o 2.x en `:text_v1` da `{:continuation_mismatch, :target}` con el perfil nuevo: se sigue con `profile: :text_v1` o se envía portable con `foreign_history: :portable`. Un modelo Google con tools deja de lanzar `ArgumentError`. Arreglo de contabilidad para todos los perfiles: un uso sin ninguna dimensión facturable disponible ya no da coste `partial` con subtotal 0, sino `unavailable`. Límites: las llamadas paralelas sin firma llevan el placeholder de stock; los ids no se reenvían; `additionalProperties` no llega al proveedor; el coste queda `partial` mientras no haya evidencia de cache write (como en OpenAI). Detalle en `[Unreleased]` y en la guía de migración.
- **Evidencia:** `req_llm_gemini_test.exs` (R1.2 en `:buffered`, `:stream` y `:fragmented`; firmas byte a byte, manipulación y firma perdida antes del IO; primera llamada sin firmar sin efectos; ajena portable; usage a cero desconocido y conteos de cache y thoughts; `ANY` con nombre en el paso final; penalties; `thinkingLevel`; binding v2) y `bin/check --partitions 9`.

### 2026-11-24 — `prompt_cache` de Anthropic con las opciones stock (K7, G3)
- **Problema:** `prompt_cache` solo admitía OpenRouter y OpenAI. Con Anthropic directo, `new/1` lanzaba `ArgumentError`, el caso 33 de ChatApp no aplicaba y una aplicación con instrucciones largas pagaba el prefijo entero en cada turno. ReqLLM 1.31.0 stock ya trae `anthropic_prompt_cache`, `anthropic_cache_messages` y `anthropic_prompt_cache_ttl`.
- **Decisión:** en Anthropic, `true` o `[ttl: "5m" | "1h"]` activa esas opciones del provider. Stock pone `cache_control` en la última tool, el último bloque de system y el último mensaje (3 breakpoints de los 4 que admite la API) y añade su cabecera beta. `[key:]`, un `ttl` desconocido o repetido lanzan `ArgumentError`. Las lecturas (`cache_read_input_tokens`) ya se normalizan como `details["cached_tokens"]` exactos. Sigue fuera del binding.
- **Alternativas:** marcar breakpoints propios reescribiendo el cuerpo (no es stock ni tiene un consumidor que lo pida); `prompt_cache: [breakpoints: ...]` configurable (sin consumidor; el esquema stock cubre el prefijo estable de instrucciones, tools e historial).
- **Impacto y migración:** aditivo. Lo que lanzaba `ArgumentError` en Anthropic se acepta, y el mensaje del resto de providers cita los tres que admiten caché. Las opciones de la caché se fusionan con `provider_options` y ganan en sus claves. Por debajo del mínimo cacheable del modelo, la API no cachea ni falla: `cached_tokens` queda en 0.
- **Evidencia:** `req_llm_profiles_test.exs` comprueba el cuerpo enviado (3 `cache_control` con ttl, segunda petición, `true` sin ttl, binding igual y rechazos); `real_providers_test.exs` «prompt cache reads the prefix of an earlier turn» lee caché en un turno posterior con OpenAI y Anthropic directos (suite 25/25); ChatApp 33 con `anthropic:claude-haiku-5-5` marca las tres peticiones y lee 1994 y 2080 tokens en frío. Evidencia en `.exagent-local/checks/prompt-cache-live/`.

### 2026-11-24 — MCP stdio en `2025-06-18` con `initialize` validado (K2, G3)
- **Problema:** stdio pedía `2024-11-05` sin validar el `initialize` (un `%{}` bastaba) y HTTP usaba `2025-06-18` con validación. K2 lo dejó así hasta tener evidencia con servidores reales, porque el binding persistido de stdio guarda `"2024-11-05"` y cambiarlo impediría restaurar registros 2.x. `structuredContent`, que el cliente ya lee, es de `2025-06-18`.
- **Evidencia nueva:** dos servidores oficiales de terceros, `@modelcontextprotocol/server-everything` 2.2.1 (npm) y `mcp-server-time` 2026.11.4 (PyPI), negocian `2024-11-05`, `2025-06-18` y `2025-11-25` y devuelven un `initialize` completo; el SDK oficial de Python 2.2.0 también negocia `2025-06-18` por stdio.
- **Decisión:** stdio pide `2025-06-18` y valida el `initialize` con el mismo comprobador que HTTP. Sin binding acepta la respuesta en `2025-06-18`, `2025-03-26` o `2024-11-05`, revisiones cuya superficie de tools implementa el cliente. Una forma inválida da `:invalid_initialize`; otra revisión, `:unsupported_protocol_version`. Con binding, el cliente pide la revisión fijada y exige la misma (`:mcp_protocol_binding_mismatch`). El binding de stdio admite `protocol_version:` (una de las tres; `2025-06-18` por defecto). HTTP lo rechaza y sigue fijo.
- **Alternativas:** dejar `2024-11-05` (versión antigua, sin validación y distinta de HTTP); exigir solo `2025-06-18` sin binding (rompe servidores construidos con SDK anteriores a mediados de 2025 sin ganancia para las tools); aceptar al restaurar un binding `2024-11-05` con un cliente `2025-06-18` (debilita la huella de C7: el binding promete la revisión).
- **Impacto y migración:** un servidor stdio que devolvía un `initialize` incompleto falla al arrancar. Un registro 2.x con tools MCP stdio enlazadas se restaura con un cliente que pasa `protocol_version: "2024-11-05"` en `:continuation_binding`. Es una capa de compatibilidad: consumidor, los registros 2.0–2.3 que 3.0 promete restaurar; retirada, cuando el host los haya drenado o en la major que deje de restaurar 2.x. Las huellas de tools stdio enlazadas nuevas cambian. Detalle en `[Unreleased]` y en la guía de migración.
- **Evidencia:** `client_test.exs` («stdio protocol revision»: revisiones aceptadas, rechazos antes de `initialized`, pin y mismatch, opciones inválidas) y `continuation_binding_test.exs` (huella nueva y huella 2.x conservada con el pin); arnés opt-in `test/support/mcp_real_servers/` contra los dos servidores en bubblewrap (sin red, sin home, sin `/run`), con descubrimiento, schemas reales, llamadas, aviso de imagen, `isError`, deny/ask/approve/allow, validación local sin IO y clientes enlazados en `2025-06-18` y `2024-11-05`; arnés del SDK oficial 5/5 perfiles.

### 2026-11-24 — Contratos que destapó la migración de ChatApp (G3)
- **Problema:** al migrar ChatApp a 3.0 con perfiles directos aparecieron dos contratos sin cerrar. `Models.ReqLLM.new/1` decía validar todas las opciones sin IO, pero `prompt_cache` solo comprobaba el tipo: un `prompt_cache` en Anthropic fallaba en la primera petición, después de las capabilities. `Jobs.list/1,2` y las respuestas de `status`/`wait`/`cancel`/`start` ya devolvían tuplas etiquetadas y `{:error, :unavailable}`, sin entrada en el changelog ni en la guía de migración.
- **Decisión:** `new/1` resuelve `prompt_cache` contra el provider del catálogo y lanza `ArgumentError` con lo que admite ese provider. La comprobación de la petición se queda como guard para structs cambiados (no se puede demostrar que sobre). Las respuestas de Jobs no cambian: se documentan como contrato 3.0.
- **Alternativas:** mantener el error en la petición y corregir solo el texto (deja una configuración inválida que consume una admisión); devolver `{:error, _}` desde `new/1` (rompe la regla común de constructores: configuración inválida → `ArgumentError`).
- **Impacto y migración:** quien construya modelos desde configuración de usuario captura `ArgumentError` o valida al arrancar; quien compare `Jobs.list/1` con una lista hace `{:ok, jobs}`. Sin cambios en formatos persistidos ni en el binding. Detalle en `[Unreleased]` y en la guía de migración.
- **Evidencia:** `req_llm_envelope_test.exs` (OpenAI `[key: ""]`/`[ttl: …]` y Groq en construcción; guard de la petición con struct cambiado) y `req_llm_openrouter_routing_test.exs` (claves y `ttl` inválidos, duplicados); `bin/check`.
- **Tools strict en Responses:** en G3, GPT-6 Luna omitió el sobre obligatorio en llamadas paralelas con `strict: false` (0 de 18 llamadas en sondas con ReqLLM stock y el caso 34 de ChatApp) y lo respetó con `strict: true` (18 de 18). R1.2 no cambia: el sobre sigue siendo obligatorio y su ausencia, fatal. Responses envía `strict: true` solo cuando la reescritura strict de stock deja el schema igual (sin propiedades opcionales y con palabras clave comprobadas contra la API: `anyOf` con `enum [null]`, arrays de objetos con `pattern`/`enum`/cotas, objeto vacío y `type: [T, "null"]`). Una tool con propiedades opcionales u otras palabras clave sigue con `strict: false` y conserva el riesgo; `:chat_tools_v1` no cambia porque no se ha cualificado en 3.0. Alternativas descartadas: aceptar argumentos sin sobre (rompe R1.2) y reescribir propiedades opcionales como nullable (cambia el schema lógico). Evidencia: fixture de cuerpos `strict` por forma de schema, el caso real `parallel tool calls keep the envelope` (OpenAI y Anthropic) y la cualificación de Responses repetida (14/14 en effort `low` y `high`).
- **Línea de instrucciones de Skills:** en el caso 31 de ChatApp, con la instrucción «without calling tools you do not have», Luna respondió una petición de CircleCI sin cargar la skill que la describe (0 de 3 con `strict` y 1 de 3 sin él); con una línea de sistema que apunta a `load_skill`, 3 de 3. `Skills.Gate.instructions/2` añade esa línea constante; el catálogo sigue en la descripción de la tool (cacheable) y la historia no cambia.
- **PDF en OpenAI Responses (aditivo):** el guard de documentos rechazaba PDF para `:openai` en cualquier perfil, aunque el ReqLLM stock codifica `input_file` en Responses y el catálogo declara `:pdf`. Se abre solo para `:openai_responses_v1`, tras probarlo: fixture del cuerpo `input_file` y caso real `PDF document input` con `openai:gpt-6-luna` y `anthropic:claude-haiku-5-5`. OpenAI Chat y `:text_v1` siguen rechazando (sin evidencia).
- **Resultado de G3:** ChatApp, 35 escenarios con `openai:gpt-6-luna` y 33 con `anthropic:claude-haiku-5-5` (08 y 33 no aplican a Anthropic), en una ola con huella única. Los defectos del arnés (admisión del 27 antes de la pausa paralela, y una entrada de paso mapeado que competía con la instrucción del paso) se corrigieron en ChatApp sin cambiar oráculos. `is_error` queda aceptado por los dos proveedores (caso real `tool error result continues the run`).
- **Imágenes con URL `data:`:** el adapter pasaba cualquier `image_url` como URL; el ReqLLM stock la codifica en Anthropic como `source: {type: "url"}` y Anthropic responde 400 a una URL `data:` (smoke 09 de ChatApp con Haiku). Una URL `data:` base64 de imagen se decodifica y se envía como bytes stock (base64 en Anthropic, data URL en Responses); otra URL `data:` falla con `:invalid_image_url` antes de IO. Evidencia: fixture de cuerpos de los dos providers y caso real `image input from a data URL` con `openai:gpt-6-luna` y `anthropic:claude-haiku-5-5`.

### 2026-11-24 — Demo de aprobación completa (K6 C6)
- **Problema:** `approval_demo` solo aprobaba o denegaba una nota; C6 exige editar, denegar con mensaje y aportar un resultado tras reiniciar, y no había comprobación sin navegador.
- **Decisión:** un lote guionizado con dos tools `requires_approval` y una diferida `:external`; los formularios y el selftest comparten `ApprovalDemo.Reviews`; la escritura que deja el run listo y su wake-up de Oban van en una transacción. El selftest reinicia VM y PostgreSQL entre las decisiones y el resultado.
- **Alternativas:** `Phoenix.LiveViewTest` (exige `lazy_html`, con un NIF que se descarga fuera de hex.pm); `curl` (LiveView necesita websocket).
- **Impacto y migración:** solo la demo (directorio y marcador nuevos). Sin cambios de librería ni de formatos.
- **Evidencia:** `EXAGENT_DEMO_SELFTEST=1 bash examples/approval_demo/run.sh` (exit 0; una fase fallida da exit 1) y un recorrido por el websocket real del LiveView con reinicios del lanzador.

### 2026-11-24 — Documentación de la 3.0 (ola 2)
- **Problema:** README de 681 líneas que duplicaba las guías, textos de 2.x que contradecían la 3.0, jerga interna en docs de usuario y guías con forma de registro de QA.
- **Decisión:** el README es la entrada breve y el moduledoc de `ExAgent`; las guías enseñan tareas y los moduledocs son la referencia contractual. El contrato de resultado y las reglas de opciones viven en una sola fuente (getting-started). La migración presenta primero 2.x → 3.0. Los estados del registro de Continuation (ciclo de vida) se distinguen de los estados de resultado de una run (`:succeeded | :paused | :failed | :cancelled`).
- **Impacto:** sin cambios de código ni de formatos persistidos; la sonda de documentación cubre los bloques que quedan.

### 2026-11-24 — Coherencia de API: campos del agente, instrucciones dinámicas y handoff
- **Problema:** `ExAgent.new(output:, model_settings:)` guardaba en `output_type` y `settings`, así que `%{agent | output: x}` lanzaba `KeyError`; unas instrucciones calculadas exigían escribir una Capability; `Coordination.handoff/2` era un alias de `Session.handoff/3` que perdía `:timeout` y documentaba errores que no devuelve.
- **Decisión:** los campos llevan el nombre de su opción, sin alias. `:instructions` acepta funciones del `RunContext` evaluadas por el mismo camino que `instructions/2` (una vez por intento, en orden, antes de las de capabilities, registradas en el request persistido y fuera del historial). Solo queda `Session.handoff/3`. `stream_text` sin `:pubsub` no se rechaza: el buffer de `events_since/2` es su destino.
- **Alternativas:** alias de los campos viejos (dos nombres por concepto, sin consumidor); intercalar funciones entre strings (los strings viven en el historial y no admiten posición relativa); rechazar `stream_text` sin PubSub (rompe el sondeo con `events_since/2`, y el llamador no ve la configuración del Server).
- **Impacto y migración:** renombrar accesos y actualizaciones del struct; sustituir `Coordination.handoff/2` por `Session.handoff/3`. C7 y la restauración no cambian. Detalle en `[Unreleased]`.
- **Evidencia:** `capability_v2_test.exs` (instrucciones dinámicas), `output_schema_contract_test.exs`, `structured_output_test.exs`, `coordination_test.exs`, `server_test.exs`.

### 2026-11-24 — Cierre definitivo, bandeja coherente y opciones keyword (K6, revisión final)

- **Problema:** un `:cancel` con una solicitud de un run anterior cancelaba el vigente; tras `cancel`/`expire`, `reconcile` o `supply_result` devolvían el run a `ready`; una diferida junto a una llamada incierta quedaba inalcanzable; el replay de `supply_result` dependía de otras decisiones; `list_runs`/`prune_page` tomaban un mapa.
- **Decisión:** el último recibo `cancel`/`expire` del run vigente sin `claim` posterior cierra el run; resolver deja `uncertain`, ese cierre, `pending` (diferida abierta), `expired` (plazo vencido) o `ready`. `:cancel` por solicitud exige su aprobación en la ejecución vigente y el target sale del registro. El comando `supply_result` lleva solo la diferida y los bytes del `ToolReturn`. Opciones keyword con `ArgumentError`.
- **Alternativas:** un campo persistido de cierre (versión nueva); mantener `ready` y confiar en el host.
- **Impacto y migración:** sin formato nuevo; los registros 2.x (recibos con `run_id`) siguen restaurando. Migrar los mapas de `list_runs`/`prune_page`.
- **Evidencia:** `continuation_{deferral,decisions,inbox,approval,cleanup}_test.exs`, `structural_admin_test.exs`.

### 2026-11-24 — Ciclo de vida F3: no entrega al parar, parada ordenada y valla en espera
- **Problema:** una petición que llegaba durante la expulsión por inactividad salía `:result_unconfirmed` y no se reintentaba. Un Server pausado y superado admitía turnos que nunca iban a correr. `Conversations.stop` descartaba la cola sin eventos. El propio intento caído se tomaba por un supersede.
- **Decisión:** un Server que sale con `{:shutdown, :idle | :superseded | :stopped}` ya respondió todo lo que leyó, así que esa salida significa no entrega (`:unavailable`) y `Conversations.call/4` reintenta. La expulsión espera un buzón vacío. Un Server de continuación en espera relee la valla en cada tick, o al admitir si no tiene temporizador, y al quedar superado cancela su cola. Una parada del host cancela en orden con razón `:stopped` y sin IO de Store. El intento propio (`record_id`, `run_id`, `attempt_id`) se adopta.
- **Alternativas:** tratar toda salida como no confirmada (rompe el reintento seguro); bloquear la expulsión con trabajo en vuelo sin leer el buzón (deja la carrera); persistir en `terminate/2` (efecto no confirmado, contra C7); `@derive Inspect` y un `handle_call` comodín (pertenecen a otra corrección).
- **Impacto y migración:** `[Unreleased]` del changelog y `guides/migration.md`. Los monitores de `stop/3` ven `{:shutdown, :stopped}`. Sin formatos nuevos; los registros 2.0–2.3 siguen restaurando.
- **Evidencia:** `conversations_test.exs` y `continuation_server_test.exs` (cinco regresiones), `published_continuation_restore_test.exs`.

### 2026-11-24 — Correcciones de revisión de F4: alcance, huella y gate
La fixture cubre todo lo que un run ejecuta en su nombre: workflows por `root_options`, y revisores y resumidores síncronos por fixture ambiente; un fallo de fixture en una revisión falla cerrado. La huella v1 incluye el binding estático y excluye `timeout`, sin versión nueva porque F4 no se publicó. Se graban los fallos deterministas y el gate decide; un run que esquiva la fixture no se escribe. Las denegaciones del guard y los miss anidados salen con 2. El lector del informe no depende de átomos cargados.

### 2026-11-24 — Fallos confirmados de paso y resultados coherentes de workflow (revisión final K8/F5/K7.6)

- **Problema:** un paso o rama que agotaba `max_steps` quedaba `running` con el registro `claimed`, la relectura daba `:continuation_not_ready` y `:collect` abortaba; en Flow el motivo vivo era el mapa portable; `step_result` no tenía `output_name`; `Coordination.Result` añadía claves fuera del struct; `Toolset` solo reservaba `final_result` exacto.
- **Decisión:** transición `node_fail` en Frame10/11, certificada solo por el frame (paso en `request`, último lote consumido, `run_step >= max_steps`), con error portable fijo; el fatal se selecciona como los de salida y retención. Los demás fallos del run siguen sin escritura terminal. Flow devuelve el motivo vivo de la rama del fatal. `output_name` se lee de la resolución de salida persistida. Claves declaradas. `Output.reserved?/1` en `Toolset`.
- **Alternativas:** marcar `:failed` solo en la proyección viva (registro bloqueado y `:collect` roto); confiar en el texto del error (viola «ningún error autoriza una escritura terminal»); campo `output_name` persistido (innecesario: la evidencia ya existe); certificar límites y validador ya (estado persistido nuevo, 3.x).
- **Impacto y migración:** `[Unreleased]`, `guides/coordination.md`, `guides/tools-and-output.md`, known-limits; un nodo 2.x que lea un registro con `node_fail` lo rechaza.
- **Evidencia:** `sequence_run_test.exs`, `flow_runtime_test.exs`, `toolset_test.exs`; frame10_*, flow_*, composition_*, delegation_runtime_* y `published_continuation_restore_test.exs` en verde.

### 2026-11-24 — Informes de caída sin contenido y reanudación generada robusta (F1, F2)
- **Problema:** en OTP 27+ el informe de caída imprime los argumentos del stacktrace, que `format_status/1` no filtra: una llamada desconocida a Server volcaba el estado, historial incluido. El chat generado arrancaba Conversations después de Oban y el worker cancelaba `:unavailable` con `max_attempts: 1`, de modo que la continuación quedaba `:approved`. Además: denegar sin motivo fallaba, un UUID en mayúsculas no recibía eventos, el instalador cableaba un `Agents` ajeno y añadir Igniter después dejaba `ExAgent.Install` sin compilar.
- **Decisión:** los estados de Server, Session y Jobs derivan `Inspect` solo con ids y estado, y Server responde `{:error, :unsupported_request}` a una llamada desconocida. El instalador pone Conversations tras el Repo y antes de Oban, lee el PubSub del entorno del Endpoint, da un issue ante un `Agents` sin `server_options/1` y, sin Igniter, define un `ExAgent.Install` vacío. El worker devuelve el error para `:unavailable`, `{:start_failed, _}` y `{:restore_failed, _}`, y Oban reintenta con backoff hasta 20 veces (reentrega segura por C7). Denegar en blanco usa el mensaje por defecto; el topic usa `row.id`; `Runtime.pending` añade `:call_id` y un `:operation_id` por lectura.
- **Alternativas:** `{:snooze, _}` para los transitorios (el motor Basic devuelve el intento al posponer, así que la espera no tendría cota); redactar en `format_status/1` (no alcanza al stacktrace); `:before` en Igniter (no existe).
- **Impacto y migración:** `[Unreleased]`; las apps ya generadas portan a mano el orden del hijo, el worker, `show.ex` y `pubsub/0`. Sin formatos persistidos nuevos.
- **Evidencia:** `runtime_test.exs`, `continuation_server_test.exs`, `exagent_install_test.exs` (golden, issue, subproceso sin Igniter) y el consumidor `gen-live` offline 8/8; `published_continuation_restore_test.exs` en verde.

### 2026-11-24 — Uso con evidencia, diagnóstico acotado y terminal incompleto (revisión K5/K7)
Stock rellena con cero lo omitido; una dimensión ReqLLM solo es `available` con `usage_reported`, un conteo de cache positivo o el detalle de reasoning del proveedor (nunca en Anthropic), y cada perfil de tools declara su semántica de input. Un coste calculado con una dimensión facturable desconocida es `partial`; el cargo del proveedor no. `[:run, :exception]` y `strip_content/1` usan `ErrorProjection.diagnostic/1`: `error_payload/1` lleva `diagnostic` junto a la proyección de UI. Un `{:incomplete_response, f}` del adaptador es `:stop` con sus tokens, como en un modelo propio. Sin formato persistido nuevo: `diagnostic` es un campo aditivo de eventos y health.

ReqLLM 1.31 de serie no conserva si OpenAI informó los tokens de caché, así que el coste de OpenAI sin evidencia de caché es `partial`: el subtotal se calcula con toda la entrada a tarifa completa, cota superior que mantiene conservadores los presupuestos estimados. Recuperar el coste exacto exige que ReqLLM exponga esa evidencia (cambio upstream, no un parche local).

### 2026-11-24 — Retirada de las macros de ejemplo (F1.4/G1)

El chat generado sustituye las macros que exigían callbacks del host y leían
registros crudos. El perfil de consumidor vigente es `gen-live`. La guía de
migración cubre las copias ya generadas, el ACK incierto y la proyección al DOM.
La retirada no cambia el formato persistido ni el despacho de runs sin Server.

### 2026-11-24 — Correcciones de revisión de la candidata F1/F2/F4

La proyección por campo content revelaba partes internas y la pérdida del ACK
se mostraba como rechazo. Ambos golden y el consumidor PostgreSQL ejercitan la
proyección y correlación. El límite de cassette se aplica al añadir cualquier
entrada de un intento, sumando target y grading. Un fallo de fixture del juez
marca el score en memoria para el gate de CI y conserva el formato portable v1.
La caducidad procede de la misma revisión que los argumentos redactados.
Los hosts con código generado incorporan los cambios a su LiveView.

### 2026-11-24 — Instalador y chat propiedad del host (F1)

Igniter opcional aporta las tareas del paquete y permite repetir la instalación.
La aplicación controla la identidad del usuario, las rutas, la tabla de propietarios y
la transacción que registra la decisión y encola la reanudación. El worker
recupera el propietario desde PostgreSQL. Las plantillas consumen la API pública
de Conversations y un códec sin estado de ReqLLM. La DDL inicial del Store
tiene versión estable para que el host controle el rollback. Los registros existentes
siguen siendo válidos. Evidencia en los golden y el perfil de consumidor `gen-live`.

### 2026-11-24 — Activación local y ciclo de vida (F3.1, F3.3)

El registro manual no resolvía la carrera de arranque ni el crecimiento de
procesos ociosos. Conversations usa hijos temporales y restaura bajo demanda
desde el Store. Un Server independiente conserva el timeout infinito. El evento
`:server_stopped` comunica `:idle` o `:superseded`. Los conflictos de checkpoint
mantienen el resultado para reconciliación, también al abortar un turno.
No cambia el formato persistido. Evidencia en las pruebas de Conversations,
Server, continuaciones y Runtime. El registro entre nodos queda para 3.1.

### 2026-11-24 — Identidad y aprobación de toolsets (F5)

Un glob podía dejar de pedir revisión tras renombrar una tool. Se elige un suelo
de aprobación ligado a la definición, con reglas por nombre final y prefijos
explícitos para resolver colisiones entre servidores. Sustituir `kind: :unapproved`
por `requires_approval: true`. La huella incluye el flag solo al activarlo y la
identidad remota MCP solo al renombrarla. Una reanudación con otro mapeo o flag
falla antes del efecto. Evidencia offline en `toolset_test.exs`,
`mcp/continuation_binding_test.exs` y `delegation_runtime_test.exs`.

### 2026-11-24 — Introspección Runtime v1 y diagnóstico OTP (F2)

Server, Session y Jobs exponían contenido en su estado formateado. Ahora
proyectan resúmenes en `format_status/1`. Los consumidores de diagnóstico migran
a `Runtime.info/2`. La historia y los resultados completos siguen en las APIs
autorizadas de la aplicación. Un Registry local mantiene las altas y un índice
ETS permite aplicar el límite en la selección. `Registry.select/2` materializaría
todas las coincidencias en cada consulta. Pruebas de privacidad, paginación y
proyección entre nodos en `runtime_test.exs` y `ets_cluster_test.exs`.

### 2026-11-24 — Resultado de coordinación y evidencia de validación (K8 W3/W6)

Una raíz estructural carece de conversación. Composition y Flow comparten un
struct con la historia y el error en cada paso. El cliente puede releer fallos
sin reclamar el registro. Los errores de argumentos de Frame10/11 conservan un
prefijo ordenado en 4096 bytes y el número omitido. El raw se deriva del JSON
canónico para verificarlo en otra VM. Las filas 2.x con `details: nil` conservan
su mensaje. Migración en el changelog, pruebas en `flow_runtime_test`,
`delegation_runtime_failure_test` y `published_continuation_restore_test`.

Una entrada por decisión de contrato tomada desde la 3.0, la más reciente
arriba. Formato: título con fecha, y luego problema, decisión, alternativas
descartadas, impacto y migración, y evidencia (§2.2), en 5–15 líneas. Las
decisiones anteriores están en [el archivo v2](../archive/2026-v2-development/design-history.md).

### 2026-11-24 — Valla de escritor por snapshot (F3.2)

Dos Servers podían sustituir una conversación confirmada con historia obsoleta.
Comparar solo la revisión del registro durante la escritura dejaba el hueco
anterior a esa lectura. Se comprueba el snapshot de origen y el Server superado
para, con cancelación individual de su cola. El digest distingue snapshots del
mismo paso. Los Stores propios pueden declarar CAS de snapshot y los clientes
deben conservar el candidato exacto para reintentos. Sin migración de datos.
Evidencia en `continuation_server_test`, `store_test` y `store/postgres_test`.

### 2026-11-24 — Aprobaciones y administración de continuaciones (K6)

- **Problema:** dos formas de `decide` con retornos distintos (`%{status, continuation}` frente a
  `%{record, receipt}`), `Server.decide/3` solo por ID, un deny que terminaba el run, aprobar o
  denegar sin editar ni explicar, sin pausa para trabajo externo, Frame10/11 sin deny, cancel ni
  expire, y recibos acumulados por lifetime hasta `:receipt_limit` en un Server duradero.
- **Decisión:** bandeja `pending/2` (aprobaciones y diferidas de una revisión) con binding por item;
  `admin_reply` único; decisiones ricas (`{:approve, args:}`, `{:deny, message:}`) declaradas en
  `decisions`, persistidas con digest y ligadas al intent; deny por llamada; `{:defer, meta}` +
  `supply_result/4` en Frame3 raíz; administración uniforme de Frame10/11 con
  `:unsupported_operation`; `get/2.effects` tipado; recibos ≤1024 por run y compactación en `start`
  con ventana anti-reuso de 64 runs; opciones inválidas → `ArgumentError`.
- **Alternativas:** versión nueva de record/frame (rompe la lectura 2.x sin necesidad: los campos
  nuevos son aditivos y los lectores antiguos los rechazan); binding por revisión completa (impide
  decidir un lote leído una vez); reescribir la llamada del modelo con los args editados (falsea la
  historia); anti-reuso ilimitado (sin cota de recibos).
- **Impacto y migración:** siete rupturas en `[Unreleased]` del changelog y `guides/migration.md`.
  Sin versiones nuevas de record, execution ni frame; 2.0–2.3 se restauran (fixtures 2.3 Frame3 y
  Flow pendientes y Server con 1020 recibos). Fuera de alcance (3.x): editar en Frame10/11,
  diferidas en Composition/Flow, `Tool.new(kind: :external)`, `expires_at`, `decide_many`.
- **Evidencia:** `continuation_decisions_test.exs` (C3a manipulación primero),
  `continuation_deferral_test.exs`, `continuation_inbox_test.exs`, `structural_admin_test.exs`,
  `published_continuation_restore_test.exs` y `event_stream_contract_test.exs`.

### 2026-11-24 — Salida tipada y resultado terminal (K7.6)

El mapa de resultado no distinguía progreso y terminal en el tipo público. Una única
tool de salida impedía elegir entre cambiosets sin codificar la selección en el prompt.
El agente devuelve `%ExAgent.Result{}` y valida cada rama por su nombre. Se conserva
`final_result` para una sola salida y el descriptor previo para sus checkpoints.
Una unión persiste el descriptor v2 con nombre, tipo y huella de cada rama en orden.
Al reanudar se contrasta con la definición del host antes de ejecutar efectos.
Los consumidores pueden conservar los patrones por campo y deben renombrar tools con
el prefijo reservado. Las pruebas de salida y continuación cubren selección, colisión y
reanudación. La cualificación del proveedor real corresponde a G3.

### 2026-11-24 — Fixtures, informes de CI y veredicto razonado (F4)

Las suites dependían de modelos vivos o de guiones que aceptaban cualquier prompt.
El despacho de Model casa la huella de la petición canónica, sin acoplar la fixture al wire.
`exagent.fixture` v1 conserva respuestas y separa intentos y grading; el guard detiene
modelos vivos. `exagent.eval_report` v1 permite comparar un baseline fuera del proceso.
El juez de Eval explica y termina con `VERDICT: PASS|FAIL`; los guiones antiguos pueden
activar `reasoning: false`. Evidencia offline en `test/exagent/eval_fixture_test.exs`.

### 2026-11-24 — Event v2, stream tipado, telemetría sin contenido y `exagent.gen_ai.v2` (K5)

F4 añade `fixture` a la metadata por petición y `exagent.fixture.mode` al span cuando
procede. Cada petición indica si se grabó o reprodujo, también en modo mixto.

- **Problema:** el stream solo daba `{:delta, t}` y el resultado, así que una UI no veía tools, pasos ni
  pausas sin `Server.stream/3` o callbacks `deps.on_*_delta`, tres rutas distintas para lo mismo; los Events
  v1 no tenían linaje, `run_step_finished` solo salía al tener éxito y `run_finished` difundía la historia
  entera (hasta 8 MiB por turno) sin forma de reconectar; `[:exagent, :run, :start]` llevaba el prompt en la
  metadata; no había telemetría por petición, y el perfil OTel v1 usaba nombres propios
  (`exagent.run|model|tool`, `exagent.content.*`) frente a la semconv GenAI.
- **Decisión:** un único sink (`RunEvent`, interno) del run y de sus tareas de tool alimenta el stream tipado
  `{type, data}` (un terminal; `run_step_finished` con `outcome` en cada paso) y los Events v2 del Server
  (`Event.payload/2`, una cláusula por tipo); se retiran `Server.stream/3`, los callbacks de `deps` y `on_event`
  en hojas. Backpressure síncrono: una entrega por demanda y emisor. Events con contenido completo y
  `strip_content/1`; linaje en el sobre; `run_finished` sin `messages` ni `steps`; `event_buffer` acotado con
  `events_since/2` y `{:cursor_expired, actual}`. Telemetría sin contenido, con linaje,
  `[:exagent, :model, :request, *]` y tokens solo si se informaron. OTel `exagent.gen_ai.v2` fijado al commit
  `371eb36a5258cfef7d80328755d5ef65251c2145` de `semantic-conventions-genai` (2026-11-05, la revisión más
  reciente con al menos dos semanas cuyo contenido de span admite la API Erlang 1.x: valores JSON string), sin
  emisión dual; contenido opt-in con campos por atributo semconv y datos con su esquema.
- **Alternativas:** buffer asíncrono en el puente (memoria sin cota o deltas perdidos); `event_content: false`
  por defecto (aditivo en 3.x si hace falta); emisión dual v1+v2 de atributos (duplica coste y no tiene
  consumidor con criterio de retirada); log durable de eventos (3.x, como el buffer de Session).
- **Impacto y migración:** `[Unreleased]` del changelog y `guides/migration.md`. Sin formatos persistidos
  nuevos: los Events no se persisten y los snapshots de Server v4 y Session no cambian. Persistencia (corte 9):
  la forma única de `persistence` y `:checkpoint_pending` ya cumplían §7 y quedan cubiertas por tests. Cortes
  10–11 (`skip`/`recover`/`deny` de capability, `tool_data` y `child_events`) pasan a 3.1.
- **Evidencia:** `test/exagent/event_stream_contract_test.exs`,
  `test/exagent/observability/open_telemetry_test.exs` con `test/fixtures/otel/exagent_gen_ai_v2.json`, suites
  migradas y `bin/check --partitions 9`.

### 2026-11-24 — Contrato SemVer de workflows (K8 W1/W2/W4/W5)

Las opciones producían errores operacionales y los callbacks perdían la causa.
Los constructores y bindings devuelven la definición y su identidad directamente.
La validación ocurre antes del Store. Los callbacks usan retornos etiquetados y el journal
conserva solo el error portable del selector o merge. Eval exige evidencia de un paso.
Un alias para `branches` o admitir dos formas de retorno prolongaría la ambigüedad.
La migración a `steps` y la adaptación de callbacks mantienen las versiones y el fingerprint.
Las pruebas de restauración incluyen bytes de 2.3 con merge versionado. Los workflows en
código con pasos journalizados quedan para 3.x; requieren otro modelo de almacenamiento.

### 2026-11-24 — Modelos multiproveedor: perfil por catálogo, reasoning y continuación v5 (K7.1–K7.4)

- **Problema:** tools y stream solo existían con `:openai`/`:openrouter` y un wire `openai_chat` explícito, así
  que ningún spec de catálogo tenía tools; Anthropic estaba bloqueado incluso en texto multiturno; un modelo
  real pedía ~15 líneas; `reasoning_mode` mezclaba `nil` y `:none`; buffered heredaba `:infinity` y stream
  60 s; Fallback solo saltaba el mismatch de destino y la regla sin continuación cambiaba por perfil.
- **Decisión:** `profile: :auto` resuelto en `new/1` desde proveedor + wire declarado (el normalizado por
  stock), nunca el nombre, y guardado; perfiles nuevos `:openai_responses_v1` (sin estado: `store: false`,
  cifrado reenviado, `max_completion_tokens`, solo `completed` autoriza) y `:anthropic_messages_v1` (thinking
  firmado byte a byte, `auto` con thinking, presupuesto que no cabe rechaza); `:gemini_v1` reservado (entra
  en 3.0 con su propia entrada).
  `reasoning_mode :disabled | :enabled` siempre resuelto, esfuerzo string; `total_timeout` 120 s en ambos
  modos; una regla de continuación con tres clases que Fallback salta; capacidades estáticas en
  `ExAgent.new/1`; credenciales por petición solo en la forma de una línea; binding v2 y continuación v5
  con lectores v1–v4 y binding v1 canonicalizado.
- **Alternativas:** parser o fork (prohibido); capacidades por nombre (se rompe con cada modelo); un perfil
  genérico que confíe en stock (ocultaría `store`, el tool_choice forzado y la pérdida de argumentos);
  `:portable` por defecto (Fallback dejaría de saltar); mantener `tool_profile` y `output_profile`.
- **Impacto y migración:** `[Unreleased]` del changelog y `guides/migration.md` (2.x → 3.0, modelos). Sin
  downgrade: 2.x no lee v5 ni el binding v2. Los ids OpenAI que stock enruta a Responses cambian de perfil;
  una conversación de texto 2.x sigue con `profile: :text_v1`. Pendiente: Gemini (K7.5) y salida/`Result`
  (K7.6) a 3.1 o tras K5; cualificación real por perfil (K7.7) en G3 con autorización.
- **Evidencia:** `req_llm_profile_contract_test.exs` (K7.1/K7.2), `req_llm_profiles_test.exs` (R1.2 por
  perfil en `:buffered`, `:stream` y `:fragmented`, K7.3/K7.4), suites ReqLLM migradas,
  `published_continuation_restore_test.exs` y `bin/check --partitions 9`.

### 2026-11-23 — Capability v2: paquete, hooks por fases y `ModelRequest` (K4)

- **Problema:** los hooks 2.x recibían y devolvían el `%Run{}` interno, así que cualquier campo era contrato
  de hecho y el runtime tenía que restaurar contadores tras cada hook; las tools que aportaba una capability
  se inyectaban en `params.function_tools` y no existían para `new/1`, la restauración ni las huellas; los
  after corrían en orden de lista; un fallo era `{:tool_hook_failed, n, r}` o `:tool_call_identity_changed`;
  la compactación fallida era invisible y un compactador propio no veía el plazo.
- **Decisión:** behaviour con callbacks opcionales por fases (sin `wrap_*`): paquete `tools/1`, `settings/1`,
  `instructions/2` resuelto en `new/1`; `%ModelRequest{}` público con cuatro campos escribibles; `before_*` en
  orden y `after_*`/`on_*_error` al revés; política fuera de la cadena (identidad, schema, autoridad tras los
  hooks, `tools ⊆ inventory`, límites, retención); `{:capability_failed, mod, hook, r}` con `{:read_only, campo}`
  en vez de ignorar en silencio; guard 2.x en compilación y en `new/1`; `compact/3` con `ctx`,
  `Compaction.capability/2` y `[:compaction, :stop]`; `RunContext.deadline` aditivo.
- **Alternativas:** `wrap_*` con `next` (el journal corta en fases y un `next` doble sería replay); `tools/2`
  por run (huellas dependientes de `deps`); mantener un adaptador 2.x (sin consumidor que no migre con un
  renombrado, y un hook inerte sería peor que un error).
- **Impacto y migración:** `[Unreleased]` del changelog y `guides/migration.md`. Sin formatos persistidos
  nuevos: las huellas de `definition/1` no cambian y el código persistido de evidencia sigue siendo
  `"tool_hook_failed"`. Fuera de alcance aquí: `{:skip, _}`, `{:recover, _}` y deny de capability (corte 10,
  entrada propia) y `tool_data`/`child_events` (corte 11).
- **Evidencia:** `test/exagent/capability_v2_test.exs`, suites existentes migradas y `bin/check --partitions 9`.
- **Revisión (2026-11-24, sin segunda revisión independiente):** (1) Frame3 guarda en `settings` los ajustes
  base del run y no los de la última petición; los de cada petición siguen en su `request_data`, y
  `RequestData.restore` los devuelve al reintento (exactos salvo `timeout`, que es del intento). Así, tras
  reanudar, las peticiones parten de la misma base que sin pausa; los `model_settings` de `resume` no la
  sustituyen, como en 2.x. No hay versión persistida nueva: en 2.0–2.3 ambos valores coinciden, y solo un
  lector 2.3 rechaza (`:retry_model_request_changed`) el reintento de una petición cuyos settings cambió un
  hook. `:rehydrate_tools` solo completa el lote o el reintento restaurados; cada petición posterior parte
  del inventario 3.0. (2) Frame10/11 certifican cada petición contra la historia canónica y un único
  binding de tools y settings por nodo: `handle10({:model_begin, _})` rechaza antes del intent una
  proyección (`instructions/2`, compactación, aviso de `on_max_steps: :final`) con
  `{:unsupported, :composition_request_projection}` y un cambio de tools o settings respecto de las
  peticiones previas del nodo con `{:unsupported, :composition_request_change}`, en vez del
  `{:invalid_record, _}` opaco. El registro queda `claimed` sin intent, como cualquier fallo previo al IO;
  un terminal requeriría una transición nueva del reducer. Alternativa descartada: ampliar el certificado
  con proyecciones (formato persistido nuevo). (3) El guard 2.x y el de inventario se aplican también en
  `Composition.new/1`, `Flow.new/1`, `delegation_tool/2` y los builders durables. (4) Re-ofrecer el struct
  de `tools/1` usa la igualdad de `new/1`; los `settings` de un hook deben ser los que construye
  `ModelSettings.new/1`; el `model` elegido por un hook se arrastra (el struct lleva su estado).

### 2026-11-23 — Vocabulario único de resultados y errores (K2 y resto de K1)

- **Problema:** un mismo concepto tenía varias formas según el modelo o el módulo: el terminal incompleto
  (`{:max_tokens_exceeded, m}`, `{:content_filter, m}`, `{:incomplete_model_response, f}` o un `RequestError`
  de ReqLLM, y la respuesta truncada en `messages` tras los hooks), los errores de modelo (struct, átomo,
  tupla o excepción), el éxito (`:completed` en Composition/Flow) y la cancelación (`:aborted` en Server).
  `run!/3` envolvía todo en `UnexpectedModelBehavior`, también la pausa, y `run/3` aceptaba la fontanería
  interna: `parent_context` saltaba el guard de `run_child/4`. MCP difería entre stdio y HTTP.
- **Decisión:** `{:incomplete_response, f}` con la respuesta en `pending_response`, antes de hooks e historia;
  `{:model_request_failed, %RequestError{}}` siempre (`provider: nil` si ExAgent envuelve) y
  `{:continuation_mismatch, :target | :routing | :mode}`, que Fallback salta; `:succeeded` en todas las
  proyecciones; `:cancelled` única razón de cancelación; `RunError` es excepción, `run!/3` la levanta y una
  pausa levanta `RunPaused`; razones de reintento planas; entrada interna `@doc false` para la fontanería;
  MCP con `ArgumentError` por valor y `{:jsonrpc_error, code}`, `:invalid_jsonrpc`, `:invalid_tool_result`.
- **Alternativas:** alias de las formas 2.x (dos vocabularios sin consumidor que no migre con un `case`);
  `run!/3` devolviendo nil en pausa; cambiar el perfil MCP de stdio (rompería bindings 2.x persistidos).
- **Impacto y migración:** `[Unreleased]` del changelog y `guides/migration.md`. No cambia ningún formato
  persistido ni guard; los registros 2.0–2.3 siguen reanudando. Detalle en `development/specs/K2-vocabulary.md`.
- **Evidencia:** `test/exagent/result_vocabulary_test.exs`, tests existentes actualizados y
  `bin/check --partitions 9`.
- **Correcciones tras la revisión (2026-11-24):** el preflight `validate_resume/4` de un run
  persistido da `{:model_request_failed, %RequestError{}}` como una petición (revoca la decisión 8
  de la spec; solo `:model_continuation_preflight_required` e `:invalid_model_continuation_preflight`
  son propias); un incompleto mayor que `max_payload_bytes` conserva `{:incomplete_response, f}` con
  la carga omitida, como el de un adapter; las opciones de hoja de Composition, Flow y los loaders de
  delegación son las de `run/3` con sus reglas (fuera `:on_event`, `:prepend_instructions` y los
  `:permission_floor*`); el guard de `run_child/4` pregunta al `ExecutionScope`, que el Writer marca;
  la proyección conserva la clase de una excepción envuelta. Sin formatos persistidos nuevos.
  Evidencia: regresiones en `result_vocabulary_test.exs`, `delegation_runtime_test.exs` y
  `event_error_projection_test.exs` y `bin/check --partitions 9` en
  `.exagent-local/checks/lane-rk2/20261124T095212Z-266340/`; sin segunda revisión independiente.

### 2026-11-23 — Contrato cerrado de tools y validación lógica en el core (K3)

- **Problema:** un `:error` suelto era un éxito y otras tuplas fallaban con errores JSON opacos; no había forma de
  decir al modelo "no encontrado" sin `{:error}` fatal o un `:ok` falso; la causa de un fallo fatal
  entraba en el historial y en la petición; con ReqLLM un argumento fuera del schema lógico era fatal y
  con Test un reintento; `final_result` en `:tool` solo pasaba por el changeset.
- **Decisión:** `Tool.result()` cerrado; estado `:tool_error` (`{:tool_error, msg[, usage]}`) que el modelo
  ve, no gasta `max_retries` y no se re-ejecuta al reanudar. `:failed`/`:unknown` llevan aviso fijo y la
  causa solo en `RunError`. Se retira el `%ModelRetry{}` devuelto. El adapter ReqLLM valida solo el sobre
  (R1.2 intacto) y el core valida el schema lógico y la tool desconocida (presupuesto 1; 0 en frame
  10/11). JSV antes del changeset en `:tool` y `:native`; `{:invalid_tool_schema, name, errs}`.
- **Alternativas:** `{:error, binary}` corregible (semántica según el tipo del dato); mantener la validación
  lógica fatal en ReqLLM (Test y ReqLLM divergen); un formato persistido nuevo (innecesario: `tool_error` es
  un estado más en record 1/2 y en Frame10/11).
- **Impacto y migración:** `[Unreleased]` y `guides/tools-and-output.md`; un nodo 2.x que lea un registro
  con `tool_error` lo rechaza, así que no se mezclan versiones durante un despliegue.
- **Evidencia:** `tool_result_contract_test.exs`, `req_llm_envelope_test.exs`, `req_llm_loss_boundary_test.exs`,
  `structured_output_test.exs`, la reanudación con `tool_error` en `continuation_runtime_test.exs` y MCP
  `isError` en `continuation_binding_test.exs`; `published_continuation_restore_test.exs` sigue en verde.

### 2026-11-23 — Contrato coherente del runtime: arranque, llamadas y persistencia (K1, K2, K9)

- **Problema:** un valor de arranque inválido devolvía `{:restore_failed, _}` como un Store roto;
  las peticiones del Server compartían opciones (`usage_limits` siempre fallaba al ejecutar); una
  llamada sin respuesta se nombraba distinto en Server, Session, Jobs y observabilidad; la
  persistencia tenía dos formas y dos errores de bloqueo; Session usaba un error para varios casos.
- **Decisión:** `start_link` valida valores en el llamante (`ArgumentError` con la clave, sin el valor) y
  `restore_failed` queda para el Store. Opciones por función; `:timeout` solo donde se espera.
  Vocabulario único `:unavailable` / `{:delivery_unconfirmed, id}` / `:result_unconfirmed`. Persistencia
  `%{mode, status, revision, error}`, `:checkpoint_pending` en ambos modos y `checkpoint` → `:ok`.
  Session separa `:not_a_participant`, `:not_your_turn` y `:continuation_pending`, y su `child_spec` es
  único por sesión y `:transient`. Configuración de continuación estricta; `Record` y `Checkpoint` internos;
  el Store atómico propio no es contrato público.
- **Alternativas:** mantener alias y formas antiguas hasta 4.0 (dos vocabularios sin consumidor), o
  publicar el reducer para Stores propios (congelaría un protocolo interno).
- **Impacto y migración:** cambios incompatibles listados con su migración en `[Unreleased]`; los guards
  de autoridad, CAS, ACK, incertidumbre y no-replay no cambian.
- **Evidencia:** tests de contrato de Server, Session, Jobs y continuación actualizados, más 2–4 tests
  falsadores por punto, y `bin/check --partitions 9`.

### 2026-11-23 — Frontera de configuración única (K1)

- **Problema:** convivían `Keyword.validate`, `Options.unique`+`struct!` y `struct!` sueltos,
  con mensajes y excepciones distintos (`KeyError`, `ArgumentError`, `RunError`), algunos con
  valores privados. Valores estáticos inválidos (límites, retención, `deadline`, permisos)
  llegaban como `RunError` tras abrir span y scope, indistinguibles de un fallo operacional.
- **Decisión:** un helper interno, `ExAgent.Options`, para todos los constructores públicos y
  la frontera de run: solo keyword lists; claves desconocidas, duplicadas u obligatorias
  ausentes → `ArgumentError` con un formato y sin valores. `Run.Config` valida la definición en
  `new/1` y de nuevo en `run/3`/`resume/3` (las actualizaciones de mapa no pasan por `new/1`) y
  las opciones de run antes de cualquier IO. Se retiran el alias `:output_type`, la opción de
  run `usage_limits`, el `:protocol_version` stdio y el aviso por evaluadores repetidos;
  `:approve` con `:continuation` lanza. `RunError` queda para hechos operacionales o de
  ejecución: tools y salida tras hooks, perfil del modelo, datos persistidos y Composition/Flow.
- **Alternativas:** mantener `RunError` para configuración (mezcla errores de código con fallos
  reintentables); validar solo claves (deja valores inválidos hasta el IO); `NimbleOptions`
  (dependencia y mensajes con valores).
- **Impacto y migración:** cambia la excepción y el texto de los errores de configuración y
  desaparece `{:unsupported, {:run_option, :usage_limits}}`; tabla en
  `guides/migration.md` (2.x → 3.0) y catálogo de `RunError` en `guides/models-and-limits.md`.
- **Evidencia:** `configuration_boundary_test.exs` (una falsación por superficie, sin IO) y
  los tests de cada constructor actualizados; `bin/check --partitions 9`.

### 2026-11-23 — Retirada de formatos de prototipo y shims 2.x (K0)

- **Problema:** unas 3 000 líneas de `lib/` (Frame 1/2 y 4–9, abort 1, lifetimes 7/8/9, Jobs
  mixto, alias y lectores 2.x) servían a datos o procesos que ninguna versión publicada produce,
  y cada guard nuevo tenía que replicarse en esas ramas.
- **Decisión:** solo se leen y escriben los formatos de 2.0–2.3 (record 1/2, Frame3 con hijo
  scope 1, Frame10, Frame11, abort 2); el resto falla cerrado. Se retiran también el envelope
  `:session`, el protocolo mixto de Jobs, el alias MCP `input_schema`, el índice 2.3.x de
  `Tool.Search`, los lectores Eval 2.x, los atajos `opencode:`/`zai:` y `Models.Test.received`.
- **Alternativas:** mantenerlos hasta 4.0 sin consumidor, o migrar en lectura (inventaría evidencia).
- **Impacto y migración:** los registros de 2.0–2.3 siguen restaurando; Jobs exige actualizar
  store y clientes juntos y sin hot upgrade. Detalle en `[Unreleased]`.
- **Evidencia:** `published_continuation_restore_test.exs` sobre bytes del tag v2.3.0 (también
  comprobado con v2.0.0) y `bin/check --partitions 9`.

### 2026-11-23 — Documento de diseño destilado

- **Problema:** `design.md` tenía 10.538 líneas. Unas 300 micro-decisiones
  fechadas se habían ido anteponiendo al diseño original, y varias superadas
  contradecían al código.
- **Decisión:** este documento solo describe los contratos vigentes por
  subsistema. El historial se archiva literal, y las discrepancias y candidatos
  de la auditoría pasan al [roadmap](../development/roadmap.md).
- **Impacto:** ninguno en el código. Los enlaces a anclas del documento antiguo
  apuntan ahora al archivo.
