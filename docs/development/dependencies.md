# Dependencias

Conjunto vigente según `mix.exs` y `mix.lock`, política de actualización y
pendientes upstream. Las revisiones fechadas, tablas de resolver y recibos de
publicación anteriores están en el
[historial](../archive/2026-v2-development/dependencies-history.md).

## Conjunto actual

Elixir `~> 1.18` (llm_db, obligatorio vía ReqLLM, exige 1.18). El lock tiene 64
paquetes Hex, sin dependencias Git o de path ni overrides.

| Paquete | Requisito | Lock | Alcance | Motivo del mínimo publicado |
|---|---|---|---|---|
| req_llm | `~> 1.33.0` | 1.33.0 | runtime | Backend stock. Exige `llm_db >= 2026.12.2` (catálogo CDB sin `toml`), `mint >= 1.12.1` y admite `zoi 0.20.0`; añade `usage_reported` para contadores de caché y mejoras de streaming/Anthropic. |
| ex_aws_auth | `~> 1.6`, opcional | 1.10.0 | test | Firma SigV4 en las pruebas de Bedrock. |
| req | `~> 0.7.4` | 0.7.5 | runtime | Opciones Finch que usa ReqLLM. Webhook usa el pipeline mínimo de Req y el transporte HTTP/1 existente sobre Mint para conservar las cabeceras privadas y conciliar el inicio del envío. |
| finch | `~> 0.24` | 0.25.0 | runtime | Cierra la conexión HTTP/1 tras un error antes de devolverla al pool. |
| mint / hpax | `~> 1.12 and >= 1.12.1` / `~> 1.1 and >= 1.1.1` | 1.12.1 / 1.1.1 | runtime | Mint 1.12.1 cubre seis avisos HTTP/TLS de 1.12.0 (`CVE-2026-144982`, `CVE-2026-140329`, `CVE-2026-134902`, `CVE-2026-142018`, `CVE-2026-143856`, `CVE-2026-144881`) más la corrección de `:cacerts`/macOS. Mint aún admite HPAX 1.1.0; el mínimo de HPAX cubre CVE-2026-129527, CVE-2026-139970 y CVE-2026-144493. |
| decimal | `~> 3.1.2 or ~> 3.2 and >= 3.2.1` | 3.2.1 | runtime | Uso directo en Tool.JSON y UsageLimits.Money. Sin Ecto, Zoi admite 2.x. El rango cubre [CVE-2026-32686](https://cna.erlef.org/cves/CVE-2026-32686.html), [CVE-2026-97853](https://cna.erlef.org/cves/CVE-2026-97853.html) y [CVE-2026-137152](https://cna.erlef.org/cves/CVE-2026-137152.html). |
| jason | `~> 1.4` | 1.4.5 | runtime | — |
| jsv | `~> 0.28.0` | 0.28.3 | runtime | Incluye la corrección GHSA-cvmg-hgv6-jqcp, admite IDNA 8 y ya cuenta la longitud en codepoints. |
| idna | `~> 8.0`, opcional | 8.0.0 | transitiva vía JSV | CVE-2026-117678. JSV acepta versiones anteriores; el requisito opcional fija la resolución del consumidor cuando IDNA está en el grafo. |
| ecto | `~> 3.14 and >= 3.14.3`, opcional | 3.15.0 | host | Reflexión, changesets y serialización de schemas de salida. Excluye las versiones afectadas por GHSA-cxjx-vmm2-qr8r. |
| nx | `~> 0.5 or ~> 1.0`, opcional | 1.1.0 | host | Nx 0.5 incorpora los destinos explícitos `{:local, name}` y `{:distributed, name}` de `Nx.Serving.batched_run/2`. |
| telemetry | `~> 1.0` | 1.4.3 | runtime | — |
| plug | `~> 1.20 and >= 1.20.6`, opcional | 1.20.6 | host | MCP y SSE. Conserva los límites de CVE-2026-130409 y CVE-2026-135639. [1.20.6](https://github.com/elixir-plug/plug/blob/v1.20.6/CHANGELOG.md) mantiene el peso tras una comilla escapada. |
| telemetry_metrics | `~> 1.1`, opcional | 1.2.0 | host | Definiciones de `ExAgent.Telemetry.metrics/0`; sólo compila si la aplicación lo trae. |
| opentelemetry_api | `~> 1.5`, opcional | 1.5.1 | host | Instrumentación opt-in. |
| opentelemetry | `~> 1.7`, opcional, `runtime: false` | 1.7.0 | host | Orden de compilación cuando el host aporta el SDK. |
| opentelemetry_api_experimental | `~> 0.6.0`, opcional, `runtime: false` | 0.6.0 | host | Adapter de métricas con las aridades públicas 0.6. |
| opentelemetry_experimental | `~> 0.6.0` | 0.6.0 | test | SDK de métricas para las pruebas. |
| opentelemetry_exporter | `~> 1.11.0` | 1.11.0 | test | OTLP nativo local; 1.11 corrige booleanos de spans/resources. |
| oban | `~> 2.24`, opcional | 2.24.3 | host | Cola PostgreSQL para `Jobs.Durable`. |
| igniter | `== 0.8.0 or ~> 0.8 and >= 0.8.4`, opcional, `runtime: false` | 0.9.0 | generadores | El núcleo y Ash excluyen 0.8.1 a 0.8.3 por [CVE-2026-82584](https://cna.erlef.org/cves/CVE-2026-82584.html). |
| ecto_sql / postgrex | `~> 3.12` opcional / `~> 0.23.1` | 3.15.0 / 0.23.1 | host / test | Oban depende de Ecto SQL. El host aporta el Repo y su driver; el test usa Postgrex 0.23.1+ (`CVE-2026-151446`, `CVE-2026-139965`). |
| stream_data | `~> 1.4` | 1.4.0 | test | Generación y reducción de secuencias de comandos para las propiedades de C7. |
| ex_doc | `~> 0.40.4` | 0.40.5 | dev | Tooling de documentación. |
| crontab | `~> 1.2`, opcional | 1.2.1 | host | Parser de expresiones de `Coordination.Actors.Calendar` (cinco campos, segundos y apodos). Sin él, `Calendar.new/1` lanza `ArgumentError`. |
| tz | `~> 0.28.4` | 0.28.4 | test | Base IANA para las pruebas del calendario. El host elige su propia base de zonas. |

ReqLLM 1.33.0 exige `llm_db >= 2026.12.2`, `mint >= 1.12.1 and < 2.0.0` y
`zoi ~> 0.19.0 or ~> 0.20.0`. Hex resuelve `llm_db 2026.12.2`, `zoi 0.20.0` y
`mint 1.12.1`, y elimina `toml` del grafo de dependencias. Solo `grpcbox 0.18.0`
sigue fijando `gproc ~> 1.2.0` y excluyendo `1.3.0` en el grafo del exporter de
test. Nx admite complex 1.1.0. El lock también incluye nimble_options 1.2.0,
splode 0.3.3, websockex 0.5.2 y tls_certificate_check 1.37.0.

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

Con el mismo build, `elixir test/support/without_crontab.exs` compila el
núcleo sin `crontab`, sin avisos de compilación, y comprueba que
`Coordination.Actors.Calendar.new/1` y `scheduler/1` lanzan `ArgumentError`
nombrando la dependencia optativa.

Aplicaciones del repositorio con su propio grafo:

- Dashboard y la demo de aprobación usan Phoenix 1.8.19 y LiveView 1.2.18.
  Dashboard admite también las ramas corregidas de
  [Phoenix](https://cna.erlef.org/cves/CVE-2026-121807.html) y
  LiveView (`>= 1.0.22` / `>= 1.1.36` / `>= 1.2.17`, que cubren
  [CVE-2026-144442](https://cna.erlef.org/cves/CVE-2026-144442.html),
  `CVE-2026-134907`, `CVE-2026-147458` y `CVE-2026-144882`). LiveView
  admite también versiones de [Phoenix HTML](https://cna.erlef.org/cves/CVE-2026-117645.html)
  con avisos. El requisito opcional del dashboard mantiene las ramas 3.3.5+
  y 4.4.0+ corregidas. Las pruebas usan
  [LazyHTML](https://cna.erlef.org/cves/CVE-2026-92106.html) desde 0.1.13 y
  Postgrex desde 0.23.1.
- La integración de Ash requiere `~> 3.42 and >= 3.42.1` por las correcciones de
  autorización en políticas de lectura, comprobaciones en ejecución, bulk
  updates/destroys y aislamiento por tenant (`CVE-2026-141257`,
  `CVE-2026-137151`, `CVE-2026-149518`, `CVE-2026-149755`, `CVE-2026-137158`).
  Su lock resuelve Spark 2.7.12.
- El consumidor de `gen-live` congela el grafo de Phoenix y Oban en
  `test/fixtures/phx_skeleton/mix.lock.source`. Comprueba el lock al preparar
  el proyecto y registra su hash en el informe de ejecución. La plantilla
  parte de Phoenix 1.8.19 con autenticación, LiveView 1.2.18, Oban 2.24.3 y
  Postgrex 0.23.1. Actualiza explícitamente bcrypt_elixir a 4.0.0 y
  dns_cluster a 0.3.1 frente a los rangos que generan `phx.gen.auth` y
  `phx.new`. También exige versiones corregidas de
  [Swoosh](https://cna.erlef.org/cves/CVE-2026-54893.html), Postgrex, Phoenix
  HTML, Igniter y LazyHTML. Estos cambios pertenecen al host de prueba.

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
- Tras actualizar desde una copia sin `deps/`, ejecutar `mix deps.get`
  antes de `mix deps.get --check-locked`. En el salto de 3.2.0 a 3.2.1
  el primer comando completa los metadatos de compilación de WebSockex
  0.5.2. Las versiones y las huellas ya estaban fijadas por la resolución.
- «Versión actual» no significa «sin avisos»: el diagnóstico estricto se evalúa
  aparte (ver [verificación](verification.md)).

## Cómo revisar una actualización

1. **Paso 0 (retirada primero):** revisar el [ledger de retirada de workarounds](#ledger-de-retirada-de-workarounds)
   para los paquetes que vayan a subir y comprobar si alguna adaptación local ya
   puede **borrarse** antes de añadir ningún shim nuevo.
2. Con el tooling aislado de [entorno](environment.md): `mix hex.outdated --all`
   y `mix hex.audit` en los cuatro grafos (`exagent`, `dashboard`,
   `integrations/kino_exagent`, `integrations/exagent_ash`) y revisar
   `test/fixtures/phx_skeleton/mix.lock.source`. `hex.outdated` sale 1 mientras
   `gproc` siga bloqueado.
3. Leer changelog y requisitos de cada release candidata
   (`https://hex.pm/api/packages/<paquete>/releases/<versión>`) y decidir si
   cambia un mínimo publicado.
4. `mix deps.update <paquetes>` y revisar el diff del lock, incluidas las
   transitivas.
5. Probar nuestras fronteras afectadas: adapter, streaming, contabilidad,
   fallback y observabilidad para ReqLLM; validación de tools para JSV; probes
   OTLP para el exporter; resolución de modelos para llm_db.
6. Si cambia ReqLLM, actualizar la versión exacta que exige
   `test/support/live_qualification/entry.exs` y valorar una ola real.
7. `./bin/check --package-consumers`: los consumidores sin lock comprueban que
   Hex resuelve los mínimos declarados.
8. Registrar en el changelog (sección de dependencias), actualizar el estado
   del ledger abajo y anotar los contratos afectados en el
   [diseño](../architecture/design.md) y el [roadmap](roadmap.md).

## Ledger de retirada de workarounds

Sustituye la lista informal de pendientes upstream por un registro accionable.
Cada fila vincula una adaptación o límite actual a su **señal de retirada** y a
la comprobación exacta (**tripwire**) que demuestra cuándo podemos borrarla sin
perder garantías. El objetivo de cada actualización de dependencias es encoger
este ledger.

Estados: `revisar ya` (sospecha o evidencia de que upstream ya lo corrigió),
`abierta` (pendiente upstream), `retenida` (comprobada en el lock vigente y aún
necesaria), `vigilada` (automática o solo avisos), `retirada` (borrada en
versión/commit).

| ID | Upstream / dueño | Comprobado en | Qué cargamos en ExAgent | Señal y tripwire de retirada | Estado |
|---|---|---|---|---|---|
| **W-01a** | `jsv` · Tools | `0.28.1` (2026-11-30) | Se delegan `minLength` y `maxLength` a JSV. | `tool_validation_test.exs` prueba directamente JSV stock y el error público de la tool en draft-07 y 2020-12 con un acento combinante y un emoji. El mínimo publicado 0.28.0 ya cumple ambas cotas. | Retirada en 3.1.0 |
| **W-01b** | `jsv` · Tools | `0.28.1` (2026-11-30) | Override de `uniqueItems` con equivalencia numérica en `lib/exagent/tool/validation_vocabulary.ex`. | En ambos drafts stock acepta `[1, 1.0]`, `[{"n":1}, {"n":1.0}]`, listas anidadas equivalentes y `[0, -0.0]`. Retirar `number_key/1` cuando JSV rechace los duplicados y conserve los enteros grandes distintos de la regresión. | Retenida |
| **W-02** | Elixir `#14576` · Toolchain | Elixir `1.20` / OTP `29` | 18 filtros `MapSet` en `.dialyzer_ignore.exs` + 1 en `dashboard/.dialyzer_ignore.exs` | Automático: `bin/check-dialyzer` falla si un filtro queda sin uso al subir Elixir/OTP. | Vigilada |
| **W-03** | OTP 28 · Toolchain | Elixir `1.18.4`, `1.19.7` y `1.20.0` con OTP 28 | Con Elixir 1.18 se aplican tres filtros de `MapSet` y cuatro de `Task.ref()` para tareas entregadas intactas por el supervisor (`RuntimeTask`, reconciler y Bus). En 1.19 solo quedan dos de `MapSet` y a partir de 1.20 ninguno. | Cada filtro exige una coincidencia de archivo, aviso y línea en `bin/check-dialyzer`. Borrar el bloque al retirar OTP 28 de la matriz soportada. | Abierta |
| **W-04** | Propio · Toolchain | `3.1.0` | 9 filtros de ramas defensivas (`eval/scenario.ex`, `eval/simulator.ex`, `run/model_request.ex`, etc.) en `.dialyzer_ignore.exs` | Decidir una vez por filtro: eliminar rama inalcanzable o documentar como defensa deliberada. *(Los 3 `unknown_function` de `pubsub.ex` son diseño de dep opcional, no workaround.)* | Abierta |
| **W-05** | `req_llm` · Modelos | `1.32.0` | El limitador conserva la captura de `Retry-After` para operaciones cuyo decoder pierde la cabecera, entre ellas Anthropic buffered. | `req_llm_timeout_test.exs` verifica la cabecera en Chat buffered (429 y 503) y streaming. Retirar la captura cuando la conserven también los decoders específicos. | Retirada la salvedad de OpenAI Chat |
| **W-06** | `req_llm` + OTel `0.6` · Obs | `1.31.0` / `0.6.0` | `Observability.ReqLLM.Metrics` (adaptador de aridades y dimensiones acotadas) | Cuando el detector stock acepte el API OTel publicado, verificar `req_llm_metrics_test.exs` (con/sin SDK, cardinalidad, desconocidos) y retirar emisión duplicada con migración de candidata. | Abierta |
| **W-07** | `req_llm` · Obs | `1.31.0` | `Observability.ReqLLM.Maintenance` (pruning TTL de tabla ETS de spans abandonados; **no promover a estable**) | Cuando stock limpie spans por vivacidad del proceso, verificar `req_llm_maintenance_test.exs` matando owner con otra petición activa y retirar el child opcional. | Abierta |
| **W-08** | `req_llm` · Modelos | `1.31.0` | Cierre ordenado del `StreamServer` en `lib/exagent/models/req_llm_stream.ex:280` | Cuando matar/detener un stream stock no emita crash reports OTP, validar cancelación en streaming y simplificar el cierre. | Abierta |
| **W-09** | `req_llm` · Modelos | `1.31.0` | `lib/exagent/models/req_llm/citations.ex` (citas Anthropic descartadas y rangos Responses aplanados) | Cuando stock preserve citas por bloque y procedencia sin aplanar, verificar fixtures buffered/stream y simplificar el extractor. | Abierta |
| **W-10** | `req_llm` · Modelos | `1.33.0` | Reconstrucción de fases en `lib/exagent/models/req_llm/responses_phase.ex` y respaldo de procedencia de uso en `models/req_llm.ex:2331–2494` (ReqLLM 1.33.0 ya emite `usage_reported.cache_read` y `cache_write` en proveedores integrados; se mantiene el respaldo para Bedrock Converse y reasoning). | Cuando stock preserve límites/fases e indique procedencia real en todos los proveedores/dimensiones (sin rellenar con 0), comparar paridad buffered/SSE antes de retirar. | Abierta (caché resuelta en 1.33.0) |
| **W-11** | `req_llm` · Modelos | `1.33.0` (2026-12-17) | El adaptador rechaza defaults que eludirían la lista permitida y el binding de rutas C7. | En `req_llm/provider/options/namespace.ex:14`, `normalize/4` llama a `Defaults.merge/4`. En `options/defaults.ex:10–11,33–35` se leen `Application.get_env(:req_llm, model.provider, [])` y `model.extra`, y se combinan sus `provider_options` con los explícitos. Retirar cuando desaparezca esa herencia y pasen las pruebas de admisión y binding de `req_llm_provider_defaults_test.exs`. | Retenida |
| **W-12** | `req_llm` · Modelos | `1.33.0` | Gemini: firma placeholder y borrado de `additionalProperties` (`models/req_llm/history_codec.ex:284,504`) | Cuando stock reenvíe IDs de llamada y conserve `additionalProperties` en Gemini, verificar loopback y live antes de retirar la salvedad. | Abierta |
| **W-13** | `req_llm` · Modelos | `1.33.0` | Bedrock Converse limitado a `:text_v1` (colapsa claves y llamadas paralelas duplicadas); `:vllm` rechaza `:response_format` | Cuando stock conserve claves/llamadas distintas en Converse o admita `response_format` en `:vllm`, pasar loopback + P1/P2/P3 live antes de habilitar. | Abierta |
| **W-14** | `opentelemetry_exporter` · Obs | `1.11.0` | `max_exporter_restarts`, recetas aisladas y `examples/otlp_transport/*` (retención de perfiles `httpc`/sockets) | Tras cambios de lifecycle upstream, repetir POST bloqueado + deadline + muerte del owner y medir perfiles/sockets/átomos; simplificar recetas si cierra limpio. | Abierta |
| **W-15** | `jsv`/`mint` · Deps | `mix.exs` | Requisitos defensivos de IDNA 8 (opcional) y HPAX 1.1.1 (Mint 1.12.1 es además dependencia directa de `ExAgent.HTTP.Direct` y ya lo exigen también `req_llm 1.33.0` y `llm_db 2026.12.2`). | Retirar IDNA o HPAX cuando el paquete intermedio declare ya ese mínimo seguro en Hex. | Vigilada |
| **W-16** | `gproc`, `jido_*` · Avisos/compat | `1.2.0` | `toml` eliminado del grafo con `llm_db 2026.12.2` y WebSockex 0.5.2 limpio. Sigue abierto `grpcbox 0.18.0` fijando `gproc ~> 1.2.0` (solo `:test`) y `jido_action 2.4.0` fijando `zoi ~> 0.18.11`. | Adoptar release compatible de `grpcbox` en Hex cuando salga, pasar consumidores del TAR y borrar la nota resuelta. | Vigilada (`toml` retirada en 3.2.2) |
| **W-17** | `plug` · MCP | `1.20.6` | `Server.Plug` separa los rangos de `Accept` sin dividir parámetros entrecomillados; Plug procesa cada tipo y sus parámetros. | Cuando `Plug.Conn.Utils.list/1` respete las comas entre comillas y los escapes, usarlo directamente y repetir `mcp/server_plug_test.exs`. | Retenida |

Los contratos propios de ExAgent (puerta R1.2 de sobre de argumentos,
validación local JSV/Ecto, límites de retención posdecodificación y
reconciliación explícita de efectos inciertos) **no son workarounds**: sobreviven
a cualquier actualización de dependencias y solo pueden cambiar mediante
[design.md §2.2](../architecture/design.md#22-qué-justifica-un-cambio-de-contrato).
