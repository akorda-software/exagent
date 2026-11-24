# Arneses para agentes de larga duración: brechas para ExAgent 3.0

Fuentes: documentación oficial de Deep Agents/LangChain, Claude Agent SDK, OpenAI Agents SDK, API de Claude y Gemini CLI (noviembre de 2026).

## Ranking

**1. Una sola capa de middleware/hooks: ciclo de vida, envoltura y decisión de permisos** (ALTA, necesita 3.0)
- **Fuentes:**
  - LangChain: `before_agent/before_model/after_model/after_agent` y `wrap_model_call/wrap_tool_call`, con `jump_to` ([middleware](https://docs.langchain.com/oss/python/langchain/middleware/custom)).
  - Claude SDK: unos 30 eventos (`PreToolUse` con allow/deny/ask/defer y `updatedInput`, `PostToolUseFailure`, `Stop`, `PreCompact`, `SubagentStart/Stop`, `UserPromptSubmit`). Manda la decisión más restrictiva: deny > defer > ask > allow ([hooks](https://code.claude.com/docs/en/agent-sdk/hooks)).
- **ExAgent: parcial.**
  - `Capability` tiene cuatro callbacks en cadena (`lib/exagent/capability.ex`).
  - `Permissions`/`approve:` es una vía de autorización aparte.
  - No hay hooks de run, de fallo de tool, de compactación ni de sub-agente.
- **En Elixir:**
  - Añadir `before_run/after_run`.
  - Añadir `wrap_model_request(cap, state, next)` y `wrap_tool_call(cap, ctx, call, next)` para retry, caché, fallback y medición.
  - Añadir `decide_tool/3`, que devuelve `:allow | {:ask, i} | {:deny, msg} | :defer` y se combina quedándose con la decisión más restrictiva.
  - `Permissions` pasa a ser una capability; `:defer` enlaza con `Continuation`.
- **Por qué 3.0:** cambia el contrato de los callbacks y unifica dos vías de autorización. Conservar ambas sería un modo duplicado permanente.

**2. Sacar los resultados grandes del contexto: referencia más vista previa** (ALTA, aditivo 3.x)
- **Fuente:** Deep Agents guarda los resultados de más de 20 000 tokens y devuelve la ruta más las 10 primeras líneas; el modelo relee con `read_file`/`grep` ([context engineering](https://docs.langchain.com/oss/python/deepagents/context-engineering)).
- **ExAgent: parcial.** `Tool.OutputLimit` recorta y expone `on_truncate` para que el host guarde el original, pero no trae almacén ni herramienta de lectura.
- **En Elixir:** `OutputLimit.new(offload: workspace)` añade `read_result(ref, offset, limit)` y `grep_result`. Las referencias van en el checkpoint, con TTL.
- **Por qué ALTA:** es la mejora barata de más impacto en tareas largas (logs, lecturas de ficheros, MCP).

**3. Workspace virtual con backends enchufables y montajes por ruta** (ALTA/MEDIA, necesita 3.0 si `Memory` se rehace encima, que es lo recomendado)
- **Fuente:** Deep Agents: `ls/read_file/write_file/edit_file/glob/grep` sobre backends State/Store/Filesystem/Composite (`/memories/` va al Store) y permisos por ruta ([overview](https://docs.langchain.com/oss/python/deepagents/overview)).
- **ExAgent: parcial.** `ExAgent.Memory` ya implementa los comandos del memory tool sobre ETS/Postgres por ámbito (`lib/exagent/memory.ex`). No hay scratchpad por run ni montajes.
- **En Elixir:**
  - Behaviour `ExAgent.Workspace` con adaptadores ETS (por run) y Ecto (durable).
  - `Workspace.Composite` reparte por prefijo; `Memory` queda como el montaje `/memories`.
  - Permisos por ruta con el compilador de globs de `Permissions`.
  - Conservar límites de bytes; no convertirlo en un sistema de ficheros general.

**4. Editar el contexto antes de resumir y recuperarse cuando se desborda** (ALTA, aditivo 3.x)
- **Fuentes:**
  - API de Claude `clear_tool_uses_20250919`: se activa a 100 000 tokens, conserva 3 usos, admite `exclude_tools` y `clear_at_least` para que la caché compense ([context editing](https://platform.claude.com/docs/en/build-with-claude/context-editing)).
  - Deep Agents trunca los argumentos de escrituras antiguas al 85 % de la ventana.
  - Deep Agents resume y reintenta ante `ContextOverflowError`.
- **ExAgent: parcial.** Solo existe `Compaction.Summary`, y no encontré clasificación del error de contexto excedido.
- **En Elixir:**
  - `Compaction.ClearToolResults`, que deja un marcador con la referencia al workspace.
  - `Compaction.Chain`: primero limpia y solo resume si no basta.
  - Clasificar `{:context_overflow, _}` y permitir un único reintento compactado, contado como request.

**5. Guardrails con tripwire en entrada, salida y tools** (MEDIA/ALTA, aditivo 3.x, depende del punto 1)
- **Fuente:** OpenAI Agents SDK: guardrails de entrada en paralelo o bloqueantes, guardrails de salida y guardrails de tool con `allow`/`reject_content`/tripwire ([guardrails](https://openai.github.io/openai-agents-python/guardrails/)).
- **ExAgent: parcial.** Cubre la salida (`output_validators`, `Judge`) y la entrada de tool (`before_tool_execute`, Permissions). Faltan los de entrada del run y los de salida de tool con rechazo tipado.
- **En Elixir:**
  - El guardrail de entrada es una `Task` enlazada, en paralelo con la primera petición al modelo; la admisión de tools espera a su veredicto.
  - Si salta, se usa la cancelación existente con `{:guardrail_tripped, name, info}`.

**6. Catálogo declarativo de sub-agentes** (MEDIA, aditivo 3.x)
- **Fuentes:**
  - Claude: `AgentDefinition` (prompt, tools, model, skills, maxTurns, background, permissionMode), `subagent_type: "fork"`, límites de profundidad (3), concurrencia (20) y gasto, y reanudación por `agentId` ([subagents](https://code.claude.com/docs/en/agent-sdk/subagents)).
  - Deep Agents: una tool `task` con `general-purpose` y `mode: "fork"`.
- **ExAgent: casi presente.** `delegation_tool`, `Jobs.agent_tool` y `run_child` heredan el presupuesto y la autoridad del ancestro. Falta:
  - una sola tool con un enum de sub-agentes;
  - fork con la proyección del historial del padre;
  - `max_depth` y `max_children` en `ExecutionScope`;
  - reanudar un hijo desde el Store.

**7. Dirigir el trabajo en curso** (MEDIA, aditivo 3.x)
- **Fuentes:** Deep Agents `update_async_task` ([async subagents](https://docs.langchain.com/oss/python/deepagents/async-subagents)); Claude `SendMessage`.
- **ExAgent: parcial.** `Server.steer/3` solo pone el turno al frente de la cola, y `Jobs` no tiene update.
- **En Elixir:** un buzón por run (Registry) que se vacía al terminar cada paso. Encaja bien con LiveView.

**8. Modos de permiso y efecto declarado de cada tool** (MEDIA, aditivo si el campo es opcional)
- **Fuentes:** Claude `default/dontAsk/acceptEdits/plan/bypassPermissions/auto` y `set_permission_mode` en caliente ([permissions](https://code.claude.com/docs/en/agent-sdk/permissions)); anotaciones `readOnly`/`destructive` de MCP.
- **ExAgent: parcial.** Reglas glob estáticas; `:ask` sin callback equivale a deny.
- **En Elixir:**
  - Campo `Tool.effect`: `:read | :write | :external | :destructive | :unknown`.
  - Presets (`:plan` = solo lecturas) y `Server.set_permissions/2`.
  - El modo "auto" sería un `approve:` con Judge que nunca anula un deny.

**9. Plan o lista de tareas fuera del historial** (BAJA/MEDIA, aditivo)
- **Fuente:** Deep Agents `write_todos`. Es opcional desde la 0.7: los modelos ya planifican solos.
- **ExAgent: ausente.**
- **En Elixir:** una capability que guarda el estado en el checkpoint y emite `:plan_updated`.
- **Valor:** mejora la UI y sobrevive a la compactación, pero no hace razonar mejor al modelo.

**10. Fork de sesión y snapshots del workspace** (BAJA/MEDIA, aditivo)
- **Fuentes:** Claude `fork_session` y file checkpointing ([sessions](https://code.claude.com/docs/en/agent-sdk/sessions)); OpenAI `AdvancedSQLiteSession` con ramas; Gemini CLI, checkpoint antes de cada tool que modifica ficheros.
- **ExAgent: parcial.** Hay snapshots en el Store, pero no fork.
- **En Elixir:** `Server.fork/2` más `Workspace.snapshot`.

**11. Perfiles de arnés por modelo** (BAJA, aditivo)
- **Fuente:** Deep Agents `register_harness_profile`: sufijo de prompt, descripciones de tools y tools excluidas según el modelo ([profiles](https://docs.langchain.com/oss/python/deepagents/profiles)).
- **ExAgent: parcial.** `ModelProfile` declara capacidades, no ajustes de prompt.
- **Valor:** útil sobre todo cuando `Models.Fallback` cambia de familia.

**12. Ejecución en sandbox** (BAJA para el núcleo)
- **Fuente:** OpenAI `SandboxAgent`, con `Manifest`, Docker y rehidratación desde snapshot ([sandbox](https://openai.github.io/openai-agents-python/sandbox/guide/)).
- **ExAgent: ausente por diseño.**
- **Propuesta:** como mucho, un paquete `exagent_sandbox` con FLAME/Docker.
- **Realtime/voz:** hoy es hype para esta librería.

## Qué hacen mal y ExAgent debe evitar

1. **Permisos con una precedencia laberíntica.**
   - Claude evalúa cada llamada en 6 pasos, más los modos y sus excepciones.
   - `allowed_tools` no limita `bypassPermissions`, y `canUseTool` puede quedar anulado en silencio.
   - ExAgent valida al construir y falla cerrado. Al unificar (punto 1), debe quedar una sola cadena explícita.
2. **Hooks que fallan abiertos y sin orden.**
   - En Claude, si un `PreToolUse` lanza una excepción, la tool se ejecuta igualmente (salvo con `onFailure: "block"`).
   - Los hooks corren en paralelo, sin orden garantizado.
   - En ExAgent una excepción deja la tool en `:not_executed` y el orden es el de la lista. Hay que mantenerlo.
3. **Paralelismo y durabilidad optimistas.**
   - En OpenAI, un guardrail en paralelo puede dejar que se ejecuten tools antes de saltar.
   - `RunState.from_json` no autentica el snapshot ni al revisor.
   - En Deep Agents JS, la descarga de resultados grandes falló en silencio ([#1025](https://github.com/langchain-ai/deepagentsjs/issues/1025)).

**Lo que ExAgent ya hace mejor:**
- Aprobación persistida con autoridad y reconciliación de efectos inciertos.
- Presupuesto y autoridad heredados del ancestro; Claude depende de variables de entorno.
- Contabilidad en la que desconocido no equivale a cero.
- Historial canónico separado de la proyección que se envía al modelo.
- OpenTelemetry con el contenido desactivado por defecto.
- Modelo de test determinista y `Eval`.
- Salida tipada con Ecto.
