### Herramientas, salida estructurada y revisores

**Responsabilidad.** Definir las herramientas que el modelo puede invocar (esquema JSON, validación
local de argumentos y resultados, controles de ejecución) y la salida final tipada (Ecto, modos
tool/native, reintentos correctivos y validadores del host). Sobre los hooks de capabilities ofrece
piezas opt-in: recorte de resultados, aviso de repetición, catálogo diferido, asesor y revisor por modelo.

**Módulos.**
- `ExAgent.Tool`: struct de definición y helpers `new/1`, `prepare/1`, `validate_args/2`, `validate_result/2` y `definition/1`.
- `ExAgent.Tools`: `use` más las macros `deftool` (con ctx como primer argumento) y `tool_plain`. Genera `tools/0`, `tool/1` y `__exagent_tool_names__/0`.
- `ExAgent.Schema`: traduce el AST de un typespec a un fragmento JSON Schema. Solo lo usa `Tools`.
- `ExAgent.OutputSchema`: deriva el JSON Schema de un módulo Ecto (`json_schema/1`) y valida con su changeset (`validate/2`).
- `ExAgent.Capability` (behaviour de 4 hooks) y `ExAgent.Capabilities` (privado): reduce los hooks en el orden de la lista.
- Capabilities (structs): `Tool.OutputLimit`, `Tool.RepeatGuard` y `Tool.Search`. `Tool.Advisor` es otra cosa: una fábrica de `%Tool{}`.
- `ExAgent.Judge`: `output_validator/1` y `approver/1`.
- Módulos privados:
  - `Tool.JSON`: normalización, decodificación con claves únicas y errores con JSON Pointer.
  - `Tool.Validator`, `Tool.SchemaBoundary` y `Tool.ValidationVocabulary`: la envoltura de JSV.
  - `Tool.Selection`: el filtro `:all | [names] | {:except, names}`.
  - `Message.Transcript`: el texto acotado que reciben los revisores.

**Contrato público.**
- *Struct `Tool`.*
  - Campos públicos: `name`, `description`, `parameters_json_schema` (mapa o booleano), `kind` (`:function`; `:output` solo para `final_result`), `takes_ctx`, `call`, `max_retries` (≥0, por defecto 1), `timeout` (ms positivos o nil) y `concurrency` (`:parallel` o `:exclusive`).
  - Campos internos: `delegation`, `execution_binding` y `prepared_validator`. No se serializan en `definition/1`.
  - `new/1` aplica `struct!` y valida los tres controles con `ArgumentError`. `ExAgent.new/1` vuelve a validar los controles y prepara los esquemas válidos; un esquema inválido se queda sin preparar y falla al ejecutar el run.
- *Validación.*
  - `prepare/1 :: {:ok, t} | {:error, {:invalid_tool_schema, errs}}`. Admite draft 2020-12 (por defecto) y draft-07, con referencias locales o embebidas. El validador se reutiliza solo para el esquema exacto del que se construyó.
  - `validate_args/2 :: {:ok, args_originales} | {:error, [%{path: pointer, keyword, message}]}`.
  - `validate_result/2`: acepta un binario UTF-8 o un término que Jason codifique con `maps: :strict` y claves únicas.
- *Retorno del callback* (`exagent.ex:3629-3661`, `3543-3579`):
  - `v`, `{:ok, v}` y `{:ok, v, %Usage{}}` dan `:succeeded`, y el usage se suma al run.
  - `{:retry, msg}`, `raise ModelRetry` y `%ModelRetry{}` (suelto o en `{:error, _}`) dan `:validation_error` y un reintento.
  - `{:error, r}` da `:failed` y el run falla con `{:tool_execution_failed, name, r}`.
  - `{:unknown, r}`, los marcadores no confirmados, una excepción, un throw, un exit o un timeout dan `:unknown`, y el run falla.
  - Un resultado no portable da `:unknown` con `{:invalid_tool_result, name, errs}`.
  - Estados posibles: `:succeeded | :validation_error | :denied | :failed | :unknown | :not_executed`.
- *Argumentos inválidos o tool desconocida.*
  - Dan `:validation_error` y un reintento; la tool desconocida lleva el motivo `{:unknown_tool, name}`.
  - `max_retries` cuenta los reintentos consecutivos de cada nombre, y un éxito reinicia la cuenta. Al agotarse: `{:unexpected_model_behavior, {:tool_retries_exhausted, name, err}}`.
  - Este camino solo se recorre con Models custom o Test (ver Discrepancias).
- *Errores de configuración*, antes de cualquier IO: `{:invalid_tool_schema, errs}`, `{:duplicate_tool_name, n}`, `{:invalid_tool_callable, n}`, `{:invalid_tool_control, n, field}`, `:invalid_tool_definition`, `{:invalid_output_schema, errs}`, `:invalid_output_configuration` y `{:unsupported, :native_output | :tools}`.
- *Salida* (`ExAgent.new/1`).
  - Opciones: `output: :text | ModuloEcto` (alias sin documentar `:output_type`), `output_mode: :tool | :native`, `output_retries` (por defecto 1) y `output_validators: [fn output, ctx]`.
  - `:text`: si la respuesta llega vacía, reintenta con "Please respond.".
  - Ecto + `:tool`: crea la tool sintética `final_result`, cuyos argumentos valida `OutputSchema.validate/2`. Un fallo produce un `Part.Retry` con `tool_call_id`. Gana la primera llamada de salida; las demás y sus hermanas reciben un stub `:not_executed`.
  - Ecto + `:native`: el esquema viaja en `params.output_object`. El texto debe ser un objeto JSON estricto, con claves únicas y sin fences ni reparación. Se valida con JSV contra el esquema anunciado y después con el changeset. Exige `supports_json_schema_output: true`; en ReqLLM, `output_profile: :chat_json_schema_v1`.
  - Los validadores del host corren después del esquema y del changeset:
    - `:ok` acepta y `{:ok, nuevo}` reemplaza la salida.
    - `{:retry, msg}` y `ModelRetry` piden otro intento.
    - `{:error, r}` falla con `{:output_validation_failed, r}`. Una excepción da `{:validator_raised, _}` y cualquier otro valor `{:invalid_validator_result, _}`.
    - Al terminar se vuelven a comprobar el deadline, los límites y la cancelación.
  - Al agotarse los reintentos: `{:unexpected_model_behavior, {:output_retries_exhausted, err}}`.
  - `OutputSchema.validate/2 :: {:ok, struct} | {:error, [%{field, message, type, path?}]}`. `path` es una lista de nombres e índices desde la raíz, solo para errores dentro de embeds.
- *Hooks.*
  - `before_model_request/2` puede reescribir `request_messages`, `model`, `settings` y `params.function_tools`.
  - `after_model_request/2` recibe el estado con la respuesta ya incorporada.
  - `before_tool_execute/3` devuelve la call; `after_tool_execute/4` recibe `{:ok, ToolReturn}` o `{:error, e}`.
  - Si un after-hook devuelve algo inválido, el error es `{:tool_hook_failed, name, _}`.
- *Constructores opt-in.*
  - `OutputLimit.new(max_bytes: 32_768 ≥256, keep: :head_tail|:head|:tail, tools:, on_truncate: fn info -> hint | nil)`.
  - `RepeatGuard.new(warn_at: 3 ≥2, tools:)`.
  - `Search.new(deferred:, max_results: 5 (1..50), name: "search_tools")`, más `Search.tools/1` en `:tools`. La búsqueda devuelve `%{"tools" => [%{"name","description"}], "message"}`.
  - `Advisor.new(model:, name: "consult_advisor", description:, instructions:, max_uses: 3, max_transcript_bytes: 32_000, model_settings:, timeout: 120_000)` devuelve un `%Tool{}` con un timeout 5 s mayor.
  - `Judge.output_validator(model:, criteria:, model_settings:, max_transcript_bytes: 24_000, on_error: :accept|:fail)`.
  - `Judge.approver(model:, policy:, model_settings:, escalate: fn call -> :approve|:deny, timeout: 20_000)`.
- *Eventos y telemetría.*
  - `:tool_call_started` lleva `tool_name`, `tool_call_id` y `args`.
  - `:tool_call_finished` lleva además `status`, `success`, `duration_ms` y `duration_measured`.
  - `[:exagent, :tool, :stop]`: `duration` en unidades nativas; metadatos `agent`, `tool_name`, `status`, `success` y `duration_measured`.
  - `[:exagent, :judge, :verdict]`: `%{count: 1}`, con `kind` (`:output` o `:approval`) y `verdict`.
  - Vista previa opt-in: `{:tool_call_delta, %{index, name, fragment}}` con `deps.on_tool_call_delta`. No entra en el historial.
- *Formatos persistidos.*
  - `ToolReturn` exige la clave `content`. `nil` se guarda como null, los átomos por su nombre y los booleanos como booleanos. También lleva `status` (si falta, vale succeeded, salvo que haya marcador de omisión) y `payload_omitted`.
  - `Retry{content, tool_name, tool_call_id}`.
  - Con ReqLLM, `ToolCall.metadata.arguments_codec` vale `"exagent.arguments/1"`.
  - Huella de una tool en continuaciones: `definition/1` (nombre, descripción y esquema) más `kind`, `takes_ctx`, `max_retries` y, si existen, `delegation` y `execution_binding` (`continuation/frame.ex:2890`). `timeout` y `concurrency` quedan fuera. El esquema de salida también entra en la huella.

**Invariantes y guards.**
- La validación local con JSV ocurre antes de invocar, sin coerciones, sin defaults y sin casts. Motivo: publicar el schema no valida el efecto local.
- `SchemaBoundary` rechaza los resolvers remotos o de archivo, las refs a módulos y la mezcla de dialectos. Motivo: los schemas MCP no son confiables y validarlos nunca debe ejecutar código.
- Las claves átomo y string se comparan como JSON. Las colisiones, los valores no JSON y las claves repetidas en el JSON crudo (incluidas las escapadas) se rechazan con `uniqueKeys`. Motivo: Jason ya habría elegido uno de los valores.
- El callback recibe el mapa original. Las tools integradas normalizan a claves string con `with_string_keys`. Motivo: compatibilidad con callbacks del host.
- El conjunto ejecutable es el ofrecido en cada petición, ya preparado tras los hooks. El inventario completo no autoriza una tool omitida. Motivo: Search y la selección por capability no deben abrir autoridad.
- `before_tool_execute` no puede cambiar la identidad de la call (id, nombre, kind, metadata) y sus argumentos se revalidan antes de los permisos. Si se rechazan, el modelo ve un aviso fijo.
- `after_tool_execute` solo puede cambiar `content`, que se revalida como JSON. El outcome bruto se confirma antes del hook. Motivo: un fallo del hook no borra un efecto ya ocurrido.
- No hay replay automático: una excepción, timeout o exit da `:unknown` y el run falla. `ModelRetry` sirve solo para un rechazo corregible antes del efecto.
- Lote: se recogen todos los outcomes antes de decidir, los resultados mantienen el orden del modelo y cada call obtiene una resolución.
- Los contadores `tool_retries`, `output_retries_used`, `run_step`, `tool_calls`, `max_steps` y `agent.output_retries` se restauran tras cada hook de Model, y los controles se revalidan tras la selección. Motivo: un hook no puede reponer presupuestos.
- El changeset Ecto es la autoridad final de la salida. No hay fallback entre modos ni reparación de JSON. Un schema native inválido tras un hook falla con `{:invalid_output_schema, _}` sin reintento: es configuración, no un dato del modelo.
- Revisores:
  - Reciben un transcript de texto acotado, sin datos de replay del proveedor.
  - Una salida nunca se acepta sin revisar si la revisión se cortó por deadline, límites, concurrencia, contabilidad estricta o cancelación (`judge.ex:283-302`).
  - El aprobador ve los argumentos completos, hasta 8.192 B de JSON. Si no caben, la decisión pasa a `:escalate`, que por defecto deniega.
- Advisor y Judge en un run durable con límites de modelo (peticiones, tokens, coste o concurrencia) no consultan: devuelven el aviso o `:judge_failed` con `:continuation_child_descriptor_required`. Motivo: no pueden reservar la petición en el journal.
- RepeatGuard añade su nota solo a la proyección, en la misma posición en cada petición. Motivo: la caché de prompts y el reasoning firmado dependen de ese prefijo.
- Search deriva las tools cargadas del historial, sin estado propio, y en orden estable. Ocultar una tool no es una frontera de seguridad.
- OutputLimit corta en límites UTF-8. El hint aparece entero o no aparece. La reserva de retención (`max_payload_bytes`) se aplica antes de los hooks.
- `ValidationVocabulary` cuenta la longitud en codepoints y aplica `uniqueItems` con igualdad numérica. Retirar solo cuando JSV upstream pase las mismas regresiones.

**Decisiones vigentes.**
- JSV como validador privado: sus structs y errores no son contrato. Un validador propio dejaría semánticas incompletas.
- Ecto es la única autoridad de salida estructurada. El esquema se refleja de un changeset con atributos vacíos: optional → `anyOf` con null (salvo `embeds_many`), Ecto.Enum → valores de almacenamiento, inclusión y exclusión solo si son representables en JSON, la cota más estricta, los umbrales Decimal quedan en el changeset y fechas → `date`/`date-time`. No se añade un segundo sistema de esquemas.
- `output_mode: :tool` por defecto. `:native` es explícito, con `strict:false` y un esquema sin refs. Sin fallback entre modos.
- Un único presupuesto `output_retries` por run, sin reinicio, compartido por esquema, validadores, respuesta vacía o sin `final_result` y JSON native inválido. `max_retries` es por tool.
- `{:error, r}` de una tool es fatal para el run. Solo `{:retry}`/`ModelRetry` vuelve al modelo. Por eso Advisor devuelve sus fallos como texto con `:ok`.
- `timeout` y `concurrency` por tool: las calls paralelas consecutivas forman grupo, una exclusiva corre sola y cada tarea se acota por el deadline del run. Superar el timeout da `:unknown`.
- `deftool`/`tool_plain` derivan el esquema del typespec: todos los parámetros son requeridos, los rangos literales dan `minimum`/`maximum`, `byte()`=0..255, `nonempty_list` da `minItems: 1` y un mapa literal con átomos da propiedades requeridas y `additionalProperties` abiertas. Se conservan las guardas `when`, sin reflejarlas, y el `@doc` se captura al compilar.
- OutputLimit, RepeatGuard y Search son capabilities opt-in sobre hooks existentes: el núcleo no trunca ni bloquea.
- `tools: {:except, names}` evita que una tool añadida después escape a un filtro por lista.
- Search clasifica en local: nombre ×3 más descripción, después nombres de argumentos y después sus descripciones. Acepta nombres exactos separados por comas o espacios y sugiere hasta 200 si no encuentra nada. Si OutputLimit acorta su resultado, recalcula desde la consulta registrada. Sin embeddings.
- Judge usa un veredicto de una línea en texto, válido con cualquier modelo. Un formato inválido recibe un recordatorio con el estado de modelo devuelto. El validador usa `run_child/4`; el aprobador ejecuta un run separado dentro del timeout de la tool.
- Ordenación: `[search, compaction]`, RepeatGuard después de compaction y OutputLimit después de los hooks que necesitan el resultado completo.
- Opciones: las claves desconocidas o duplicadas se rechazan y la precedencia se expresa con `Keyword.merge/2`. Hoy conviven tres mecanismos (ver Candidatos).

**Límites conocidos.**
- La reflexión no describe reglas custom o condicionales. Un changeset que lanza con `%{}` produce un esquema sin `required`.
- No hay modo strict ni `additionalProperties: false`. Hay que comprobar contra el backend real el soporte de `anyOf`.
- Native: puede pasar un refusal perdido junto a JSON válido. El output solo puede ser `:text` o un módulo Ecto.
- OutputLimit no rescata un resultado que supera su reserva, que falla antes del hook, y tampoco acorta fallos ni reintentos.
- Search no indexa propiedades anidadas ni enums. Su plural es mínimo y no es una barrera de seguridad.
- RepeatGuard cuenta por separado `%{id: 7}` y `%{"id" => 7}` en memoria.
- `deftool` no tiene argumentos opcionales ni defaults (se usa `Tool.new/1`).
- El uso de `Judge.approver` nunca se contabiliza. El de Judge en un run durable tampoco. Advisor en un run durable sí aporta su uso mediante el resultado.
- En composiciones durables (frame 10/11) solo la salida por tool admite validadores. El texto y native fallan con `{:unsupported, :output_validators_without_output_tool}`.
- Los callbacks locales no están en un sandbox. Un encoder con estado puede variar entre la validación y la serialización.
- Un juez o un asesor puede equivocarse o ser manipulado: los límites duros pertenecen a Permissions y a las tools.

## Discrepancias

1. **Grave: corrección de argumentos con el backend stock.**
   - La guía promete la autocorrección: `tools-and-output.md:33-35` («lets the model correct an out-of-range value before the body runs») y `:514-516` («Invalid output can trigger corrective requests»).
   - Con `Models.ReqLLM`, unos argumentos que incumplen el esquema lógico (incluido el de `final_result`) hacen que `ReqLLMEnvelope.decode!` lance `:invalid_tool_arguments` (`req_llm_envelope.ex:58-62`, capturado en `req_llm.ex:443-444`). El run termina con `{:model_request_failed, %RequestError{reason: :invalid_tool_arguments}}`, sin segunda petición (`test/exagent/req_llm_envelope_test.exs:399-426`).
   - La guía solo es cierta con el modelo Test o con un Model custom, y `known-limits.md:10` dice lo contrario («reject»).
   - Con ReqLLM, el mismo error del modelo es corregible en `:native` (`exagent.ex:2425-2437`) y fatal en `:tool`.
2. **MCP `isError`.** `mcp.md:175` dice «A result with `isError: true` supplies tool execution output». En realidad `Protocol.result_to_text/1` lo convierte en `{:error, texto}` (`mcp/protocol.ex:220-223`) y el run falla con `{:tool_execution_failed, name, texto}` (`exagent.ex:3571-3572`). El modelo nunca ve el error.
3. **Retornos de tool.**
   - `tools.ex:39`, `tools-and-output.md:114-116` y `migration.md:130-131` solo enumeran `value | {:ok, v} | {:error, r}`.
   - El código acepta además `{:retry, msg}`, `{:unknown, r}`, `{:ok, v, %Usage{}}` y `%ModelRetry{}` (`exagent.ex:3629-3661`).
   - `tools-and-output.md:141` dice «usually ends the run». En el código, `{:error, r}` termina el run siempre.
4. **Tipo de validador.** `ExAgent.output_validator` (`exagent.ex:33-35`) no incluye los retornos `%ModelRetry{}` ni `{:error, %ModelRetry{}}` que acepta `exagent.ex:3729-3734`.
5. **Constructores.**
   - `Tool.new/1` documenta «Raises ArgumentError» (`tool.ex:160`). En realidad una clave desconocida da `KeyError` y un duplicado se resuelve en silencio a favor del último (`struct!`, `tool.ex:163`).
   - `OutputLimit.new/1` y `RepeatGuard.new/1` documentan `ArgumentError` (`output_limit.ex:64-66`, `repeat_guard.ex:231`), pero una clave desconocida da `KeyError`.
6. **Alias `:output_type`.** `exagent.ex:81` acepta `:output_type`, que no aparece en ninguna guía. Si se pasan `:output` y `:output_type` juntos, gana `:output` en silencio (`exagent.ex:173`), en contra de la política de duplicados.
7. **Ejemplo de `OutputSchema`.** `output_schema.ex:81-82` muestra `properties: %{city: ...}` con claves átomo, pero el código genera claves string (`output_schema.ex:98-99`).
8. **`ExAgent.Schema`.**
   - `schema.ex:3-5` se presenta como base de «structured output», pero `OutputSchema` no lo usa.
   - El comentario de `schema.ex:310` dice «its string form», pero el código devuelve `%{}`.
   - Las cláusulas `{:__aliases__, _, [:boolean|:integer|:float]}` (`schema.ex:276-278`) son inalcanzables.
   - `map` sin paréntesis da `%{}`, mientras que `map()` da un objeto (`schema.ex:251`).
9. **Versión de JSV.** `validation_vocabulary.ex:4` dice «JSV 0.25», la guía `tools-and-output.md:131` dice 0.27, design.md:5481 dice 0.22.x y `mix.exs:64` fija `~> 0.28.0`.
10. **`capability.ex`.**
    - `capability.ex:49-51` conserva narrativa de proceso («behavioral change for the pending major»).
    - Los `@callback` declaran `cap :: module()` (`capability.ex:70-73`), pero las capabilities pueden ser structs.
11. **Enlace de Advisor.** `agents.md:45` remite Advisor a `tools-and-output.md`, que no lo documenta. Está en `coordination.md:68-93`.
12. **Qué ven los validadores.** `tools-and-output.md:421` («see … native JSON output») es ambiguo: en native el validador recibe el struct Ecto, no el JSON (`exagent.ex:2429-2433`).
13. **`Tool.kind`.** El valor `:unapproved` (`tool.ex:48`, `message.ex:617`) no tiene ningún productor. `:external` solo se usa en `execution_scope.ex:620`.
14. **`on_tool_call_delta`.** El callback se lee de `deps` (`exagent.ex:2377`) y solo aparece en el changelog 2.0.1. Las guías no lo documentan.

## Candidatos 3.0

1. **ALTA. Errores de esquema de argumentos con ReqLLM.** El mismo dato inválido del modelo hoy se corrige en native, es fatal en `:tool` con ReqLLM y se acepta por cast Ecto en `:tool` con un Model custom (`final_result` no pasa por JSV local, `exagent.ex:2595-2597`).
   - Propuesta: dirigir el fallo del *esquema lógico*, con el sobre bien formado, al camino `:validation_error` + `max_retries` del loop.
   - Aplicar el mismo pre-check JSV a `final_result` en ambos modos.
   - Mantener el rechazo fatal del sobre, del JSON y de los `metadata.error` (guard R1.2).
   - Requiere decidir cómo proyecta `Envelope.encode!` una call rechazada en el historial. Hoy exige argumentos lógicos válidos (`req_llm_envelope.ex:72-75`).
   - Como mínimo, corregir la guía.
2. **ALTA. Contrato de retorno de tools.** Hoy no hay forma de devolver un «falló, sigue» visible al modelo. `{:error, r}` mata el run y `{:retry}` consume `max_retries` (1 por defecto) y se etiqueta como `validation_error`. Un `isError` de MCP (error de dominio, p. ej. «file not found») termina el run.
   - Definir un único `@type Tool.result()` documentado.
   - Crear un estado «fallo informado al modelo» (`:failed`, el run continúa, acotado por `max_steps` y límites), distinto del fallo fatal explícito.
   - Mapear `isError` al primero.
   - Reducir los sinónimos de reintento (`%ModelRetry{}` suelto y `{:error, %ModelRetry{}}`) en tools y validadores.
3. **ALTA. Validación de opciones unificada.** Conviven tres mecanismos:
   - `Keyword.validate`, que da `ArgumentError` ante desconocidas o duplicadas: Search, Advisor, Judge, `ExAgent.new` y 13 módulos en total.
   - `Options.unique` + `struct!`, que da `ArgumentError` ante duplicadas y `KeyError` ante desconocidas, y además acepta mapas o streams: OutputLimit, RepeatGuard y Fallback.
   - `struct!` solo, donde la desconocida da `KeyError` y la duplicada se resuelve en silencio: `Tool.new`, `Skill`, OpenTelemetry y `Models.ReqLLM.new`.
   - Lo que falta en una requerida tampoco es uniforme: `KeyError` por `fetch!`.
   - Propuesta: un helper privado único que exija lista keyword y lance `ArgumentError` ante desconocidas, duplicadas o inválidas nombrando la clave sin su valor. Decidir una sola excepción para lo requerido.
   - El argumento de «streams de pares» (design.md:599-603) no tiene consumidor documentado.
   - El changelog 3.0 ya anuncia «option validation» como cambio.
4. **MEDIA. Errores de configuración de tools con nombre y momento únicos.**
   - `{:invalid_tool_schema, errs}` no dice qué tool falla (`exagent.ex:1547`).
   - Un elemento que no es `%Tool{}` en `:tools` da `{:execution_failed, _}` (`exagent.ex:1552`), pero `:invalid_tool_definition` si lo selecciona una capability.
   - Los duplicados se detectan en el run, mientras que los choques de skills lanzan en `new/1`.
   - Propuesta: `{:invalid_tool_schema, name, errs}` y validar la configuración estática en `ExAgent.new/1`.
5. **MEDIA. Una sola forma de error de validación** para el modelo y para la API. Ahora hay dos: `Tool.validate_args` (`%{path: pointer, keyword, message}`) y `OutputSchema.validate` (`%{field: atom, type, path: [..]}`), y native mezcla las dos en el mismo reintento.
6. **MEDIA. `:output` y `:output_mode` en `new/1`.**
   - Eliminar el alias `:output_type`.
   - Validar en la construcción que el output sea `:text` o un módulo Ecto (`__schema__/1`) y el modo, `:tool` o `:native`.
   - Hoy un valor inválido lanza `ArgumentError` o un `UndefinedFunctionError` en tiempo de run (`exagent.ex:267`).
7. **MEDIA. Mover `deps.on_tool_call_delta` a una opción de run** (`:on_tool_call_delta`, junto a `:on_progress` y `:on_event`). `deps` pertenece a la aplicación y el framework no debería leer claves mágicas de ella.
8. **MEDIA. Contabilidad de revisores.**
   - `:approve` es de aridad 1 y no recibe ctx, así que `Judge.approver` nunca cuenta contra el uso ni los límites.
   - Judge en un run durable no aporta su uso, mientras que Advisor sí.
   - Propuesta: un callback `:approve` de aridad 2 (call, ctx) y que un validador pueda aportar usage. Afecta también a Permissions.
9. **BAJA (hacer, coste trivial). Retirar la compatibilidad del índice 2.3.x de Search** (`search.ex:264-271`, más el párrafo del moduledoc y `tools-and-output.md:397-401`). Solo sirve para una actualización en caliente desde 2.3 y no tiene sentido en una major.
10. **BAJA. Limpiezas menores:**
    - JSON Schema con claves string coherentes en `Schema` y `OutputSchema`.
    - Quitar `:unapproved` de `kind`.
    - Quitar el argumento ignorado de `Tool.validate_result/2`.
    - Quitar `success`, redundante con `status`, de eventos y telemetría.
11. **BAJA, no hacer:**
    - Cambiar el default `on_error: :accept` de Judge: está documentado y `:fail` es opt-in.
    - Renombrar el namespace `Tool.*`, que mezcla capabilities, una fábrica y helpers: sería churn cosmético.
    - El cableado doble de Search (capability más `tools/1`) y las opciones o argumentos opcionales en `deftool` son extensiones aditivas posteriores, no hace falta resolverlos antes de congelar.

## Superado

- **8.2:** «JSV 0.22.x». Hoy se usa `~> 0.28.0`. Sigue vigente el adaptador de vocabulario.
- **8.58 y «Integridad de las pistas de OutputLimit»:** el hint demasiado largo ya no se recorta a prefijo (comportamiento de 2.3.0); se omite y se conserva la vista previa.
- **«Opciones repetidas…», «Configuración del buscador», «Opciones de escalado de Judge»:** la regla de que gane el último o el primer duplicado queda sustituida por el rechazo.
- **«Descripción de herramientas en scripts y releases»:** la lectura de `@doc` desde el BEAM en cada `tools/0` queda sustituida por la captura en compilación. Solo queda el fallback para cabeceras separadas.
- **«Listas en parámetros», «Guardas en funciones», «Matrices…», «Fechas y horas…»:**
  - Ya no se usa `list(integer())` sin `items` ni el esquema abierto para un mapa literal o para `byte()`.
  - Las guardas ya no se descartan.
  - Las fechas ya no se anuncian con nombres de formato literales.
- **«Casteo por defecto…» y «Reintento cuando Ecto…»:** un changeset que lanza ya no termina el run, sino que da un error genérico con reintento.
- **8.61-8.62:** «dentro de un run el revisor usa `run_child/4`» y «con continuación persistida corre aparte y devuelve su uso» quedan matizados por «Límites de la revisión de salida durable» y «Autoridad de modelo en consultas durables de Advisor»: con límites de modelo no se consulta.
- **8.60:** el índice de cuatro campos de 2.3.0, si se aplica el candidato 9.
- **design.md §4:** «`ExAgent.Permissions` (futuro)» y «Schema · OutputSchema» como un único bloque. `Schema` solo sirve a `deftool`.
- No reintroducir el loop textual separado, un flag para desactivar la validación de tools, la reparación de JSON ni el fallback native→tool (alternativas descartadas en 8.2, 8.3 y 8.29).
