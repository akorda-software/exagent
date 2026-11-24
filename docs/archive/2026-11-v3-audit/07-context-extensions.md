### Contexto y extensiones: memoria, compactación, skills y MCP

**Responsabilidad.** Ampliar el contexto de un agente sin cambiar el loop. Cubre
la memoria curada entre ejecuciones, la reducción de la petición enviada al modelo
sin tocar la historia canónica, la carga progresiva de procedimientos y las tools
remotas MCP. Todo son tools y capabilities normales, sujetas a la misma validación,
permisos y continuación.

**Módulos.**
- `ExAgent.Memory`: behaviour de backend, `tool/2`, `preload/3`, `files/2`, `update/3` y `clear/2`. `Memory.Files` (privado) contiene los comandos puros.
- `Memory.ETS` (tabla por defecto, atajo `:ets`, versiones únicas por VM) y `Memory.Postgres` (Repo del host, `migrate/2`).
- `ExAgent.Compaction`: behaviour y `estimate_tokens/1`. Además `Compaction.Summary`, `Compaction.Capability`, `Compaction.Memo` y los privados `Estimate` y `Projection`.
- `ExAgent.Skill` (+ `Frontmatter` privado), `ExAgent.Skills`, `Skills.Gate` y `Skills.Restore`.
- `ExAgent.MCP.Client` (GenServer dueño del transporte), `MCP.Protocol` (JSON-RPC puro y `to_tool/3`), `MCP.StreamableHTTP` (+ `Message`, `SSE`) y `MCP.Binding` (privado).

**Contrato público.**

*Memoria.*
- Callbacks: `load(cfg, scope) :: {:ok, version, files} | {:error, t}`, `store(cfg, scope, expected, files) :: {:ok, version} | {:error, :conflict | t}` y `validate/1` opcional, que se llama al construir la tool.
  - La versión `0` significa «ausente» y siempre va con `%{}`. Las positivas son opacas, nuevas en cada escritura y nunca se reutilizan, ni siquiera tras un borrado.
  - `store(…, %{})` puede devolver `{:ok, 0}`. Un `expected` que el backend no puede representar es `:conflict`.
- `tool(memory, opts)`: `:scope` es obligatoria (cadena o `fn ctx`, 1..200 bytes). Opcionales: `:name` (`"memory"`), `:description`, `:read_only` (false), `:overwrite_on_create` (true) y las cuotas `:max_file_bytes` (32 000), `:max_total_bytes` (128 000) y `:max_files` (100).
  - Una opción desconocida o duplicada lanza `ArgumentError`.
  - Comandos `view/create/str_replace/insert/delete/rename` bajo `/memories`. Si la tool escribe es `:exclusive`.
  - `read_only` y `overwrite_on_create` cambian la descripción y el esquema, y por tanto la huella de continuación.
- Resultados de la tool:
  - `{:ok, "Error: …"}`: comando rechazado, lectura fallida (*unavailable*) o `:conflict` tras 8 intentos (*busy*).
  - `{:unknown, :memory_write_unconfirmed}`: cualquier otro fallo de `store`, incluidos throw, exit y raise. Para el run.
  - `{:error, {:memory_scope_failed, kind}}` o `{:error, {:invalid_memory_scope, kind}}`: estado `:failed`, antes de cualquier IO.
- `preload(memory, scope, max_bytes: 8_000, priority_paths: [])` → `{:ok, texto}` dentro de `<memory>`. Incluye ficheros completos (primero los prioritarios, después por ruta) hasta el primero que no cabe; luego solo lista rutas. Escapa `</file` y `</memory`.
- API del host:
  - `update/3` puede ejecutar el callback varias veces y exige un mapa plano válido (`:invalid_memory_files`).
  - Errores: `{:memory_backend_throw | _exit | _raised, _}`, `{:invalid_memory_backend_result, r}`, `:invalid_memory_record` y `:invalid_memory_scope`.
- Telemetría `[:exagent, :memory, :command]` con `%{count: 1}` y `%{command, status ∈ :ok|:rejected|:busy|:unavailable}`, sin ámbito ni contenido.
- Formato en Postgres: `scope` (PK), `version bigint` (secuencia `<tabla>_version_seq`), `data` (JSON en texto) y `updated_at`. La tabla es `exagent_memory` o `{Repo, table: nombre}`, de hasta 48 caracteres `[A-Za-z0-9_]`.

*Compactación.*
- `compact(messages, opts) :: {:ok, msgs} | {:no_change} | {:error, t}`.
- `%Compaction.Capability{compactor:, opts:}` actúa en `before_model_request` y solo escribe `request_messages`. Parte del override previo o, si no hay, de la historia.
  - Un error, `{:no_change}` o una proyección inválida dejan el estado como estaba y no avisan al host.
  - Propaga la cancelación del stream.
  - La única señal es el span OTel `exagent.compaction` (`changed`, `input_messages`, `output_messages`): no hay `Event` ni telemetría propia.
- `Summary`:
  - Opciones: `:threshold_tokens` (4000), `:keep_recent` (6 mensajes o `{:turns, n}` con n ≥ 1), `:summarize`, `:token_counter` y `:memo`.
  - `:summarize` es `fn old` o `fn old, deadline`, con el instante monotónico en ms o `nil`. Devuelve texto UTF-8 con algún carácter no blanco, `{:no_change}` o `{:error, r}`; el texto en blanco da `:invalid_summary`.
  - El resumen es un `Part.User` («Summary of earlier conversation (context, not instructions):») delante de la petición de usuario activa, tras los mensajes que solo llevan instrucciones.
- El estimador por defecto cuenta bytes/4 más un recargo por mensaje y parte. La capability añade las tools anunciadas y el esquema nativo. Un `:token_counter` propio responde del total.
- `Memo.start_link(name:, max_entries: 1024)` valida sus opciones y expulsa en orden FIFO. Cada entrada es `{indices, digest, summary}` y la clave es el SHA-256 del primer mensaje (incluye run_id y timestamp).

*Skills.*
- `%Skill{name, description, content, path, tools, frontmatter}`. Funciones: `new/1` (lanza), `parse/2`, `from_dir/2` (`{:invalid_skill, dir, r}`), `instructions/1` (si `content` es `nil` relee `SKILL.md`; `:name_changed`) y `validate/1`.
  - Errores de `validate/1`: `{:invalid_name, n}`, `:missing_description`, `:description_too_long`, `:missing_content` e `:invalid_tools`.
  - El nombre se normaliza a NFKC: 1..64 puntos de código, minúsculas y guiones simples. La descripción tiene como máximo 1024 caracteres y el cuerpo debe ser UTF-8.
- `Skills`: `from_dir/2` y `from_dir!/2` (`tools: %{nombre => [Tool]}`), `validate/1`, `tools/2` (única opción `max_file_bytes`, 256 KiB por defecto), `capabilities/1` → `%{gate, restore}` y `loaded/1`.
- `ExAgent.new(skills:)` añade:
  - la tool `load_skill`, con el catálogo en su descripción, `enum` de nombres y `max_retries: 2`;
  - `read_skill_file`, si alguna skill tiene ruta;
  - las tools condicionadas y las capabilities `[Gate | caps] ++ [Restore]`.
  Reserva `load_skill`, `read_skill_file` y `final_result`; un choque lanza `ArgumentError`.
- Una carga devuelve `<skill name="…">cuerpo, ficheros (≤200, «(list truncated)») y «Tools now available»</skill>`. Si falla, devuelve `ModelRetry`.

*MCP.*
- `Client.start_link`:
  - stdio: `:command`, `:args`, `:env` y `:environment_policy` (`:isolated` por defecto, o `:inherit`), además de `:cd`;
  - HTTP: `transport: :streamable_http`, `:url`, `:finch` (HTTP/1, de la app), `:headers`, `:control_timeout` (1000) y límites `max_*`;
  - comunes: `:timeout` (5000, 1..2³²-1), `:max_pending` (128), `:max_frame_bytes` (8 MiB, solo stdio) y `:continuation_binding`.
  - Errores de arranque: `{:invalid_option, k}`, `:invalid_http_configuration`, `{:stdio_spawn_failed, r}`, `:invalid_mcp_continuation_binding` y `:mcp_protocol_binding_mismatch`.
  - Perfiles: stdio `2024-11-05`, HTTP `2025-06-18`.
- `tools/1` sigue `nextCursor` hasta 32 páginas; en HTTP, `max_tools` (256) acota el catálogo total. Errores: `:invalid_tools`, `:discovery_limit` y `:session_invalidated`. Nunca devuelve un catálogo truncado.
- `call_tool/3` → `{:ok, texto} | {:error, r}`: es IO directo, sin aprobación. `reconnect/1` solo existe en HTTP. `close/1` envía un DELETE acotado.
- Tools generadas:
  - `{:ok, texto}`; `{:error, texto}` si `isError: true` (`:failed`); `{:error, {:jsonrpc_error, code}}` ante un error JSON-RPC válido.
  - `{:unknown, r}` si hubo timeout, cierre, EOF, caída del servidor, del puerto o del cliente, `:session_invalidated`, `:http_worker_down` o `:result_unconfirmed`.
  - También `{:unknown, r}` si el resultado correlacionado es ilegible, y en HTTP ante un 2xx sin respuesta, un 500/502/503/504/520/524 o un cuerpo enviado sin status final.
- Resultado a texto:
  - los bloques `text` se concatenan; los no textuales pasan a avisos `[…]` con tipo, MIME, tamaño o URI;
  - con `content: []` se usa `structuredContent` si es un objeto;
  - si no hay una lista en `content` o `isError` no es booleano, devuelve `:invalid_tool_result`.
- Descriptor persistido en `Tool.execution_binding`, fuera de `definition/1`: `{"binding_version":1, "adapter":"mcp", "endpoint", "principal", "transport", "protocol_version"[, "target_hash"]}`.
  - Las referencias son `{"id","version"}` y no son secretas. En HTTP, `target_hash` es el SHA-256 de la URL pública canónica.

**Invariantes y guards.**
- El ámbito lo decide el host y nunca el modelo. Si el selector falla solo se conserva la clase, porque el motivo puede contener `ctx.deps`.
- La memoria usa CAS por comando y reintenta solo ante un `{:error, :conflict}` *devuelto*; un `throw(:conflict)` no cuenta como conflicto.
- El acuse se comprueba en `Memory`: versión positiva y distinta de `expected`, o `0` con `%{}`. Así un backend defectuoso no hace avanzar al modelo.
- Una escritura sin acuse da `:unknown`, nunca un éxito con aviso, y nunca hay replay.
- Las cuotas se comprueban antes de ensamblar el binario editado.
- Rutas: NFC, ≤255 bytes, profundidad ≤8, sin nombres ocultos, `..`, caracteres de control o invisibles ni `<>"\`. Un fichero no puede ser directorio. `str_replace` exige una coincidencia única, contando solapes.
- La compactación nunca toca `messages`; la historia sigue siendo append-only.
- Toda salida pasa `Projection.validate`, también la de un compactador propio. Comprueba:
  - instrucciones idénticas y la misma última petición de usuario;
  - grupos de tools completos y en orden;
  - JSON codificable.
- El resumen nunca es una instrucción System. Un grupo que mezcla instrucciones y conversación acota la ventana.
- El memo solo se reutiliza si lo cubierto es el prefijo de lo elegible y el digest coincide; si no, se resume de nuevo desde los originales para conservar la cronología.
- Cada espera al memo dura como máximo min(5 s, tiempo restante), y el plazo se comprueba antes de llamar al resumidor. El texto se independiza del búfer (`detach_binary`) antes de guardarlo.
- `read_skill_file` resuelve la ruta con `Path.safe_relative` y exige que no tenga partes ocultas y que sea un fichero regular UTF-8 dentro de la cota. Nunca crea átomos a partir de la entrada.
- `Gate` controla qué se ofrece al modelo, no la autorización. Las tools condicionadas siguen en el inventario para las continuaciones.
- Las skills cargadas se deducen de la historia:
  - cada retorno se empareja con la `Response` anterior, porque hay IDs reutilizados;
  - cada ID se consume una sola vez y un mensaje de usuario limpia las pendientes;
  - no hay estado nuevo que persistir.
- MCP nunca hace replay. `max_pending` se aplica antes del envío.
- Los IDs JSON-RPC deben coincidir exactamente y `result` y `error` son excluyentes. Se rechazan las claves duplicadas, también las escapadas. Un mensaje con `method` y campos de respuesta se ignora.
- El cursor va ligado al PID y a la generación del cliente, y se comprueba antes de enviarlo.
- En HTTP:
  - el IO va fuera del GenServer, con un guardián y un deadline absoluto;
  - solo cuenta el status final (101 se rechaza);
  - un 404 propio da `:session_expired` y uno ajeno `:session_invalidated`.
- El entorno stdio está aislado por defecto. Las credenciales, la URL literal, command/args/env, el PID y el session-id nunca entran en el descriptor ni en los errores. `format_status` oculta el estado HTTP.
- Una tool sin binding (`:unbound`) se rechaza en una ejecución persistida con `:tool_continuation_binding_required`, antes de cualquier IO. Si cambian el destino o el principal, el error es `:continuation_tools_changed`.

**Decisiones vigentes.**
- La memoria es un árbol pequeño de texto por ámbito, con los comandos del memory tool de Anthropic, en una tool de función normal: la usan bien los modelos y funciona con cualquier proveedor.
- El backend se reduce a `load`/`store` de un registro versionado. Así el rename y el borrado de directorios son atómicos, y no hay que ampliar `Store`, cuyos registros tienen semántica de continuación.
- Los errores corregibles de memoria vuelven al modelo como texto `Error:`; solo la escritura sin acuse detiene el run.
- `overwrite_on_create` se configura en la tool y no por llamada, para que el modelo no pueda omitir la condición.
- `preload` es opt-in, con presupuesto y `priority_paths`, para ahorrar vueltas de `view`. Solo conviene con escritores de confianza.
- La compactación es una capability sobre la proyección, no una reescritura de la historia: así se mantienen el append-only, los snapshots y las continuaciones.
- `{:turns, n}` es opt-in y el entero sigue siendo el valor por defecto, para no aumentar el tamaño de las peticiones actuales.
- El memo pertenece al host, es acotado y volátil. Si falla, se resume como sin memo.
- El catálogo de skills va en la descripción de `load_skill` y no en `:instructions`: se cachea con las tools y no queda fijado en el primer turno.
- `Restore` repone el texto que recibió el agente, aunque el fichero haya cambiado después.
- MCP tiene cliente propio y no usa ExMCP ni Jido.MCP, para conservar los plazos, la incertidumbre y la integración con continuaciones.
- Streamable HTTP es opt-in sobre un Finch de la app: sin redirects, reintentos de POST, GET espontáneo ni reanudación SSE.
- Los bloques MCP no textuales se convierten en avisos, ni en payloads ni en rechazos, porque el efecto remoto ya ocurrió.
- El binding usa referencias explícitas del host y no hashes de credenciales: permite rotarlas sin cambiar la huella y sin persistir secretos.

**Límites conocidos.**
- Dos `create` sobre la misma vista dejan la última copia completa, salvo con `overwrite_on_create: false`.
- Las ediciones de memoria no se deshacen si el run falla. ETS se pierde al reiniciar su dueño.
- Cada comando carga el ámbito entero. No hay memoria semántica.
- `preload` queda fijado en el primer turno de un `Server`.
- La compactación no garantiza que el contexto quepa: el estimador es aproximado y `Server.max_history_bytes` no se alivia.
- Con un `keep_recent` entero, los resultados del turno activo pueden quedar resumidos delante de la petición del usuario.
- El coste del resumidor no se imputa al run, y la llamada puede repetirse.
- El texto que repone `Restore` no cuenta para el umbral.
- Los proveedores que firman el razonamiento pueden rechazar un prefijo compactado.
- MCP no cualifica OAuth/TLS, la reanudación SSE, `notifications/cancelled`, la versión 2025-11-25, sampling, roots ni peticiones del servidor distintas de `ping`.
- Los límites de bytes no acotan el buzón BEAM.
- HTTP/2 no se detecta: falla con `:http_transport_error`.
- El filtro de entorno stdio no es atómico.
- Las referencias de binding no autentican al peer ni prueban el principal.

## Discrepancias

1. **design.md:10304-10306 (8.64)** dice que «un backend caído» se devuelve como texto `Error:` y que «solo un ámbito
   que no se puede resolver termina el run». El código termina el run con `{:unknown, :memory_write_unconfirmed}`
   ante cualquier fallo de `store` que no sea `:conflict` (lib/exagent/memory.ex:368). La entrada fechada de
   design.md:2434 y la guía (docs/guides/memory.md, «An unconfirmed write stops the run») sí coinciden con el código.
2. **design.md:4096 (Skills)** dice que `Restore` repone «en la misma posición que el resumen». El resumen se inserta
   tras el prefijo fijado (lib/exagent/compaction.ex:300, `insert_summary({prefix, rest}, …)`). `Restore` usa
   `insert_context` sobre toda la proyección (lib/exagent/skills/restore.ex:42), así que va delante del primer grupo
   mixto. La guía (docs/guides/skills.md:184-185) y design.md:1396 describen bien el comportamiento real.
3. **design.md:10223 (8.63)** y **design.md:8924 (8.40)** dicen que la paginación de `tools/list` y el contenido no
   textual se rechazan. 8.65 y el código (lib/exagent/mcp/client.ex:200-232; lib/exagent/mcp/protocol.ex:216-266)
   ya los admiten.
4. **design.md:8939 (8.40)** da límites HTTP «65KiB/pending4/tools4». Los valores por defecto reales son
   `max_tools: 256`, `max_line_bytes: 65_536` (lib/exagent/mcp/streamable_http.ex:20-32) y `max_pending: 128`, común a
   ambos transportes (lib/exagent/mcp/client.ex:74).
5. **Opción no documentada `:protocol_version`**. Stdio la acepta con cualquier texto (lib/exagent/mcp/client.ex:413;
   lib/exagent/mcp/binding.ex:48) y además entra en el descriptor persistido. No aparece en la documentación de
   `start_link` (client.ex:109-155) ni en docs/guides/mcp.md, que solo menciona el perfil `2024-11-05`.
6. **Contenido mal formado en MCP según el transporte.** HTTP lo rechaza con `:unsupported_tool_content`
   (lib/exagent/mcp/streamable_http/message.ex:115-118). Stdio lo convierte en el aviso «unrecognized content not
   shown» (lib/exagent/mcp/protocol.ex:260). El mismo servidor produce resultados distintos según el transporte, y
   docs/development/r7-mcp-implementation.md:104 solo documenta el caso HTTP.
7. **design.md:5219 (§6)** sigue listando `:compaction_started` y `:compaction_finished` (marcados como «previstos»),
   pero no existen. La única señal es el span OTel (lib/exagent/event.ex:62-64; compaction.ex:377-404).
8. **design.md:9822 (8.56)** dice que `Projection.old_indices/2` factoriza `partition/2`. Ambas funciones son código
   muerto: no se usan en lib (lib/exagent/compaction/projection.ex:81-95).
9. **docs/development/r7-mcp-implementation.md:93** dice «Remote errors expose code only». Eso solo vale para HTTP: el
   `call_tool/3` directo por stdio devuelve el mapa de error completo (lib/exagent/mcp/client.ex:254-255). Lo documenta docs/guides/mcp.md.
10. **docs/guides/models-and-limits.md:315-316 y :364-365** incluyen notas sobre el comportamiento con la versión 2.3.0
    (`keep_recent` en tupla, resumidor de un argumento). Son notas de compatibilidad entre versiones, sin valor en 3.0.

## Candidatos 3.0

- **ALTA — Validar la compactación al construirla y dar visibilidad a sus fallos.** `Summary` lee opciones con
  `opts[:k] || default` (compaction.ex:146-149), ignora claves desconocidas, y la capability descarta cualquier error
  (compaction.ex:406-415). Una errata (`threshold:`), un `keep_recent` inválido o un resumidor que falla dejan el
  contexto sin compactar sin ninguna señal salvo OTel. Esto contradice la regla que ya aplican `Memory.tool/2`,
  `preload/3`, `Memo.start_link/1` y `Skills.tools/2` (`ArgumentError` ante opciones desconocidas o duplicadas).
  Propuesta: un constructor `Compaction.Summary.capability(opts)` (o `Capability.new/2`) que valide con
  `Keyword.validate` y telemetría `[:exagent, :compaction, :stop]` con `status` (`:compacted | :no_change | :error`)
  y una clase de error acotada. Conviene hacerlo antes de congelar 3.0, porque cambia la forma de configurarla.
- **ALTA — Una sola semántica para el «error de ejecución corregible» de las extensiones.** Memoria devuelve
  `{:ok, "Error: …"}` (estado `:succeeded`), las skills `ModelRetry` (`:validation_error`, que consume reintentos) y MCP
  `{:error, texto}` ante `isError: true` (`:failed`, que **termina el run**: lib/exagent/mcp/protocol.ex:221 →
  lib/exagent.ex:3570). MCP define `isError` precisamente para que el modelo vea el fallo y se corrija. Con el
  contrato actual, un «file not found» de un servidor MCP aborta el agente. Propuesta: para `isError`, devolver el
  texto al modelo sin terminar el run (o una opción del cliente `on_tool_error: :return | :fail` con `:return` por
  defecto), y unificar el estado persistido. Afecta a los outcomes persistidos y al runtime de tools, que es otro
  subsistema, así que hay que decidirlo antes de 3.0.
- **MEDIA — Un solo perfil de protocolo MCP.** Stdio negocia `2024-11-05` y acepta en secreto `:protocol_version`;
  HTTP fija `2025-06-18` y valida la respuesta de `initialize` (message.ex:76-83), mientras que stdio sin binding no
  valida nada. El `protocol_version` forma parte del descriptor persistido, así que cambiarlo después de 3.0 cambia
  huellas. Propuesta: `2025-06-18` en ambos transportes, retirar la opción oculta y validar `initialize` igual en los dos.
- **MEDIA — Validar y separar por transporte las opciones de `MCP.Client` y unificar sus errores.** Hay validación
  estricta en `:env` y `:environment_policy`, ninguna en el resto (las claves desconocidas o de otro transporte se
  ignoran) y dos formas de error (`{:invalid_option, k}` frente a `:invalid_http_configuration`). Hay átomos distintos
  para el mismo fallo (`:invalid_jsonrpc` / `:invalid_jsonrpc_response`, `:unsupported_tool_content` /
  `:invalid_tool_result`), y el error JSON-RPC directo es un mapa en stdio y `{:jsonrpc_error, code}` en HTTP.
  Además, `{:invalid_response, exception}` (client.ex:873) filtra un struct de excepción. Propuesta: `Keyword.validate`
  por transporte y una taxonomía común documentada (por ejemplo `{:jsonrpc_error, code, data_opcional}`).
- **MEDIA — Pasar contexto al behaviour `Compaction`.** `Summary` recibe el plazo por una vía privada (`compact/3`
  `@doc false`, compaction.ex:420-424) y los compactadores propios no reciben ni el plazo ni `params`. Propuesta:
  `compact(messages, opts, ctx)` con `%{deadline, params}` para todos. Es el momento barato de cambiar la firma del
  behaviour.
- **MEDIA — Valor por defecto de `:keep_recent`.** El entero (6 mensajes) puede invertir el orden aparente en turnos
  con muchas tools, el problema que motivó `{:turns, n}`. Valorar `{:turns, 1}` por defecto en 3.0: la petición puede
  crecer, pero el valor por defecto deja de producir proyecciones engañosas. Requiere evidencia de tamaño; no es urgente.
- **BAJA — Ciclo de vida de stdio.** Tras la caída del transporte el cliente sigue vivo con `ready: false`, no tiene
  `reconnect/1` (`:not_available`) y un supervisor no lo reinicia. `tools/1`, `close/1` y `reconnect/1` dejan escapar
  el exit si el cliente muere, mientras que `call_tool/3` lo convierte en `:result_unconfirmed`. Conviene
  documentarlo o hacer que el cliente stdio termine.
- **BAJA — Exponer `max_file_bytes` en `ExAgent.new(skills:)`.** Hoy obliga a componer las piezas a mano. Es aditivo y
  puede esperar.
- **BAJA — Eliminar capas de compatibilidad que solo sirven para hot-upgrade desde 2.x:** la política booleana de
  `Files.run/4` (files.ex:35), la cláusula de estado `{table, _legacy_counter}` de `Memory.ETS` (ets.ex:63), el alias
  `input_schema` no estándar de `Protocol.to_tool/3` (protocol.ex:190) y el código muerto `Projection.partition/2` y
  `old_indices/2`. `@version_base` de ETS cuesta poco; mantenerlo no tiene coste.
- **BAJA — Errores del host en Memory:** `:invalid_memory_scope` (atom) en la API del host frente a
  `{:invalid_memory_scope, kind}` en la tool, y `{:memory_backend_raised, Exception.message(e)}` puede transportar
  datos del backend. Es cosmético salvo por la posible fuga.
- **BAJA — `RequestData` valida `execution_binding` con `MCP.Binding.valid?`** (continuation/request_data.ex:68): el
  núcleo de continuación conoce un adaptador concreto. Solo merece la pena generalizarlo cuando exista un segundo adaptador.
- **Poco valor (no hacer):** cambiar `{:no_change}` por `:no_change` (churn cosmético); poner `overwrite_on_create:
  false` por defecto (contradice la semántica del memory tool de Anthropic); un espacio de nombres en la clave del memo
  (basta con un memo por política, como ya documenta la guía).

## Superado

- design.md:10304-10306 (8.64): «backend caído → texto `Error:`; solo el ámbito termina el run». Lo sustituye
  design.md:2434: una escritura sin acuse da `:unknown` y para el run.
- design.md:8924 y 10223: rechazo de la paginación de `tools/list` y de los bloques no textuales en HTTP. Lo
  sustituyen 8.65 y 8.63.
- design.md:8926-8929 (8.40): «binding durable C7 de destino/principal no cualificado». Lo sustituye 8.43
  (design.md:9122).
- design.md:8939 (8.40): límites «pending4/tools4» y la cualificación de evidencia de interop. Son recibos históricos
  y no contrato.
- design.md:10352-10372 (8.65, versión inicial): «stdio ignora el cursor», «HTTP `:pagination_unsupported`». Ese
  error ya no existe y cada página debe incluir `tools` (actualización 2026-11-19).
- design.md:9816-9822 (8.56, «Decisión»): un memo válido «si esas posiciones son las primeras reemplazables». Lo
  precisan las entradas 2026-11-22: deben ser el prefijo de las elegibles, con reconstrucción cronológica, y se
  rechazan los resúmenes en blanco.
- design.md:4093-4096 (Skills): «misma posición que el resumen». Lo sustituye design.md:1396: Restore va al inicio de
  la proyección y el resumen va tras el prefijo fijado.
- design.md:5219 (§6): eventos `:compaction_started` y `:compaction_finished`. No se implementaron; la observabilidad
  es el span OTel.
- design.md:5146 y 5103 (§3–4): «compaction como agente oculto del sistema» (inspiración de opencode). El diseño
  vigente es una capability con un resumidor que proporciona el host, y no un agente interno.
- Comportamiento de stdio anterior a 2026-11-21: heredar todo el entorno del padre. Ahora `:isolated` es el valor por
  defecto y `:inherit` es opt-in.
