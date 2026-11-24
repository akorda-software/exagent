# Ecosistema Elixir/BEAM de agentes: oportunidades para ExAgent 3.0 (2026-11-23)

**Señales de adopción** (descargas semanales en Hex, API del 2026-11-23): req_llm 42,8k · langchain 21,5k · ash_ai 18,5k · jido 10,9k (jido_ai 6,7k) · sagents 4,8k · sagents_live_debugger 1,2k · **exagent 173** (1.854 en total, 3 estrellas en GitHub). Jido ya está en 3.0.0-beta.3, con durabilidad por `Address` y Flows sobre Runic. Hermes MCP pasó a llamarse Anubis (2.2, licencia LGPL-3.0). Tidewave tiene 71k descargas semanales.

## 1. Ranking

**1. Modelo real en una línea.** `ExAgent.new(model: "anthropic:claude-sonnet-4-5", tools: ...)`, igual que en Jido AI, Ash AI y `ChatReqLLM` de LangChain, con las capacidades tomadas de `llm_db` ([ReqLLM](https://github.com/agentjido/req_llm)).
- Estado: **parcial**. El texto plano funciona. Tools y streaming exigen unas 15 líneas de `capabilities` y `wire` explícitos (`docs/guides/models-and-limits.md`), aunque `llm_db` ya declara `tools`, `reasoning` y `streaming.tool_calls` para cada modelo.
- Adaptación: perfil derivado del catálogo por defecto. `qualification: :strict` conserva el modo actual. Si el catálogo no declara tools, error claro.
- **ALTA**: es lo primero que ve cualquier usuario, y hoy ExAgent pierde aquí frente a todos.
- **Necesita 3.0** (cambian los valores por defecto de admisión).

**2. Tools nativos multiproveedor.** Anthropic Messages (con thinking firmado), OpenAI Responses, Gemini y Bedrock, mediante el `Context`/`ToolCall` normalizado de ReqLLM 1.31.
- Estado: **parcial**. Solo existe el protocolo `openai_chat`. La continuación con razonamiento de Anthropic se rechaza (`lib/exagent/models/req_llm.ex`, `examples/zai_anthropic.exs`).
- Adaptación: un perfil por protocolo (`:anthropic_messages_tools_v1`, `:openai_responses_tools_v1`...), manteniendo el sobre obligatorio y la validación local.
- **ALTA**: llamar a Claude o Gemini directamente es el caso habitual. LangChain lleva meses puliendo justo esto ([CHANGELOG 0.15.x](https://github.com/brainlid/langchain/blob/main/CHANGELOG.md)).
- Aditivo 3.x por perfil, pero Anthropic y Responses deberían entrar ya en 3.0.

**3. Gestor de conversaciones como procesos (función estrella BEAM).** Obtener o arrancar por clave, activación perezosa desde el Store, hibernación por inactividad y registro distribuible. Lo tienen Jido (`InstanceManager`, Pods, [jido_cluster](https://github.com/agentjido/jido_cluster)) y [Sagents](https://github.com/sagents-ai/sagents) (Horde, `inactivity_timeout`, Phoenix.Presence).
- Estado: **parcial**. `AgentSupervisor` es local y el restore es manual. `name:` acepta `{:via, ...}`, pero no hay ninguna función auxiliar.
- Adaptación: `ExAgent.Conversations.ensure(key, spec)` con `registry:` enchufable (Registry, `:global` o Horde opcional), `idle_timeout:` que guarda un checkpoint y para el proceso, y reanudación tras la caída de un nodo usando la continuación existente.
- **ALTA**: un proceso por conversación con failover durable es algo que Python y TypeScript no ofrecen de serie, y ExAgent ya tiene la parte difícil (checkpoint confirmado).
- Aditivo 3.x.

**4. Instalador y generadores con Igniter.** `mix igniter.install exagent` y `mix exagent.gen.live`: chat LiveView con streaming, aprobación persistida, worker de Oban y migraciones de Postgres. Inspiración: `mix ash_ai.gen.chat` ([Ash AI](https://ash-ai.hexdocs.pm/readme.html)), `mix sagents.setup`, y los instaladores Igniter de Tidewave y jido_action.
- Estado: **ausente**. Hoy hay que copiar a mano `examples/continuation_integrations/*.ex`.
- Adaptación: generar el módulo host de `framework-integrations.md` y un `ExAgent.Oban.Worker` opcional.
- **ALTA**: la mayor fortaleza de ExAgent (la aprobación durable) se vería en 5 minutos.
- Aditivo 3.x.

**5. Depurador en vivo.** [sagents_live_debugger](https://github.com/sagents-ai/sagents_live_debugger) (con más descargas semanales que todo ExAgent), jido_live_dashboard y jido_studio.
- Estado: **ausente**. Existen `:telemetry`, OTel y `ExAgent.Event`, pero ninguna vista en vivo.
- Adaptación: página `Phoenix.LiveDashboard.PageBuilder` en un paquete aparte (`exagent_dashboard`) que muestre Servers y Sessions vivos, historial, tool calls, uso y coste, y aprobaciones pendientes. Inspecciona procesos vivos, no solo trazas.
- **ALTA**: mejora la DX y da confianza en producción.
- Aditivo 3.x.

**6. Servidor MCP.** Exponer las tools `deftool` (y agentes como tool) por Streamable HTTP con un Plug, como hacen `AshAi.Mcp.Router`, `Anubis.Server`, el modo MCP de [Legion](https://github.com/software-mansion/legion) y [Tidewave](https://github.com/tidewave-ai/tidewave_phoenix).
- Estado: **ausente**. Solo hay cliente (`docs/guides/mcp.md`).
- Adaptación: `ExAgent.MCP.Server` reutilizando `MCP.Protocol`, con los permisos `allow/ask/deny` traducidos a elicitation o aprobación. Conviene evitar una dependencia dura de Anubis (LGPL-3.0).
- **MEDIA**: útil para B2B e IDEs, pero no decide qué framework se elige.
- Aditivo 3.x.

**7. Limitador global por proveedor (backpressure).** Límites de RPM/TPM y de concurrencia por proveedor y modelo, compartidos por todas las ejecuciones del nodo (o del clúster), respetando `Retry-After`. Es un problema recurrente ([langchain#31](https://github.com/brainlid/langchain/issues/31)) que hoy se resuelve con los límites de cola de Oban.
- Estado: **parcial**. Hay `max_concurrent_requests` por árbol y `models/retry_after.ex`, y `support.md` deja la contrapresión a la aplicación.
- Adaptación: `ExAgent.RateLimit` con `:atomics` o un proceso propietario, y una cola acotada con deadline. Opción `:global` para el clúster.
- **MEDIA-ALTA**: muchos agentes concurrentes es justo el caso fuerte de BEAM, y sin esto los 429 los sufre el usuario.
- Aditivo 3.x.

**8. HITL con edición y decisión por llamada.** Aprobar, editar o rechazar cada tool de un lote paralelo, y rechazar con un mensaje para el modelo, como `execute_tool_calls_with_decisions/3` de LangChain y el HITL de Sagents.
- Estado: **parcial**. Solo `approve`/`deny` (`lib/exagent/continuation/approval.ex`).
- Adaptación: una decisión `edit` que vuelve a ligar el hash del payload con el actor como autor, y `deny` con un `reason` visible para el modelo.
- **MEDIA**: las demos de HITL con las que la gente compara muestran la edición.
- **Necesita 3.0**: el esquema de decisión persistido se valida con `exact?`.

**9. Livebook/Kino.** `Kino.Render` para resultados y eventos, `ExAgent.Kino.chat/2` y una smart cell. Jido publica guías `.livemd`. Ejemplo comunitario: [kino_promptbuddy](https://github.com/fredguth/kino_promptbuddy).
- Estado: **ausente**. El README solo menciona `Mix.install`.
- Adaptación: módulo opcional y tres notebooks (primer agente, tools con Ecto, evals con `Eval.Report` en tabla).
- **MEDIA**: barato y ayuda al onboarding y a las evals.
- Aditivo 3.x.

**10. "Baterías" al estilo Claude Agent SDK.** Tool de plan/todo, espacio de trabajo con ficheros virtuales y una receta plan→act→verify. Lo ofrecen `TodoList`, `FileSystem` y `SubAgent` de Sagents, y jido_vfs. Es la lista de deseos del [hilo del foro](https://forum.elixirforum.com/t/state-of-developing-agents-with-elixir-not-coding-agents/74313).
- Estado: **parcial** (`Jobs.agent_tool`, `Memory`, `Judge`, `Flow`).
- Adaptación: capabilities opcionales (`Capability.Todo`, `Capability.Workspace` sobre los backends de Memory).
- **MEDIA**.
- Aditivo 3.x.

**11. Extras de ReqLLM útiles para agentes.** `ReqLLM.Router` (enrutado por petición), `ReqLLM.Cache` (hooks de caché) y `embed`/`rerank` para búsqueda semántica en Memory.
- Estado: **ausente**. Memory no tiene búsqueda semántica (`Models.Fallback` sí existe).
- Adaptación: aceptar `model: %ReqLLM.Router{}` y un `Memory.search` opcional con embeddings. Imagen, voz, Realtime y OCR **no se deben envolver**: mejor usar ReqLLM directamente (BAJA).
- **MEDIA-BAJA**.
- Aditivo 3.x.

**12. Herramientas para agentes de código.** `usage_rules` 1.3 sincroniza skills desde las dependencias, Tidewave expone el runtime por MCP y ReqLLM tiene `ReqLLM.Doctor`.
- Estado: **parcial** (`usage-rules.md`, `docs/guides/agents.md`, `llms.txt`).
- Adaptación: skills empaquetadas (`usage-rules/`), `mix exagent.doctor` (credenciales, perfil, Store, migraciones) y herramientas de inspección para desarrollo.
- **BAJA-MEDIA**: barato, y mejora mucho la experiencia con Claude Code o Codex.
- Aditivo 3.x.

**Hype o no prioritario:**
- El catálogo de estrategias de razonamiento de Jido AI (ToT/GoT/TRM): los modelos actuales ya razonan de forma nativa.
- Reescribir hacia `cmd/2` y Directives: la continuación ya cubre la durabilidad.
- Hot code upgrade como función estrella: casi nadie usa appups, y lo que de verdad hace falta son snapshots versionados, que ya existen.
- A2A y AG-UI: a2a_ex tiene 36 descargas semanales.
- Distribución sin failover: no aporta por sí sola.
- `tune` (estilo DSPy): 122 descargas.

## 2. Posicionamiento

**Dónde gana hoy:** ofrece un rigor de contratos que no tiene nadie más:
- aprobación y continuación persistidas, con autoridad y reconciliación;
- presupuestos atómicos por árbol (Jido AI 2.3 no reserva capacidad, según la auditoría de 2026-09);
- calidad declarada en uso y coste;
- OTel nativo con privacidad;
- salida Ecto con las validaciones del changeset reflejadas en el schema;
- modelo de test determinista y Evals;
- Skills `SKILL.md`;
- un solo paquete MIT, frente a unos 40 repositorios de Jido.

**Dónde pierde hoy:**
- **Adopción:** 173 descargas semanales frente a 4,8k–21k de los demás. No hay anuncio en Elixir Forum, y el hilo del foro titulado "ExAgent" es de otro paquete (`ex_agent`).
- **DX:** configurar tools lleva 15 líneas y solo funciona con el protocolo OpenAI Chat.
- **Documentación:** precisa pero defensiva. Cada guía empieza por los límites y falta un camino feliz de 10 líneas.
- **Onboarding:** no hay generadores, ni demo LiveView publicada, ni depurador.
- **Funcionalidad:** faltan tools nativos de Anthropic/Gemini, distribución, servidor MCP y RAG.

**Las 3 cosas que más moverían la adopción:**
1. **#1 + #2:** que `"anthropic:claude-sonnet-4-5"` funcione a la primera con tools y streaming.
2. **#4 + #5:** que `mix igniter.install exagent && mix exagent.gen.live` produzca en 5 minutos un chat LiveView con aprobación durable, Oban y depurador.
3. **Lanzamiento de 3.0 con un mensaje claro** ("el runtime de agentes durable y gobernable de Elixir"): anuncio en Elixir Forum, página comparativa honesta frente a Jido, Sagents y Ash AI, notebooks de Livebook y desambiguación del nombre.

Fuentes adicionales: [Hex API](https://hex.pm/api/packages/jido), [Jido README](https://jido.hexdocs.pm/readme.html), [Jido AI](https://jido-ai.hexdocs.pm/readme.html), [Anubis](https://anubis-mcp.hexdocs.pm/readme.html), [crítica BEAM/durabilidad](https://georgeguimaraes.com/what-the-critics-got-right-about-elixir-and-ai-agents/), [Oban Pro agentic workflows](https://oban.pro/articles/unlocking-agentic-workflows-with-oban-pro), [ash_ai#122 (migración a ReqLLM)](https://github.com/ash-project/ash_ai/issues/122), [Kino.SmartCell](https://kino.hexdocs.pm/Kino.SmartCell.html).
