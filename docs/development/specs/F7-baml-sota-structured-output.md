# F7 — Salida estructurada BAML SOTA en Elixir (especificación aprobada)

Base: rama `3.1.0` con F6 (U1–U5) verificado.
Revisión previa: **Claude Opus 5.5 (`high`, `ctx_54e6e998cc5d`) el 2026-11-29** — veredicto `AJUSTAR`, **todos los ajustes B1–B10 incorporados abajo**.
Política de compatibilidad: **SemVer estricto sobre contratos estables de 3.0.0**. Todas las APIs, opciones, campos, eventos y módulos nuevos son **candidatos (`candidate`)**. Sin opciones nuevas, cada byte, huella, descriptor, evento, error, cassette y golden de 3.0.0 permanece idéntico. Una sola `repair_version: 1` y `render_version: 1` para toda la release 3.1.0 (B4).

---

## 1. Decisiones arquitectónicas cerradas tras revisión previa (B1–B10)

1. **B1 — Frame 3 duradero mediante `output_descriptor` `"policy"` (sin `Store.Format` nivel 2):**
   - `Store.Format.@latest` permanece en **`1`** (sin bloqueo irreversible de tabla para binarios 3.0.x, sin cambios en `format_test`/`migration_test`, sin IO extra al admitir).
   - Campo interno `output_policy: nil` en `ModelRequestParameters` (`internal_fields`), poblado en `Loop.parameters/2` y `Run.Restore`.
   - `Frame.Inventory.output_descriptor/1` incluye `"policy" => %{"version" => 1, ...}` **solo cuando no es el valor por defecto** (claves activas entre `"repair"`, `"repair_version"`, `"schema_format"`, `"render_version"`, `"aliases"` digest). Enmienda explícita a F6 A4 en §12: configuraciones por defecto de 3.0.0 producen descriptores y huellas 100 % idénticos byte a byte; las no por defecto (que nunca existieron en 3.0.0) atan su política dentro de `"output_fingerprint"`.
   - **Rollback a 3.0.0:** un binario 3.0.0 (al que se le retiran las opciones nuevas) calcula la huella por defecto ≠ `"output_fingerprint"` guardado y `Restore` devuelve `{:error, :continuation_output_changed}` **antes de escribir nada**, dejando intacto el registro y sin afectar al resto de agentes del Store.
   - `Capabilities`: `:output_repair`, `:compact_output_schema`, `:prompted_union` y `:output_checks` pasan a `@agent_frames` (Frame 3 raíz y delegado). Frame 10 (Composition) y Frame 11 (Flow) siguen rechazando las cuatro.
   - `ExAgent.Catalog` y `mix exagent.catalog.lock` admiten definiciones F6/F7 (validando aliases y checks al construir el catálogo; `Catalog.Fingerprint` hereda `"policy"` vía `output_descriptor` y añade `output_checks` solo si la lista no está vacía).

2. **B2 — Aliases de campo (`exagent_field_aliases/0`, solo Ecto, kind `:field_alias`):**
   - Convención opcional en módulos Ecto `embedded_schema` y recursiva por nodo en `embeds_one`/`embeds_many`: `%{field_atom => ["alias1", "alias2"]}`.
   - Validación en `ExAgent.new/1`, `Config.definition!/1` y `Catalog`/`catalog.lock` (antes de IO): mapa no-struct; claves átomo de propiedades ofrecidas; listas no vacías de binarios UTF-8 no blancos; sin colisión con nombres canónicos ni aliases duplicados dentro del mismo nivel de objeto (`ArgumentError`).
   - Ignorados sin error con `output_repair: :none` (un módulo Ecto puede compartirse entre agentes).
   - **Solución a la pérdida silenciosa en campos opcionales (B2):** con `output_repair == :lenient` y aliases declarados, también cuando la fase 0 estricta pasa se comprueba si algún objeto contiene una clave alias con su clave canónica ausente; si es así, se remapea a la clave canónica, se revalida por JSV+Ecto y se acepta con `:field_alias` en `kinds` (excepción documentada a «el éxito estricto es final»). Si coexisten clave canónica + alias o ≥2 aliases para el mismo campo en el mismo objeto: conflicto → vía estricta. Coincidencia exacta en bytes.
   - El digest de aliases entra en `output_policy` **solo** con `output_repair == :lenient` y aliases no vacíos. `:compact` no los anuncia.

3. **B3 — `:unescaped_quotes` con las 7 reglas estrictas de D1 (O(n), cero corrupción silenciosa):**
   - Solo se aplica si se cumplen **todas** las condiciones (si falla una, no se repara y cae al error estricto de fase 0):
     1. Solo en valores de miembro de objeto (comilla de apertura precedida de `:` salvo espacios, a profundidad ≥ 1; nunca claves ni elementos de array).
     2. Misma línea física (entre la apertura y el cierre real no hay `\n` ni `\r` crudos; no se combina con `:unescaped_control_chars` en el mismo valor).
     3. Número **par ≥ 2** de comillas interiores en ese valor.
     4. Ninguna comilla interior va seguida (salvo espacios) de `:`, `"`, `{` o `[`, ni precedida (salvo espacios) de `,`, `:`, `{` o `[`.
     5. Tras el cierre real viene (salvo espacios y comentarios) `}`, `]` o `,` seguido de `"`.
     6. **Postcondición ligada al esquema:** la fase léxica anota el JSON Pointer de cada valor reparado con `:unescaped_quotes` y la alineación comprueba que apunta a una propiedad `type: "string"` (o `string | null`); si no, cae al error estricto.
     7. **Propiedad StreamData obligatoria:** toda aceptación con `:unescaped_quotes` conserva el multiconjunto de claves del texto crudo fuera de los tramos reparados; los contraejemplos de coma ausente (`{"a": "x" "b": "y"}`) y número impar (`{"nota": "dijo "hola", "x": 1}`) van siempre a la vía estricta.

4. **B4 — SAP consolidado en `repair_version: 1`:**
   - `:unescaped_control_chars`: en `clean/2`, `skip_string` pasa a copiar escapando `\n` (`0x0A`), `\r` (`0x0D`) y `\t` (`0x09`) crudos solo dentro de literales de cadena.
   - `:string_to_boolean`: `"true"`/`"false"` tras `String.trim/1` + `String.downcase(:ascii)` solo en campos `"boolean"` / `"boolean" | "null"`.
   - `repair_version: 1` y `render_version: 1` unificados para toda la release 3.1.0.

5. **B5 — Uniones tipadas en `:prompted` con envoltorio explícito `{"<rama>": {...}}`:**
   - `output_mode: :prompted` admite listas de ≥2 ramas estructuradas (`[Invoice, CreditNote]` o `[Output.tool(Invoice, name: "invoice", description: "..."), CreditNote]`, mapas o Ecto).
   - Rechazos en frontera (`ArgumentError`): `:text` dentro de unión `:prompted`, `Output.function/4` en `:prompted` y uniones en `:native`.
   - **Envoltorio explícito `{"<nombre_rama>": {...}}`:**
     - `:json_schema`: esquema raíz canónico `{"type":"object","properties":{rama: esquema…},"minProperties":1,"maxProperties":1,"additionalProperties":false}` con `Record.canonical/1` (descripción de rama en `"description"` del subesquema).
     - `:compact`: `{ invoice: { ... } } | { credit_note: { ... } }` (claves no identificador JSON-codificadas; `// <descripción>` por rama).
     - Selección O(1) por la única clave exterior (`Result.output_name = rama`); después se aplica el pipeline de una sola rama (incluido `:lenient` y aliases de esa rama).
     - `:lenient` **no** desenvuelve ni adivina un objeto sin envoltorio: falla a la vía estricta con mensaje de reintento que nombra las claves de rama válidas.
   - **Descriptor v2:** `"version" => 2, "mode" => "prompted", "outputs" => [%{"kind", "name", "fingerprint"}]` (con ramas en orden y `"policy"` si aplica).
   - `structural_mode` aplica `:prompted_map` en Frame 10/11 a cada rama mapa. Adaptados `output_config`, `prepare_request_output`, `finalize_prompted`, `cast_validated`, `failure_schema`, `RequestPreview` (incluido `rendered_schema`) y `OutputPreview` (elige rama al cerrar la clave exterior).

6. **B6 — Checks blandos no bloqueantes (`output_checks` / `Result.output_checks`):**
   - Opción candidata `output_checks: [{name_atom, fun_arity_2 | {:pure, fun_arity_1}}]` en `ExAgent.new/1`, validada en `Config.definition!/1` y `Catalog`/`catalog.lock` (nombres átomo únicos no-nil).
   - **Orden crítico:** corren **después de `guard_output` y ANTES de `Writer.output_resolution` / `Writer.finish`** (tanto en `handle_output_call/3` como en `accept_output/3`). La cancelación y el plazo en `ExecutionScope.check/1` siguen ganando antes del commit duradero.
   - Vocabulario único: `:ok | {:fail, binary}`. Cualquier otro retorno (`{:fail, non_binary}`, excepción, exit/throw, `ModelRetry`) → `%{status: :error, message: bounded_512_utf8}` (no reintenta ni falla el run). `:exagent_stream_cancelled` se relanza.
   - Reciben el `Result.output` final (tras `Output.function/4` si la hay).
   - `Result.output_checks` (`candidate_fields`, default `nil`): mapa `%{name => %{status: :passed | :failed | :error, message: String.t() | nil}}` solo en vivo (ni en registros persistidos ni en `Event` `:run_finished`; `nil` sin checks o en resultados reconstruidos).
   - Telemetry `[:exagent, :output, :checks]` (candidate, sin contenido): medidas `%{total, passed, failed, error}`, metadatos `%{agent, run_id, root_run_id, attempt_id, mode}` (sin nombres ni mensajes).
   - Fuera de `output_descriptor`; clave `output_checks` en `Catalog.Fingerprint` solo cuando no está vacía (sin exigir MFA). Admitidos en Frame 3 (se reejecutan al refinalizar), rechazados en Frame 10/11.

7. **B7 — Streaming semántico recortado (`output_stream` + `OutputPreview` v2):**
   - Opción candidata `output_stream: nil | keyword()` en `ExAgent.new/1` (default `nil`; `ArgumentError` con `output: :text` o claves desconocidas).
   - **Sin `complete_fields` ni `include_state`** (cero cambios en `Event`, `Event.Export`, `RunEvent`, `Server.EventStream` ni `Chat.*`).
   - Dos claves limpias de alto valor:
     - `stream_text_fields: [atom() | String.t()]`: streaming incremental de texto para propiedades de nivel superior que sean `string` o `string | null` **sin** `enum`, `const`, `pattern`, `format` ni `minLength` (validado en `new/1`/`definition!/1` con `ArgumentError`). Recorte seguro al último escape JSON completo (`\uXXXX`, pares sustitutos) y límite UTF-8 válido, coste acotado O(n) dentro de los techos vigentes de `OutputPreview` (64 KiB, 4096 fragmentos, máx 32 emisiones).
     - `not_null: [atom() | String.t()]`: retiene la emisión de `:output_partial` hasta que todos los campos listados estén completos y no sean `nil` (validado contra propiedades ofrecidas).
   - **Preview tolerante (solo con `output_repair: :lenient` en `:prompted`):** comparte el escáner de prefijo de `OutputRepair` (BOM, vallas, prosa, `[` a nivel 0, comentarios en objeto) para emitir `:output_partial` en vivo incluso cuando el modelo escribe prosa antes del `{`. Documentado en `known-limits.md` que un `<think>{...}</think>` provisional puede aparecer en preview antes de ser rechazado al finalizar.
   - **Uniones `:prompted` en streaming:** eligen rama en cuanto aparece la clave exterior `{"<rama>": ...}` del envoltorio B5.

8. **B8 — `ExAgent.OutputSchema.Builder` (candidato, mínimo y solo sobre mapas):**
   - Módulo público `@moduledoc stability: :candidate` (listado en `design.md` §3), puro e inmutable, **sin `from_ecto/1`** (evitando la ilusión de perder el struct/changeset Ecto; quien quiera partir de Ecto pasa explícitamente `ExAgent.OutputSchema.json_schema(Mod) |> Builder.from_schema()`).
   - API mínima y afilada:
     - `new/0`, `from_schema/1`
     - `put_field/4`, `drop_field/2`
     - `put_enum/3`, `add_enum_values/3` (soporta campos simples, opcionales `anyOf: [T, null]` y rutas anidadas como `["lines", "category"]`)
     - `put_description/3`
     - `build/1` (`{:ok, map()} | {:error, [map()]}`) y `build!/1` (valida 64 KiB + JSV; `ArgumentError` si falla).
   - Documentado: en runs duraderos el host debe reconstruir exactamente el mismo mapa para conservar la huella.

9. **D.2 — `KinoExAgent.playground/2` v2:**
   - Muestra `result.output_checks` (estado + mensaje por check) y `result.output_name` para uniones `:prompted`, y funciona con esquemas construidos con `OutputSchema.Builder` y uniones `:prompted` lado a lado (`:json_schema` vs `:compact`). Conserva `version: "0.2.0"` y `{:exagent, "~> 3.0"}` hasta la preparación de la release 3.1.0.

---

## 2. Plan de pruebas falsadoras (B10)

1. **Rollback simulado (B1):** Frame 3 escrito con `:lenient` + `:compact` en ETS y PostgreSQL 17.4 privado → reanudar con el agente por defecto (3.0.0) devuelve `{:error, :continuation_output_changed}` sin mutar el registro (misma revisión) → reanudar después con la definición 3.1 termina con la misma salida reparada.
2. **Cursor `"response"`:** caída simulada entre respuesta y terminal con `:lenient` → reanudación produce salida idéntica, mismo recibo `output_repair` y mismo `output_retries_used`.
3. **Goldens 3.0 por defecto:** `output_descriptor`, `Catalog.Fingerprint`, `HandoffCatalog`, `Fixture.Dispatch` e instrucciones `:json_schema` idénticos byte a byte a 3.0.0.
4. **D1 y B2:** contraejemplos de comillas (`{"a": "x" "b": "y"}` y `{"nota": "dijo "hola", "x": 1}`) van a la vía estricta + propiedad StreamData de conservación de claves; campo opcional con alias (`exagent_field_aliases/0`) conserva su valor en el struct; conflicto canónica+alias y doble alias van a la vía estricta.
5. **B6:** check que excede el plazo falla el run **antes** de escribir `output_resolution`/`finish`; check que lanza excepción o `ModelRetry` produce `status: :error` con salida aceptada; Telemetry `[:exagent, :output, :checks]` sin contenido.
6. **B5:** ramas solapadas con envoltorio `{"<rama>": {...}}` → selección exacta; sin envoltorio → vía estricta nombrando las ramas válidas; Frame 10/11 rechaza `:prompted_union` y `:prompted_map` por rama.
7. **Recorrido E2E integral:** unión `:prompted` + `:compact` + `:lenient` (con control chars, comillas interiores, alias, número en cadena, enum) + `output_checks` + pausa/reanudación por aprobación en **Frame 3 (ETS y PostgreSQL 17.4)** + streaming semántico (`stream_text_fields` + `not_null` + preview tolerante) + `Builder` + `KinoExAgent.playground/2`.
