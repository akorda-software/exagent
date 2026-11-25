# K2 — Vocabulario de resultados y errores (+ resto de K1)

Base: `main` @ `829d87a` más K0, N2, K9 y la parte hecha de K1. Ya cerrado con K9 y no se toca:
llamadas sin acuse (`:unavailable`, `{:delivery_unconfirmed, id}`, `:result_unconfirmed`), errores de
Session y lecturas de Jobs. Los errores administrativos de `Continuation` son de K6 y el contrato de
resultados de tools (`:tool_error`, `%ModelRetry{}`) es de K3.

## 1. Problema

Un consumidor genérico (Eval, una UI, una cola) necesita hoy varias ramas para un mismo concepto:

- **Terminal incompleto:** ReqLLM da `{:model_request_failed, %RequestError{reason: {:incomplete_response, f}}}`;
  un modelo propio, `{:max_tokens_exceeded, m}`, `{:content_filter, m}` o `{:incomplete_model_response, f}`,
  con la respuesta truncada en `partial.messages` y tras pasar por los hooks `after_model_request`
  (`run/loop.ex:264-271`). Un hook podía además cambiar `:unknown` por `:stop` (`model_request.ex:309`).
- **Errores de Model:** `{:model_request_failed, r}` con `r` en cuatro formas: `%RequestError{}`, átomo
  (`:incomplete_stream`, `:invalid_model_identity`), tupla (`{:unsupported, :streaming}`,
  `{:invalid_stream_event, _}`, `{:invalid_option, f}`, `{:invalid_model_result, _}`) o excepción.
- **Mismatch de continuación:** tres átomos sueltos y Fallback solo salta `:continuation_target_mismatch`
  (`fallback.ex:274-281`): una historia de otro routing o modo falla en terminal.
- **Éxito:** `:succeeded` en run, Server y Jobs; `:completed` en Composition, Flow, sus pasos y ramas, y Eval
  acepta ambos.
- **Cancelación:** `:cancelled` en el núcleo y `:aborted` en `Server.abort/1`, ambos con status `:cancelled`.
- **Excepciones:** `RunError` no es excepción; `run!/3` levanta `UnexpectedModelBehavior` para todo, también
  para una pausa (`:run_paused`), y dos razones van envueltas en `{:unexpected_model_behavior, …}`.
- **MCP:** stdio y HTTP difieren para el mismo fallo.
- **K1 pendiente:** `run/3` acepta `:parent_context`, `:observability_operation`, `:prepend_instructions`,
  `:run_id` y `:on_event`. `run(agent, p, parent_context: ctx)` se salta el guard de `run_child/4`
  (`:continuation_child_descriptor_required`), y `run_child/4` devolvía ese error sin `RunError`.

## 2. Tabla antes → después

| Concepto | Antes (2.x) | Después (3.0) |
|---|---|---|
| Truncado / filtrado / fin desconocido (cualquier modelo) | ver §1 | `RunError.reason = {:incomplete_response, finish}`; respuesta en `partial.pending_response`, nunca en `messages`; sin hooks after-model ni tools |
| Error de modelo en un run | `{:model_request_failed, %RequestError{} \| term}` | `{:model_request_failed, %RequestError{}}` siempre |
| Rechazo explícito de la ventana de entrada | fallo HTTP genérico | `{:model_request_failed, %RequestError{reason: :context_overflow}}` |
| `Model.request/4`, `request_stream/4` (dispatch) | `{:error, term}` del adapter tal cual | `{:error, %RequestError{}}`; una razón suelta se envuelve con `provider: nil` |
| Streaming no implementado, stream sin terminal, evento inválido | `{:unsupported, :streaming}`, `:incomplete_stream`, `{:invalid_stream_event, e}` | el evento inválido da `:invalid_stream_event` dentro de `%RequestError{provider: nil}` |
| Resultado fuera de contrato | `{:invalid_model_result, v}` | `%RequestError{reason: :invalid_model_result}` |
| Excepción / throw / exit del adapter | la excepción o `{kind, r}` | `%RequestError{reason: excepción \| {kind, r}}` (`provider: :test` en `Models.Test`) |
| Identidad del modelo al admitir | `{:model_request_failed, :invalid_model_identity}` | `{:model_request_failed, %RequestError{reason: :invalid_model_identity}}` |
| Fallback mal formado | `{:model_request_failed, {:invalid_option, f}}` | `{:model_request_failed, %RequestError{provider: :fallback, reason: {:invalid_option, f}}}` |
| Historia de otro destino / routing / modo | `:continuation_target_mismatch`, `:continuation_routing_mismatch`, `:continuation_mode_mismatch` | `{:continuation_mismatch, :target \| :routing \| :mode}` en `RequestError.reason`; Fallback salta las tres |
| Éxito de Composition / Flow | `status: :completed` | `status: :succeeded` |
| Paso (`steps[].status`) | `:completed` | `:succeeded` |
| Rama (`branches[]["status"]`, entrada de `merge`) | `"completed"` | `"succeeded"` |
| Eval `run_status` | acepta `:succeeded` y `:completed` | solo `:succeeded` |
| `Server.abort/1`, `abort_run/2` | `RunError.reason = :aborted` | `:cancelled` |
| `RunError` | struct | excepción (`defexception [:reason, :partial]`) |
| `run!/3` con error | `UnexpectedModelBehavior` con `error: %RunError{}` | levanta el `%RunError{}` |
| `run!/3` con pausa | `UnexpectedModelBehavior` con `:run_paused` | levanta `%ExAgent.RunPaused{result: result}` |
| `UnexpectedModelBehavior` | excepción pública | retirada |
| Reintentos de salida agotados | `{:unexpected_model_behavior, {:output_retries_exhausted, e}}` | `{:output_retries_exhausted, e}` |
| Reintentos de tool agotados | `{:unexpected_model_behavior, {:tool_retries_exhausted, n, e}}` | `{:tool_retries_exhausted, n, e}` |
| `run_child/4` en run durable sin descriptor | `{:error, :continuation_child_descriptor_required}` | `{:error, %RunError{reason: :continuation_child_descriptor_required}}` |
| Opciones internas en `run/3`, `run_stream/3`, `resume/3`, `resume_stream/3`, `run_child/4` | aceptadas (`run_child` las descartaba) | `ArgumentError` `unknown or duplicate run options: [...]` |
| MCP: valor de opción inválido en `start_link/1` | stdio `{:error, {:invalid_option, k}}`, HTTP `{:error, :invalid_http_configuration}` | `ArgumentError` en el llamante que nombra la clave |
| MCP: error JSON-RPC (llamada directa, `tools/1`, initialize) | stdio: mapa completo; HTTP: `{:jsonrpc_error, code}` | `{:jsonrpc_error, code}` en ambos |
| MCP: respuesta JSON-RPC ilegible | `:invalid_jsonrpc` / `:invalid_jsonrpc_response` | `:invalid_jsonrpc` |
| MCP: contenido de `tools/call` ilegible | `:invalid_tool_result` / `:unsupported_tool_content` | `:invalid_tool_result` (no confirmado en las tools generadas) |
| MCP: fallo al mapear una respuesta | `{:invalid_response, %Exception{}}` | `:invalid_tools` (`tools/1`), `:invalid_tool_result` no confirmado (`tools/call`), `:invalid_jsonrpc` (resto) |

## 3. Decisiones propias

1. **Terminal incompleto antes de los hooks.** El núcleo desvía la respuesta incompleta justo tras recibirla
   y acotarla, igual que ya hacía ReqLLM al devolver un error. Así no entra en la historia, los hooks no pueden
   borrar la señal y el `finish_reason` de la respuesta efectiva es siempre el del proveedor. El conjunto es el
   vigente: `:length`, `:content_filter`, `:unknown`, `:incomplete`, `:error`. `handle_response` mantiene un
   guard para respuestas ya journaladas (restauración). El uso informado cuenta como hasta ahora en cada ruta.
   El terminal incompleto tiene prioridad sobre `:deadline_exceeded`: el proveedor ya contestó.
2. **Forma única, no módulo nuevo.** `RequestError` conserva sus campos; `reason` pasa a `term()`.
   `provider: nil` marca un error que ExAgent envolvió. El `RequestError` del adapter con
   `{:incomplete_response, f}` sigue siendo el contrato de un adapter (también propio) y se proyecta igual.
3. **Pausa en `run!/3`.** Una pausa no es un fallo (`run/3` sigue dando `{:ok, %{status: :paused}}`), pero
   `run!/3` promete el output y no lo hay. `ExAgent.RunPaused` (no `RunError`: no hay `partial` fallido) lleva
   el resultado con su `continuation` para reanudar con `resume/3`.
4. **Sin alias.** No se conservan `UnexpectedModelBehavior` ni los átomos de mismatch: no hay consumidor que
   no pueda migrar con un `case`, y dos vocabularios es lo que K2 elimina (§2.1).
5. **Persistencia.** Ninguna razón cambiada se persiste: `ToolEvidence.error/1` y `OutputResolution` ya
   guardan códigos (`runtime_error`, `output_retries_exhausted`), los registros guardan `"completed"` y los
   diagnósticos de `RequestError` solo tipo, proveedor y estado. Lectura y escritura de registros no cambian; la
   salida por defecto de Flow ya persistida en 2.x conserva sus `"completed"` porque es dato del host.
6. **MCP.** Los valores de opción pasan a la frontera única (§2.3) en el llamante, como `Server.start_link`.
   El perfil de protocolo **no** cambia en 3.0: el binding persistido de stdio contiene `"2024-11-05"` y pasar
   a `2025-06-18` impediría reanudar registros 2.x; validar el `initialize` de stdio como el de HTTP requiere
   evidencia con servidores reales (G3). Queda pendiente. **Revisada el 2026-11-24 con esa evidencia:** stdio
   pide `2025-06-18` y valida el `initialize`; el binding admite `protocol_version: "2024-11-05"` para
   restaurar registros 2.x (design §12, «MCP stdio en `2025-06-18`»).
7. **Entrada interna.** `ExAgent.run_internal/3`, `resume_internal/3`, `run_stream_internal/3` y
   `resume_stream_internal/3` (`@doc false`) aceptan además la fontanería; los usan Server, `run_child/4` y
   `RunStream`. `run_child/4` valida las opciones del llamante como `run/3` y rechaza en vez de descartar.
8. **Preflight de reanudación.** `validate_resume/4` no es una petición: conserva sus razones
   (`:model_continuation_preflight_required`, el `{:invalid_option, f}` de Fallback o el `RequestError` de
   mismatch del adapter) y el run termina con esa razón, como antes. **Revocada tras la revisión
   (2026-11-24):** en un run el fallo del preflight es `{:model_request_failed, %RequestError{}}`,
   como el de una petición; solo `:model_continuation_preflight_required` e
   `:invalid_model_continuation_preflight` son propias (design §12).
9. **Observabilidad.** El span del modelo marca el terminal incompleto como fallo con
   `error.type = "incomplete_response"`; la cancelación de `Server.abort/1` usa el mismo resultado que el núcleo.

## 4. Alternativas descartadas

- `{:model_request_failed, %RequestError{reason: {:incomplete_response, f}}}` para todos: conserva el
  envoltorio de transporte para algo que no es un fallo de petición y duplica la respuesta en la razón.
- `run!/3` devolviendo `nil` o el mapa en pausa: confunde «sin output» con «esperando aprobación».
- Mantener `:aborted` para distinguir quién canceló: la causa ya está en el evento `:server_request_cancelled`.
- Cambiar los `@stored_statuses` `:completed` de `Continuation`: son estado de bandeja (K6), no éxito de un run.

## 5. Tests falsadores

- Incompleto: un modelo `Test` con `:length`, `:content_filter` y `:unknown` y un adapter que devuelve el
  `RequestError` incompleto dan la misma razón, con la respuesta en `pending_response`, fuera de `messages`, sin
  hooks after-model ni efectos, en sync, `stream_text` y `run_stream`.
- Model: un adapter propio con `{:error, :busy}`, uno que lanza y uno sin `request_stream` dan
  `%RequestError{}`; Fallback con primer candidato `:routing` y luego `:mode` responde con el tercero sin
  peticiones a los dos primeros.
- Éxito: Composition y Flow (con ramas) devuelven `:succeeded` en resultado, pasos y ramas; los registros 2.3
  de `published_continuation_restore_test.exs` siguen reanudando.
- `run!/3`: levanta `RunError` (y `rescue` lo atrapa) y `RunPaused` con la continuación.
- K1: cada opción interna en `run/3`, `run_stream/3`, `resume/3`, `run_child/4` lanza sin IO.
- Cancelación y MCP: `Server.abort/1` da `:cancelled`; stdio y HTTP dan `{:jsonrpc_error, code}` y un valor
  inválido lanza `ArgumentError` en ambos.
