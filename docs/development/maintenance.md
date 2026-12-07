# Mantenimiento, gobierno de funcionalidades y evolución a largo plazo

Guía operativa para mantener **ExAgent** sólido, auditable y sostenible tras
`3.0.0` / `3.1.0`. Nace del consejo estratégico conjunto (2026-11-30, Claude
Fable 5.2, Codex Astra 6.2 y Gemini 4 Neon) sobre el estado real del
repositorio (`426` archivos `lib/`, `131,5k` LOC, `117` módulos estables y
`74` candidatos en el build con opcionales, `4` grafos Mix más el lock del
esqueleto Phoenix).

Este documento complementa —sin duplicar— [Dependencias](dependencies.md)
(versiones, política de mínimos y ledger de retirada de workarounds),
[Flujo de ejecución](execution-flow.md) y [Verificación](verification.md).

---

## 1. Principio rector y ventaja competitiva (foso)

La ventaja duradera de ExAgent en el ecosistema Elixir **no es el número de
features ni la amplitud de proveedores** (los proveedores pertenecen a
`ReqLLM`, y los wrappers de UI o utilidades de prompt se copian en semanas).

El foso real de ExAgent es:

1. **Aprobación y continuación persistidas (C7) que nunca repiten un efecto sin
   confirmar**, con reconciliación explícita y trazabilidad de autoridad, sobre
   el **PostgreSQL y Oban** que un equipo Elixir ya opera en producción.
2. **Contabilidad honesta y presupuestos por árbol/tenant** donde lo
   desconocido nunca vale cero (`unknown != 0`) y cada admisión queda acotada.
3. **Pruebas 100 % deterministas sin red** (`Models.Test`, `ExAgent.Case`,
   cassettes v1 y `ExAgent.Eval`) con el mismo bucle que corre en producción.
4. **Ergonomía para humanos y agentes de código** (`usage-rules.md`, skills y
   documentación verificada por sonda ejecutable).

**El error que destruiría ese foso** sería seguir creciendo a lo ancho con
agentes a ritmo acelerado sin adopción externa: la ruta durable queda rezagada
respecto a la volátil, crece la probabilidad del único fallo imperdonable (un
efecto duplicado o un coste mal contado en producción) y el código supera el
tamaño que cualquier equipo ajeno al autor puede auditar.

---

## 2. Mapa de las 3 zonas de mantenimiento

| Zona | Subsistemas representativos | Peso aprox. | Rotación real | Regla operativa |
|---|---|---:|---|---|
| **1. Cimientos BEAM/OTP** | `continuation/`, `run/`, `store/`, `server/`, `jobs/`, `coordination/`, `session/`, `usage_limits/`, `rate_limiter/`, `permissions`, `retention`, `fixture` | ~65 % (~85k LOC) | **Muy baja** (pasivo casi cero) | Solo se toca por bugs, mejoras de ergonomía/durabilidad o cambios de Elixir/OTP. Proteger sus invariantes por encima de cualquier feature nueva. |
| **2. Fronteras externas** | `models/req_llm*` + `llm_db` (7,2k), `mcp/` (8,4k), `jsv` + `output_schema/` + `output_repair/` (~5k), `chat/` (`AGUI`/`AISDK`, 2,6k), `observability/` (`OTel 0.6`, 3,1k), `lib/mix` (`igniter`, 4,6k), 3 compañeros (`dashboard`, `kino_exagent`, `exagent_ash`) | ~20 % (~26k LOC) | **Media–alta** (guiada por upstream) | Aquí vive el mantenimiento recurrente real. Automatizar canarios sin LLM, ejecutar primero el [ledger de retirada](dependencies.md#ledger-de-retirada-de-workarounds) y contribuir fixes upstream a `ReqLLM` en vez de acumular shims. |
| **3. Superficie candidata y documentación de proceso** | `74` módulos candidatos (build con opcionales), `design.md` (~10,2k LOC), `roadmap.md` (~2,3k LOC), `changelog.md` (~5,6k LOC), 27 guías + `usage-rules` | Multiplicador transversal | **Alto si no se poda** | Cada opción nueva toca 6–16 archivos de código y 5–7 documentos. Congelar/graduar/extraer candidatos y archivar decisiones cerradas en cada ciclo menor. |

---

## 3. Puerta de admisión de funcionalidades

Se aplica **antes de escribir una spec** (nunca después). El resultado se anota
en una línea de decisión: destino, vetos evaluados y factura de superficie.
Corregir un defecto de un contrato publicado sigue el circuito normal de bugs.

### 3.1. Cinco vetos (uno basta para que NO entre al núcleo)

| Veto | Pregunta falsable | Si falla → destino |
|---|---|---|
| **V1 · Tirón demostrado** | ¿Existe una petición de un usuario externo, un bloqueo reproducible en **dos aplicaciones independientes**, o un cambio de wire/protocolo que rompe un contrato existente? *(«Lo tiene X» o «salió en el SOTA» no cuentan.)* | Archivar idea (o receta si una sola app la necesita) |
| **V2 · Costura pública** | ¿Se puede construir enteramente sobre API pública estable, o exponiendo **una** costura pequeña y limpia? | Paquete compañero o receta |
| **V3 · Cadencia ajena** | ¿Arrastra una dependencia pesada, runtime de seguridad o protocolo con versionado propio (`Nx`/`Bumblebee`, Docker, `AG-UI`, `AI SDK`, `Ash`, `Kino`, protocolos agente-a-agente)? | Paquete compañero (`integrations/*`) |
| **V4 · No-goal** | ¿Choca con un no-goal de [design.md §11](../architecture/design.md#11-no-goals) sin reabrirlo explícitamente por §2.2? | Rechazar o extraer |
| **V5 · Medición honesta** | ¿Promete una ruta de proveedor real sin cualificación en vivo? | Fusionar desactivada por defecto o no anunciar hasta medir |

### 3.2. Factura de superficie por versión menor

Toda propuesta para el núcleo declara su coste estructural antes de aprobarse:

- **Opciones públicas nuevas:** objetivo ≤ **6** por versión menor.
- **Filas nuevas en `Continuation.Capabilities`:** objetivo ≤ **3** por versión
  menor (una fila con `frames: []` —solo volátil— cuenta doble, porque ensancha
  la brecha entre la ruta volátil y la durable).
- **Formatos persistidos nuevos:** **0** sin lector backward-compatible y prueba
  de rollback.
- **Indicador trimestral:** un crecimiento neto > **+3 %** de LOC en `lib/`
  exige justificación explícita del mantenedor.

### 3.3. Regla de destino

1. **Núcleo (`exagent`):** supera V1–V5, exige acceso a internos del runtime
   (loop, `Writer`, `ExecutionScope`, adaptador) y refuerza un invariante central
   (efectos, contabilidad, límites, durabilidad o fidelidad de historial). Entra
   siempre como `stability: :candidate` con fecha de revisión.
2. **Paquete compañero (`integrations/*`):** cae en V2 o V3, tiene consumidor
   identificado, dueño claro, prueba de instalación del TAR del núcleo sin el
   paquete y no depende de internos privados sin costura explícita.
3. **Receta (`docs/guides/recipes/` + `examples/`):** cabe en ~150 líneas sobre
   API pública estable, sin estado propio, verificada por
   `test/support/documentation_probe.exs`.
4. **Código de aplicación / Rechazo:** lógica de dominio, ranking/memoria
   semántica, UI específica, plataforma de evals o ideas sin tirón (V1).

### 3.4. Calibración sobre el historial de ExAgent

- **Pasa al núcleo:** salida estructurada `F6–F10` (vive dentro del ciclo de
  reintentos, validación JSV/Ecto, puerta R1.2, huella de Frame 3 y negociación
  de proveedor; medida en vivo), cambios de wire que protegen fidelidad de
  historial (Responses, razonamiento firmado), revisiones ratificadas de MCP en
  perfiles cualificados, cierre de brechas en Frame 10/11.
- **Frontera a no ampliar en el núcleo (revisión/extracción en `3.2`):**
  - `Chat.AGUI` y `Chat.AISDK`: primer piloto de extracción a compañero (V2+V3,
    consumen `Event` y `Chat.Reader` estables).
  - `ExAgent.Optimize`: congelar variantes en `3.1.x`; extraer a compañero si
    aparece segundo consumidor y se diseña una costura pública limpia en `Eval`.
  - `Media` y `Embeddings`: congelar en `3.1.x`; extraer en `3.2` (además
    resuelve la tensión de `Embeddings` con §11).
  - `Classifier.NxServing` y `Sandbox.Docker`: separar del núcleo en `3.2` por
    V3 (`nx`/Bumblebee y frontera de seguridad Docker), manteniendo behaviours y
    recibos C7 en el núcleo.
  - `Tool.CodeMode`: candidata volátil con caducidad si no tiene adoptante en
    dos revisiones.
- **Rechazar en el núcleo:** motor genérico de grafos/FSM tipo LangGraph,
  almacén vectorial/RAG integrado, voz dúplex tiempo real o computer-use (otro
  bucle y garantías), más algoritmos de optimización tipo DSPy.

---

## 4. Cadencia operativa y presupuesto de tokens (post-3.1.0)

**Regla de oro: asignar 0 tokens recurrentes de agentes de frontera a «buscar
novedades del SOTA».** Un agente periódico incentivado a proponer mejoras acaba
generando superficie que nadie pidió. La rutina periódica es **determinista y
sin LLM**; la investigación con agentes se dispara **solo por eventos reales**.

### 4.1. Calendario determinista

| Cadencia | Qué ejecutar | Coste en tokens | Salida esperada |
|---|---|---|---|
| **Semanal y al recibir un aviso** | El workflow `maintenance.yml` audita los cuatro proyectos y el lock congelado de Phoenix, informa de versiones disponibles en los cuatro proyectos y ejecuta `bin/check-req-llm-main` en una copia temporal. Admite despacho manual. GitHub ejecuta el cron de la rama predeterminada los lunes a las 06:15 UTC. | **0 tokens** | Un retiro o aviso falla la auditoría. Las versiones pendientes y los logs del canario se conservan como artefactos. |
| **Cada 2–4 semanas** *(si hay releases pertinentes o aviso/canario rojo)* | Actualizar lote `req_llm` + `llm_db` + patches compatibles en los 5 locks. **Paso 0 obligatorio:** pasar el [ledger de retirada](dependencies.md#ledger-de-retirada-de-workarounds) y **borrar** antes de añadir. Ejecutar `bin/check --partitions 9` y cualificación en vivo acotada si cambió el wire. | **1 sesión acotada** | PR/commit de actualización + recibo de borrados o contraejemplos. |
| **Mensual** | `mix exagent.doctor` para retiradas de modelos/tiers; triaje de incidencias externas. | **Bajo** | Ajustes de catálogo/avisos si aplican. |
| **Trimestral o al abrir versión menor** | Auditoría de candidatos (graduar / prorrogar 1 vez / extraer / retirar), matriz Elixir/OTP, filtros Dialyzer y único barrido opcional **T5** de vigilancia. | **1 ola acotada** | Decisiones fechadas en roadmap; lista de vigilancia sin pasar a spec. |
| **Por release** | `bin/check --partitions 9`, PostgreSQL, consumidores del TAR y `bin/release-check`. | Ya automatizado | Release verificada. |

### 4.2. Cuándo SÍ lanzar un agente investigador (disparadores T1–T5)

Lanzar una investigación acotada **solo** ante uno de estos cinco disparadores:

- **T1 (Demanda externa):** petición de un usuario distinto del autor (dos
  peticiones independientes tienen prioridad).
- **T2 (Fricción repetida):** bloqueo real o rodeo incómodo observado en **dos
  aplicaciones independientes**.
- **T3 (Presión upstream):** canario `bin/check-req-llm-main` rojo, aviso de
  seguridad, retirada de wire/modelo/tier, o revisión ratificada de un protocolo
  ya soportado (MCP, OTel).
- **T4 (Oportunidad de resta o pérdida documentada):** nueva versión upstream
  que permite retirar una fila del ledger, o alguien eligió otra librería y
  explicó por qué.
- **T5 (Único temporal — trimestral):** un barrido de ecosistema de **1 sola
  página** que alimenta una lista de vigilancia. **Nada pasa de T5 a spec sin
  un disparador T1–T4.**

**Presupuesto por investigación:** 1 pregunta concreta, 1 responsable, tope de
**45 minutos o ~20k tokens adicionales** (lo que ocurra antes). Debe entregar:
(1) reproducción mínima, (2) alternativa con receta pública, (3) factura de
superficie y (4) recomendación `núcleo / compañero / receta / archivar`.

**Reparto orientativo del esfuerzo tras 3.1.0:** ~50 % adopción externa, DX de
primera hora y pruebas reales · ~30 % mantenimiento de dependencias, borrado de
workarounds y simplificación · **≤ 20 %** superficie nueva.

---

## 5. Política de candidatos, deuda documental y ReqLLM

### 5.1. Ciclo de vida de los candidatos (`74` módulos en build con opcionales)

- Ningún módulo candidato pasa a estable solo por antigüedad: exige ensayo de
  adopción en una aplicación real + cualificación del mismo recorrido en su
  backend real ([design.md §3](../architecture/design.md#3-mapa-de-módulos-y-estabilidad)).
- **Reloj de caducidad:** en cada revisión trimestral/menor, cada familia
  candidata recibe una de cuatro etiquetas: `graduar`, `prorrogar (1 vez)`,
  `extraer a compañero` o `retirar con migración`. Dos revisiones consecutivas
  sin consumidor real congelan ampliaciones y abren extracción o retirada.
- **Objetivo para `3.2`:** bajar el volumen de candidatos del núcleo por debajo
  de **40 módulos** mediante graduación de lo validado y extracción/retirada de
  lo accesorio.

### 5.2. Higiene de contexto y costes de documentación

- **Presupuesto de arranque de sesión:** mantener la lectura inicial de
  `AGENTS.md` + `design.md` §2.1–2.3 + `roadmap.md` `## Estado` + `[Unreleased]`
  por debajo de **~8k tokens**.
- **Rotación en cada cierre de menor:** mover las entradas cerradas de
  `design.md` §12 y los ciclos terminados de `roadmap.md` `## Estado` a
  `docs/archive/`, dejando en el documento vivo el contrato vigente, el ciclo
  abierto (≤ 150 líneas) y enlaces a los recibos.
- **Menos duplicación manual:** priorizar derivar listas y tablas de soporte de
  fuentes de verdad únicas (`Continuation.Capabilities.rows/0`, manifiesto API,
  `documentation_probe.exs`).

### 5.3. Estrategia frente a `ReqLLM`

- `ReqLLM` evoluciona rápido (~1 menor por semana durante `1.24 → 1.31`). El pin
  `~> 1.32.0` protege frente a cambios silenciosos de wire, pero ata a los
  consumidores al ritmo de publicación de ExAgent.
- **Compromiso operativo:** (1) ejecutar `bin/check-req-llm-main` semanalmente
  por CI; (2) publicar parche compatible en ≤ 14 días cuando una menor de
  `ReqLLM` sea relevante; (3) **contribuir upstream** cada divergencia con su
  fixture de loopback para reducir `lib/exagent/models/` por debajo de 5k LOC;
  (4) solo valorar abrir el rango a dos menores si **3 menores consecutivas**
  upstream pasan canario y tripwires con cero cambios en ExAgent.

---

## 6. Hoja de ruta estratégica (3.1.x → 3.2 → 4.0)

1. **`3.1.x` — Estabilización y adopción externa (sin opciones nuevas):**
   - Solo bugfixes, actualizaciones de dependencias (`ReqLLM`/`llm_db`/`JSV`),
     borrados del ledger y mejora de la **primera hora** (objetivo: primer
     resultado offline en 5 min y primera aprobación C7 reanudada en PostgreSQL
     en 30 min con `bin/ttfa`, `getting-started`, `doctor` y generadores).
   - Conseguir aplicaciones reales de terceros (al menos 2–5 equipos ajenos al
     autor) operando C7 en producción y publicar una página honesta comparando
     cuándo usar `ReqLLM` solo, `Jido`, `LangChain` o `ExAgent`.
2. **`3.2` — Versión de resta, graduación y primer piloto de extracción:**
   - LOC neto de `lib/` **negativo** o plano.
   - Graduar únicamente las familias de `3.1` con adopción y cualificación real
     en producción (priorizando salida estructurada).
   - Piloto de extracción de paquete compañero empezando por el caso más limpio
     (`Chat.AGUI` / `Chat.AISDK`), midiendo el coste real de publicación y CI
     antes de mover `Optimize`, `Media`, `Embeddings`, `Classifier.NxServing` y
     `Sandbox.Docker`.
   - Decidir con datos de adopción el futuro de Composition/Flow durables
     (invertir en paridad con Frame 3 o congelar explícitamente) y rotar la
     historia de `design.md` / `roadmap.md`.
3. **`4.0` — Paciencia (no antes de 12–18 meses):**
   - No encadenar versiones mayores: en Elixir, la estabilidad de contratos es
     parte central de la reputación (modelo Ecto/Oban/Req/Broadway).
   - Reservar `4.0` únicamente para cobrar simplificaciones/retiradas con
     beneficio medible y migración automatizable (`mix exagent.upgrade`),
     buscando que `4.0` sea **más pequeña y nítida** que `3.x`.
