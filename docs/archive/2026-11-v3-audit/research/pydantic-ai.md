# Pydantic AI (v2.71, nov. 2026) frente a ExAgent 3.0: huecos

Pydantic AI 2.0 salió el 2026-06-23 y va por la 2.71.0 (2026-11-18). En v2 la *capability* es la primitiva central y el núcleo es pequeño; el resto vive en `pydantic-ai-harness`. ExAgent ya tiene equivalentes de casi todo el harness (Tool.Search, Advisor, Jobs, Memory, Skills, Permissions, RepeatGuard, OutputLimit, Judge, Eval, Fallback), así que los huecos están sobre todo en el **núcleo**.

## Ranking

**1. Capability como paquete, no solo middleware** · ALTA · needs 3.0
- **Pydantic AI:** una capability aporta toolset, instrucciones, model settings, hooks y eventos. Con `defer_loading=True` queda oculta tras un catálogo hasta que el modelo llama a `load_capability`, y el estado de carga se deriva del historial ([overview](https://pydantic.dev/docs/ai/capabilities/overview/), [on-demand](https://pydantic.dev/docs/ai/capabilities/on-demand/)).
- **ExAgent: parcial.** `ExAgent.Capability` solo define 4 hooks (`lib/exagent/capability.ex`). `Tool.Search` hay que cablearlo dos veces (`tools: [... | Search.tools(s)]` y `capabilities: [s]`), y Skills resuelve la carga bajo demanda por su cuenta.
- **Adaptación Elixir:** callbacks opcionales `tools/2`, `instructions/2` y `settings/2` con defaults vía `use`. El agente resuelve el inventario una sola vez, así que la validación de continuaciones y `:rehydrate_tools` ven también las tools de las capabilities. Skills, Search y Memory pasarían a esta misma forma.
- **Por qué ALTA:** un único punto de extensión antes de congelar 3.0.

**2. Hooks envolventes y ciclo de vida completo** · ALTA · needs 3.0
- **Pydantic AI:** cada etapa (run, petición al modelo, validación y ejecución de tool, output) tiene `wrap_*`, `before_*`, `after_*` y `on_*_error`. Los `after` corren en orden inverso, y `SkipModelRequest`/`SkipToolExecution` cortocircuitan la operación ([hooks](https://pydantic.dev/docs/ai/core-concepts/hooks/)).
- **ExAgent: parcial.** No hay hooks de run ni de error, y los `after_*` se aplican en el orden de la lista.
- **Adaptación Elixir:** `wrap_model_request(cap, req, next)`, al estilo del middleware de Tesla o Plug, que puede devolver `{:skip, resp}` o `{:recover, v}`. Permisos, límites y revalidación de argumentos se quedan **fuera** de la cadena. En Pydantic, un wrap que no llama al handler se salta los hooks de política.
- **Impacto:** cambia el orden y la semántica del behaviour. Conviene hacerlo junto con el punto 1.

**3. Salida: uniones, funciones de salida, modo prompted** · ALTA · additive 3.x
- **Pydantic AI:** `output_type=[A, B, str]` crea una tool de salida por tipo. Las *output functions* validan los argumentos y terminan la run, y pueden pedir un reintento. Hay además `PromptedOutput`, `TextOutput`, `StructuredDict` y `Choices` ([output](https://pydantic.dev/docs/ai/core-concepts/output/)).
- **ExAgent: parcial.** `output_type :: :text | module()` con modos `:tool | :native` (`lib/exagent.ex`).
- **Adaptación Elixir:** `output: [Refund, Escalation, :text]`, y luego `case result.output do %Refund{} -> …`; el pattern matching sobre structs encaja de forma natural. `ExAgent.Output.function(schema, &f/2)` devolvería `{:retry, msg}`. Un modo `:prompted` cubriría los modelos sin tools ni salida nativa.
- **Impacto:** aditivo, pero el nombre de las tools de salida (`final_result_<tipo>`) se persiste. Hay que fijarlo en 3.0.

**4. Stream tipado con salida estructurada parcial** · ALTA · needs 3.0
- **Pydantic AI:** `run_stream_events` emite deltas de texto, thinking y tool-call, los resultados de las tools, `FinalResultEvent` y el resultado final. `stream_output()` produce snapshots parciales ya validados ([agent](https://pydantic.dev/docs/ai/core-concepts/agent/)).
- **ExAgent: parcial.** `run_stream/3` solo emite `{:delta, text}` y el terminal. Las tools solo se ven por `Server`/PubSub (`docs/guides/runtime-and-events.md`).
- **Adaptación Elixir:** nuevos elementos `{:tool_call, …}`, `{:tool_result, …}` y `{:output_partial, struct}`. El parcial sale de aplicar `Ecto.Changeset.cast` sin `required` al JSON parcial. Mismo vocabulario que `ExAgent.Event`; LiveView pinta el formulario mientras llega.
- **Impacto:** cambia el contrato de los elementos del stream.

**5. Toolsets componibles** · ALTA · additive 3.x
- **Pydantic AI:** `AbstractToolset` (`get_tools`/`call_tool`, `for_run`, ciclo de vida) con `.prefixed`, `.filtered`, `.renamed`, `.prepared` y `.approval_required`, más toolsets dinámicos por paso ([toolsets](https://pydantic.dev/docs/ai/tools-toolsets/toolsets/)).
- **ExAgent: parcial.** `tools:` es una lista plana. Dos servidores MCP que publican el mismo nombre de tool fallan con `{:duplicate_tool_name, _}` (`lib/exagent.ex`), y `MCP.Client.tools/1` no admite prefijo.
- **Adaptación Elixir:** un behaviour `ExAgent.Toolset` y funciones puras (`prefix/2`, `filter/2`, `rename/2`, `require_approval/2`). El ciclo de vida lo gestiona el proceso supervisado que ya existe (el cliente MCP). La inmutabilidad evita su bug de defaults mutados en `Tool` compartidos (#12617).

**6. Llamadas diferidas externas y HITL más rico** · ALTA/MEDIA · needs 3.0
- **Pydantic AI:** `CallDeferred`/`ExternalToolset` para tools que ejecuta el frontend u otro servicio, y el tipo `question` (AskUser). La aprobación admite `ToolApproved(override_args=)` y `ToolDenied(message)`, y también puede resolverse inline con `HandleDeferredToolCalls` ([deferred](https://pydantic.dev/docs/ai/tools-toolsets/deferred-tools/)).
- **ExAgent: parcial.** La aprobación persistida es sólida, pero `decide/4` solo acepta `approve`/`deny` (`lib/exagent/continuation/approval.ex`). Tampoco hay forma de aportar el resultado de una tool externa.
- **Adaptación Elixir:** la tool devuelve `{:defer, meta}`. `Continuation.supply_result/4` aporta el resultado, y `decide` acepta `{:approve, args: …}` y `{:deny, message: …}`.
- **Impacto:** amplía el vocabulario de decisiones persistidas. Mejor hacerlo junto con la cola de revisión de 3.0.

**7. Adaptadores de UI y ConversationStore en servidor** · MEDIA · additive 3.x
- **Pydantic AI:** `UIAdapter`/`UIEventStream` para AG-UI y Vercel AI, servidos por SSE. `ConversationStore` añade `revision` (con `ConversationConflict` si hay escrituras concurrentes), `scope`, `branch()` y `fork()` ([UI](https://pydantic.dev/docs/ai/integrations/ui/overview/), [persistence](https://pydantic.dev/docs/ai/core-concepts/persistence/)).
- **ExAgent: ausente.** Hay integración con LiveView mediante eventos, pero no hay ramificación para regenerar o editar mensajes.
- **Adaptación Elixir:** un `Stream.transform` puro que traduce eventos al protocolo, y `Plug.Conn.chunk/2` para enviarlos. El historial vive siempre en servidor, con bloqueo optimista de Ecto. Depende del punto 4.
- **Por qué MEDIA:** en Phoenix lo nativo es LiveView, aunque React con `useChat` es frecuente.

**8. Evaluación online, evaluadores sobre spans y datasets en fichero** · MEDIA · additive 3.x
- **Pydantic AI:** `OnlineEvaluation` muestrea runs de producción con `sample_rate`. Cuando se supera `max_concurrency`, descarta las evaluaciones sobrantes en vez de encolarlas. Emite `gen_ai.evaluation.result`, ofrece `span_tree` en el contexto y carga datasets en YAML/JSON ([online](https://pydantic.dev/docs/ai/evals/online-evaluation/)).
- **ExAgent: parcial.** `ExAgent.Eval` tiene repeat, concurrency, judge y `compare/2`, pero solo evalúa offline.
- **Adaptación Elixir:** un hook al final de la run lanza un `Task.Supervisor.async_nolink` acotado o un job de Oban. El resultado sale por `:telemetry`/OTel, y las runs guardadas en el Store se pueden volver a calificar.

**9. Fallback por respuesta y cierre ordenado ante límites** · MEDIA · additive 3.x
- **Pydantic AI:** `ModelFallback` también cambia de modelo ante un rechazo o un corte por longitud. Ofrece `sticky` y `first_event_timeout`, y se complementa con `RetryOnModelErrors` y `WrapUpAtLimits` ([fallback](https://pydantic.dev/docs/ai/capabilities/model-fallback/)).
- **ExAgent: parcial.** `Models.Fallback` solo reintenta fallos sin output, y `on_max_steps: :final` solo cubre el límite de pasos.
- **Adaptación Elixir:** un predicado `fallback_on: fn resp -> … end` y una opción `on_limit: :final` para `UsageLimits`.

**10. Cliente MCP completo** · MEDIA · additive 3.x
- **Pydantic AI:** prefijos, caché de tools invalidada por `list_changed`, recursos, elicitation, sampling y carga de configuración `mcpServers` ([client](https://pydantic.dev/docs/ai/mcp/client/)).
- **ExAgent: parcial.** Solo tools, por stdio y HTTP (`lib/exagent/mcp/client.ex`).
- **Adaptación Elixir:** la elicitation reutiliza el flujo del punto 6, y el sampling pasa por `run_child`, con su contabilidad.
- **Servidor MCP:** no merece la pena uno propio. Pydantic tampoco lo tiene y delega en FastMCP.

**11. Batch API del proveedor** · BAJA · additive 3.x
- **Pydantic AI:** `BatchModelRequests` y `PendingModelResponse` usan las batch APIs de los proveedores, a cerca del 50 % del coste. Sirve para evals y extracción ([batch](https://pydantic.dev/docs/ai/core-concepts/batch/)).
- **Adaptación Elixir:** la run se aparca como continuación y un cron de Oban hace el sondeo. Depende de que ReqLLM lo soporte de serie.

**Modas o poco valor:**
- **Agent Specs en YAML:** BAJA. En ExAgent las definiciones son código de confianza.
- **GraphBuilder:** BAJA. En v2 Pydantic eliminó `pydantic_graph.persistence`, mientras que `Flow`/`Composition` de ExAgent sí persisten.
- **A2A:** BAJA. Pydantic lo sacó del núcleo y donó FastA2A a Datalayer.
- **Voz en tiempo real y la ristra de sandboxes:** fuera del alcance de una librería.

## Qué hace mal Pydantic AI (y conviene evitar)

1. **Confía en el cliente por defecto.** `manage_message_history='client'` es el valor por defecto. El adaptador de UI no comprueba que una aprobación la haya emitido el servidor; su propia documentación avisa de que la aprobación no es una frontera de autorización. ExAgent ya guarda las peticiones pendientes en estado de confianza en servidor, con `actor`/`authorize`.
2. **Durabilidad fragmentada.** Conviven `ConversationStore`, `StepPersistence` (sin el uso acumulado ni las peticiones diferidas), motores durables y un grafo sin persistencia. Los motores imponen determinismo, solo admiten uno por agente, y mover una tool rompe las runs en vuelo. ExAgent tiene un único contrato de continuación versionado con reconciliación explícita, y hay que mantenerlo así.
3. **Cambios constantes y trampas.** Ha publicado 71 minors en 5 meses y ha tenido arreglos de ReDoS en el harness. Sus hooks wrap pueden saltarse la política, y `run_stream()` termina con el primer output sin ejecutar las tools que vienen después. ExAgent ya hace mejor varias cosas: en streaming recorre el bucle completo, el uso que no se conoce queda como desconocido y no como 0, y los contadores se restauran tras cada hook. Además deriva el JSON Schema de los changesets de Ecto.
