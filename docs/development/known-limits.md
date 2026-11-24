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

**Causa:** `handle_generation_response/2` de ReqLLM 1.31 construye el error HTTP
sin las cabeceras de la respuesta.
**Tratamiento:** en esa ruta `RequestError.retry_after_ms` queda nil y
`Models.Fallback` aplica su propio backoff y `:max_backoff_ms`.
**Siguiente acción:** adoptar una release que conserve las cabeceras y probar
que Fallback respeta la espera indicada.

## `invalid_record` del caso 24 de ChatApp

**Causa:** sin determinar. En la aceptación de la candidata 2.4 (2026-11-22), el
caso complejo 24 devolvió `invalid_record` al reanudar en el primer intento; el
último registro persistido era válido y dos repeticiones en bases nuevas
completaron los seis pasos con efectos únicos.
**Tratamiento:** ninguno todavía; no se ha relajado ninguna validación.
**Siguiente acción:** reproducirlo con `scripts/run_complex_e2e.py --offline`
del consumidor y la evidencia por intento de
`.exagent-local/releases/2.4.0-candidate-v2.3-base/acceptance/`, y corregir la
causa con su regresión. Ver [E2E del consumidor](real-consumer-e2e.md).

## Errores de schema en composiciones durables

**Causa:** en Flow y Sequence con `:continuation` (frames 10/11), la corrección de
una call con argumentos inválidos toma el contenido de `error["message"]`, que es
el aviso fijo «Tool batch control failed.». Desde K3 también llegan por aquí los
errores de schema de ReqLLM.
**Tratamiento:** la call se corrige igual y nunca se ejecuta, pero el modelo no ve
los errores JSV. Está documentado en `guides/tools-and-output.md`.
**Siguiente acción:** llevar los errores JSV acotados en `error["details"]`, que el
schema del registro ya admite, y construir el contenido desde ahí en `host_raw10`
(revisión de K3, 2026-11-23).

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
