# K3 — Contrato de tools y validación (propuesta)

Base: `main` @ `829d87a`. Evidencia del código real; las guías se citan solo donde contradicen al código.
Nombres de razones (`{:tool_..., name, _}`) sujetos al vocabulario que fije K2.

## 1. Problema y objetivo

- **No hay un «falló, sigue» visible al modelo.** `{:error, r}` mata el run (`lib/exagent.ex:3570`) y `{:retry, m}`
  consume `max_retries` (1 por defecto) etiquetado `:validation_error` (`:3551`). Consecuencia: MCP `isError` →
  `{:error, texto}` (`mcp/protocol.ex:221`) aborta el agente; Memory disfraza sus rechazos como `{:ok, "Error: …"}`
  con estado `:succeeded` (`memory.ex:352,364,379`); Skills usa `ModelRetry` y agota reintentos (`skills.ex:382-389,
  497-505`); Advisor devuelve `{:ok, nota}` para no matar el run (`tool/advisor.ex:178-181`).
- **Contrato abierto.** El catch-all `value -> {:ok, value, nil}` (`exagent.ex:3654`) da `:succeeded` a `{:error, a, b}`,
  `{:ok, a, b}` sin `Usage` o `:error`; hay 4 formas de reintento (`:3639,3651,3658`). La guía solo enumera
  `value | {:ok, v} | {:error, r}` (`tools.ex:39`, `tools-and-output.md:115`).
- **Autocorrección según backend.** Con ReqLLM un argumento que incumple el esquema lógico es fatal
  (`req_llm_envelope.ex:58-62`, test `req_llm_envelope_test.exs:399`); con Test/custom es `:validation_error`; en
  `:native` es corregible (`exagent.ex:2425-2437`); `final_result` en `:tool` no pasa JSV en el núcleo, solo el cast
  Ecto (`:2597`). La guía promete corrección (`tools-and-output.md:35`) y `known-limits.md:10` dice «reject».
- **La premisa «el reason de `{:error, r}` nunca llega al modelo» es falsa hoy.** Se escribe en el `ToolReturn`
  (`reason_msg`, `exagent.ex:3570,3574`), queda en la historia, `Server` la adopta (`server.ex:992`) y se reenvía al
  proveedor en el turno siguiente; la guía lo anuncia (`tools-and-output.md:147`). Hay que hacerla verdad.
- **Aprobación síncrona dentro del plazo del efecto.** `:approve` corre en la tarea (`exagent.ex:3382`) armada con
  `kill_after(timeout)` desde el inicio (`:2910`); una espera larga da `:unknown` (`:2809`) aunque el efecto no empezó.

**Objetivo:** un `Tool.result()` cerrado y documentado, un estado nuevo de error corregible no fatal, la misma
autocorrección en todos los backends sin tocar R1.2, y clasificación por fase de la admisión.

## 2. Diseño propuesto

### 2.1 Tipo público (`ExAgent.Tool`)

```elixir
@typedoc "Éxito: valor JSON-portable que no es una tupla ni el átomo :error."
@type value :: nil | boolean() | number() | String.t() | atom() | list() | map()
@type result ::
        value()
        | {:ok, value()} | {:ok, value(), Usage.t()}
        | {:tool_error, String.t()} | {:tool_error, String.t(), Usage.t()}
        | {:retry, String.t()}
        | {:error, term()}
        | {:unknown, term()}
# y `raise ExAgent.ModelRetry, message: String.t()` (equivale a {:retry, msg})
@type callback :: (RunContext.t(), map() -> result()) | (map() -> result())
```

Un único normalizador privado, `ExAgent.Tool.Result.normalize/1`, lo usan el loop (`invoke/3`) y `Jobs`
(`jobs.ex:1062-1083`, «Same result shapes a tool may return»). K4 (`wrap_tool_call`) y K6 (`{:defer, meta}`) lo
extienden de forma aditiva: una etiqueta nueva era antes un resultado inválido, nunca un éxito.

### 2.2 Tabla retorno → estado → qué ve el modelo → efecto en el run

| Retorno | Estado | Contenido al modelo (`is_error`) | Run |
|---|---|---|---|
| `v`, `{:ok, v}`, `{:ok, v, %Usage{}}` | `:succeeded` | `v` serializado (no) | sigue; usage sumado; reinicia el contador de la tool |
| `{:tool_error, msg}`, `{:tool_error, msg, %Usage{}}` | **`:tool_error`** (nuevo) | `msg` tal cual (sí) | sigue; **no** consume `max_retries`; reinicia el contador; acotado por `max_steps`, `tool_calls` y `usage_limits` |
| `{:retry, msg}`, `raise ModelRetry` | `:validation_error` | `msg` (sí) | sigue mientras queden `max_retries` consecutivos; si no, `{:tool_retries_exhausted, n, _}` |
| Args que incumplen JSV, JSON mal formado (backend no ReqLLM), tool desconocida | `:validation_error` | errores con JSON Pointer / `{:unknown_tool, n}` (sí) | igual que `{:retry, _}` |
| Permiso `:deny` o `:approve` → `:deny` | `:denied` | «Tool "x" is not permitted.» (sí) | sigue (sin cambios) |
| `{:error, r}` | `:failed` | **aviso fijo** «The tool failed.» (sí) | falla `{:tool_execution_failed, n, r}`; `r` solo en `RunError` |
| `{:unknown, r}`; `{:error, r}` con `r` no confirmado (`Tool.unconfirmed_error?/1`); excepción, throw, exit o plazo **del efecto** | `:unknown` | aviso fijo «The tool did not return a confirmed result.» | falla; reconciliación del host |
| Fuera de contrato: tupla no listada, `:error` suelto, `%ModelRetry{}` devuelto (suelto o en `{:error, _}`), `msg` no UTF-8/no binario, payload no portable | `:unknown` | mismo aviso fijo | falla `{:invalid_tool_result, n, :unsupported_return \| [errs]}` |
| Fallo o plazo de la **admisión** (hook before, aprobación) | `:not_executed` | aviso fijo | falla (`{:tool_hook_failed,…}`, `{:tool_approval_failed,…}`, `{:tool_admission_timeout, n}`) |
| Aprobación persistida pendiente | `:pending` | — | pausa (sin cambios) |

Reglas que fija la tabla:
- **Cuándo usar cada una** (guía): `{:retry, m}` = la entrada del modelo es corregible y repetir es seguro, antes de
  cualquier efecto; `{:tool_error, m}` = resultado definitivo y conocido que el modelo puede aprovechar («no existe»,
  «conflicto», regla de negocio); `{:error, r}` = fallo del host/configuración que el modelo no arregla;
  `{:unknown, r}` = puede haber ocurrido.
- **`:tool_error` es efecto conocido:** se confirma y persiste con el mismo tratamiento que un éxito (no se
  re-ejecuta al reanudar, no pide reconciliación). Si la tool no sabe si actuó, debe devolver `{:unknown, r}`.
- **Avisos fijos para lo fatal:** la causa nunca entra en la historia ni en el proveedor; queda acotada en
  `RunError.reason`, como ya ocurre con excepciones y con `:tool_approval_failed`.
- **Contador:** `ToolEvidence.reduce/3` reinicia con `:succeeded` y `:tool_error` (ejecución confirmada con args
  válidos); el reductor es el mismo en vivo y en el portable.
- **Hooks:** `after_tool_execute` recibe `{:ok, %ToolReturn{status: :tool_error}}` y solo puede cambiar `content`.
  `OutputLimit` actúa también sobre `:tool_error` (un `isError` de MCP puede ser largo). La retención
  (`tool_return_bytes`) se aplica igual que a un éxito.
- Validadores de salida: mismo recorte de sinónimos (`%ModelRetry{}` y `{:error, %ModelRetry{}}` →
  `{:invalid_validator_result, _}`, `exagent.ex:3732-3733`); `{:retry, String.t()}` ya es obligatorio (`:3731`).

### 2.3 Extensiones

- **MCP:** `Protocol.result_to_text/1 :: {:ok, t} | {:tool_error, t} | {:error, r}` (`isError: true` → `{:tool_error, t}`).
  `Client.call_tool/3 :: {:ok, String.t()} | {:tool_error, String.t()} | {:error, term()}`; la tool generada lo pasa
  tal cual. Los errores JSON-RPC siguen fatales `{:error, {:jsonrpc_error, code}}` (taxonomía: K2).
- **Memory:** rechazos, *busy* y *unavailable* → `{:tool_error, "Error: …"}` con el mismo texto. ReqLLM 1.31 solo
  transmite `is_error` a Anthropic y Bedrock (`anthropic/context.ex:155`, `amazon_bedrock/converse.ex:933`); en
  OpenAI/OpenRouter el texto es la única señal. Sin cambios: `{:unknown, :memory_write_unconfirmed}`, errores de
  ámbito fatales y telemetría `[:memory, :command]`.
- **Skills:** fallos de `load_skill` y `read_skill_file` → `{:tool_error, msg}`; `max_retries: 2` queda para el `enum`.
  `Skills.loaded/1` sigue contando solo `:succeeded` (`skills.ex:318`).
- **Advisor:** `unavailable` → `{:tool_error, nota}` o `{:tool_error, nota, usage}`; `uses/2` cuenta `:succeeded` y
  `:tool_error` (`advisor.ex:219`), o `max_uses` dejaría de acotar consultas fallidas que gastan tokens.
- **Jobs:** `{:tool_error, m}` → trabajo `:failed` con `m`.

### 2.4 Argumentos y salida con ReqLLM (R1.2 intacto)

| Defecto del wire | Hoy | 3.0 |
|---|---|---|
| `metadata.error` explícito, JSON inválido o con claves repetidas | fatal `:invalid_tool_arguments` | igual |
| Sobre mal formado (raíz no objeto, sin `arguments`, claves extra, `arguments` no objeto) | fatal | igual |
| Respuesta incompleta (`length`, `content_filter`…) | `{:incomplete_response, _}` | igual |
| `arguments` objeto que incumple el esquema lógico (función) | fatal | `:validation_error` + `max_retries` |
| Ídem para `final_result` (`output_mode: :tool`) | fatal | `Part.Retry` + `output_retries` |
| Nombre no anunciado | fatal `:unknown_tool` | `{:unknown_tool, n}` + reintento (P4) |

- `ReqLLMEnvelope.decode!/2` valida solo el sobre con un esquema genérico preparado una vez
  (`{"type":"object","properties":{"arguments":{"type":"object"}},"required":["arguments"],"additionalProperties":false}`)
  y devuelve `arguments` sin validar el esquema lógico. El núcleo ya valida con JSV antes de permisos e invocación
  (`exagent.ex:3356`, `:3102`): ningún efecto ocurre sin argumentos lógicos válidos.
- **`final_result`:** el núcleo prepara la tool de salida y aplica `Tool.validate_args/2` antes de
  `OutputSchema.validate/2` en `handle_output_call` (hoy solo Ecto, `:2597`), igual que `finalize_native`. Mismo
  pre-check en `:tool` y `:native` y en todos los backends; deja de aceptarse por cast Ecto lo que JSV rechaza.
- **Proyección de la call rechazada (decisión):** la historia conserva la `ToolCall` con los argumentos tal como los
  emitió el modelo, seguida de su `ToolReturn{status: :validation_error}` o `Part.Retry{tool_call_id}`.
  `Envelope.encode!/2` exige el codec `exagent.arguments/1` y que los argumentos sean un objeto JSON portable, y
  envuelve `{"arguments": args}` sin revalidar el esquema lógico. Así decode y encode aplican la misma regla (sobre,
  no lógica), el modelo ve su propio error, y una historia sigue enviándose aunque el esquema de la tool cambie
  entre turnos. `:invalid_tool_history` queda para args no objeto.
- Los hooks `before_tool_execute` reciben con ReqLLM los args originales aunque sean inválidos, como ya ocurre con
  Test/custom; la revalidación tras el hook y el bloqueo de identidad no cambian. Un hook puede repararlos.
- `{:invalid_tool_schema, name, errs}` en todos los sitios (`exagent.ex:1546-1548`, `Tool.prepare/1`); el momento
  (`new/1` con `ArgumentError`) lo decide K1.

### 2.5 Aprobación síncrona antes del efecto

Contrato: hook before, decodificación, validación, permisos, `:approve` y reserva forman la **admisión**. El
`timeout` de la tool (o `tool_timeout`) cuenta desde el **despacho** del efecto. La admisión tiene un presupuesto
propio del mismo valor, siempre dentro del deadline del run (P5). Una tarea detenida antes del despacho da
`:not_executed` con `{:tool_admission_timeout, name}`; después, `:unknown` como hoy.
Mecanismo: justo antes de `invoke_outcome`, la tarea envía `{:exagent_tool_dispatched, ref, call_id}` al owner y
rearma `:timer.kill_after` con el límite del efecto. `await_tool_batch` registra los despachados; al clasificar un
`{:exit, _}`: confirmado → su parte; despachado → `:unknown`; no despachado → `:not_executed`. Si la tarea muere
entre el envío y la invocación, sale `:unknown`: el error va hacia el lado seguro. El `timeout` de
`Task.async_stream` pasa a `min(deadline, 2 × longest)`. Frames 10/11 no cambian: no ejecutan `:approve` síncrono y
ya clasifican por la fase persistida.

### 2.6 Ejemplos

```elixir
deftool read_doc(ctx, path :: String.t()) do
  case MyApp.Docs.read(ctx.deps.root, path) do
    {:ok, text} -> {:ok, text}
    {:error, :enoent} -> {:tool_error, "No document #{path}. Call list_docs first."}
    {:error, :not_configured} -> {:error, :docs_root_missing}  # fatal, no llega al modelo
  end
end

deftool refund(ctx, order_id :: String.t(), cents :: pos_integer()) do
  order = Orders.get!(order_id)
  if cents > order.total, do: {:retry, "cents must be <= #{order.total}"},   # antes del efecto
    else: Payments.refund(order, cents)  # {:ok, receipt} | {:tool_error, "card expired"} | {:unknown, :gateway_timeout}
end
```

Con ReqLLM, `{"arguments":{"cents":"5"}}` produce una segunda petición cuya historia contiene esa misma call y un
`tool_result` con `is_error` y `[{"path":"/cents","keyword":"type",…}]`; el efecto corre una vez, con args válidos.

### 2.7 Eventos, telemetría y formatos persistidos

- Ningún evento nuevo. `:tool_call_finished.status` y `[:exagent, :tool, :stop]` admiten `:tool_error`
  (`success: false`; su retirada es K5). OTel: el span de tool marca error con `error.type = "tool_error"`
  (`observability/open_telemetry.ex:621-623`).
- `Message.Part.ToolReturn.status`: valor JSON nuevo `"tool_error"` (`message.ex:551,1069-1077`).
- Continuaciones: `"tool_error"` entra en `Record.outcome?/1` (`record.ex:804`) y en `Continuation.reconcile/5` (el
  host puede confirmar un fallo de dominio, `continuation.ex:273,288`); no entra en los estados `pre_dispatch`
  (`transition.ex:576`, `frame.ex:2815`). `Eval.tool_called(status:)` lo acepta (`eval.ex:658`).
- El contenido de `:failed`/`:unknown` nuevos es el aviso fijo (dato, no forma). Los registros 2.x se leen sin
  cambios: los returns guardados se reutilizan, no se recalculan.
- Historia ReqLLM: puede contener `ToolCall` con args lógicamente inválidos, siempre emparejados con
  `:validation_error`/`Retry`. Codec `exagent.arguments/1`, huella de tool y `frame_version` sin cambios.
- Un lector 2.x rechaza `"tool_error"` y no lo malinterpreta (`ArgumentError` en `tool_return_status/1`,
  `Record.outcome?` falso). Si la 3.0 sube versiones de formato, lo decide la unidad de persistencia; K3 no lo exige.

### 2.8 Alternativas descartadas

- Reusar `:failed` con la fatalidad en el control: eventos, telemetría y `Eval` no distinguirían visto de fatal (P2).
- `{:error, binary}` corregible y `{:error, term}` fatal: la semántica dependería del tipo del dato.
- `on_tool_error: :return | :fail` en el cliente MCP: duplica lo que ya expresa el retorno.
- `{:error, {:tool_error, t}}` en `call_tool/3`: los `{:error, _}` de 2.x lo tratarían como fallo de transporte.
- Reescribir o quitar la call rechazada: falsea la evidencia, rompe el razonamiento firmado y oculta el error.
- Validar antes del hook: inutiliza los hooks que reparan sin añadir ningún guard sobre el efecto.

## 3. Migración

**Módulos:** `ExAgent` (`invoke/3` → `Tool.Result`, `invoke_outcome`, avisos fijos, `handle_output_call` con JSV,
`prepare_agent_tools`, `tool_batch`/`await_tool_batch` por fases), `Tool` (tipos, docs, `prepare/1`), `Tools`
(moduledoc), `Message` (estado y codec), `Continuation.{ToolEvidence, Record}`, `Continuation.reconcile/5`,
`Models.ReqLLMEnvelope` (`decode!`, `encode!`), `MCP.{Protocol, Client}`, `Memory`, `Skills`, `Tool.{Advisor,
OutputLimit}`, `Jobs`, `Eval`, `Observability.OpenTelemetry`, `Telemetry` (doc). Docs: `design.md` §5 y §12 (entrada
§2.2), `tools-and-output.md:33-35,113-148,514-516`, `mcp.md:175`, `memory.md:32`, `skills.md:78,144-145,165`,
`migration.md:130-131`, `known-limits.md:10`, `troubleshooting.md:12`, changelog.

**Qué rompe para un consumidor 2.x y cómo migra:**
1. `{:error, msg}` pensado para el modelo → `{:tool_error, msg}`. En 2.x ya era fatal, así que el código que no se
   toque sigue igual de fatal, ahora sin filtrar `msg` al historial.
2. Tuplas fuera de contrato, `:error` suelto, `{:retry, no_string}` → `{:invalid_tool_result, n, :unsupported_return}`
   en el primer run: se corrige el retorno.
3. `%ModelRetry{}` devuelto o `{:error, %ModelRetry{}}` → `{:retry, msg}` o `raise ExAgent.ModelRetry`.
4. Quien lea la causa en el `ToolReturn` de un fallo fatal pasa a leer `RunError.reason`.
5. Un `case` sobre estados (UI, `Eval`) añade `:tool_error`. Los errores de Memory, MCP `isError`, Skills y Advisor
   dejan de ser `:succeeded`/`:failed`/`:validation_error`.
6. Llamadas directas a `MCP.Client.call_tool/3` manejan `{:tool_error, text}`.
7. Un `match` sobre `{:invalid_tool_schema, errs}` pasa a `{:invalid_tool_schema, name, errs}`.
8. Con ReqLLM, el esquema lógico deja de dar `:invalid_tool_arguments`: ahora reintenta. Con `max_retries: 0` se
   conserva el rigor (`tool_retries_exhausted` sin segunda petición). Los hooks before pueden ver args inválidos.
9. `final_result` en `:tool` con Test/custom ya no acepta por cast lo que JSV rechaza ("7" para un entero).

**Registros:** sin migración de datos. Los 2.x se leen igual. Los 3.0 con `"tool_error"` fallan cerrados en 2.x,
así que un Store compartido no admite un rolling deploy mixto (changelog).

## 4. Plan por cortes

**C1 — Contrato cerrado y estado `:tool_error`** (imprescindible). `Tool.Result`, tipo, tabla 2.2, avisos fijos,
reductor, codec, whitelists persistidas, Jobs, OTel.
- Con el modelo Test, una tool con `max_retries: 0` devuelve dos veces `{:tool_error, "nope"}` y el run termina bien.
  La segunda petición lleva `status: :tool_error`, `content: "nope"`. Falsa el consumo de reintentos y la fatalidad.
- Una tabla de retornos (`{:ok,1,2}`, `{:error,1,2}`, `:error`, `%ModelRetry{}`, `{:error,%ModelRetry{}}`,
  `{:retry, :x}`) da `:unknown` e `{:invalid_tool_result, n, :unsupported_return}`; `"x"` y `%{}` sueltos dan éxito.
- `{:error, %{secret: "s3cr3t"}}`: `RunError.reason` contiene la causa; ni `Message.to_json(partial.messages)` ni la
  petición del turno siguiente en `Server` contienen `s3cr3t`.
- Un run durable (frame 11) con un `:tool_error` confirmado se reanuda sin reinvocar la tool, y el JSON hace el
  viaje de ida y vuelta. Un registro fixture 2.x carga sin cambios.

**C2 — Extensiones** (imprescindible).
- Un servidor MCP fake (stdio y HTTP) responde `isError: true`: el run sigue, el modelo recibe el texto con
  `is_error` y el estado es `:tool_error`. Un error JSON-RPC sigue siendo fatal.
- Memory `view` de un fichero ausente da `:tool_error` con `"Error: …"`, y la telemetría `:rejected` no cambia. Un
  `store` sin acuse sigue dando `:unknown`.
- `read_skill_file` con una ruta mala tres veces seguidas (`max_retries: 2`): el run no falla. Con Advisor fallando,
  `max_uses: 1` bloquea la segunda consulta.

**C3 — Autocorrección uniforme** (imprescindible). Cumple el criterio de cierre: un test por backend.
- Fixture ReqLLM `{"arguments":{"value":"bad"}}` y después uno válido: dos peticiones. La segunda reenvía el sobre
  original y un `tool_result` `is_error` con errores JSV, y el efecto corre una vez con args válidos.
- `final_result` inválido para JSV con ReqLLM, Test y un Model custom: `Part.Retry` y éxito en el segundo intento.
  En Test, `"7"` para un entero ya no se acepta por cast.
- El test de envelopes (`req_llm_envelope_test.exs:399`) sin el caso lógico: una sola petición y ningún hook ni
  efecto para cada defecto del sobre y para `metadata.error`.
- Si se acepta P4: un nombre no anunciado con ReqLLM da `{:unknown_tool, n}` y luego éxito.

**C4 — Admisión antes del plazo del efecto** (deseable en 3.0; aceptable en 3.1 como corrección, porque solo
mueve `:unknown` a `:not_executed`, nunca al revés).
- `approve` duerme más que `timeout`: `:not_executed`, sin efecto, `{:tool_admission_timeout, n}`.
- La aprobación tarda 0,8×`timeout` y el efecto otros 0,8×: éxito.
- El efecto supera `timeout` después de aprobarse: `:unknown`, como hoy.

**C5 — Docs y decisión** con C1–C3: §5 y §12 de `design.md`, las guías citadas y el changelog. Cierre: la tabla
2.2 aparece igual en la guía y en `@typedoc`, y la cubren los tests de C1.

**Para 3.x:** una sola forma de error de validación para el modelo (A2 cand. 5), payload estructurado en
`:tool_error`, JSON-RPC `-32602` como reintento, un tope por tool de `:tool_error` (solo si aparece evidencia),
`Tool.validate_result/1` y la retirada de `kind: :unapproved` (K0).

## 5. Riesgos y preguntas abiertas

- **Riesgos:** un `:tool_error` en bucle (p. ej. de MCP) gasta pasos y tokens hasta `max_steps` (50) o
  `usage_limits`. Es lo esperado (OpenAI Agents devuelve el error al modelo por defecto) y la guía recomienda
  límites. Además, habrá quien use `:tool_error` para tapar bugs del host; la guía separa los casos.

**P1. ¿Avisos fijos para `{:error, r}`/`{:unknown, r}` en la historia?** Rompe el uso documentado de diagnóstico en
historia (`tools-and-output.md:147`). *Recomiendo sí:* cierra una fuga real al proveedor vía Server, y el camino
para lo visible pasa a ser `:tool_error`.
**P2. ¿Estado nuevo `:tool_error` o reutilizar `:failed` con fatalidad en el control?** *Recomiendo el estado nuevo:*
cuesta un valor en cinco listas y es autodescriptivo en eventos, telemetría y `Eval`.
**P3. ¿Retirar `%ModelRetry{}` devuelto y `{:error, %ModelRetry{}}`?** A1 dice «no hacer», A2 «reducir».
*Recomiendo retirarlos con fallo ruidoso (`:unsupported_return`):* un contrato cerrado no admite formas sin
documentar, y conservar `{:error, %ModelRetry{}}` como reintento convierte `{:error, term}` en una excepción por tipo.
**P4. ¿Tool desconocida con ReqLLM también al reintento?** Hace falta que Anthropic, OpenAI y OpenRouter acepten
historia con un nombre no anunciado. *Recomiendo sí:* fixtures en C3 y una comprobación real con autorización del
usuario. Si un proveedor la rechaza, solo ese caso queda fatal.
**P5. ¿Plazo de la admisión?** *Recomiendo el mismo `timeout` como presupuesto separado,* sin opción nueva. Una
espera humana larga va por la aprobación persistida (C7), no por `:approve` síncrono. Descarto `:approval_timeout`
porque no tiene consumidor.

## Decisiones del coordinador (2026-11-23)

- **P1:** sí. Para `:failed` y `:unknown`, la historia lleva un aviso fijo y la causa queda solo en `RunError`.
- **P2:** estado nuevo `:tool_error`.
- **P3:** se retiran `%ModelRetry{}` devuelto como valor y `{:error, %ModelRetry{}}`, con fallo ruidoso. Se mantienen `raise ModelRetry` y `{:retry, msg}`.
- **P4:** la tool desconocida pasa también al reintento con ReqLLM, cubierta con fixtures. La aceptación de los proveedores reales queda para G3, con autorización del autor.
- **P5:** la admisión tiene un presupuesto igual al `timeout` de la tool, sin opción nueva.
- **C4** (aprobación antes de despachar) entra en 3.0 si no retrasa C1–C3; si no, va a 3.1 como corrección.
