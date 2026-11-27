# Dependencias

Conjunto vigente según `mix.exs` y `mix.lock`, política de actualización y
pendientes upstream. Las revisiones fechadas, tablas de resolver y recibos de
publicación anteriores están en el
[historial](../archive/2026-v2-development/dependencies-history.md).

## Conjunto actual

Elixir `~> 1.18` (llm_db, obligatorio vía ReqLLM, exige 1.18). El lock tiene 61
paquetes Hex, sin dependencias Git o de path ni overrides.

| Paquete | Requisito | Lock | Alcance | Motivo del mínimo publicado |
|---|---|---|---|---|
| req_llm | `~> 1.31.0` | 1.31.0 | runtime | Backend stock. Desde 1.31 un cargo USD informado por el proveedor (incluido cero) precede al precio de catálogo y puede detener antes un run con presupuesto; ≥ 1.29 corrige GHSA-6vww-5m28-f26v. |
| req | `~> 0.7.4` | 0.7.5 | runtime | Opciones Finch que usa ReqLLM. |
| finch | `~> 0.24` | 0.25.0 | runtime | Cierra la conexión HTTP/1 tras un error antes de devolverla al pool. |
| mint / hpax | `~> 1.11` / `~> 1.1` | 1.11.0 / 1.1.0 | runtime | Tratamiento del receive timeout; se adoptan junto con Finch. El lock de una biblioteca no protege a sus consumidores. |
| jason | `~> 1.4` | 1.4.5 | runtime | — |
| jsv | `~> 0.28.0` | 0.28.0 | runtime | Incluye la corrección GHSA-cvmg-hgv6-jqcp y admite IDNA 8. |
| idna | `~> 8.0`, opcional | 8.0.0 | transitiva vía JSV | CVE-2026-117678. JSV acepta versiones anteriores; el requisito opcional fija la resolución del consumidor cuando IDNA está en el grafo. |
| ecto | `~> 3.14 and >= 3.14.3`, opcional | 3.14.3 | host | Reflexión, changesets y serialización de schemas de salida. Excluye las versiones afectadas por GHSA-cxjx-vmm2-qr8r. |
| nx | `~> 0.5 or ~> 1.0`, opcional | 1.1.0 | host | Nx 0.5 incorpora los destinos explícitos `{:local, name}` y `{:distributed, name}` de `Nx.Serving.batched_run/2`. |
| telemetry | `~> 1.0` | 1.4.3 | runtime | — |
| plug | `~> 1.18`, opcional | 1.20.4 | host | Servidor MCP como Plug (Streamable HTTP); sólo compila si la aplicación trae Plug. |
| telemetry_metrics | `~> 1.1`, opcional | 1.2.0 | host | Definiciones de `ExAgent.Telemetry.metrics/0`; sólo compila si la aplicación lo trae. |
| opentelemetry_api | `~> 1.5`, opcional | 1.5.0 | host | Instrumentación opt-in. |
| opentelemetry | `~> 1.7`, opcional, `runtime: false` | 1.7.0 | host | Orden de compilación cuando el host aporta el SDK. |
| opentelemetry_api_experimental | `~> 0.6.0`, opcional, `runtime: false` | 0.6.0 | host | Adapter de métricas con las aridades públicas 0.6. |
| opentelemetry_experimental | `~> 0.6.0` | 0.6.0 | test | SDK de métricas para las pruebas. |
| opentelemetry_exporter | `~> 1.11.0` | 1.11.0 | test | OTLP nativo local; 1.11 corrige booleanos de spans/resources. |
| oban | `~> 2.24`, opcional | 2.24.2 | host | Cola PostgreSQL para `Jobs.Durable`. |
| ecto_sql / postgrex | `~> 3.12` opcional / `~> 0.23.0` | 3.14.0 / 0.23.0 | host / test | Oban depende de Ecto SQL. El host aporta el Repo y su driver. |
| stream_data | `~> 1.4` | 1.4.0 | test | Generación y reducción de secuencias de comandos para las propiedades de C7. |
| ex_doc | `~> 0.40.4` | 0.40.5 | dev | Tooling de documentación. |

Transitivas relevantes: llm_db 2026.11.6 (catálogo empaquetado, exigido por
ReqLLM 1.31), zoi 0.19.0, nimble_options 1.2.0, splode 0.3.3, toml 0.7.0,
websockex 0.5.1, gproc 1.2.0 (vía grpcbox 0.18.0, sólo con el exporter de test),
tls_certificate_check 1.36.0 y complex 1.0.1 (vía Nx).

Con las dependencias de test ya compiladas, ejecuta desde la raíz
`elixir test/support/without_ecto.exs`. En una VM nueva, la sonda compila
`lib/` sin los BEAM de ExAgent, Ecto, Ecto SQL, Postgrex ni Oban en el code path.
Ejercita texto, Server, Jobs, una tool JSON, el servidor MCP y una aprobación
Frame3 con Models.Test, y comprueba el rechazo de salidas Ecto antes del IO.
La suite Mix ordinaria conserva Ecto para probar los changesets.

Con el mismo build, `elixir test/support/without_nx.exs` compila el núcleo
sin Nx y comprueba el error de configuración del adaptador. Las pruebas
de clasificación con Nx usan un serving local con el backend de CPU. El
rango admite el Nx 0.9 de Bumblebee 0.6.3 y EXLA 0.9.2, el Nx 0.12/0.13
de Bumblebee 0.7.1 y el Nx 1.x de Bumblebee 0.8.0. En Elixir 1.20.0 y
OTP 29, los siete casos del adaptador pasan con Nx 0.5.0, 0.9.0 y 1.1.0
en consumidores del TAR.
[Bumblebee 0.6.3](https://hex.pm/api/packages/bumblebee/releases/0.6.3) ·
[EXLA 0.9.2](https://hex.pm/api/packages/exla/releases/0.9.2) ·
[Bumblebee 0.7.1](https://hex.pm/api/packages/bumblebee/releases/0.7.1) ·
[Bumblebee 0.8.0](https://hex.pm/api/packages/bumblebee/releases/0.8.0)

Aplicaciones del repositorio con su propio grafo:

- `examples/approval_demo/start.exs` pide `phoenix_live_view ~> 1.2.14`, que
  incluye la corrección de autorización
  [GHSA-v4p7-3pm2-wq6c](https://github.com/phoenixframework/phoenix_live_view/security/advisories/GHSA-v4p7-3pm2-wq6c).
- El consumidor de `gen-live` congela el grafo de Phoenix y Oban en
  `test/fixtures/phx_skeleton/mix.lock.source`; comprueba el lock al preparar
  el proyecto y registra su hash en el informe de ejecución.

## Política

- **Backend stock.** Sólo releases oficiales de ReqLLM; sin fork, vendor,
  parche, monkeypatch, override ni supresión de avisos. Tampoco se añaden
  dependencias directas para fijar transitivas, salvo un requisito opcional de
  seguridad como IDNA, que no instala nada por sí mismo.
- **Mínimos en el manifiesto.** Una biblioteca Hex no distribuye su lock: el
  mínimo que protege a los consumidores (seguridad, comportamiento del que
  depende ExAgent) va en `mix.exs`. Subirlo es un cambio visible y va al
  [changelog](../changelog.md) con la migración del consumidor.
- **Catálogo.** Una versión nueva de llm_db puede retirar IDs o cambiar precios,
  límites y capabilities. No se inventa metadata ni se recupera la retirada; la
  aplicación usa specs explícitas
  ([modelos](../guides/models-and-limits.md)). Las altas no cualifican
  transportes y los bindings de continuación no se relajan.
- **Separación.** No mezclar una actualización con bump, tag o publicación. Las
  aplicaciones consumidoras tienen su propio lock (`mix deps.update exagent
  <paquetes>`); no se modifican desde este checkout.
- «Versión actual» no significa «sin avisos»: el diagnóstico estricto se evalúa
  aparte (ver [verificación](verification.md)).

## Cómo revisar una actualización

1. Con el tooling aislado de [entorno](environment.md): `mix hex.outdated --all`
   y `mix hex.audit`. `hex.outdated` sale 1 mientras gproc siga bloqueado.
2. Leer changelog y requisitos de cada release candidata
   (`https://hex.pm/api/packages/<paquete>/releases/<versión>`) y decidir si
   cambia un mínimo publicado.
3. `mix deps.update <paquetes>` y revisar el diff del lock, incluidas las
   transitivas.
4. Probar nuestras fronteras afectadas: adapter, streaming, contabilidad,
   fallback y observabilidad para ReqLLM; validación de tools para JSV; probes
   OTLP para el exporter; resolución de modelos para llm_db.
5. Si cambia ReqLLM, actualizar la versión exacta que exige
   `test/support/live_qualification/entry.exs` y valorar una ola real.
6. `./bin/check --package-consumers`: los consumidores sin lock comprueban que
   Hex resuelve los mínimos declarados.
7. Registrar en el changelog (sección de dependencias) y en el
   [roadmap](roadmap.md); los contratos afectados, en el
   [diseño](../architecture/design.md).

## Pendientes upstream

| Tema | Situación | Qué esperar o comprobar |
|---|---|---|
| gproc 1.3 | grpcbox 0.18.0 exige `~> 1.2.0`; gproc 1.2 emite avisos con OTP 29. Sólo grafo exporter. | Un grpcbox que admita 1.3, sin override. |
| TOML 0.7.0 | El arreglo de charlists está mergeado pero sin release; llega vía llm_db. | Una release publicada que lo incluya. |
| WebSockex 0.5.1 | Avisos de bitstrings; llega vía ReqLLM. ExAgent no usa sus sesiones WebSocket. | Una release compatible. |
| Retry-After en peticiones buffered | `handle_generation_response/2` de ReqLLM 1.31 crea el error HTTP sin cabeceras, así que `RequestError.retry_after_ms` queda nil en esa ruta. | Una release que conserve las cabeceras; comprobar Fallback. |
| Jido Action / Jido Signal | Hex rechaza `jido_action 2.4.0` (pide `zoi ~> 0.18.11`) y `jido_signal 2.3.2` junto a ReqLLM 1.31 (`zoi ~> 0.19.0`). Con `jido_action ~> 2.0` resuelve 2.3.2. | Una versión estable de Jido que comparta el rango de Zoi. |
| Métricas ReqLLM y exporter HTTP | Ver [límites conocidos](known-limits.md). | — |
