# Spec F8–F10 — ExAgent 3.1: Salida estructurada de extremo a extremo

**Estado:** Aprobada por el propietario el 2026-11-29 tras consenso técnico entre Gemini (coordinador) y Claude Fable 5.2 (`xhigh`) en `.exagent-local/coordination/AGREEMENT-3.1.0.md`.
**Rama:** `3.1.0` (base `2bb73a54`, con F6 + F7 commiteados; `main` intacta en `v3.0.0` = `f1b8ba8f`).
**Nivel de estabilidad:** todas las superficies nuevas salen como **Candidate** (`@moduledoc` / `candidate_options` / `candidate_fields`); **0 cambios rupturistas** sobre contratos estables de `3.0.0`. `@version "3.0.0"` permanece hasta el commit de release-prep.

---

## Invariantes globales

1. **Solo ReqLLM 1.31 stock** (sin fork, vendor, parche ni parser de wire privado; mantener R1.2 intacta).
2. **`Store.Format.@latest` permanece en `1`.** Toda política nueva de Frame 3 se enlaza en `"policy"` dentro de `output_descriptor` **solo cuando es no por defecto**, de modo que los agentes con defaults de `3.0.0` conservan descriptores, huellas y bytes idénticos a `v3.0.0`, y un rollback a `3.0.0` falla cerrado con `{:error, :continuation_output_changed}` sin mutar el registro.
3. **`%UsageLimits{}` no añade campos en `3.x`** (porque `Authority.limits_load/1` valida `Record.exact?` contra las claves del struct).
4. **`Eval.Report` JSON versión 1 y `%Eval.Result{}` no cambian su esquema serializado** (`Record.exact?` en `report_json.ex`).
5. **Desconocido nunca es cero** (`Eval.budget/1`, `Message.Usage.cache_hit_ratio/1`).
6. **Sin llamadas a proveedores de pago** en pruebas automáticas; verificación offline/loopback + PostgreSQL 17.4 privado.

---

## Objetivo 1 (F8) — Restringir: `output_strict: false | true`

### 1.1 Superficie pública (candidata)
- Nueva opción y campo candidato en `ExAgent`: `output_strict: false` (booleano; default `false`).
- Nuevo campo candidato en `ExAgent.ModelProfile`: `strict_output_modes: []` (subconjunto de `[:native, :tool]`, `@moduledoc candidate_fields: [:file_references, :reasoning_binding, :strict_output_modes]`).
  - `Models.ReqLLM.profile/1`:
    - `:openai_responses_v1`: `[:native, :tool]` (filtrando `:native` por `supports_json_schema_output` y `:tool` por `supports_tools`).
    - `:openai_chat_v1`: `[:native]` (si `supports_json_schema_output == true`).
    - `:anthropic_messages_v1`: `[:native]` (si `supports_json_schema_output == true`).
    - Resto de perfiles (Gemini, OpenRouter, Ollama, LM Studio, vLLM, Bedrock, `:text_v1`): `[]`.
  - `Models.Test.profile/1`: deriva `[:native, :tool]` según `supports_json_schema_output` y `supports_tools` del perfil (si no se sobrescribe explícitamente).
  - `Models.Fallback.profile/1`: intersección de `strict_output_modes` entre todos sus miembros (hojas y fallbacks anidados), igual que `common_file_references/1`.
  - Adaptadores personalizados sin el campo heredan `[]` (fallo cerrado).
- **Sin función pública en `ExAgent.OutputSchema`** (`OutputSchema` es estable). La proyección estricta es interna (`ExAgent.Models.ReqLLM.StrictSchema` o equivalente interno) y visible a través de `ExAgent.preview_request/2..3`.

### 1.2 Matriz de admisión y fallo cerrado (construcción y pre-IO)
Cuando `output_strict: true`:
- `output: :text`, `output_mode: :prompted`, o una unión `:tool` que incluya `:text` → `ArgumentError` en `ExAgent.new/1`.
- Modelo cuyo perfil no incluya `output_mode` en `strict_output_modes` (incluido `Models.Fallback` si alguna hoja no lo admite) → `ArgumentError` en `ExAgent.new/1` y `{:error, {:unsupported, :strict_output}}` en `ModelProfile.check_request/3` / pre-IO.
- Solo aplica a la salida (`:native`, `final_result`, cada rama de unión `:tool` y cada `Output.function/4`). **Las tools de función nunca se tocan.**

### 1.3 Reglas de proyección interna (sin mutar la respuesta del modelo)
- **La respuesta devuelta por el modelo no se transforma ni se borran `null` en silencio.** JSV y Ecto siguen validando la respuesta contra el esquema local completo.
- **Rutas OpenAI (`:openai_responses_v1` `:native`/`:tool`, `:openai_chat_v1` `:native`, y validación en `Models.Test`):**
  1. Cerrar nodos objeto sin `additionalProperties` añadiendo `"additionalProperties" => false`. Si un nodo declara explícitamente `"additionalProperties" => true` o `"additionalProperties" => map` (como Ecto `:map`), **fallo cerrado** indicando la ruta del campo.
  2. Añadir a `"required"` las propiedades que ya son anulables (`anyOf` con `%{"type" => "null"}` o `"type"` que incluya `"null"`). Para módulos Ecto, las asociaciones `embeds_many` opcionales también pueden añadirse a `"required"` porque en Ecto omitido equivale a `[]` (`output_schema.ex:35`).
  3. Opcionales **no anulables** en esquemas escritos a mano → **fallo cerrado** indicando la ruta del campo.
  4. Relajar palabras clave no impuestas por OpenAI strict conservando únicamente el subconjunto verificado en `Envelope.strict?/1` (JSV + Ecto siguen aplicándolas en local).
  5. Fallo cerrado con ruta del campo ante `patternProperties`, `oneOf`, `allOf`, tuplas (`prefixItems` / `items` lista), `$ref`, profundidad ≥ 10 o exceso de presupuestos (5.000 propiedades, 1.000 enums, 120.000 caracteres).
  6. Aserción final interna: `Envelope.strict?(projected) == true` como única fuente de verdad.
- **Ruta Anthropic (`:anthropic_messages_v1` `:native`):**
  - Valida mediante `anthropic_schema!/1` y los límites de complejidad (`optional <= 24`, `unions <= 16`) en `ExAgent.new/1` / pre-IO, fallando cerrado con diagnóstico claro ante esquemas no expresables.
- **Wire en `Models.ReqLLM`:**
  - En `:native` OpenAI con `output_strict: true`: envía `strict: true` y el esquema proyectado (`strict: false` y esquema sin cambios cuando `output_strict: false`).
  - En `:tool` OpenAI Responses con `output_strict: true`: envía `strict: true` y el esquema proyectado en las tools de salida (conservando R1.2); cuando `output_strict: false`, comportamiento exacto de 3.0.0.
  - En `Models.Fallback`: valida el esquema contra las restricciones de **todas** las hojas (p. ej. OpenAI + Anthropic aplica ambos chequeos).
- **`ExAgent.preview_request/2..3`:** añade `strict: agent.output_strict` y `wire_schema` (o proyección de salida cuando `output_strict: true`) dentro de `preview.output` conservando todas las claves existentes.

### 1.4 Durabilidad C7 y pruebas de F8
- `Output.policy/2` incluye `"strict" => true` solo cuando `output_strict: true` (`false` conserva `policy: nil` y bytes 3.0.0 idénticos).
- `Capabilities`: `:strict_output` en `@agent_frames` (Frame 3 raíz y delegado); rechazado en Frame 10/11 con `{:unsupported, :continuation_strict_output}`.
- Pruebas obligatorias:
  - **Canario de wire offline (loopback)** por ruta (OpenAI Responses `:native`, OpenAI Chat `:native`, OpenAI Responses `:tool`, Anthropic `:native`) verificando que ReqLLM 1.31 envía `strict: true` y **no** reescribe `response_format` ni elimina `anyOf` anulables.
  - Prueba dedicada de rechazo (`{:unsupported, :refused_output}`) bajo `output_strict: true`.
  - Estabilidad de `reasoning_prefix` (digest intacto con `output_strict: false`).
  - Frame 3 pausa/reanudación + rollback simulado a `3.0.0` (`:continuation_output_changed` sin mutar Store) en ETS y PostgreSQL 17.4 + rechazo Frame 10/11.
  - Ecto (con opcionales y `embeds_many`), `OutputSchema.Builder`, esquemas a mano (opcional no anulable, `:map`, `oneOf`, tuplas, profundidad), `Models.Fallback` mixto y `preview_request`.

---

## Objetivo 2 (F9) — Cierre de F6/F7 antes de congelar `repair_version: 1`

### 2.1 `:lenient` en la tool de salida (`output_mode: :tool`, post-R1.2)
- `output_repair: :lenient` se admite también con `output_mode: :tool` (cuando `output != :text`; en uniones `[Schema, :text]` aplica a las ramas estructuradas).
- **Frontera férrea:**
  - Corre **solo después** de que el sobre pase R1.2 y solo si falla la validación estricta JSV/Ecto (o si el módulo Ecto declara `exagent_field_aliases/0`, con el mismo fallback estricto monotónico).
  - **Nunca** reparación léxica y **nunca** en tools de función.
  - Aplica únicamente alineación sobre mapa decodificado (`OutputRepair.align_decoded/3`): `:field_alias`, `:string_to_integer`, `:string_to_number`, `:string_to_boolean`, `:single_to_array`, `:enum_normalization`.
  - Incluye `final_result`, uniones `:tool` y `Output.function/4` (recibe el valor ya alineado y validado).
  - No cambia la selección de llamada (`ToolBatch` sigue tomando la primera llamada de salida por posición).
  - **Solo cambia el valor de salida:** el `ToolCall` del historial y los spans OTel conservan los argumentos originales byte a byte (requisito de replay de Anthropic).
  - Monotonía intacta, `Result.output_repair`, `[:exagent, :output, :repaired]` con `mode: :tool`, ligado en `"policy"` de Frame 3 y rechazado en Frame 10/11.

### 2.2 Bloque `<think>…</think>` inicial (`kind: :leading_think_block`)
- Regla estricta en `OutputRepair` (`:prompted` y `:native` con `:lenient`):
  1. Solo si el texto, tras UTF-8 BOM y espacios ASCII, empieza literalmente por `"<think>"`.
  2. El bloque termina en el **primer** `"</think>"`.
  3. El escáner opera únicamente sobre el texto que sigue a `"</think>"`.
  4. **Lo que hay dentro de `<think>` nunca se acepta como respuesta:** si falta `"</think>"` (bloque sin cerrar) o si no existe un objeto válido tras el cierre, **no hay reparación** y se devuelve el error estricto original (corrige el caso actual donde `<think>{obj}</think>` solo o `<think>{obj}` sin cerrar se aceptaban).
  5. Un único bloque inicial; un segundo `<think>` posterior es texto corriente.
  6. Emite `:leading_think_block` en `Result.output_repair.kinds` (y `:surrounding_text` solo si hay prosa adicional fuera de `<think>` alrededor del objeto).
  7. El historial conserva el texto crudo; no sintetiza `Part.Thinking` ni `:thinking_delta`.
- **Streaming (`:prompted` + `:lenient`):** `OutputPreview` retiene las vistas previas mientras un bloque `<think>` inicial esté abierto y solo proyecta borradores sobre el texto posterior al primer `"</think>"`.

### 2.3 Cierre P3-6, P3-7 y telemetría de `output_checks`
- **P3-6:** `:unescaped_control_chars` no escapa `\n`/`\r`/`\t` dentro de **claves de objeto** (solo dentro de valores string); una clave con control crudo cae al error estricto.
- **P3-7:** `ExAgent.OutputSchema.Builder` (`put_field/4`, `put_enum/3`, `add_enum_values/3`) valida que cada valor de `:enum` / `:not_enum` coincida con el tipo declarado del campo (`string`, `integer`, `number`, `boolean`; `nil` permitido solo si el campo es anulable), lanzando `ArgumentError` si diverge.
- **Telemetría `[:exagent, :output, :checks]`:** añade `failed_checks` y `error_checks` (listas ordenadas de nombres declarados, sin mensajes ni contenido) a los metadatos del evento.

---

## Objetivo 3 (F10) — Medir (`Eval`, caché, prefijo estable y `mix exagent.qualify`)

### 3.1 Evaluadores candidatos en `ExAgent.Eval`
- `Eval.output_checks(opts \\ [])`: evalúa `result.output_checks` (opciones: `only: [atom()]`, `require_present: true | false` default `true`, `name:`, `threshold:`). Sin checks cuando `require_present: true` → fallo explícito; devuelve score proporcional y razón nombrando los checks fallidos/error.
- `Eval.tool_sequence(names, opts \\ [])`: comprueba la secuencia de nombres de tools llamadas (`match: :exact | :in_order | :any_order`, default `:exact`, `name:`, `threshold:`). Sin `:subset`/`:superset` y sin colisionar con `outcome.trajectory`.
- `Eval.budget(opts)`: requiere al menos una opción entre `requests:`, `tool_calls:`, `cost_cents:` (más `name:`, `threshold:`). Aplica **`unknown != 0`**: si se fija `cost_cents:` y el coste del resultado es desconocido (`nil`), el evaluador **falla** con razón explícita.

### 3.2 `Message.Usage.cache_hit_ratio/1` (función candidata pura)
- `Message.Usage.cache_hit_ratio(%Usage{}) :: {:ok, float()} | :unknown`.
- Devuelve `:unknown` si faltan `"cache_read_input_tokens"`, `input_tokens`, `"input_semantics"` (o es `"unknown"`), o si el denominador es `<= 0` o el numerador supera al denominador.
- `"inclusive"`: `cache_read / input_tokens`.
- `"exclusive_cache"`: `cache_read / (input_tokens + cache_read + (cache_creation || 0))`.
- **Sin cambios en `%Eval.Result{}` ni en `Eval.Report` JSON versión 1.**

### 3.3 `assert_stable_prefix` en `ExAgent.Case` / `ExAgent.Testing` (candidato)
- Funciona 100 % offline capturando las peticiones `(messages, params)` con `Models.Test`.
- Dos comprobaciones:
  1. **Determinismo entre ejecuciones:** dos runs con la misma entrada producen una primera petición idéntica (detecta timestamps/UUID en instrucciones dinámicas u orden inestable de tools/esquema).
  2. **Monotonía de prefijo en el mismo run:** la petición `N+1` comienza con la proyección exacta de la petición `N` (detecta hooks o compactación que rompen la caché).
- Informa con exactitud de la petición (`1` o `N -> N+1`) y la sección rota (`:system`, `:tools`, `:output` o `:history` con índice).
- Límite declarado: comprueba la proyección de ExAgent, no los bytes de wire de ReqLLM.

### 3.4 Suite de salida estructurada en `mix exagent.qualify`
- Nueva opción `--suite protocol | structured_output | all` (default `protocol`, preservando el comportamiento exacto de 3.0.0; `--switches` estrictamente aditivo).
- Matriz de casos de salida estructurada (plano, anidado con opcionales, enum, unión, lista de objetos) cruzando modos aplicables al perfil (`:tool`, `:native`, `:prompted`), formato (`:json_schema`, `:compact`), reparación (`:none`, `:lenient`) y estrictez (`output_strict: false | true`), marcando celdas no aplicables como `:not_applicable`.
- Por celda reporta: válidas al primer intento, válidas tras reparar, histograma de `kinds`, reintentos, bytes de instrucciones de esquema y `latency_ms`.
- Recibo `--json` estructurado y aviso de consentimiento ajustado al techo real de peticiones de la suite elegida.
- Verificado offline con pruebas de CLI, consentimiento, JSON y loopback HTTP.

### 3.5 Limpieza menor documental
- Corregir referencias obsoletas a «v4» (`docs/guides/support.md:134`, `docs/architecture/design.md:5607`, `lib/exagent/eval/case.ex:204`) para reflejar la versión publicada `1`.
