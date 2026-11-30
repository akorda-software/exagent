# Spec F11–F14 — ExAgent 3.1: Bloques A, B, C y D

**Estado:** Aprobada tras pre-revisión arquitectónica de Claude Fable 5.2 (`xhigh`, `.exagent-local/coordination/REVIEW-F11-F14-prereview-fable52.md`, dictámenes `C1..C22`).
**Rama:** `3.1.0` (base `f4324f1a`, con F6–F10 commiteados y cualificados en vivo; `main` intacta en `v3.0.0` = `f1b8ba8f`).
**Nivel de estabilidad:** todas las superficies nuevas son **Candidate**; 0 cambios rupturistas sobre contratos estables de `3.0.0`; `@version "3.0.0"` permanece hasta el commit de release-prep.

---

## Invariantes globales

1. **Solo ReqLLM 1.31 stock** (sin fork, vendor, parche ni parser de wire privado; mantener R1.2 intacta).
2. **`Store.Format.@latest` permanece en `1`**, **`%UsageLimits{}` no añade campos en `3.x`**, **`Eval.Report` JSON v1 y `%Eval.Result{}` no cambian**, y **`%Tool{}` estable no cambia su esquema ni sus huellas built-in**.
3. **Desconocido nunca es cero** (uso, costes, `cache_hit_ratio`, presupuesto de `Optimize`).
4. **Cero afirmaciones de proveedor no medidas en vivo:** no activar `:native` en `:ollama`/`:lmstudio` sin gate en vivo P1/P2/P3, y documentar que stock ReqLLM 1.31 rechaza `:response_format` en `:vllm`.

---

## Bloque A (F11) — Override de salida por ejecución/turno + Kino v2.1 + Dashboard

### A.1 Override de salida en `run/3`, `run!/3`, `run_stream/3`, `preview_request/3` (`C1–C4`)
- **Lista propia fuera de `@run_options` (`C1`):** `ExAgent.Run.Config.output_override_options/0` = `[:output, :output_mode, :output_repair, :output_schema_format, :output_strict, :output_stream, :output_checks]`.
  - **NO** entran en `@run_options`, `@leaf_options`, `resume/3`, `run_child/4`, `@child_opts` de `Coordination`, pasos de `Composition`/`Flow` ni `Jobs.Durable`.
  - Todas las 7 se registran como candidatas en `priv/api-stability.exs` (`@run_candidate_options` y `@doc validated_options: {{override_keys, Config}, []}`).
- **Regla de fusión (`C2`):**
  - Si la llamada incluye `:output`, las otras 6 claves parten de los **defaults de `%ExAgent{}`** antes de aplicar las que vengan en la misma llamada (evita heredar `output_checks`, `:native`, etc. escritos para otro esquema).
  - Si la llamada NO incluye `:output`, cada clave presente sustituye a la del agente.
- **Un único punto de validación (`C3`):** `Run.Config.output_override!(agent, opts, label) :: {effective_agent, rest_opts}` aplica C2, ejecuta `Config.definition!/1` y `ExAgent.check_model_profile!/1` (expuesta `@doc false`), y falla antes de IO con `ArgumentError` nombrando la función pública.
- **Durabilidad (`C4`):**
  - En `run/3`, `run!/3` y `run_stream/3`: cualquier clave de override + `:continuation` → `ArgumentError`.
  - En `Server` con `continuation:` o `catalog:`: `{:error, {:unsupported, :continuation_output_override}}`, con nueva fila en `ExAgent.Continuation.Capabilities` (`frames: []`).

### A.2 Override por turno en `ExAgent.Server` (`C5–C6`)
- **Superficies (`C5`):** admitir las 7 claves candidatas en `Server.chat/3`, `Server.send_message/3` y `Server.regenerate/2` (lista propia `@turn_output_options` en `@request_candidate_options`, **NUNCA** en `steer/3` ni `resume/3` ni `Request.forwarded_options/0`). El Server no recuerda overrides de turnos anteriores (`regenerate/2` usa el agente base salvo que el llamante pase de nuevo el override).
- **Tres puntos de validación (`C5`):**
  1. Proceso llamante: solo forma de opciones.
  2. `handle_call` de admisión: llama a C3 con `rescue` → devuelve error que `Request.call!` convierte en `ArgumentError` en el llamante (precedente `:approve_with_continuation`), **nunca** levanta dentro del GenServer.
  3. `Turn.start`: re-valida contra el modelo vigente (que pudo cambiar por `set_model/2` mientras el turno esperaba en cola) y si falla termina **ese turno** con `RunError` dejando vivo el Server.
  - `state.agent` permanece intacto.
- **Guarda de presentación fail-closed (`C6`):**
  - Admitir el override solo si `state.output_guarded? or not AcceptedRows.guarded_definition?(effective_agent)`.
  - Si un Server de texto no guardado recibe un turno con override estructurado → `{:error, {:unsupported, :output_override_unguarded}}`.

### A.3 `KinoExAgent.playground/2` al 100 % con F8–F10 (`C7`)
- Elimina `Map.replace!` en `PlaygroundSession` y delega en las opciones de override de `preview_request/3`, `run/3` y `run_stream/3`.
- Habilita el selector `output_repair` también en `:tool` (cuando `output != :text`).
- Añade selector `output_strict` (`false: "Default"`, `true: "Strict"`) cuando `output_mode in ModelProfile.strict_output_modes(Model.profile(agent.model))` y `output != :text`.
- Muestra `output.strict` y `output.wire_schema` en la vista previa.
- Añade acción `:stream` (deshabilitada cuando haya `cassette_path`) que enumera `ExAgent.run_stream/3` en una `Task` (sin bloquear `handle_info`) y limita repintados de `:output_partial` (~10/s).
- Mantiene `version: "0.2.0"` y `{:exagent, "~> 3.0"}` en `integrations/kino_exagent/mix.exs` hasta release-prep.

### A.4 Telemetría de checks y `exagent_dashboard` pull-only (`C8` paso i)
- En `ExAgent.Telemetry.metrics/0`: añade contadores/sumas para `[:exagent, :output, :checks]` (`exagent.output.checks.count`, `exagent.output.checks.failed`, `exagent.output.checks.error`, `tags: [:mode]`).
- En `dashboard/lib/exagent/dashboard/`: añade el ratio de acierto de caché por conversación usando `Message.Usage.cache_hit_ratio/1` sobre el uso existente (`"unknown"` cuando sea `:unknown`, nunca `"0%"`, y **nunca** promediando ratios entre filas). Mantiene `exagent_dashboard` 100 % pull-only (sin procesos nuevos ni supervisores) y con Dialyzer limpio (`bin/check-dashboard`).

---

## Bloque B (F12) — `max_depth`, `history: :transcript` y `ExAgent.Coordination.subagent_tool/2`

### B.1 `:max_depth` volátil y relativo (`C9–C10`)
- Semántica relativa al hijo (`C9`): `max_depth: n` (`pos_integer`) significa «el subárbol que cuelga de este hijo tiene como mucho `n` niveles, contando al hijo» (`1` = el hijo no puede delegar a su vez).
- Campo volátil `depth_left` en nodo de `ExecutionScope` (`:infinity` en raíz). En `{:join}`: si `parent.depth_left == 0` → rechazar con `{:max_depth_exceeded, ...}`; si no, `child.depth_left = min(parent.depth_left - 1, n - 1)`. Cuenta todo hijo de `ExecutionScope` (incluidos Judge, Advisor y MCP).
- **Fuera de `@run_options` y fuera de `%UsageLimits{}` (`C10`):** opción exclusiva de creación de hijo aceptada en `ExAgent.run_child/4`, `Coordination.delegation_tool/2` y `Coordination.subagent_tool/2`, propagada explícitamente en `Run.Lifecycle.execute_scoped/2` (`Keyword.take`) y validada en `ExecutionScope.validate_options/1`. No se exporta al checkpoint.
- Con `:continuation` al construir la tool → `ArgumentError`; bajo scope durable en ejecución → `{:unsupported, :continuation_max_depth}` (con fila nueva en `Continuation.Capabilities`).
- Errores: `run_child/4` devuelve `{:error, %RunError{reason: {:max_depth_exceeded, n}}}`; las tools de delegación traducen ese fallo a `{:tool_error, message}` visible al modelo para que pueda resolverlo por sí mismo en vez de abortar el padre.

### B.2 `history: :none | :transcript` en delegación (`C11`)
- Opción candidata `history: :none | :transcript` (default `:none`) en `delegation_tool/2` y por especialista en `subagent_tool/2`, junto con las mismas concesiones y rangos que `%Handoff{}` (`share_images: false`, `share_audio: false`, `share_file_references: false`, `max_history_bytes: 65_536` en `256..1_048_576`).
- Extrae una función pura sobre `messages` compartida con `Run.Handoff.view/6` (cero duplicación).
- Reglas propias de delegación: el prompt de la subtarea **nunca se trunca** (se presupuesta primero; si no cabe historial, se omite el historial), se excluye la respuesta en curso del padre (cero `ToolCall` huérfano, cero razonamiento firmado), imágenes filtradas según `supports_images?` del modelo hijo.
- Combinado con `:continuation` → `ArgumentError`.

### B.3 `ExAgent.Coordination.subagent_tool/2` (`C12`)
- `@doc stability: :candidate`. Construye una única tool (`name: "subagent"` por defecto) con 1..32 especialistas declarativos (`id` único `[a-z0-9_-]{1,64}`, `description`, `agent` o builder `(ctx, args -> ExAgent.t())`, opcionales `history`, concesiones, `max_depth`, `permissions`, `approve`, `deadline`, `max_concurrent_requests`, `estimate_cost`).
- Esquema cerrado y todo requerido: `{"type" => "object", "properties" => %{"agent" => %{"type" => "string", "enum" => ids}, "prompt" => %{"type" => "string"}}, "required" => ["agent", "prompt"], "additionalProperties" => false}` (cualifica como strict en Responses de fábrica).
- Comparte ejecutor privado con `delegation_tool/2`. `agent` desconocido → `{:retry, ...}`.
- Solo volátil: en un agente durable debe fallar **en la admisión antes de la primera petición al modelo** (vía `execution_binding: :unbound` / `Capabilities`).

---

## Bloque C (F13) — `ExAgent.Optimize` (Optimizador reflexivo acotado tipo GEPA)

- Módulos candidatos (`@moduledoc stability: :candidate`): `ExAgent.Optimize` y `ExAgent.Optimize.Result`. Sin formato persistido, nunca escribe en disco.
- Firma: `ExAgent.Optimize.reflect(agent, cases, opts) :: {:ok, ExAgent.Optimize.Result.t()}` (errores de configuración → `ArgumentError`, `C14`).
- Opciones validadas:
  - Obligatorias: `:evaluators` (lista no vacía de `ExAgent.Eval.Evaluator`), `:reflection_model` (modelo o spec).
  - Opcionales: `:params` (default `[:instructions]`; admite `:instructions` —exige exactamente una parte estática— y `{:tool, name}` —solo tools propias del usuario, nunca tools de capabilities/skills/toolsets/MCP, `C16`—; `{:skill, _}` fuera de 3.1), `:max_iterations` (default `5`), `:budget` (`[requests: pos_integer(), cost_cents: number()]`, default `[requests: 50]`, `C15`), `:validation_cases` (opcional), `:minibatch_size` (default `min(length(cases), 4)`), `:max_frontier` (default `4`), `:max_candidate_bytes` (default `16_384`), `:seed` (entero, default `0`, usando estado funcional explícito de `:rand`, `C17`).
- Captura de trazas (`C13`): opción privada `@doc false` en `Eval.run/3` que entrega `{case, attempt, outcome, scores}` antes de `compact_outcome` (cero cambios a `%Eval.Result{}` ni `Eval.Report` JSON v1). Traza acotada en bytes: entrada del caso, salida/error, `{evaluator, score, reason}`, `output_repair.kinds`, nombres de checks fallidos/error.
- Presupuesto (`C15`): suma `target + reflection`, se comprueba antes de cada fase; si hay límite `cost_cents:` y algún uso reporta coste desconocido → detiene inmediatamente con `stop_reason: :unknown_cost` (`unknown != 0`).
- Bucle Pareto: evalúa baseline → mantiene frontera acotada de no-dominados (desempate determinista por índice) → muestrea padre y minibatch fallido con `:rand` funcional → pide edición estructurada a `reflection_model` vía `ExAgent` (con tope `max_candidate_bytes`) → si mejora en minibatch, evalúa en conjunto completo/holdout y actualiza frontera.
- `%ExAgent.Optimize.Result{}`: `best` (nunca descarta el baseline), `baseline_report`, `best_report`, `comparison` (`Eval.Report.compare/2`), `frontier`, `diff` (`[%{param: ..., before: ..., after: ...}]`), `usage` (`%{target: ..., reflection: ...}`), `iterations`, `stop_reason` (`:max_iterations | :budget_exhausted | :unknown_cost | :perfect_score | :reflection_failed`).

---

## Bloque D (F14) — `strict_tools: false | true` + estado verificado de `:native` local

### D.1 `strict_tools: false | true` para tools de función (`C18–C20`)
- Opción y campo candidato `strict_tools: false` en `ExAgent`, `ModelProfile` (`strict_tools: false`) y `ModelRequestParameters` (`strict_tools: false`).
  - `false` conserva byte a byte el comportamiento actual (strict oportunista en Responses).
  - `true` exige que TODAS las tools de función se proyecten y envíen con `strict: true` o falla cerrado antes de IO.
  - Soportado en `:openai_responses_v1` (`:openai`/`:azure`) y `Models.Test`; `Models.Fallback` exige `strict_tools == true` en **todas** las hojas y proyección válida en todas.
- Proyección (`C19`): reutiliza `StrictSchema` (modo `:tool`, SIN convertir opcionales no anulables en anulables en el wire), envuelve con `Envelope.wrap/1` y afirma `Envelope.strict?/1`. El validador lógico sigue siendo el esquema original. Fallo cerrado: `ArgumentError` en `new/1` con `"<tool> <puntero>: <motivo>"` y `{:unsupported, {:strict_tools, tool, puntero}}` en petición (tools dinámicas/MCP).
- Durabilidad (`C20`): no cambia `Inventory.fingerprint/2`; fila nueva en `Continuation.Capabilities` (`:strict_tools`, admitido en `@agent_frames`, rechazado en Frame 10/11 con `{:unsupported, :continuation_strict_tools}`).
- Test falsador obligatorio: tabla de tools integradas (`deftool`, `subagent_tool`, `Memory`, etc.) acreditando cuáles proyectan y cuáles fallan cerrado con nombre y puntero, más prueba en vivo en `openai:gpt-6-luna` con llamadas paralelas a tools `deftool` con `strict_tools: true`.

### D.2 Proveedores locales (`:ollama`, `:lmstudio`, `:vllm`) (`C21–C22`)
- **Decisión rigurosa:** en stock ReqLLM 1.31, `:vllm` rechaza `:response_format` (`NimbleOptions.ValidationError`), y `:ollama`/`:lmstudio` no tienen servidor local disponible para ejecutar el gate P1/P2/P3 en vivo aquí. Por coherencia con `AGENTS.md` (*no tratar offline como prueba de backend real*), en 3.1.0 **NO** se activa `:native` sin evidencia real en `:ollama`/`:lmstudio`, y se documenta explícitamente en `known-limits.md` y `design.md` §12 el estado verificado en stock ReqLLM 1.31 (`:vllm` bloqueado por stock; `:ollama`/`:lmstudio` pasan `response_format` literal con claves átomo y quedan pendientes de gate P1/P2/P3 en vivo).
