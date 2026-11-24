# Auditoría 3.0 e investigación del estado del arte (2026-11-23)

Insumos con los que se destiló el [diseño vigente](../../architecture/design.md)
y se planificó la [ventana 3.0 del roadmap](../../development/roadmap.md). Son
evidencia, no tareas: el roadmap decide qué se hace.

## Auditoría por subsistema

Cada archivo contiene la sección destilada que pasó a `design.md` y, a
continuación, `Discrepancias` (documentación frente a código, con `file:line`),
`Candidatos 3.0` (ALTA/MEDIA/BAJA y lo que no conviene hacer) y `Superado`
(decisiones del diseño v2 que no deben reintroducirse). Las referencias de línea
corresponden al commit `829d87a`.

| Archivo | Subsistema |
|---|---|
| [01-run-loop.md](01-run-loop.md) | Núcleo del run loop |
| [02-tools-output.md](02-tools-output.md) | Tools, salida estructurada y revisores |
| [03-models.md](03-models.md) | Capa de modelos |
| [04-runtime-events.md](04-runtime-events.md) | Server, Session, eventos y observabilidad |
| [05-persistence-continuations.md](05-persistence-continuations.md) | Persistencia y continuaciones (C7) |
| [06-coordination-jobs-eval.md](06-coordination-jobs-eval.md) | Coordinación, Jobs y Eval |
| [07-context-extensions.md](07-context-extensions.md) | Memoria, compactación, skills y MCP |

## Investigación externa

Comparativas con fuentes enlazadas, cada una con un ranking de huecos y lo que
conviene evitar:

- [pydantic-ai.md](research/pydantic-ai.md): Pydantic AI 2.x y su harness.
- [harnesses.md](research/harnesses.md): Claude Agent SDK, OpenAI Agents SDK,
  LangChain Deep Agents y otros arneses de larga duración.
- [orchestration.md](research/orchestration.md): LangGraph, ADK, Microsoft Agent
  Framework, Vercel AI SDK y Temporal.
- [elixir-ecosystem.md](research/elixir-ecosystem.md): Jido, Sagents, Ash AI,
  LangChain Elixir, ReqLLM y la posición de ExAgent.
- [evals-observability.md](research/evals-observability.md): DSPy y GEPA,
  OpenTelemetry GenAI, Langfuse, Braintrust e Inspect.
