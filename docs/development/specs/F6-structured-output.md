# F6 — Salida estructurada al estilo BAML para ExAgent 3.1.0 (especificación aprobada)

Base: `v3.0.0` (`f1b8ba8f`) en rama `3.1.0` (`main` permanece congelada en `3.0.0`).
Política de compatibilidad: SemVer estricto sobre contratos estables de 3.0 (`docs/architecture/design.md` §2.1 y §3).
Todas las opciones, funciones, eventos y campos nuevos nacen como **candidatos** (`candidate`).
Estado de revisión previa: **revisada por Claude Opus 5.5 (`high`, `ctx_947fc1718b1f`) el 2026-11-29**; veredicto `AJUSTAR` — todos los ajustes obligatorios **A1–A10** y recomendaciones aceptadas están incorporados abajo.

---

## 1. Problema y evidencia (medición de partida sobre `v3.0.0`)

Hoy ExAgent 3.0.0 ofrece tres modos de salida estructurada (`output_mode: :tool | :native | :prompted`), con cuatro puntos de fricción cuando se trabaja con modelos locales o baratos (Ollama, vLLM, llama.cpp) o en `:prompted`:

1. **Rigidez léxica y de forma en `:prompted` y `:native`.**
   - `ExAgent.Run.Output.finalize_native/2` exige JSON estricto sin vallas ni texto alrededor.
   - `ExAgent.Run.Output.finalize_prompted/2` solo retira **una** valla Markdown que rodee la respuesta entera (`~r/\A```(?:json)?[ \t]*\r?\n(.*)\r?\n[ \t]*```\z/si`).
   - Ambas pasan por `Tool.JSON.decode_unique/1` → `Tool.validate_args/2` (JSV) → `ExAgent.OutputSchema.validate/2` (Ecto). Como JSV corre antes que Ecto, cualquier número serializado como cadena (`"120.50"`), enum en otra caja (`"APPROVED"`), valor único en campo `array`, coma sobrante, comentario `//`/`/* */`, BOM o preámbulo alrededor del JSON fuerza un reintento completo al modelo (o falla con `output_retries: 0`).
2. **Sobrecoste de tokens de JSON Schema en `:prompted`.**
   - `prompted_instructions/1` inserta `Record.canonical(json_schema)`. Para esquemas medianos con opcionales (`anyOf: [..., {"type":"null"}]`), el ruido estructural JSON Schema infla el prefijo de entrada.
3. **Ausencia de descripciones de campo en `ExAgent.OutputSchema`.**
   - Comprobado: ni `ExAgent.Tools` (`@doc` describe solo la tool completa), ni `ExAgent.Schema`, ni `ExAgent.OutputSchema.EctoAdapter` ofrecen descripciones por campo (`description`). Ecto rechaza opciones desconocidas en `field/3`.
4. **Sin vista previa sin IO ni playground de salida estructurada.**
   - No existe una función sin IO para inspeccionar las instrucciones exactas + esquema renderizado + bytes/estimación de tokens antes de llamar al modelo, ni un widget de comparación en `kino_exagent`.

### Medición de partida sobre `v3.0.0` (corpus sintético offline, n = 72 inicial; 74 tras añadir los 2 casos A1/Inv.9)

Corpus en `test/support/structured_output_corpus.ex` (salidas sintéticas etiquetadas, 0 datos reales). **Nota metodológica:** el corpus es sintético y diseñado para ejercitar cada regla y cada prohibición; mide tasa de aceptación en **primer intento** (`output_retries: 0` = aceptadas / fallidas; `output_retries: 1` = aceptadas en 1ª petición / necesitan reintento) y **no** representa frecuencias medidas sobre tráfico real.

| Modo (`v3.0.0` estricto, n = 72) | 1er intento aceptadas | 1er intento rechazadas (reintentan / fallan con 0 retries) |
|---|---:|---:|
| `:prompted` | **11** | **61** |
| `:native` (nota: en producción los modelos locales rara vez llegan a `:native` sin decodificación restringida) | **7** | **65** |

Medición de partida de tamaño en `:prompted` (`v3.0.0`, bytes exactos como cifra principal y tokens como estimación aproximada no facturable mediante `ExAgent.Compaction.Estimate.content/1`, `div(byte_size + 3, 4)`):

| Esquema | `:json_schema` (bytes) | `:json_schema` (tokens est. aprox.) | Instrucción `:prompted` completa (bytes / tokens est.) |
|---|---:|---:|---:|
| Pequeño (`SmallBenchmark`, 4 campos) | 267 | 67 | 383 / 96 |
| Borrador factura (`InvoiceDraftBenchmark`, 16 campos + líneas) | 1.174 | 294 | 1.290 / 323 |
| Anidado (`NestedOrderBenchmark`, 3 niveles) | 1.379 | 345 | 1.495 / 374 |

**Referencia externa:** BAML (BoundaryML, pre-1.0) combina Schema-Aligned Parsing (SAP), esquemas compactos estilo TypeScript y `@description`. Sus cifras BFCL 2024 (gpt-4o-mini 19,8 % → 92,4 %; claude-3-haiku 57,3 % → 91,7 %) son **del propio proveedor, no reproducidas de forma independiente**, sobre modelos de 2024. No copiamos lenguaje propio, codegen multi-lenguaje, telemetría de terceros, emparejamiento difuso de enums ni cierre de JSON truncado.

---

## 2. API y arquitectura cerrada (tras revisión Opus 5.5)

### 2.1 Opciones en `ExAgent.new/1` y campos en `%ExAgent{}`

Añadidos a `@agent_options`, `@agent_candidate_options` y `@moduledoc candidate_fields` de `ExAgent`:

- `output_repair: :none | :lenient` (default `:none`).
  - Válido solo con `output_mode in [:native, :prompted]` (que ya rechazan `output: :text`).
  - Con `output_mode: :tool`, `output: :text`, o cualquier otro valor: `ArgumentError` en `ExAgent.new/1` y `Config.definition!/1`.
- `output_schema_format: :json_schema | :compact` (default `:json_schema`).
  - Válido solo con `output_mode == :prompted`.
  - Con `output_mode in [:tool, :native]`, `output: :text`, o cualquier otro valor: `ArgumentError` en `ExAgent.new/1` y `Config.definition!/1`.
  - **A8:** si `output_schema_format: :compact` recibe un JSON Schema de mapa con construcciones que definen la forma y no se pueden renderizar fielmente (`$ref`, `allOf`, `oneOf`, `if`/`then`/`else`, `dependentSchemas`, `patternProperties`, `prefixItems`, `contains`), `ExAgent.new/1` y `Config.definition!/1` lanzan `ArgumentError` antes de cualquier IO.

**Invariante crítico A4 (sin tocar `params.output_object` ni descriptores 3.0):**
- **Nunca** se añaden claves nuevas a `params.output_object`, `ExAgent.ModelRequest.output`, `Frame.Inventory.output_descriptor/1`, `Catalog.Fingerprint` ni la huella de `Fixture.Dispatch`.
- `ExAgent.Run.Output` lee `state.agent.output_repair` y `state.agent.output_schema_format` directamente desde `state.agent` (manteniendo `ModelRequestParameters` y todos los hashes de 3.0 idénticos byte a byte cuando se usan los valores por defecto).

### 2.2 U1 — Reparación tolerante opcional (`ExAgent.OutputRepair`, `@moduledoc false` interno; `repair_version: 1`)

- **Puerta de entrada única (Inv. 9 borde 1) y puerta de finalización explícita (A7):**
  - Invocada **únicamente** desde `ExAgent.Run.Output.finalize_object/4`. Nunca desde `ToolExecution.decode_args/1`, `Run.EnvelopeRetry`, `handle_output_call/3` (`final_result` en `:tool`) ni `Run.OutputPreview`.
  - `Run.Loop.handle_complete_response/2` pasa explícitamente `response.finish_reason` a `Output.finalize_native/3` y `Output.finalize_prompted/3`.
  - La reparación **solo** se activa cuando `state.agent.output_repair == :lenient` **y** `finish_reason == :stop`. Ni `:tool_calls` (sin llamadas), ni `:length`, ni `nil` ni ningún otro motivo activan reparación.
- **Orden exacto en `finalize_object/4` (A1, A2, D1, D2, D3):**
  1. **Fase 0 — Camino estricto 3.0.0** sobre `strict_text` (el texto tras quitar una sola valla en `:prompted`, o el texto intacto en `:native`):
     - `Tool.JSON.decode_unique(strict_text)` → si `{:ok, data}` y `is_map(data)` → `Tool.validate_args(state.prepared_output, data)` → `cast_validated(state.agent.output, data)`.
     - Si tiene éxito: acepta directamente (`output_repair: nil`, sin evento `[:exagent, :output, :repaired]`).
     - Si falla, guarda `strict_error` exactamente como lo produciría 3.0.0.
     - Si `output_repair != :lenient` o `finish_reason != :stop`: llama inmediatamente a `retry_or_fail(state, strict_error)`.
  2. **Disparador estricto de fase léxica (A1):**
     - La fase léxica corre **únicamente** cuando `decode_unique(strict_text)` devolvió `{:error, %Jason.DecodeError{}}` (JSON ilegible).
     - Si `decode_unique(strict_text)` devolvió `{:ok, non_map}` (p. ej. un array JSON válido `[{...}]` o una cadena `"..."`), o devolvió `{:error, errors}` (claves duplicadas, número inexacto): **nunca** entra en la fase léxica; cae a `retry_or_fail(state, strict_error)`.
  3. **Fase léxica en una pasada lineal O(n) (A2, D1, R4, R6):**
     - Opera sobre el texto crudo completo (`raw_text`, antes del recorte de valla de `:prompted`):
       1. Retira BOM UTF-8 inicial (`\uFEFF`) si existe (`:bom`).
       2. **Extracción de un único objeto equilibrado de nivel 0** (`:surrounding_text` / `:markdown_fence` deducido de lo descartado):
          - Escáner lineal O(n) sin backtracking.
          - Conciencia de cadenas JSON (`"..."` con escapes `\"`, `\\`) **solo a profundidad ≥ 1** (a profundidad 0 las comillas son prosa y no deben abrir cadenas falsas).
          - Rastrea también `[` / `]` a profundidad 0 (**A1**): si un `{...}` aparece dentro de un `[` equilibrado a nivel 0 (p. ej. `Aquí está: [{...}]`), **no** se extrae y falla.
          - **Sin stripping de marcas de proveedor** (Inv. 9 borde 2): no elimina `<think>…</think>`, `<|channel|>` ni `[TOOL_CALLS]`; si `<think>` contiene un borrador con `{...}` además del objeto final, habrá 2 objetos candidatos a nivel 0 y el extractor **falla**.
          - Falla si hay 0 objetos, >1 objetos a nivel 0, o cualquier `{`, `[` o cadena sin cerrar (truncado).
          - Si había texto descartado fuera del objeto: etiqueta `:markdown_fence` si lo descartado contiene vallas ```` ``` ```` y/o `:surrounding_text` si hay otro texto no blanco fuera de vallas. (Sin paso duplicado de vallas.)
       3. **Comentarios y comas sobrantes solo dentro del objeto extraído** (pasada lineal consciente de cadenas):
          - Elimina comentarios `//...\n` y `/* ... */` fuera de literales de cadena (`:comments`). Un `/*` sin cierre falla. Preserva `https://...` y `/* ... */` dentro de cadenas.
          - Elimina comas sobrantes antes de `}` o `]` fuera de cadenas (`:trailing_comma`).
          - **D1 (`repair_version: 1`):** **NO** se admiten claves sin comillas, **NO** se admiten comillas simples, **NO** se admiten comillas tipográficas.
       4. Decodifica el objeto limpio estrictamente con **`Tool.JSON.decode_unique/1`** (garantiza rechazo de claves duplicadas incluyendo escapes Unicode, `NaN`/`Infinity`, números inexactos y sintaxis inválida/truncada). Debe devolver `{:ok, data}` con `is_map(data)`.
  4. **Fase de conversión alineada con el esquema (D3, R7, R8, R9):**
     - Corre sobre `{data, json_schema}` recorriendo esquema y dato a la vez (decidido por desajuste de tipo respecto al esquema, **nunca** parseando mensajes de error de JSV).
     - Subconjunto recorrido (R8): `type`, `properties`, `items`, `enum` y `anyOf` anulable (`[T, %{"type" => "null"}]` o `[%{"type" => "null"}, T]`, más `type: [T, "null"]`). Cualquier otro combinador (`$ref`, `allOf`, `oneOf`, `if`/`then`, `patternProperties`, `prefixItems`, `additionalProperties` con esquema, `anyOf` no anulable) **no se convierte** en ese nodo.
     - Conversiones permitidas:
       - `:string_to_integer`: valor binario en campo `"integer"` que casa exactamente `~r/\A-?(?:0|[1-9][0-9]*)\z/` → `String.to_integer/1`.
       - `:string_to_number`: valor binario en campo `"number"` que casa exactamente la gramática numérica JSON `~r/\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?\z/` y pasa `Tool.JSON.decode_unique/1` (heredando `checked_float!/1`, por lo que números inexactos como `"12.345678901234567890"` no se convierten). Sin espacios, sin `+`, sin ceros a la izquierda, sin separadores locales ni moneda.
       - `:single_to_array` *(desviación registrada sobre el brief: incluye objetos sueltos para `embeds_many`, R7)*: valor distinto de `list` y distinto de `nil` en un campo `"array"` → `[valor]`, alineando después el elemento recursivamente contra `"items"`. (`nil` en array anulable permanece `nil`.)
       - `:enum_normalization`: valor binario en campo con `"enum"` que contiene cadenas, no coincidente aún, donde `String.downcase(String.trim(val), :ascii)` (R9: ASCII determinista independiente de versión de tablas Unicode) coincide con **exactamente una** cadena del enum (si hay 0 o ≥2, como `["open", "OPEN"]`, no convierte).
  5. **Validación final y monotonía (D2, A6):**
     - Si `kinds == []`: falla con `strict_error` (fase 0).
     - Ejecuta `Tool.validate_args(state.prepared_output, repaired)` y `cast_validated(state.agent.output, repaired)`.
     - Si **falla**: llama a `retry_or_fail(state, strict_error)` — **exactamente el mismo error, `Part.Retry`, `output_failure.paths` y presupuesto que el camino estricto 3.0.0** (garantizando la propiedad de monotonía A6; única excepción documentada: un `output_validator` o `output_guard` del host puede rechazar un dato ya validado por JSV+Ecto).
     - Si **pasa**: normaliza `kinds` (orden canónico sin duplicados), emite Telemetry `[:exagent, :output, :repaired]` y llama a `accept_output/3` con el recibo `%{kinds: kinds, repair_version: 1}` (anotado en `Result.output_repair` solo si el intento termina aceptado; si un validador reintenta y el siguiente intento es estricto, `Result.output_repair` es `nil`).
- **Telemetry `[:exagent, :output, :repaired]` (candidate, D4):**
  - Medidas: `%{count: 1}`.
  - Metadatos (sin contenido): `%{agent: state.agent.name, run_id: state.run_id, root_run_id: state.root_run_id, attempt_id: state.attempt_id, mode: mode, kinds: kinds, repair_version: 1}`.
  - Se documenta en `ExAgent.Telemetry` (añadiendo `(candidate)` para que entre en `priv/api-stability.exs`) y se añade `Metrics.counter("exagent.output.repaired.count", tags: [:mode])` a `Telemetry.metrics/0` (declarado en changelog). Sin nuevos tipos de `ExAgent.Event`.
- **Campo candidato en `ExAgent.Result` (D4):**
  - `@moduledoc candidate_fields: [:output_repair]`, campo `output_repair: nil` con tipo `%{kinds: [atom()], repair_version: pos_integer()} | nil`.
- **Historial:** `Message.Response` en `messages`/`new_messages` conserva intacto el texto crudo del modelo.

### 2.3 U2 — Esquema compacto en `:prompted` (`ExAgent.OutputSchema.Compact`, `@moduledoc false` interno; `render_version: 1`)

- Función pura y total `render(json_schema)` que devuelve `{text, lossy_paths}` (nunca lanza excepción, cumpliendo propiedad de totalidad y determinismo).
- En la frontera de configuración (`ExAgent.new/1` y `Config.definition!/1`), si `output_schema_format == :compact` y `lossy_paths != []` (construcciones definitorias de forma no representables: `$ref`, `allOf`, `oneOf`, `if`/`then`/`else`, `dependentSchemas`, `patternProperties`, `prefixItems`, `contains`), lanza `ArgumentError` (A8).
- Reglas de renderizado (`render_version: 1`):
  - Claves ordenadas alfabéticamente (`Enum.sort/1`). Claves que cumplen `\A[A-Za-z_][A-Za-z0-9_]*\z` se escriben tal cual; cualquier otra clave se codifica con `Jason.encode!/1` (R16).
  - Literales de `enum` y `const` codificados con `Jason.encode!/1` (R16).
  - Tipos: `string`, `integer`, `number`, `boolean`, `null`, `object`, `unknown`, uniones `type: ["string", "null"]` → `string | null` (R18).
  - Opcionales (`OutputSchema`): `anyOf: [T, null]` fuera de `required` → `field?: T | null,`; fuera de `required` sin `null` (`embeds_many`) → `field?: T,`; en `required` con `anyOf: [T, null]` → `field: T | null,`.
  - Arrays: `T[]` (o `(A | B)[]` si `T` es unión).
  - Objetos anidados: indentación de 2 espacios; `additionalProperties` con esquema → `Record<string, T>`; objeto sin `properties` → `Record<string, unknown>`.
  - Comentarios inline `// ...` en la línea de la propiedad:
    - Descripción U3 (colapsando `\s+` a un espacio único y saneada en una sola línea, D5);
    - `format: <fmt>`;
    - límites numéricos (`>= N`, `> N`, `<= N`, `< N`, `multipleOf: N`);
    - límites de longitud/ítems (`minLength: N`, `maxLength: N`, `minItems: N`, `maxItems: N`);
    - exclusiones `not: %{enum: [...]}` → `not: <v1> | <v2>` (R17);
    - `pattern` → `pattern: <Jason.encode!(p)>` (R17).
- **Tabla documentada de «no se muestra en `:compact`, lo hace cumplir JSV/Ecto»:** `uniqueItems`, `minProperties`, `maxProperties`, `propertyNames`, `examples`, `default`, `deprecated`, `readOnly`, `writeOnly`, validaciones custom/condicionales del changeset Ecto y restricciones rechazadas en la frontera para `:compact` (`$ref`, `allOf`, `oneOf`, `if`/`then`/`else`, `dependentSchemas`, `patternProperties`, `prefixItems`, `contains`).
- **Instrucción y reintento en `:compact` (D1/A3):**
  - Instrucción: `"Respond only with a valid JSON object (double-quoted keys and strings) matching this schema, with no text or Markdown fences before or after it:\n\n" <> compact`
  - Reintento: `"Respond only with a valid JSON object (double-quoted keys and strings) matching the schema in the instructions, with no text before or after it."`
  - Con `:json_schema` (default): `@prompted_instruction` y `@prompted_retry` **100 % idénticos byte a byte a 3.0.0**.

### 2.4 U3 — Descripciones de campo (`exagent_field_descriptions/0`)

- Convención opcional en módulos Ecto (y sus `embeds_one`/`embeds_many` recursivamente):
  `def exagent_field_descriptions, do: %{field_atom => "non-empty UTF-8 binary"}`
- Validación en `ExAgent.new/1`, `Config.definition!/1` y `OutputSchema.json_schema/1` (D5):
  - Retorno debe ser mapa no-struct;
  - Toda clave debe ser átomo y existir entre las propiedades ofrecidas del esquema (incluidos virtuales ofrecidos; rechaza virtuales no ofrecidos y campos desconocidos);
  - Todo valor debe ser binario UTF-8 válido y no vacío tras `String.trim/1`.
  - Si falla cualquier regla: `ArgumentError` antes de cualquier IO.
- Sin el callback: JSON Schema idéntico byte a byte a 3.0.0.
- Con el callback: añade `:description` (normalizado a `"description"`) en la propiedad (sobre el nodo externo `%{anyOf: [inner, %{type: "null"}], description: text}` en opcionales anulables).
- **Durabilidad (R13):** U3 **sí** se admite en marcos duraderos (es parte del esquema que ya entra en la huella). Nota de migración del host documentada: añadir o cambiar descripciones en un esquema con ejecuciones duraderas abiertas cambia la huella (`continuation_output_changed` / `definition_changed` / `mix exagent.catalog.lock`), también en modo `:tool`. También cuenta contra el límite de 64 KiB de `OutputSchema.Size`.
- **Loopback por proveedor:** se probará OpenAI Responses (`:tool` y `:native`), OpenAI Chat (`:tool` y `:native`), Anthropic Messages (`:tool` y `:native`) y Gemini (`:tool` y `:prompted`) y se documentará dónde se conserva o pierde `"description"`.

### 2.5 U4 — `ExAgent.preview_request/2..3` y `KinoExAgent.playground/2` (A9, A10)

- **`ExAgent.preview_request(agent, prompt, opts \\ [])`** (`@doc stability: :candidate` en `ExAgent`, listada en `design.md` §3):
  - Opciones validadas (candidatas): `[:deps, :message_history, :model_settings]`. Configuraciones inválidas (agente, prompt, opciones) lanzan `ArgumentError` (frontera única, R22).
  - **Un solo camino de código (R21):** comparte una función pura extraída de `ExAgent.Run.Loop` para ensamblar el prefijo del mensaje y las instrucciones (`static` + funciones de instrucciones + `Capability.instructions/2` + `Output.prompted_instructions/1`).
  - **Sin IO propio del framework (R20):** nunca llama al modelo ni toca `UsageLimits`, `RateLimiter`, `SpendBudget`, `Continuation`, `Steering` ni `Fixture`. **No** ejecuta `memory_preload` ni hooks `before_model_request`; devuelve `skipped_hooks: [module()]` con las capabilities que implementan esos hooks omitidos. Documenta explícitamente que las funciones de instrucciones y `Capability.instructions/2` son código del host y se asumen puras, y distingue «request preview» de las vistas previas de streaming (`:output_partial`).
  - Retorno: `{:ok, %{instructions: [String.t()], system_parts: [Part.System.t()], messages: [Message.t()], output: %{mode: atom(), schema_format: atom(), repair: atom(), json_schema: map() | nil, rendered_schema: String.t() | nil, tools: [Tool.t()]}, skipped_hooks: [module()], projection_bytes: non_neg_integer(), estimated_tokens: non_neg_integer(), estimator: :bytes_div_4}}` (o `{:error, reason}` solo si falla una función de instrucciones del host, con el mismo shape `{:capability_failed, ...}` que `run/3`).
- **`KinoExAgent.playground(agent, opts \\ [])`** (candidata en `integrations/kino_exagent`, versión `0.2.0`):
  - Widget mínimo con `Kino.Frame` + `Kino.Control.form` + `KinoExAgent.PlaygroundSession`:
    1. Vista previa lado a lado de `:json_schema` frente a `:compact` (usando `ExAgent.preview_request/3`) con `projection_bytes` y `estimated_tokens` cuando `output_mode == :prompted` (o vista previa única en `:native`/`:tool`).
    2. Ejecución de `ExAgent.run/3` mostrando: texto crudo del asistente → reparaciones aplicadas (`result.output_repair`) → struct/mapa validado o errores.
    3. Exportación de caso para `mix exagent.eval` (**A10 / R23:** nunca usa `Eval.Capture`, que exige C7; exporta `ExAgent.Eval.Case` como dato puro y opcionalmente graba cassette mediante `ExAgent.Fixture.open(path, mode: :record)` si se configura `:cassette_path`!).
  - **Nota de dependencia (`bin/check-livebook`):** `integrations/kino_exagent/mix.exs` pasa a `@version "0.2.0"` y `CHANGELOG.md` documenta que `0.2.0` requiere `exagent ~> 3.1` (la restricción Hex `{:exagent, "~> 3.1"}` se sube junto con `@version "3.1.0"` en el commit de preparación de la release 3.1.0 para que `bin/check-livebook` siga pasando mientras `@version` nominal de desarrollo en raíz sea `"3.0.0"`; anotado también en `docs/development/releasing.md`).

### 2.6 Marcos duraderos y `ExAgent.Catalog` (Invariante 4 + A5)

- Dos filas nuevas en `ExAgent.Continuation.Capabilities` con `frames: []`:
  - `{:output_repair, "Lenient structured output repair", [], {:unsupported, :continuation_output_repair}}`
  - `{:compact_output_schema, "Compact prompted output schema format", [], {:unsupported, :continuation_compact_output_schema}}`
- Comprobadas en:
  1. `Run.Lifecycle.durable_definition/2` y `Run.Loop.prepare_run/1` (Frame 3 root)
  2. `Continuation.Delegation.check_agent/2` (Frame 3 delegate)
  3. `Continuation.HandoffCatalog.definition/4` (Frame 3 handoff)
  4. `Run.Loop.check_structural_projection/2` (Frame 10 Composition, Frame 11 Flow y delegados 10/11)
  5. **`ExAgent.Catalog` y `mix exagent.catalog.lock` (A5):** rechazan construir/bloquear agentes con `output_repair: :lenient` o `output_schema_format: :compact` con los mismos motivos de `Capabilities`.
- **Nota Frame 3 (no implementar en 3.1):** `Continuation.OutputResolution` solo escribe registros en `:tool`; `:native` y `:prompted` reconstruyen el terminal desde el texto de `Message.Response`. Un rollback a 3.0 volvería a finalizar en modo estricto con otro resultado. Para soportarlo en 3.2+ sin nueva versión de journal habría que vincular las opciones y sus versiones (`repair_version`/`render_version`) en `output_descriptor` y `Catalog.Fingerprint` solo cuando no son por defecto, y persistir la salida aceptada reparada o garantizar reejecución versionada.

---

## 3. Registro de decisiones tomadas con el revisor (2026-11-29)

- **Inv. 9:** aceptado con 4 bordes explícitos (entrada única `finalize_object`, sin stripping de `<think>`/marcas de proveedor, solo `Response` terminal, solo `finish_reason == :stop`).
- **D1:** **NO** a `:unquoted_key`, comillas simples ni tipográficas en `repair_version: 1` (sin evidencia en el corpus; `:compact` pide comillas dobles explícitamente y JSON-codifica claves no identificador).
- **D2:** error estricto de fase 0 si la reparación no produce un objeto válido, garantizando la propiedad de monotonía (A6) y documentando el posible coste de reintentos extra en `known-limits.md` y §12.
- **D3:** gramática numérica estricta vía `Tool.JSON.decode_unique/1` (heredando `checked_float!`), decidida recorriendo esquema + dato y no parseando errores de JSV.
- **D4:** campo candidato `:output_repair` en `ExAgent.Result` con forma simplificada `nil | %{kinds: [atom()], repair_version: 1}`; Telemetry `[:exagent, :output, :repaired]` con linaje (`agent, run_id, root_run_id, attempt_id, mode, kinds, repair_version`) y sin contenido; sin nuevo `ExAgent.Event`.
- **D5:** rechazar descripciones vacías/blancas, no binarias, UTF-8 inválidas, claves no átomo o campos no ofrecidos; nombres aceptados (`output_repair`, `output_schema_format`, `exagent_field_descriptions/0`, `ExAgent.preview_request/2..3`, `KinoExAgent.playground/2`), distinguiendo «request preview» de `:output_partial`.
- **D6:** trabajar en la rama `3.1.0` actual (`main` intacta en `v3.0.0`), registrando en el informe qué hunks pertenecen al setup de rama frente a F6.
- **Desviación registrada (R7):** `:single_to_array` incluye objetos sueltos además de escalares para cubrir `embeds_many` sin saltarse JSV/Ecto.

---

## 4. Plan de tests (focalizado en los que falsean la propuesta)

1. **Propiedad de monotonía (A6, prioridad 1):** sobre el corpus ampliado (74 casos) y entradas generadas con StreamData, toda entrada en `:lenient` produce o bien un resultado idéntico al estricto (mismo `Part.Retry`, mismo error, mismos `output_failure.paths`, mismo presupuesto) o bien una aceptación reparada; los casos prohibidos (incluidos `prosa + [{...}]`, `<think>{...}</think> {...}`, `finish_reason: :tool_calls` con solo texto, `finish_reason: :length` en buffered y stream, y `:decimal` inexacto) producen siempre el resultado estricto.
2. **Propiedades StreamData:** round-trip sobre corrupciones permitidas; propiedad «no inventa nada»; determinismo e idempotencia; renderizado compacto total y determinista; coste lineal O(n) sobre 1 MiB de `{` desequilibrados.
3. **Goldens de no ruptura 3.0 (A4):** `Frame.Inventory.output_descriptor/1`, `Catalog.Fingerprint`, huella de `Fixture.Dispatch`, JSON Schema sin descripciones e instrucción/reintento `:prompted` con `:json_schema` idénticos byte a byte a 3.0.0; más test estructural (grep/AST) de entrada única a `OutputRepair`.
4. **Goldens U2 y frontera A8:** renderizado `:compact` de los 3 esquemas benchmark, exclusiones (`not`), `pattern`, `type: ["string", "null"]`, claves no identificador y rechazo con `ArgumentError` de esquemas con `$ref`/`oneOf`/`allOf`.
5. **U3 loopback por proveedor:** OpenAI Responses (`:tool` y `:native`), OpenAI Chat (`:tool` y `:native`), Anthropic Messages (`:tool` y `:native`), Gemini (`:tool` y `:prompted`).
6. **Marcos duraderos + Catalog (A5):** rechazo de `:output_repair` y `:compact_output_schema` en Frame 3 (root, delegado, handoff), Frame 10, Frame 11 y `ExAgent.Catalog`, en ETS y PostgreSQL.
7. **Frontera de configuración + Telemetry + Manifiesto:** `ArgumentError` antes de IO; `[:exagent, :output, :repaired]` solo al reparar y con metadatos libres de contenido; `mix exagent.api.manifest` estrictamente aditivo.
8. **U4 Playground:** `ExAgent.preview_request/2..3` sin IO (modelo que falla si se llama), igualdad golden con instrucciones reales capturadas por `Models.Test`, `skipped_hooks`, y tests unitarios/humo en `integrations/kino_exagent`.

---

## 5. U5 — Nota de diseño: plantillas de prompt comprobadas al compilar (sin implementar en 3.1)

### Concepto

En BAML, cada plantilla es un bloque tipado donde referenciar una variable o campo inexistente falla antes de ejecutar la llamada al modelo. El equivalente idiomático en Elixir sería una macro declarativa o sigilo tipado en tiempo de compilación, por ejemplo:

```elixir
defmodule MyApp.Prompts do
  use ExAgent.PromptTemplate

  defprompt extract_invoice(document_text :: String.t(), currency :: :eur | :usd) do
    ~P"""
    Extract the invoice draft in <%= @currency %> from:
    <%= @document_text %>
    """
  end
end
```

Al compilar el módulo, la macro parsearía el AST de la plantilla (`EEx.compile_string/2` o analizador mínimo de placeholders) y contrastaría todas las referencias con los argumentos declarados (y con `__struct__/0` / `__schema__(:fields)` si el tipo es un struct conocido), lanzando `CompileError` ante claves inexistentes o variables sin usar.

### Coste y compromisos en Elixir

- **Acoplamiento de compilación:** inspeccionar structs externos desde una macro introduce dependencias de compilación entre módulos y riesgo de recompilaciones en cascada o ciclos en Mix.
- **Redundancia con Elixir nativo:** en Elixir, una función pura `def prompt(%Input{document_text: text, currency: currency}), do: "..."` ya valida al compilar claves de struct (`CompileError`) y variables sin usar sin DSL nueva ni fricción con `mix format`/LSP.
- **Mantenimiento:** un sigilo propio requiere reglas de escape, control de flujo, diagnósticos de línea exactos y compatibilidad entre versiones de Elixir.

### Recomendación para 3.2

**No priorizar en 3.2 como núcleo obligatorio** (avalado en revisión previa por Opus 5.5). Solo compensaría en una 3.2+ si existe demanda real de plantillas en ficheros externos `.eex`/`.md` cargados con `@external_resource`, donde una macro ligera `embed_prompt/3` sobre EEx estándar sería más limpia que un DSL propio.
