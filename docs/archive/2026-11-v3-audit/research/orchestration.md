# Orquestación, durabilidad y streaming a UI: brechas de ExAgent (nov. 2026)

El motor de ExAgent ya es más riguroso que el de la competencia. Las brechas están en el canal de eventos hacia la UI y en la forma de las pausas.

## Ranking

**1. Log de eventos reanudable con cursor**
- **Qué hace la fuente:** Vercel `useChat({resume})` y `WorkflowChatTransport` reanudan desde el último evento recibido ([docs](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-resume-streams)). En Temporal Workflow Streams los eventos van numerados, el suscriptor hace long-poll desde su offset y los reintentos se deduplican ([blog](https://temporal.io/blog/workflow-streams-live-interactivity-agents-other-applications)).
- **Estado: parcial.** `seq` no es durable (`lib/exagent/event.ex`), "Queue events have no replay" y tras reconectar se relee la historia (runtime-and-events.md).
- **BEAM:** buffer acotado por ejecución dentro del Server y cursor persistido con el checkpoint. `Server.subscribe(server, after: cursor)` entrega backlog y eventos en vivo de forma atómica, lo que elimina la carrera de "suscríbete antes de admitir". El LiveView guarda el cursor en assigns y lo usa al reconectar en `mount`.
- **Valor: ALTA.** Reconectar, desplegar o abrir varias pestañas es lo normal, y hoy cada host reinventa la reconciliación.
- **Contrato: needs 3.0** (semántica de `seq` y API de suscripción).

**2. Interrupciones generales con reanudación tipada**
- **Qué hace la fuente:** LangGraph HITL ofrece `approve/edit/reject/respond` con `allowed_decisions` por tool ([docs](https://docs.langchain.com/oss/python/langchain/human-in-the-loop)). Mastra tiene `suspend()` + `resumeSchema` ([docs](https://mastra.ai/docs/workflows/suspend-and-resume)). MAF usa `ctx.request_info`, y AG-UI 1.0 define `RUN_FINISHED.outcome.interrupts` + `resume[]`.
- **Estado: parcial.** Solo existe `approve|deny`, y solo antes de una tool (`lib/exagent/continuation/approval.ex`). Ninguna tool puede pedir datos ni esperar un webhook.
- **BEAM:** una tool o Capability devuelve `{:interrupt, kind, payload, resume: EctoSchema}` sobre el mismo registro. `Continuation.resolve/4` acepta `{:edit, args}`, `{:reject, nota}` y `{:respond, valor}`. Webhooks con token firmado; Oban despierta la ejecución, también con `wake_at` para esperas con plazo.
- **Valor: ALTA.** "Editar antes de enviar", "preguntar al usuario" y los callbacks externos son el HITL real, y hoy se simulan con deny más un turno nuevo.
- **Contrato: needs 3.0** (cambian el esquema de decisión persistido, `decide/4`, `ApprovalRequest` y la configuración `:ask`).

**3. Eventos de datos desde tools y streaming de argumentos**
- **Qué hace la fuente:** Vercel tiene data parts tipados que se reconcilian por `id`, con opción `transient` ([docs](https://ai-sdk.dev/docs/ai-sdk-ui/streaming-data)). LangGraph usa `get_stream_writer` con el modo `custom` ([docs](https://docs.langchain.com/oss/python/langgraph/streaming)), y Mastra un `writer` por step.
- **Estado: ausente.** `RunContext` no puede emitir eventos (`lib/exagent/run_context.ex`). Los deltas de argumentos solo llegan por el callback `deps.on_tool_call_delta` (`lib/exagent.ex:2189`), no como `Event`.
- **BEAM:** `RunContext.emit(ctx, :progress, %{id:, data:}, transient: true)` genera un evento `:data_part` con `part_id`, que encaja directamente con `stream_insert/3` de LiveView. Publicar además `:tool_input_delta` para UI generativa.
- **Valor: ALTA.** Progreso, artefactos parciales y UI generativa a bajo coste.
- **Contrato: additive 3.x.**

**4. Linaje jerárquico de eventos**
- **Qué hace la fuente:** LangGraph `subgraphs=True` etiqueta cada salida con un namespace `("nodo:<task_id>",)`. ADK 2.0 añade `node_info` al `Event` ([adk.dev/2.0](https://adk.dev/2.0/)), y AG-UI atribuye cada actualización a su subagente.
- **Estado: parcial.** `RunContext` tiene `parent_run_id/root_run_id`, pero el envelope no. `run_child/4` hereda deps y trazas, pero no `on_event` (`lib/exagent.ex:560`).
- **BEAM:** campos `parent_run_id`, `root_run_id` y `path` en un Event v2, con reenvío opcional (`:summary | :all`) al tópico del padre.
- **Valor: ALTA.** Permite dibujar en vivo el árbol de delegaciones y ramas de Flow; hoy solo lo ve OTel.
- **Contrato: needs 3.0** (envelope; hacerlo junto con el 1).

**5. Núcleo de workflow en código con pasos journalizados**
- **Qué hace la fuente:** convergencia general: LangGraph `@entrypoint/@task` ([docs](https://docs.langchain.com/oss/python/langgraph/functional-api)), ADK 2.0 `@node` + `ctx.run_node()`, Vercel `"use workflow"/"use step"` ([blog](https://vercel.com/blog/a-new-programming-model-for-durable-execution)) y Temporal.
- **Estado: parcial.** Composition y Flow son declarativos y experimentales (coordination.md).
- **BEAM:** `Workflow.run(id, store, fn wf -> Workflow.step(wf, :k, fn -> … end) end)`. Cada `step/agent/await_input` se memoiza en el journal de Continuation, y lo que no está journalizado tiene que ser puro.
- **Valor: ALTA estratégica, coste alto.** O sustituye a Composition/Flow (que pasarían a ser helpers sobre este núcleo) o se aplaza; no debe convivir como tercer modo permanente.
- **Contrato: needs 3.0** si sustituye; **additive 3.x** si se aplaza.

**6. Fan-out dinámico y bucles durables**
- **Qué hace la fuente:** LangGraph `Send` para map-reduce ([docs](https://docs.langchain.com/oss/python/langgraph/use-graph-api)); Mastra `.foreach({concurrency})` y `.dountil`; ADK `LoopAgent`.
- **Estado: ausente.** Flow solo admite de 1 a 32 ramas estáticas (`lib/exagent/coordination/flow.ex`).
- **BEAM:** `Flow.map(over:, step:, max_concurrency:)` con una clave estable por ítem sobre `Task.Supervisor`, y `loop(until:, max_iterations:)`.
- **Valor: MEDIA.** Hoy se hace con Oban; lo valioso es la versión durable, incluida si se hace el 5.
- **Contrato: additive 3.x.**

**7. Jobs y sub-agentes en segundo plano durables**
- **Qué hace la fuente:** la Durable Task extension de MAF (GA en nov. 2026) da sesiones con id estable, TTL y llamadas fire-and-forget ([docs](https://learn.microsoft.com/en-us/azure/durable-task/sdks/durable-agents-microsoft-agent-framework)).
- **Estado: parcial.** `ExAgent.Jobs` es volátil (support.md).
- **BEAM:** un behaviour de backend con adaptador Oban: jobs `unique` por clave de negocio, resultado en el Store y notificación vía continuation.
- **Valor: MEDIA-ALTA.** Hoy un despliegue mata trabajos de minutos.
- **Contrato: additive 3.x.**

**8. Deltas de estado compartido**
- **Qué hace la fuente:** AG-UI `STATE_SNAPSHOT`/`STATE_DELTA` con JSON Patch ([docs](https://docs.ag-ui.com/concepts/state)); ADK `EventActions.state_delta`.
- **Estado: parcial.** `:shared_state_updated` solo lleva `participant_id` (`lib/exagent/session.ex:337`).
- **BEAM:** añadir `revision` y un parche opcional calculado sobre el JSON del codec. Si hay un hueco de revisión, el LiveView recarga el estado.
- **Valor: MEDIA.**
- **Contrato: additive 3.x.**

**9. Adaptador AG-UI sobre SSE**
- **Qué hace la fuente:** AG-UI es el protocolo adoptado por MAF, ADK, LangGraph, Mastra y CopilotKit ([interrupts](https://docs.ag-ui.com/concepts/interrupts)).
- **Estado: ausente.**
- **BEAM:** paquete aparte que traduce `Event` a AG-UI sobre `Plug.Conn.chunk/2`. Los `resume[]` se convierten en decisiones autorizadas en el servidor.
- **Valor: MEDIA.** Abre la puerta a frontends React; las implementaciones todavía divergen (ADK no emite `outcome`, [#2101](https://github.com/ag-ui-protocol/ag-ui/issues/2101)).
- **Contrato: additive 3.x**, pero conviene diseñar el Event v2 (1, 3, 4) para que este mapeo no pierda información.

**10. Fork / time travel**
- **Qué hace la fuente:** LangGraph `update_state` sobre un checkpoint antiguo crea una rama ([docs](https://docs.langchain.com/oss/python/langgraph/use-time-travel)); Mastra `run.timeTravel({step})`.
- **Estado: ausente.** El Store solo guarda la última revisión confirmada.
- **BEAM:** `Server.fork(snapshot, at: índice, agent_id:)` y `Composition.fork(at_step:)` con un id de ejecución nuevo y re-aprobación de efectos.
- **Valor: MEDIA-BAJA.** Casi siempre basta con truncar la historia.
- **Contrato: additive 3.x.**

**11. Artefactos por referencia**
- **Qué hace la fuente:** ADK guarda blobs versionados con scope de sesión o `user:` ([docs](https://adk.dev/artifacts/)).
- **Estado: ausente.** Los payloads grandes chocan con `max_payload_bytes`.
- **BEAM:** behaviour `ArtifactStore`; las tools devuelven una referencia y un resumen.
- **Valor: BAJA-MEDIA.**
- **Contrato: additive 3.x.**

**12. A2A**
- **Qué hace la fuente:** A2A v1.0 (marzo de 2026) define un Task con estado `input-required`, streaming y push ([spec](https://a2a-protocol.org/latest/specification/)).
- **Estado: ausente.**
- **BEAM:** paquete `exagent_a2a` en el que una ejecución pausada se expone como `input-required`.
- **Valor: BAJA.** Hoy es hype para usuarios de Elixir.
- **Contrato: additive 3.x.**

**Descartado por hype:** el zoo de orquestaciones con nombre (Magentic-One, group chat, networks con routing por LLM), que ya cubren `delegation_tool`, `Session.handoff/2` y TurnPolicy, y los modos `exit/async` de LangGraph, que debilitan la confirmación.

## Qué hacen mal y ExAgent debe evitar

1. **Re-ejecución implícita al reanudar.** LangGraph re-ejecuta el nodo entero, con sus llamadas LLM, APIs e interrupts. ADK declara tools "at least once, may run more than once" ([resume](https://google.github.io/adk-docs/runtime/resume/)). En Temporal Streams, los reintentos dejan deltas previos que la UI tiene que retractar. *ExAgent ya lo hace mejor:* journal de intent/outcome, estado `:unknown`, reconciliación explícita e `idempotency_key`.
2. **Checkpoints que confían en datos o eligen código.** MAF usa pickle con un unpickler restringido ([checkpoints](https://learn.microsoft.com/en-us/agent-framework/workflows/checkpoints)). ADK resumable despacha tools leídas de eventos sin comprobar el autor ([#7076](https://github.com/google/adk-python/issues/7076)). En Vercel la aprobación viaja en los mensajes que manda el cliente. *ExAgent ya lo hace mejor:* JSON portable, plantilla de confianza y aprobación ligada a revisión, hash y `authorize`. Mantenerlo en el 2 y el 9.
3. **Churn de API.** ADK depreca Sequential/Parallel/LoopAgent; Vercel depreca `needsApproval` por `toolApproval` ([ref](https://ai-sdk.dev/docs/reference/ai-sdk-core/tool)) y DurableAgent por WorkflowAgent; LangGraph acumula streaming v1/v2/v3 con siete modos. *Lección para 3.0:* un solo núcleo (Event v2, pasos journalizados e interrupciones) y los patrones como recetas.

**Recomendación para 3.0:** sacar los puntos 1, 3 y 4 como un único Event v2, junto con el formato de registro del 2. Decidir ahora el 5. El resto es aditivo.
