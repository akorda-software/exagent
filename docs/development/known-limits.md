# Límites conocidos: causa, tratamiento y siguiente acción

Límites abiertos para mantenedores, con las versiones de `mix.lock`. La versión
para usuarios está en [known limits](../guides/known-limits.md). La investigación
fechada, sus controles y los límites ya cerrados (como la extracción nativa del
caso 08 de ChatApp, resuelta en el contrato de la aplicación) están en el
[historial](../archive/2026-v2-development/known-limits-history.md).

## Mapper de secuencias

El Writer ejecuta `input/2` de forma síncrona antes de confirmar el input del paso.
Un mapper lento bloquea ese Writer y puede agotar el plazo del intento.
Tras recuperar un claim con input sin confirmar, el mapper puede volver a ejecutarse.
Usar mappers puros y rápidos. Mover su ejecución fuera del Writer queda para 3.x.

## Avisos estrictos de dependencias

| Ruta | Aviso | Por qué sigue abierto |
|---|---|---|
| ReqLLM → llm_db → TOML 0.7.0 | 15 deprecaciones de charlists en 1.18; en 1.20, además, 4 ramas inalcanzables del decoder datetime | La [corrección de charlists](https://github.com/bitwalker/toml-elixir/pull/43) está mergeada, sin release en Hex; no cubre los avisos de tipos. |
| ReqLLM → WebSockex 0.5.1 | 19 avisos de tamaño de bitstring que piden pin explícito (1.20) | 0.5.1 sigue siendo la release estable. ExAgent no usa sus sesiones WebSocket. |
| Exporter de test → grpcbox 0.18.0 → gproc 1.2.0 | 8 bindings exportados desde subexpresiones y 1 `lists:zf` (OTP 29) | La [corrección](https://github.com/uwiger/gproc/pull/206) está en gproc 1.3, pero grpcbox exige `~> 1.2.0`. |

**Causa:** código upstream; no hay warnings de compilación de ExAgent.
**Tratamiento:** el diagnóstico estricto de los consumidores del TAR sale 1 y se
registra aparte de los contratos funcionales, que pasan. Sin fork, parche,
override ni supresión. Los avisos de gproc son también deuda frente a futuras
versiones de OTP.
**Siguiente acción:** al publicarse una release compatible (TOML con los
arreglos, WebSockex con el pin, grpcbox que admita gproc 1.3), adoptarla según
[dependencias](dependencies.md) y repetir `./bin/check --package-consumers`;
comprobar catálogo/resolución de modelos, fronteras HTTP/SSE o el grafo
exporter y OTLP local, según el paquete.

## Informes OTP del stream de ReqLLM

El cierre forzado del productor de ExAgent detiene antes el StreamServer
enlazado para que el estado de la petición quede fuera del informe OTP.
Se verificó ReqLLM 1.31 stock con credenciales y prompt sintéticos. Eventos
como una caída interna del backend o sus logs explícitos siguen bajo la
política de diagnósticos del host. Al actualizar ReqLLM, verificar el orden
de cierre y los marcadores con `test/exagent/req_llm_stream_test.exs`.

## Elección forzada de herramientas en Anthropic Messages

Messages rechaza `any` y las herramientas con nombre en Sonnet 5.5, Opus 5.5,
Fable 5.1/5.2 y Mythos 5.1/5.2. El catálogo del checkout declara la restricción
en Fable 5.1/5.2 y omite el campo en Sonnet y Opus 5.5. ExAgent cubre estos
modelos con datos suplementarios para la API directa. En modelos inline el
host puede declarar `capabilities.tools.forced_choice`. Con elección automática
una respuesta de texto consume un reintento de salida. Sonnet tiene evidencia
live de L4. La lista deberá revisarse al actualizar llm_db.
[Restricciones publicadas por Anthropic](https://platform.claude.com/docs/en/api/errors#forced-tool-use-not-supported)

## Velocidad de Anthropic Messages

El encoder oficial de Messages de ReqLLM 1.31.0 carece del campo de envío
`speed`. La configuración de ExAgent lo rechaza como opción desconocida.
Para exponerlo, primero cualificar el campo en una versión oficial de ReqLLM.

## Fases SSE y citas de OpenAI Responses

ReqLLM 1.31 etiqueta los deltas cuando recibe la fase del ítem a tiempo.
Un delta sin esa etiqueta sigue por el canal provisional de texto. El
terminal puede recuperar las fases tardías cuando encajan con el texto
normalizado. Las anotaciones aplanadas se omiten si hay narración
identificada. En buffered, stock puede plegar dos ítems contiguos con
contenido idéntico en la respuesta final.
[Contrato](../guides/models-and-limits.md#read-assistant-narration)

## Exporter OTLP HTTP directo

**Causa:** con `opentelemetry_exporter` 1.11.0, el shutdown HTTP no libera el
perfil httpc derivado del PID; un POST retenido conserva su socket y los
reinicios del worker crean perfiles y átomos nuevos. Arreglarlo requiere
lifecycle upstream.
**Tratamiento:** `BoundedProcessor` acepta `max_exporter_restarts` (entero no
negativo o `:infinity`, el valor por defecto). Al agotarlo, la instancia deja de
admitir, descarta los spans pendientes y queda unavailable, con contadores
`exporter_restarts` y `restart_limit_reached`; limitar recreaciones no libera el
socket original. Para cierre acotado, la
[receta de VM aislada](../guides/recipes/otlp-isolated-transport.md) ejecuta
cada batch en una VM que el launcher mata tras éxito, error, deadline o muerte
del owner (1–8 spans, 65.536 bytes ETF, deadline 100–5.000 ms, coste de arranque
por batch), o se usa un Collector
([receta](../guides/recipes/otlp-collector-transport.md)). HTTP stock descarta
el cuerpo de respuesta: un 2xx informa transporte correcto con aceptación de
spans desconocida.
**Siguiente acción:** revisar cada release del exporter; si libera el perfil en
shutdown, verificarlo con los probes nativos de `test/exagent/observability` y
reevaluar la receta. No prueba ingestion cloud ni throughput elevado.

## Métricas del bridge ReqLLM

**Causa:** el detector stock de ReqLLM 1.31 exige
`otel_meter_provider.get_meter/3` y `otel_histogram.record/4`; el API
experimental 0.6 publicado exporta `get_meter/1–2` y `record/5`. El API estable
1.5 no incluye métricas.
**Tratamiento:** `ExAgent.Observability.ReqLLM.Metrics` usa las aridades
públicas 0.6 mediante `attach(metrics: [models: [...]])`, sin modificar ReqLLM ni
añadir otro handler. Desactivado por defecto; cuatro instrumentos fijos, 1–32
modelos permitidos más `"other"` y sin IDs, endpoints ni contenido como
dimensiones. El host instala y arranca SDK, reader y exporter; sin SDK, los
puntos se pierden. Si una respuesta omite `total_tokens`, el uso normalizado
upstream es 0 y no se inventa consumo. La aceptación de trazas Langfuse/Opik no
cualifica métricas.
Las series de intentos de ExAgent usan Telemetry y la evidencia de uso del
adaptador. Si el worker muere antes del cleanup, puede faltar su evento de cierre.
**Siguiente acción:** cuando ReqLLM o el API experimental cambien esas
aridades, repetir `test/exagent/observability/req_llm_metrics_test.exs` y
valorar el bridge stock frente al adapter.

## Tracking de spans abandonados en ReqLLM

**Causa:** `ReqLLM.OpenTelemetry` guarda los spans en curso en una tabla ETS;
si el proceso que llama muere entre `:start` y `:stop`, la entrada permanece
hasta `detach/1`.
**Tratamiento:** la aplicación puede supervisar
`ExAgent.Observability.ReqLLM.Maintenance` con `ttl_ms:` e `interval_ms:`
explícitos, que llama al prune público sólo para el bridge integrado. El TTL
debe superar la duración máxima de toda petición ReqLLM permitida (incluidos
streaming y retries); si alguna es ilimitada, ningún TTL es seguro. La edad no
demuestra muerte, y no es un límite duro de RAM. `stats/0` expone sólo
contadores.
**Siguiente acción:** si upstream limpia por vivacidad del proceso, reevaluar
el child con `test/exagent/observability/req_llm_maintenance_test.exs`.

## `Retry-After` en peticiones buffered

ReqLLM 1.32.0 conserva la cabecera en OpenAI Chat. La prueba de loopback
comprueba que 429 y 503 con `Retry-After: 60` dan 60.000 ms. Algunos
decoders específicos, como el de Messages buffered, aún descartan la cabecera.
El limitador mantiene su captura del 429 en el transporte para esas rutas.

## `invalid_record` del caso 24 de ChatApp

**Causa:** sin determinar. En la aceptación de la candidata 2.4 (2026-11-22), el
caso complejo 24 devolvió `invalid_record` al reanudar en el primer intento; el
último registro persistido era válido y dos repeticiones en bases nuevas
completaron los seis pasos con efectos únicos.
**Tratamiento:** ninguno todavía; no se ha relajado ninguna validación. En G3
de 3.0 (2026-11-24, APIs directas) el 24 pasó en las diez ejecuciones reales en
que entró (seis con `openai:gpt-6-luna`, cuatro con `anthropic:claude-haiku-5-5`),
sin reproducir el fallo.
**Siguiente acción:** reproducirlo con `scripts/run_complex_e2e.py --offline`
del consumidor y la evidencia por intento de
`.exagent-local/releases/2.4.0-candidate-v2.3-base/acceptance/`, y corregir la
causa con su regresión. Ver [E2E del consumidor](real-consumer-e2e.md).

## Diagnósticos de herramientas en Frame10/11

Desde K8 se conserva el prefijo de errores de schema que cabe en los 4096 bytes
del error portable. `truncated` cuenta los restantes. Los registros escritos por
2.x con `details: nil` conservan su aviso original. Un lector 2.x no puede
validar el nuevo contenido derivado de `details`.

## Fallos de paso sin certificado en composiciones durables

**Causa:** en Frame10/11 una escritura terminal necesita que el registro pruebe
la causa; ningún error del run la autoriza. Desde la revisión final de K8 se
certifican los fallos de tool, la salida agotada, la retención y, además, un paso
o rama en `request` con su último lote consumido y sin pasos (`max_steps`), que
fallaría igual en cada reanudación (`node_fail`, `ToolEvidence.terminal_steps10?/2`).
Los límites de uso antes del IO, un validador `{:fail}` y los fallos de modelo no
dejan esa prueba en el registro, y un fallo de modelo puede tener un resultado
desconocido.
**Tratamiento:** esos fallos siguen como antes. El resultado vivo da
`status: :failed`, `error_step_id`, `error_phase: :execute` y la causa en
`RunError.reason`, pero el paso sale `:running` con `error: nil` y el registro
queda `claimed` hasta que expira el lease. En un Flow con `:collect` cualquiera de
ellos aborta el Flow. No se repite ningún efecto. Está documentado en
`guides/coordination.md`.
**Siguiente acción:** certificar los límites con el ledger persistido y el
validador con una decisión de salida `failed` (estado persistido nuevo, con su
lector), y dar a los fallos de modelo una reconciliación explícita (3.x).

## Ventana anti-reuso de 64 runs

**Causa:** desde K6 un `start` de agente conserva solo el último recibo de cada
uno de los 64 runs anteriores más recientes (`Record.compact_receipts/1`), para
que un Server duradero no acabe en `:receipt_limit`.
**Tratamiento:** `start` rechaza los `run_id` y `continuation_id` de esos 64 runs
(`:invalid_start`) y conserva sus recibos sin cambios. Un ID de un run más antiguo
no se detecta como reutilizado, y el ACK perdido de una escritura de un run
anterior ya compactado da `:conflict` en vez de un replay; se resuelve leyendo
`get/2`. Documentado en el diseño §8 y en `guides/durability-and-approvals.md`.
**Siguiente acción:** ninguna mientras los IDs del runtime sean aleatorios. Si un
consumidor necesita deduplicar IDs propios más allá de 64 runs, medir el coste de
una ventana configurable antes de ampliarla.

## Peticiones reescritas por capabilities en composiciones durables

**Causa:** los frames 10/11 certifican cada petición de modelo de un paso contra
su historia canónica y un único binding de tools y settings para todas sus
peticiones (`frame.ex`, validación del registro; `transition.ex` fija el binding
en cada `begin_effect`). Una capability que proyecta los mensajes
(`instructions/2`, compactación, y también el aviso de `on_max_steps: :final`)
o que ofrece otras tools o settings que las peticiones anteriores del paso (por
ejemplo `Tool.Search`) no cabe en ese certificado.
**Tratamiento:** desde la revisión de K4 (2026-11-24), `handle10({:model_begin, _})`
la rechaza antes de escribir el intent y sin IO de modelo, con
`{:unsupported, :composition_request_projection}` o
`{:unsupported, :composition_request_change}`; antes era un `{:invalid_record, _}`
opaco. Un hook que solo observa, o que deja la petición igual, sigue
funcionando. El registro queda `claimed` sin intent, como cualquier fallo
previo al IO, hasta que expira el lease y se recupera. Está documentado en
`guides/coordination.md`.
**Siguiente acción:** si un consumidor lo necesita, persistir la proyección y el
binding por petición en el certificado de los frames 10/11 (formato persistido
nuevo, con su lector) y una transición terminal para los fallos previos al IO;
ambas son contrato de continuación (K6 o posterior).
