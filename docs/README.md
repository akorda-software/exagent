# Documentation map

This is the source repository's maintainer index. The public manual starts at
[Documentation for applications](guides/index.md); its navigation contains usage
guides and API contracts. Internal plans and dated records below are not published
in HexDocs. This documentation covers [ExAgent 3.2.0](https://hex.pm/packages/exagent/3.2.0).

## Learn and build

| Start from | Read next |
|---|---|
| Your first agent | [Getting started](guides/getting-started.md) |
| A function the model may call | [Tools and structured output](guides/tools-and-output.md) |
| A provider, gateway or budget | [Models, budgets and limits](guides/models-and-limits.md) |
| A conversation or streaming UI | [Runtime and events](guides/runtime-and-events.md) |
| A restart or human decision | [Durability and approvals](guides/durability-and-approvals.md) |
| Several agents or shared state | [Coordination](guides/coordination.md) |
| Keyed actors, checkpoints, cron and teams *(candidate)* | [Keyed actors and teams](guides/actors.md) |
| Domain signals, Bus, Journal and webhooks *(candidate)* | [Signals, Bus, Journal and webhooks](guides/signals.md) |
| Deterministic application tests | [Testing](guides/testing.md) |
| Traces and backend diagnosis | [Observability](guides/observability.md) |
| External tools over stdio or HTTP | [MCP](guides/mcp.md) |
| An unexpected result or error | [Troubleshooting](guides/troubleshooting.md) |

The [documentation home](home.md) gives the layer map.
[Integration notes for coding agents](guides/agents.md) provide a compact API map
and contract checklist. ExDoc's generated `llms.txt` and per-page Markdown use
the same sources as the human-facing site.

## Integrate with your application

| Integration | Recipe and boundary |
|---|---|
| Queue jobs and human approval | [Persisted continuation jobs](guides/recipes/continuation-jobs.md) |
| Phoenix, LiveView and Oban | [Framework integrations](guides/recipes/framework-integrations.md) |
| Extraction, specialists and review | [Coordination recipes](guides/recipes/coordination-recipes.md) |
| Actor tests, teams, tenants, state machines and pools | [Actor recipes](guides/recipes/coordination-actors.md) |
| Candidate verification, refinement, routing and native reasoning | [Reasoning recipes](guides/recipes/reasoning.md) |
| External data as an application tool | [Retrieval](guides/recipes/external-retrieval.md) |
| MCP with stable approval identity | [MCP continuation binding](guides/recipes/mcp-continuation-binding.md) |
| OTLP with an owned process lifecycle | [Isolated exporter](guides/recipes/otlp-isolated-transport.md) |
| OTLP through an owned Collector | [Collector route](guides/recipes/otlp-collector-transport.md) |

Runnable recipes live in `examples/` in the checkout and package. Their guides
distinguish offline demos from real provider, SQL and backend acceptance.

## Understand the contract

| Question | Reference |
|---|---|
| What is actually supported? | [Support and release status](status.md) |
| How do the layers fit together? | [Architecture](architecture/overview.md) |
| Where are the application-facing contracts documented? | [Application manual](guides/index.md) |
| What changes from 1.x? | [Migration](guides/migration.md) |
| What changed? | [Changelog](changelog.md) |

The [project README](../README.md) preserves the compact API tour. The ExDoc
**Modules** tab and search provide function-level reference.

## Mantener ExAgent

Estos documentos describen el trabajo del paquete. Para integrar una aplicación,
las guías anteriores son la entrada habitual. En el checkout, empezar por
`AGENTS.md`.

| Objetivo | Documento |
|---|---|
| Estado, plan 3.0 y orden de trabajo | [Roadmap](development/roadmap.md) |
| Mantenimiento, puerta de admisión y evolución | [Mantenimiento y gobierno](development/maintenance.md) |
| Contratos vigentes y registro de decisiones | [Diseño en el repositorio](https://github.com/akorda-software/exagent/blob/main/docs/architecture/design.md) |
| Método de ejecución vigente | [Execution flow](development/execution-flow.md) |
| Rutina local, exclusiones y gates | [Verificación](development/verification.md) |
| Publicar una versión oficial desde GitHub | [Publicación en Hex](development/releasing.md) |
| Versiones actuales y actualizaciones compatibles | [Dependencias](development/dependencies.md) |
| Causa y tratamiento de límites conocidos | [Límites conocidos](development/known-limits.md) |
| Tooling por proyecto | [Entorno](development/environment.md) |
| E2E real y límites observados | [Consumidor real](development/real-consumer-e2e.md) |
| Auditoría 3.0 e investigación del estado del arte | [Auditoría](archive/2026-11-v3-audit/README.md) |
| Historial v2: diseño, roadmap, R4–R7, alcance, handoff | [Archivo v2](archive/2026-v2-development/) |

## Mantener las páginas y la evidencia

- Guías: explicar el contrato actual, sus requisitos y su siguiente paso. Los
  ejemplos locales seleccionados se ejecutan desde el Markdown real.
- Roadmap: separar comportamiento implementado, evidencia, limitaciones y
  futuro. Cada cifra tiene fecha y alcance; excluidos no son pases.
- Diseño y changelog: documentar decisiones y cambios observables sin crear
  contratos alternativos en las guías. El diseño describe lo vigente; el
  historial va al archivo.
- Histórico: los archivos bajo `docs/archive/` son evidencia, no tareas
  activas. Permanecen en el repositorio, fuera de la navegación de uso y del
  paquete.
- Verificación: comprobar ejemplos, ExDoc estricto, enlaces, recursos visuales,
  Markdown/`llms.txt` y el TAR real después de reorganizar páginas.

`usage-rules/skills/` contiene las skills que distribuye el paquete para agentes
de código. Los prompts del marcador y los registros operativos viven en el checkout.
