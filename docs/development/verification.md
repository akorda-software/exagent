# Verificación y aceptación local

Todos los comandos runtime de esta página son offline salvo los perfiles reales
marcados como opt-in. No activar proveedores pagados ni Postgres para conseguir
un verde. El tooling de este host está en [entorno](environment.md), la cadencia
en el [flujo de trabajo](execution-flow.md) y las puertas de publicación 3.0
(G1–G4) en el [roadmap](roadmap.md). Los recibos fechados anteriores están en el
[historial](../archive/2026-v2-development/verification-history.md).

## Qué verificamos

Las fronteras de ExAgent (adapters, schemas, uso/coste, efectos, ownership,
dependencias opcionales) y el paquete tal como lo instala una aplicación. Las
suites internas de Req, gproc u otra dependencia son de sus mantenedores. Si un
defecto externo rompe una garantía, se conserva una regresión pequeña en esa
frontera. Un aviso upstream no es un fallo funcional, y un pase funcional no
vuelve verde un diagnóstico estricto rojo: se registran por separado.

## Cuándo ejecutar qué

Tras compilar las fuentes en el mismo entorno, es seguro usar
`mix test --no-compile test/ruta/al_fichero_test.exs` para repetir ficheros
concretos. La aceptación de la suite completa usa `mix test` con compilación.

| Momento | Qué ejecutar |
|---|---|
| Durante el desarrollo | Focales del delta, compilación con warnings como errores y formato. |
| Antes de commit/push | `./bin/check` en la máquina local. La matriz de GitHub es manual. |
| Cambio de manifiesto, deps, SDK opcional, empaquetado o toolchain; antes de una release | `./bin/check --package-consumers` y, si procede, la CI manual. |
| Cambio de admisión, opciones, schema/output, historia/codec o transporte de un perfil anunciado | Cualificación OpenRouter opt-in. |
| Cambio de persistencia SQL o recuperación entre VMs | Perfil PostgreSQL opt-in. |
| Cambio sólo documental | Enlaces, snippets, ExDoc y membresía del paquete. |

## Rutina local: `bin/check`

```bash
./bin/check                       # serie, referencia antes de una release
./bin/check --partitions 9        # suite offline en 9 copias aisladas
./bin/check --chaos               # añade una ronda corta con tres nodos y PostgreSQL privado
./bin/check --chaos-long          # añade ocho semillas consecutivas
./bin/check --integrations       # prueba los paquetes candidatos del checkout
./bin/check --package-consumers   # añade cuatro consumidores limpios del TAR
./bin/check && git commit && git push
```

Requiere exactamente Elixir 1.20.0 (formatter canónico) con OTP compatible, Hex,
Rebar y `elixir`, `git`, `timeout`, `sha256sum` y `tee` (más `tar` y `nproc` al
particionar); si no, sale 64. Carga `.exagent-local/check-env.sh` si existe
(sólo tooling del host, ignorado por Git) y fija `MIX_ENV=test EXAGENT_OFFLINE=1`.

Prepara las dependencias con `mix deps.get` en la raíz, `dashboard/`,
`integrations/exagent_ash/` e `integrations/kino_exagent/`.

Fases, en orden: `whitespace`, `staged-whitespace`, `format` (sin escribir),
`hex-audit`, `unused-deps`, Dialyzer del núcleo y los tres compañeros, `dashboard`,
integraciones si se solicitan,
`harness` (compilación estricta, C0,
snippets, R3, evals y load smoke), `suite` (semilla 37556), `chaos` si se
solicita, `docs` (ExDoc estricto), `docs-links`, `package` (`hex.build`),
`package-contents`, `package-match` (sólo con particiones), `package-isolation` y, si se pide,
`package-consumers`. Un fallo detiene la rutina.

- **Dependencias.** `hex-audit` ejecuta `HEX_OFFLINE=1 mix hex.audit` sobre el
  lock del núcleo y usa los avisos y retiradas del registro local. Si faltan
  entradas, Hex falla sin conectarse. Prepara o actualiza el registro por
  separado con `mix hex.audit` y acceso a Hex. El pase offline corresponde
  a la fecha de los datos en caché. `unused-deps` ejecuta
  `mix deps.unlock --check-unused` y comprueba el lock sin escribirlo.
- **Dashboard.** `bin/check-dashboard --no-deps-get` usa la ruta al core local y
  comprueba formato, compilación estricta y LiveViewTest con el grafo de
  dependencias del paquete hermano. Deja su recibo en
  `.exagent-local/checks/dashboard-*`. La etapa de tests exige `test.done`
  tras volver de Mix. Una salida cero prematura falla con código 70.
- **Dialyzer.** `bin/check-dialyzer` analiza los cuatro proyectos y se ejecuta
  también en las dos celdas de CI manual. Usa `MIX_ENV=dev` y conserva las
  PLT por checkout, proyecto y toolchain bajo
  `${XDG_CACHE_HOME:-$HOME/.cache}/exagent/dialyzer`. Para elegir otro
  directorio de caché, usa `EXAGENT_DIALYZER_CACHE`. Los avisos y las
  exclusiones que dejen de coincidir hacen fallar el gate.
- **`--integrations`.** Prepara las dependencias con `MIX_ENV=test mix deps.get`
  dentro de `integrations/kino_exagent` y `integrations/exagent_ash`. Usa el
  [tooling aislado](environment.md) de este host. Cada proyecto comprueba
  formato y tests offline con sus propios `deps/` y `_build/`. El runner
  conserva recibos separados y los paquetes se distribuyen desde el checkout.
- **Particiones:** cada copia tiene proyecto, deps, build y temporales propios
  con las mismas fuentes, incluidos los cambios sin commit. `package-reference`
  construye un TAR desde la primera copia. Si los bytes difieren,
  `package-match` coteja los miembros, sus cabeceras y los metadatos Hex.
  El orden de los miembros y el del inventario `files` pueden variar por
  el sistema de archivos. Cada TAR conserva su propio checksum.
  El gate divide las CPUs disponibles (`nproc`) entre las particiones, redondea
  hacia abajo y asigna al menos un scheduler por VM. Si el perfil de Erlang ya
  habilita menos schedulers, conserva ese límite. En el host de 24 CPUs,
  `--partitions 9` con `ERL_FLAGS='+S 8:8'` usa dos schedulers por partición
  y ExUnit admite cuatro casos asíncronos por VM. `runtime.txt` registra tanto
  el runtime inicial como el de las particiones. Las copias fallidas se
  conservan. La serie sigue siendo la referencia: también detecta
  interacciones por estado global entre archivos.
- **`--package-consumers`:** instala el TAR en los grafos none/API/SDK/exporter,
  con los ocho casos de [`package_manifest/1`](../../test/support/testing_audit_harness.exs)
  (incluido C7) en cada uno, en destinos aislados. Descarga tooling y deps.

### Criterio de publicación

La candidata necesita tres ejecuciones completas y consecutivas en verde de
`./bin/check --partitions 9` sobre las mismas fuentes. Ejecuta una de ellas
con `ERL_FLAGS='+S 2:2' ./bin/check --partitions 9`. Registra los tres
`exits.txt`, los schedulers en `runtime.txt` y las huellas de la suite.
Un fallo reinicia la secuencia.

### Cobertura de líneas

Para obtener los datos de una ejecución completa con una semilla reproducible,
ejecuta `EXAGENT_OFFLINE=1 MIX_ENV=test mix test --cover --export-coverage patch --warnings-as-errors --seed 321984`.
El archivo `cover/patch.coverdata` se puede consultar con `:cover` o combinar
con otras exportaciones mediante `mix test.coverage`.

La instrumentación sustituye el BEAM en memoria. Las comprobaciones de
arquitectura leen el objeto original, la política de restauración en frío
se compila en un directorio temporal, la reflexión de esquemas se comprueba
en una VM nueva y los callbacks que viajan entre nodos usan capturas
externas. Así se ejercitan las mismas aserciones en ambas
ejecuciones. La cobertura por línea no distingue todas las ramas de una
expresión ni incluye los perfiles que se hayan excluido.

### Pruebas con reloj real

Usa barreras de mensajes, monitores o un reloj controlado cuando se comprueben
orden, caducidad o idempotencia. Reserva `@tag :wall_clock` para pruebas cuyo
resultado requiere que venza un plazo real. La etiqueta permite seleccionarlas
con `mix test --only wall_clock`. Los topes de espera que detectan un bloqueo
en una barrera son guardas del arnés.

`@tag wall_clock: :opt_in` reserva las sondas de integración que necesitan
medir un plazo real y ya tienen una regresión determinista en la suite. Las
dos pruebas de la espera de un memo suspendido usan este perfil.

### Caos de clúster

`./bin/check --chaos` añade una ronda con semilla 37556. Requiere PostgreSQL
nativo con `initdb`, `pg_ctl` y `createdb` en el mismo directorio. Busca ese
directorio con `pg_config --bindir` o a partir de `initdb` en el PATH.
`EXAGENT_CHAOS_PG_BIN` permite indicar explícitamente la ruta. El perfil crea una
base efímera por socket Unix privado y la borra al terminar. Usa un
`TMPDIR` corto si la ruta por defecto excede el límite del socket.

Con `--chaos-long` se ejecutan ocho semillas consecutivas a partir de
37556, las pruebas del arnés y un soak de 20 minutos.
`EXAGENT_CHAOS_ROUNDS` permite elegir entre
una y doce semillas del primer ensayo. Para reproducir una semilla de ese
ensayo, pasa la que figura en el historial a ExUnit.

```bash
EXAGENT_OFFLINE=1 MIX_ENV=test EXAGENT_CHAOS_ROUNDS=6 \
  mix test --only cluster_chaos --seed 37556 test/exagent/cluster_chaos_test.exs
```

La semilla elige el orden de las operaciones habilitadas y en qué lado se
ejecutan. Cada escenario intercala chat, aprobación, cancelación, adopción,
censo, borrado, Jobs y un paso de Flow con los cortes de distribución,
la suspensión del dueño, el reemplazo de la VM de Oban y los saltos de
reloj de Store y de entrega. El Store se prueba con registros inline y
segmentados. Los tres peers comparten PostgreSQL y se comprueba que las
reservas de Budget y RateLimiter siguen contando durante el corte y
después de reemplazar al peer que las obtuvo.

Otras dos pruebas delegan una escritura a un hijo. Una mata la tarea
y comprueba el recibo `tool_interrupted` del Writer. La otra detiene la
VM completa con la escritura en curso y exige que venza la reserva para
recuperar la ejecución. Ambas concilian el resultado y comprueban en SQL
que cada efecto se observó una sola vez.

Cada semilla conserva un JSONL con el plan, llamadas, acuses y evidencia
SQL de escrituras y lápidas. `bin/check` lo guarda en `chaos-history/`
dentro de sus logs. La ejecución directa usa `.exagent-local/chaos-history/`.
`EXAGENT_CHAOS_HISTORY_DIR` permite cambiar el destino. El comprobador
compara las escrituras por clave de efecto, las revisiones de cada diario,
la autoridad de escritura en cada revisión, el sellado de lápidas y la
ausencia de mediciones inventadas ante un uso desconocido. Las pruebas del
comprobador introducen una violación de cada invariante.

El soak usa una app generada con `Models.Test`, tres VMs y un PostgreSQL
privado con retención activa. Un libro externo conserva las escrituras
durante las muertes y los cortes de base de datos. Un trabajo de fondo y
una revisión de chat pierden el acuse de la primera petición. El host de
prueba deja las respuestas inciertas en la bandeja con `model: :leave`.
El controlador conserva la respuesta del modelo simulado y el índice de
su guion durante cinco minutos. El informe comprueba los identificadores
de ejecución, registro y petición, la huella y la ausencia de duplicados.
Si un corte ajeno interrumpe la respuesta final de un trabajo después
de su escritura, el informe exige la revisión y el efecto confirmados,
la caída de ese nodo y un trabajo aún pendiente de recuperación.
La lista `open_job_models` lo distingue de las escrituras inciertas.
Las dos interrupciones dirigidas siguen exigiendo conciliación.
Los cortes de VM y PostgreSQL esperan al primer registro C7 de cada
turno admitido, incluidos los jobs. El auditor enlaza el ID admitido
del job con el registro y la ejecución de su revisión. Dos pruebas
interrumpen el paso anterior. En
[ServerAdmissionTest](../../test/exagent/server_admission_test.exs)
se pierde el acuse antes de crear el registro en ETS y en PostgreSQL.
En [DurableJobsTest](../../test/exagent/durable_jobs_test.exs) muere el
trabajador tras reservar la entrega en PostgreSQL. Reentregar ese ID
mantiene la reserva y, una vez vencida, exige una decisión del operador.
Cada VM del ensayo carga los módulos de ExAgent y de la app generada
antes de aceptar tráfico. El coste de la precarga forma parte de la
memoria inicial del ensayo. La primera muestra de una VM de reemplazo
cuenta para su pendiente una vez pasado el calentamiento global.
Cada minuto se registran la memoria por tipo, el censo de procesos,
las tablas ETS y el número y tamaño de las filas SQL.
La misma fase se ejecuta con
`bin/soak --short --seed 41008`. El resumen fechado, sus datos y el
manifiesto quedan en `soak/` dentro de los logs de `bin/check`.

## Canario de ReqLLM main

Ejecuta `bin/check-req-llm-main` con el tooling de
[entorno](environment.md) y acceso a GitHub y Hex. Toma las fuentes actuales,
incluidos los archivos nuevos visibles a Git. En una copia bajo `TMPDIR`
(`/tmp` por defecto) resuelve la rama `main` oficial y compila. Ejecuta el
gate R1.2, los contratos de Responses Background y Gemini, y la suite offline de ExAgent.
El contrato de Background usa un servidor local para verificar envío,
consulta, cancelación y pérdida de acuse en los POST. La fase `google` usa
el mismo transporte local para comprobar el orden de resultados por
intercambio, incluso cuando se repite un ID en otro turno, y el motivo de
fin de un candidato vacío en la operación `:object`.
[ReqLLM #1281](https://github.com/agentjido/req_llm/pull/1281) · [ReqLLM #1286](https://github.com/agentjido/req_llm/pull/1286)

El comando presenta el SHA resuelto, los fallos por fase y el resultado de
ExUnit. Devuelve un código distinto de cero ante cualquier fallo. Descarta la
copia al salir y deja los logs en la ruta impresa. La conexión de red sirve
para resolver dependencias. Las pruebas omiten proveedores reales y PostgreSQL.

Para programarlo semanalmente, usa una copia de verificación con tooling
preparado y guarda el siguiente script como `/srv/ci/exagent/run-reqllm-canary`.
El planificador puede ejecutar `bash /srv/ci/exagent/run-reqllm-canary` los
lunes con `0 6 * * 1`. Conserva los recibos de éxito y de fallo.

```bash
#!/usr/bin/env bash
set -euo pipefail
cd /srv/ci/exagent/checkout
archive=/srv/ci/exagent/canary-receipts
mkdir -p -- "$archive"
run=$(mktemp -d "$archive/$(date -u +%F).XXXXXXXX")
exit_code=0
bin/check-req-llm-main > "$run/canary.log" 2>&1 || exit_code=$?
logs=$(sed -n 's/^ReqLLM main canary\. Logs in //p' "$run/canary.log")
if [[ -n "$logs" && -d "$logs" ]]; then
  cp -a -- "$logs/." "$run/"
fi
printf '%s\n' "$exit_code" > "$run/exit.txt"
exit "$exit_code"
```

El archivo `req-llm-main.txt` identifica el commit upstream que el canario
resolvió y `exagent-head.txt` el commit del checkout. Usa una copia limpia
para que ese SHA identifique las fuentes probadas. Si la resolución falla
antes de obtener el SHA upstream, el log y el código de salida conservan
el fallo de la ejecución.

## Cómo leer el resultado

Cada ejecución deja su evidencia en `.exagent-local/checks/<timestamp>-<pid>/`:
`runtime.txt`, `commit.txt`, `worktree.txt`, un log por fase y `exits.txt`.

- **Códigos:** 64 es uso o runtime incorrecto. 70 indica que Mix volvió con 0
  sin escribir su `.done` (VM interrumpida). Otro código de Mix se conserva.
- **Exclusiones.** Con `EXAGENT_OFFLINE=1` se excluyen `integration`, `postgres`,
  `docker`, `cluster_chaos` y `wall_clock: :opt_in`. Si falta `python3`, también
  se excluye `mcp_e2e`. Consulta el recuento de ExUnit en cada partición y
  contabiliza las exclusiones por separado.
- **Transporte OTLP aislado:** la prueba dispara el vencimiento después del
  acuse del receptor local. La evidencia incluye cierre del socket, del proceso
  lanzador y del grupo de la VM.
- **`package-match`:** su log enumera miembros añadidos, retirados o
  modificados (un archivo ignorado por Git en un directorio empaquetado cuenta).
  También informa de cambios en metadatos, miembros duplicados o
  checksums internos inválidos. El SHA-256 del TAR final queda en su recibo.
  `package-isolation.log` indica en `Evidence:` dónde quedaron sus proyectos.
- **Consumidores:** `summary.term` separa runtime del diagnóstico estricto;
  `graph.term` contiene el grafo y `phase-graph.term` su diagnóstico. Los avisos
  de TOML y gproc mantienen exit 1 estricto aunque los contratos
  pasen; ver [límites conocidos](known-limits.md). No se suprimen.

## Comandos base y focales

```bash
EXAGENT_OFFLINE=1 MIX_ENV=test mix compile --force --warnings-as-errors
EXAGENT_OFFLINE=1 MIX_ENV=test mix test --warnings-as-errors
mix format --check-formatted
git diff --check
# Harness finito (comandos, exits y logs) y revalidación de sus JSON:
EXAGENT_OFFLINE=1 MIX_ENV=test elixir test/support/testing_audit_harness_ci.exs harness <dir>
elixir -pa '_build/test/lib/jason/ebin' test/support/testing_audit_harness_validate.exs c0 <dir>/c0.json
```

Aplicar el prefijo de tooling de [entorno](environment.md) cuando corresponda.
El alias `mix check` reescribe el formato y no equivale a `bin/check`. Los pasos
del harness (C0, snippets, R3 con `-pa` sólo a OTel/telemetry, evals y load
`--smoke`) están en ese script. La carga completa (sin `--smoke`) sólo se mide
con un workload fijado antes.

## Perfil GenAI por OTLP

La prueba local usa el Collector oficial 0.162.0 y el receptor HTTP del repo.
Reutiliza el lanzador que comprueba el SHA-256 del binario y cierra el grupo
del proceso. El SDK exporta trazas y métricas por gRPC. El receptor verifica
los dos protobufs que el Collector reenvía por HTTP.
[Collector](../guides/recipes/otlp-collector-transport.md#prepare-the-collector)

```bash
mkdir -p .exagent-local/checks/gen-ai
EXAGENT_OFFLINE=1 MIX_ENV=test mix run --no-start \
  test/support/otlp_transport/gen_ai_profile_probe.exs \
  /path/to/otelcol .exagent-local/checks/gen-ai
```

El caso usa TestModel, ETS y destinos de loopback. Comprueba Flow, Fallback,
compactación, el veto de contenido y los histogramas tras el transporte.
El backend del proveedor y los destinos externos quedan fuera de esta prueba.

## Documentación

```bash
EXAGENT_OFFLINE=1 MIX_ENV=dev mix docs --warnings-as-errors --output <dir>
python3 test/support/documentation_site.py <dir>
```

El lector comprueba enlaces y anchors del HTML, del Markdown/`llms.txt` y del
EPUB. Al reorganizar páginas, comprobar también los enlaces Markdown locales,
`docs/README.md`, extras/grupos de ExDoc y los archivos de `mix.exs` contra el
TAR real. `EXAGENT_DOCS_SOURCE_REF=<rama>` cambia la referencia de los enlaces a
la fuente (por defecto `main`).

## Consumidores de bytes del paquete

```bash
EXAGENT_OFFLINE=1 mix hex.build --output <dir>/exagent.tar
elixir test/support/package_acceptance.exs --check-contents <dir>/exagent.tar
elixir test/support/package_acceptance_isolation.exs <dir>/exagent.tar
elixir test/support/package_acceptance.exs --tar <dir>/exagent.tar \
  --work-dir <directorio-nuevo> --mode all --seed 771506
```

`--work-dir` debe ser nuevo, con padres reales sin symlinks; `--checksum` fija
el SHA256 y `--lock` usa un lock de entrada. Se rechaza un exit 0 al que le
falte un caso del manifiesto o tenga skips/exclusiones.

En `summary.term`, cada consumidor registra `runtime_contracts` y los
diagnósticos por fase. Si los ocho casos pasan y aparece `stage: :phase_warnings`,
el runner conserva el exit 1. El log de la fase identifica la dependencia que
emitió los avisos. Para comprobar qué se ejecutó, cotejar `package-files.sha256`
desde la raíz del checkout o desde `vendor/exagent` del consumidor. El
`mix.lock` de cada consumidor registra la resolución, `graph.term` sus aristas
y `provenance.term` las rutas fuente y BEAM de los módulos de ExAgent.

## CI manual

`.github/workflows/ci.yml` sólo se lanza a mano (`gh workflow run ci.yml --ref
<rama>`) para cualificar compatibilidad o una release: suite en 1.18.4/OTP 28.0
y 1.20.0/OTP 29.0.5 (formato sólo en 1.20), harness en 1.20, un TAR con su
SHA256 y consumidores de esos bytes en ambos runtimes. No repite aceptación real
con proveedores, SQL, Langfuse u Opik. Publicar: ver [releasing](releasing.md).

## Aceptación real opt-in

**Proveedores (G3).** `test/support/live_qualification/` (su README detalla
perfiles y oráculos) no forma parte de `mix test` ni es un fallback para obtener
verde. Cualifica cada perfil de K7 contra su API: por defecto OpenAI directo con
`openai:gpt-6-luna` (`:openai_responses_v1`, 18 casos con los cuatro de fases);
Anthropic directo con
`anthropic:claude-haiku-5-5` (`:anthropic_messages_v1`, 12 casos sin native) es
opcional, y los perfiles de OpenRouter (`openai/gpt-4o-mini`, `openai/gpt-6-luna`
con 14 casos; `z-ai/glm-5.3-flash` y `deepseek/deepseek-v4.1-flash`, sólo
`text_sync`) siguen disponibles. Cada ola usa un directorio nuevo y fija modelo,
casos y presupuesto antes del primer request, con concurrencia 1 y retries 0.

Las claves van en el `.env` de la raíz (modo 0600, ignorado por Git):
`OPENAI_API_KEY`, `ANTHROPIC_API_KEY` y, si se usa, `OPENROUTER_API_KEY`. El
runner pasa al hijo sólo las del proveedor elegido (del entorno o de `--dotenv`),
nunca en argv ni logs, y las redacta de la salida.

```bash
python3 test/support/live_qualification/run.py \
  --live --dotenv .env --model openai:gpt-6-luna \
  --artifacts <directorio-nuevo> --max-admissions 40 --budget-usd 1.0
python3 test/support/live_qualification/run.py \
  --live --suite integration --providers openai,anthropic --dotenv .env
python3 test/support/live_qualification/run.py \
  --offline-check --model openai:gpt-6-luna --artifacts <directorio-nuevo>
```

Sin `--live` ni `--offline-check` sale 64 antes de leer claves. Máximo 80
admisiones y USD 5 por invocación; son reservas operativas, no factura. El
entry exige ReqLLM 1.32.0 exacto y comprueba sin IO el perfil y el modo
resueltos. Un directorio reutilizado se rechaza: no borrar un ledger para
repetir, ni cambiar oráculos o presupuesto tras un rojo. `--suite integration`
ejecuta `real_providers_test.exs` (`EXAGENT_LIVE_PROVIDERS`, por defecto
`openai,anthropic`; OpenRouter sólo si se lista), sin el ledger de la puerta;
sin clave, cada caso se salta. En modo offline, los cuatro casos de fases
de Responses envían JSON y SSE a loopback con una credencial sintética.
Los demás casos directos construyen el agente sin enviar peticiones.
El [README del runner](../../test/support/live_qualification/README.md#openai-responses-assistant-phases)
recoge la selección y el presupuesto de las fases. La falta de evidencia
de fase deja el gate pendiente.
`--reasoning-effort <nivel>` activa el reasoning en un perfil directo y exige
que al menos un caso de tools reenvíe reasoning reproducible (cifrado en
Responses, firmado en Anthropic) aceptado por el proveedor.

### Bedrock Converse con Claude (pendiente)

Primero ejecutar `EXAGENT_OFFLINE=1 MIX_ENV=test mix test test/exagent/req_llm_bedrock_test.exs`.
Con ReqLLM 1.31.0, verde significa que se reprodujeron la pérdida de evidencia
y el rechazo de ExAgent. Para reabrir el perfil, verificar que una versión
oficial conserva los dos IDs, el sobre y la propiedad de cada llamada y
replantear esas expectativas antes de incorporar Bedrock al runner G3.

Con autorización de gasto y un modelo habilitado en la cuenta, la siguiente
sonda de AWS CLI v2 y `jq` comprueba la ruta regional con dos solicitudes
SigV4 y un resultado sintético. Preparar `AWS_REGION`, `BEDROCK_MODEL_ID`,
`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` y, para credenciales temporales,
`AWS_SESSION_TOKEN`. Los fixtures usan `us-west-2` y
`anthropic.claude-3-haiku-20240307-v1:0`. Si la cuenta exige otro modelo o
un perfil de inferencia, registrar el ID efectivo como candidato distinto.

```bash
(
  set -eu
  export AWS_MAX_ATTEMPTS=1 AWS_PAGER=""
  messages='[{"role":"user","content":[{"text":"Call echo once and then report its result."}]}]'
  tools='{"tools":[{"toolSpec":{"name":"echo","description":"Synthetic echo","inputSchema":{"json":{"type":"object","properties":{"arguments":{"type":"object"}},"required":["arguments"],"additionalProperties":false}}}}]}'
  converse() {
    aws bedrock-runtime converse --region "$AWS_REGION" --model-id "$BEDROCK_MODEL_ID" \
      --messages "$1" --tool-config "$2" --inference-config '{"maxTokens":128}' --output json
  }
  first=$(converse "$messages" "$(jq -c '.toolChoice={tool:{name:"echo"}}' <<< "$tools")")
  call=$(jq -ce 'select(.stopReason=="tool_use") | [.output.message.content[].toolUse // empty]
    | select(length==1) | .[0] | select(.name=="echo" and .type==null and
      (.toolUseId|type=="string" and length>0) and (.input|keys==["arguments"]) and
      (.input.arguments|type=="object"))' <<< "$first")
  next=$(jq -cn --argjson m "$messages" --argjson r "$first" --argjson c "$call" \
    '$m+[$r.output.message,{role:"user",content:[{toolResult:{toolUseId:$c.toolUseId,content:[{text:"ok"}]}}]}]')
  converse "$next" "$tools" | jq -e 'select(.stopReason=="end_turn") | {stopReason,usage}'
)
```

La sonda acredita acceso y wire del servicio. Para aceptar el adaptador se
necesita además el mismo recorrido por ExAgent con uso cualificado y errores
tipados, y aprobación C7 reanudada en proceso nuevo: una ejecución de la tool
con idénticos región, ruta y modelo efectivo, cero ejecuciones al cambiar cada
campo por separado. La admisión de streaming exige el mismo oráculo sobre
ConverseStream, incluidos fragmentos truncados y bloques de servidor.
[Converse](https://docs.aws.amazon.com/bedrock/latest/APIReference/API_runtime_Converse.html) ·
[ConverseStream](https://docs.aws.amazon.com/bedrock/latest/APIReference/API_runtime_ConverseStream.html) ·
[Error de longitud de Bedrock](https://repost.aws/knowledge-center/bedrock-validation-exception-errors)

**MCP.** `test/support/mcp_sdk_interop/run.py --profile all` cruza el cliente con
el SDK oficial de Python 2.2.0 (stdio y cuatro perfiles HTTP, peers sintéticos en
localhost). `test/support/mcp_real_servers/run.py --run --python <python3>`
descarga dos servidores oficiales fijados (`server-everything` 2.2.1 de npm sin
scripts de instalación y con firmas verificadas, `mcp-server-time` 2026.11.4 de
PyPI sólo en wheels) y los ejecuta por stdio dentro de bubblewrap, sin red, sin
home, sin `/run` y con el entorno vacío. `--servers <dir>` reutiliza una
preparación sin red. Ninguno lee `.env` ni credenciales. Los dos READMEs listan
los oráculos.

**Chat AI SDK.** El arnés usa `DefaultChatTransport` y `AbstractChat` de
`ai@7.0.183` en Node 22 o superior. Verifica el procesamiento del stream
fragmentado, la validación del mensaje serializado, los estados de tool y
aprobación y el replay de la respuesta.
El gate offline `bin/check` ejecuta las regresiones Elixir. Ejecuta también
el cliente oficial con el arnés del checkout.

```bash
fixtures=$(mktemp -d)
EXAGENT_OFFLINE=1 EXAGENT_AI_SDK_FIXTURES_DIR="$fixtures" MIX_ENV=test \
  mix test test/exagent/chat_ai_sdk_test.exs --warnings-as-errors
npm ci --prefix test/support/chat_ai_sdk --ignore-scripts --no-audit --no-fund
node test/support/chat_ai_sdk/verify.mjs "$fixtures"
```

**PostgreSQL.** `test/support/postgres_acceptance/run.py` crea un cluster nativo
propio con socket privado y TCP desactivado; `--list` no arranca nada.
`--execute --project <checkout-aislado> --pg-bin <bin>` ejecuta las fases; su
README describe los modos acotados y los escenarios pendientes.

Las [sondas de carga](../guides/observability.md#performance-and-load-envelopes)
usan modelos sintéticos. La sonda ETS comprueba el inventario de snapshots y
ejecuciones. La de PostgreSQL instala el esquema unificado v2 en un esquema
temporal y cuenta recibos indexados tras cada tanda. Admite socket Unix y
loopback en un puerto dedicado. La comparación de cabeceras usa PostgreSQL
17 o posterior.

Para ExUnit, `EXAGENT_PG_HOST` admite el directorio absoluto de un socket Unix.
Usa una base desechable `exagent_test` en un clúster privado con el usuario
`postgres`. El comando siguiente requiere que `PGHOST` apunte al directorio
del socket y `PGPORT` al puerto de ese clúster. La selección excluye integraciones.

```bash
EXAGENT_OFFLINE=0 EXAGENT_PG_HOST="${PGHOST:?}" EXAGENT_PG_PORT="${PGPORT:?}" \
  MIX_ENV=test mix test --only postgres --exclude integration --warnings-as-errors
```

**Consumidor Phoenix.** Ver [E2E del consumidor](real-consumer-e2e.md).

## Cómo registrar un resultado

Guardar fecha, revisión o estado WIP, runtime, comandos y exits, semillas,
pases/fallos/exclusiones, límites y artefactos. Actualizar [estado](../status.md)
y el [roadmap](roadmap.md) sólo con la última aceptación significativa.
