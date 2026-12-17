# Roadmap de ExAgent

Tablero de ExAgent para el mantenimiento **`3.2.2`** sobre la versión
`3.2.1`, publicada el 2026-12-12. El parche se prepara en `main`.
Cada unidad es un objetivo funcional con un
criterio de cierre comprobable, y se ejecuta según
[el flujo de trabajo](execution-flow.md). Al cerrar una unidad, actualiza su
estado y su evidencia aquí, la sección afectada del
[diseño](../architecture/design.md) y el [changelog](../changelog.md).

El roadmap v2 (R0–R9, con sus recibos) está archivado en
[roadmap-v2](../archive/2026-v2-development/roadmap-v2.md). Las referencias
`A1`–`A7` apuntan a la [auditoría 3.0](../archive/2026-11-v3-audit/README.md)
(`01`–`07`, sección «Candidatos 3.0»), e `I:<informe>` a su investigación.

## Estado

- **3.2.2 preparada localmente en `main` (2026-12-17).** Mantenimiento sobre
  `3.2.1` que actualiza la pila de ejecución a **ReqLLM `1.33.0`**, **LLMDB
  `2026.12.2`** (catálogo CDB, retirando por completo `toml` y sus avisos de
  compilación), **Zoi `0.20.0`** y **Mint `1.12.1`** (6 CVEs HTTP/TLS de
  `1.12.0` + fix de `:cacerts`/macOS), adapta `ExAgent.Mix.Doctor` a la API
  pública `LLMDB.loaded_catalog_revision/0`, y eleva los mínimos de seguridad
  de `postgrex` (`~> 0.23.1`), `exagent_dashboard` (LiveView `>= 1.0.22` /
  `>= 1.1.36` / `>= 1.2.17`, Phoenix `1.8.19`) y `exagent_ash` (Ash
  `~> 3.42 and >= 3.42.1`). Los cinco locks pasan `mix hex.audit` limpios;
  solo queda bloqueada `gproc 1.3.0` por `grpcbox 0.18.0` (`only: :test`).
- **Verificación offline de 3.2.2.** `./bin/check --partitions 9 --integrations`
  en verde (21/21 gates, **5.081** casos del núcleo, **37** Dashboard, **10**
  Ash, **15** Kino, 4 Dialyzer limpios sin filtros obsoletos, ExDoc y enlaces
  sin errores, TAR de 575 archivos idéntico byte a byte), PostgreSQL 17.4
  (**457** core + **4** Dashboard), sondas `without_ecto`/`without_nx`/`without_crontab`,
  `release_workflow_test.py` (28/28) y consumidores limpios del TAR: en Elixir
  1.18.4 / OTP 28 pasan los 4 perfiles (`none`, `api`, `sdk`, `exporter`) con
  **0 avisos** (`exit 0`); en Elixir 1.20.0 / OTP 29 pasan `none`, `api` y
  `sdk` con **0 avisos** y `exporter` pasa 8/8 contratos con solo los 9 avisos
  upstream de `gproc 1.2.0`. Ver [cambios](../changelog.md) y
  [estado](../status.md#322-verification).

- **3.2.1 publicada en Hex (2026-12-12, `5fac079b`).** Mantenimiento sobre
  `3.2.0` centrado en seguridad de aprobaciones, recuperación de flujos
  interrumpidos, plazos/cancelaciones, streaming, presupuestos, memoria, MCP y
  actualización de 15 dependencias. Conserva intactas las API estables, los 205
  módulos públicos comparados contra el TAR de `3.2.0`, el formato de Store v1
  y los esquemas PostgreSQL de las migraciones 1 y 2. Los cinco locks pasan
  `mix hex.audit`; solo quedan bloqueadas `llm_db`, `zoi` (vía ReqLLM 1.32.0) y
  `gproc` (vía grpcbox 0.18.0).
- **Verificación offline de 3.2.1.** Tres pasadas consecutivas en verde de
  `./bin/check --partitions 9 --integrations` (5.081 casos del núcleo por
  pasada, más Dashboard, Ash y Kino, Dialyzer limpio en Elixir 1.18/1.19/1.20 y
  PostgreSQL 17.4/18.7), usando modelos simulados y servicios locales sin
  proveedores de pago. Los cuatro perfiles de consumidor del TAR pasan sus
  contratos funcionales; el control estricto de dependencias mantiene los
  [avisos upstream de TOML y gproc](known-limits.md#avisos-estrictos-de-dependencias).
  Ver [cambios](../changelog.md), [estado](../status.md#321-verification) y
  [verificación](verification.md). Los informes locales están en
  `.exagent-local/maintenance-321/`.

- **R1/R2 · Auditoría de compatibilidad y estabilidad 3.2.0 y correcciones (checkout 3.2.0).**
  La auditoría independiente R1 (`.exagent-local/coordination/w32-jido/R1-review.md`)
  comparó el checkout contra los TAR publicados de `3.0.0` y `3.1.0` (0
  eliminaciones públicas, DDL v1 idéntico bit a bit, actualización y
  reanudación C7 con datos reales 3.1 → 3.2 en PostgreSQL 18.7, 4 pasadas
  completas sin fallos intermitentes en Elixir 1.20/OTP 29 y 1.18.4/OTP 28,
  estrés 51×2 de coordinación offline y PG) y halló 1 *blocker*, 2 *important*
  y 2 *minor*. El dueño aplicó las correcciones en el repositorio sin segunda
  revisión independiente (según `execution-flow.md`):
  - *Blocker* (`ExAgent.Migration` / `Store.Postgres`): resolución determinista
    sin colisión (`exagent_actor_checkpoints` → `_2` / `_3`) cuando `:table` o
    `:memory_table` ya ocupa ese nombre, resuelta por el ledger en
    `current_schema()` tanto en instalación nueva como en actualización v1→v2,
    lectura/escritura de checkpoints y rollback v2→v1→v0, con regresiones PG en
    `test/exagent/migration_test.exs`. [Diseño §12](../architecture/design.md#2026-12-07--resolución-sin-colisión-de-la-tabla-de-checkpoints-de-actor-en-exagentmigration-v2-r1r2)
  - *Important* (documentación Mythos 5.1/5.2): aclarado en guías, changelog,
    contratos LLM y skills que en el catálogo fijado `llm_db` los IDs por
    cadena devuelven `{:unsupported, :tools}` antes de HTTP y requieren un
    catálogo con tools o un mapa `LLMDB.Model` inline (con ejemplo verificado).
  - *Important* (runner E2E offline de ChatApp): los 13 casos rojos son
    idénticos en `3.1.0` publicado y en `3.2.0` (0 regresiones de 3.2.0); no se
    toca la aplicación consumidora sin petición explícita.
  - *Minor*: guía de migración actualizada (`mix deps.update exagent req_llm`,
    pin `~> 3.1.0` y migración v2 generada en instalaciones nuevas) y
    `validated_options` añadidos a `ExAgent.Jobs.start_link/1` en
    `priv/api-stability.exs`.
  - Verificación en `.exagent-local/coordination/w32-jido/R2-logs/`:
    `mix format --check-formatted`, `mix compile --warnings-as-errors` (test y
    dev), pruebas afectadas (`188 passed`), pruebas PostgreSQL (`49 passed`,
    incluidas regresiones de colisión v1→v2 y recetas), `mix docs --warnings-as-errors`,
    `documentation_site.py` (`0` errores en 245 HTML / 244 MD / 243 EPUB),
    `documentation_probe.exs` (`53 passed`), ejemplo inline de Mythos y
    `./bin/check --partitions 9` en verde (`.exagent-local/checks/20261207T034132Z-3543605/`,
    9/9 particiones, 4.968/4.968 casos offline, 4 Dialyzer limpios sin filtros
    obsoletos, 573 ficheros en el TAR con SHA256
    `b1d43094f33825959ada02ddd7f5ec2e682c530bbc1335051a1c33765068a198`,
    coincidencia byte a byte y aislamiento PASS).
  - Cualificación live final sobre el checkout R2 con Anthropic (Haiku 5.5 y
    Sonnet 5.5, ReqLLM 1.32.0, coste acumulado ~US$3,45):
    - `g3-haiku-r2-01` (12/12, 15 admisiones), `coord32-r2-01` (7/7, 17 admisiones),
      `coordload32-r2-01` (**6/6 completo** con PostgreSQL 18.7, 141 admisiones,
      soak de 10 min con delta de procesos `[-1, 0]`, memoria máx. `+5,96 MB` y
      `0` tablas ETS nuevas), `erase30-r2-01`, `media-anthropic-r2-01` (PDF/TXT/PNG
      + C7 buffered/stream), `citations` (2/2), `integration` (12/12) y
      `evalk33-r2-02`: **100 % PASS**.
    - `r2-sonnet55-full-01` (9/9 PASS en Sonnet 5.5 live: texto sync/stream,
      tools + reasoning firmado, Ecto `:native` + `output_strict: true` en 1 turno
      sync/stream, JSON Schema cerrado `:tool` en 1 turno sync/stream, tools + Ecto
      estricto). Diagnóstico A/B (`r2-sonnet55-envelope-01`): con schemas abiertos
      (como Ecto en `:tool`), Sonnet 5.5 puede anidar `arguments` en el primer
      turno (5/6 vs 0/3 con `"additionalProperties" => false`), documentado en
      `docs/guides/models-and-limits.md`.
    - `stress32-r2-01`: **60/61 oráculos** (8/9 casos completos PASS, 193
      admisiones, US$0,235; en `large_context` 390.107 tokens recuperó 4/4 agujas
      en orden pero añadió prosa defensiva). Diagnóstico controlado
      `r2-large-context-01` (7 ensayos, US$3,16): en un corpus realista de
      **598.653 tokens**, Haiku 5.5 (2/2) y Sonnet 5.5 (1/1) devolvieron 4/4 con
      formato exacto; en el relleno repetitivo de `stress32`, Sonnet 5.5 dio 1/1
      exacto y Haiku 5.5 entró en respuesta defensiva (2/3 con prosa + 4/4, 1/3
      rehusando listarlas), confirmando cero bugs de transporte/retención.
  - Límites reales documentados: los demás proveedores (OpenAI, Gemini,
    OpenRouter, Azure, Bedrock) se apoyan en ReqLLM 1.32.0 stock + pruebas
    sintéticas/loopback sin recualificación live propia en 3.2.0.

- **F1 · Correcciones de V2 (checkout 3.2.0).** La FIFO distingue una
  negativa de arranque de una interrupción en vuelo y expone la cola por
  store. La receta Oban conserva el sucesor ante un disparo anticipado en
  PostgreSQL. La receta refine recupera el último borrador y D6 reduce el
  contexto del selector. L2 recoge la remedición de ambas recetas.
  Sin segunda revisión independiente. El informe y los recibos están en
  `.exagent-local/coordination/w32-jido/F1-report.md`.

- **Pruebas, generador y recetas de actores (W7, checkout 3.2.0).** Un actor
  generado pasa su prueba sin procesos. Un evento de reconciliación cubre la
  topología, y la prueba de inventario exige documentación y métrica para
  cada evento nuevo. Nueve recetas probadas incluyen dos inquilinos con
  subequipo y guardián tras un reinicio, y una FSM en tabla con checkpoint y
  `:recovered`. [Guía](../guides/recipes/coordination-actors.md)

- **Bus con memoria (W6, checkout 3.2.0).** Journal volátil acotado, aviso
  posterior a la anotación, política de publicación común y espera con plazo.
  La recuperación desde la señal 30 y la publicación de outbox tras una caída
  se ejercitan con PostgreSQL 18 local y Oban. [Guía](../guides/signals.md#read-recent-signals-and-resume-a-consumer)

- **Coordinación bajo carga con Haiku 5.5 (S2, checkout 3.2.0).** La suite
  `coordload32` pasó 38/38 oráculos reales y offline. Midió 16 peticiones
  simultáneas de 64 actores, 50 cancelaciones con retirada de sus tareas
  y conexiones, dos actores recuperados desde PostgreSQL 18.7 y tres
  reanudaciones de una composición de doce pasos. El relevo retirado
  identificó un evento perdido. En diez minutos la memoria de BEAM subió
  como máximo 6.763.912 bytes y quedaron cero tablas ETS nuevas. Hubo 141
  admisiones, 25 con uso desconocido. [Casos y reproducción](../../test/support/live_qualification/README.md#coordination-under-load-on-direct-anthropic-haiku-55)

- **Estrés del núcleo con Haiku 5.5 (S1, checkout 3.2.0).** La suite
  `stress32` comparó el agregado de uso con las 31 respuestas de un run de
  30 turnos de herramienta, restauró su historial en ETS y completó otros
  diez turnos. Las 100 extracciones tool y las cinco peticiones de caché
  cumplieron sus oráculos. En una entrada de 390.107 tokens el modelo devolvió
  las cuatro agujas en orden y añadió texto, por lo que el oráculo de formato
  exacto sigue rojo. El corte en vuelo de 20 streams verificó el cierre de
  las tareas HTTP y de los sockets del cliente y del relé. El balance es de
  60/61 oráculos reales y 61/61 offline. Los recibos por caso y el historial de las invocaciones
  están en `.exagent-local/coordination/w32-jido/S1-report.md`.
  [Suite y reproducción](../../test/support/live_qualification/README.md#agent-core-stress-on-direct-anthropic-haiku-55)

- **Coordinación 3.2.0 (checkout, integración INT2).** Sobre B1 y R1 se
  integraron el sobre de señal y el enrutador (S1), el calendario cron/TZ
  optativo (R5), el Bus local (S2), el reemplazo seguro de fuentes y los
  presupuestos del actor (R4 y R7) y las topologías de equipos (R2). Cada unidad
  tiene su sonda frente a Jido 2.4.0 o jido_signal 2.3.2 en
  `.exagent-local/coordination/w32-jido/`. La guía de coordinación cubre las seis
  superficies. La revisión independiente única (V1) encontró 19 hallazgos, que
  B2 corrigió sin segunda revisión. Las 18 reproducciones de V1 pasan, y las sondas
  frente a Jido conservan sus ventajas. `./bin/check --partitions 9` pasó en
  `.exagent-local/checks/20261205T180930Z-1296749/`: 9/9 particiones, 4.837
  pruebas y 521 exclusiones, Dialyzer sin avisos sin filtrar, ExDoc, 551 ficheros
  en el TAR (SHA256 `812338075b26199bb8525aa2af336de45ce63f53b87e48ef2a6f728e3b21d154`),
  coincidencia byte a byte con la instantánea y aislamiento del paquete.
  La cualificación L1 de coordinación con Anthropic Haiku 5.5 pasó siete casos
  y 41 oráculos en una ejecución con 17 admisiones. La reactivación desde ETS
  añadió cero peticiones. La petición cancelada quedó con uso desconocido.
  [Suite y reproducción](../../test/support/live_qualification/README.md#coordination-on-direct-anthropic-haiku-32).
  Los demás proveedores quedan sin cualificar en L1. La paridad en ChatApp
  (unidad P) sigue pendiente de autorización del dueño.

- **R1 · Raíces gestionadas (checkout 3.2.0).** Reinicio transitorio e intensidad
  por clave, activación con cliente adjunto, idle con reintento y checkpoint
  acotado al apagar. Las pruebas comparan 200 cierres idle, 800 lectores y el
  contador restaurado después de un error del almacén y de apagar el supervisor.
  La sonda D distingue la entrega tras recuperar el PID de la pérdida durante
  la carga. [Diseño y límites](../architecture/design.md#2026-12-05--raíces-gestionadas-y-reposo-por-inactividad-r1)

- **Preparación de `3.2.0` (correcciones B1 del HOLD A1 en el checkout).**
  `Coordination.Actors` y `Coordination.Actor` son candidatos optativos del
  paquete (`@version "3.1.0"` hasta preparación de release). Se cerraron las
  tres causas del HOLD anterior con vigilancia de trabajos ligada a la
  ejecución admitida (`Jobs.start_watched/7` interno, sin lecturas por ID tras
  expulsión FIFO ni replay en admisión incierta), encarnación lógica en
  `Ownership` y una compuerta `Ingress` FIFO acotada. A1 reprodujo pérdida
  al hibernar con una entrega encolada y al cerrar el emisor de un relé
  admitido. B1 conserva la reserva hasta el acuse o la salida del destino,
  entrega los relés dentro de plazo y comunica los descartes al emisor
  vivo. La recuperación de un job tras caída requiere que la clave esté
  activa al terminar. En caso contrario, se registra `:undelivered`.
  Verificación del TAR **anterior a B1** (SHA256
  `452b5bf061159817c44731975ea61b87f059da507b59ac817b1ac4ce6692e9ae`):
  `./bin/check --partitions 9` **19/19** (4.675 pruebas + 15 propiedades, 4
  Dialyzer 0 sin filtrar / 0 obsoletos, ExDoc limpio, 540 ficheros con TAR
  idéntico bit a bit y metadatos Hex fuera de `files` idénticos a `3.1.0`: 424
  de 426 ficheros `lib/` idénticos, 2 ampliados aditivamente —`jobs.ex` y
  `telemetry.ex`— y 4 nuevos bajo `lib/exagent/coordination/`).
  Las 22 regresiones de ese TAR pasaron en Elixir 1.20.0/OTP 29 y
  1.18.4/OTP 28 junto con `examples/event_supervisor.exs`. Las sondas
  `completion`, `hibernate` e `ingress` pasaron en 1.20.0 (`25 ms` para un
  plazo de `20 ms`). Dos consumidores con el mismo `mix.lock` ejecutaron
  `supervised_approval`, `continuation_job` y la reanudación C7 en
  PostgreSQL 17.4 entre dos VMs, con una sola ejecución del efecto.
  Los comandos históricos de consumidores y coexistencia omitieron `--run`
  para `coordination_workflows.exs`. El checkout B1 sí ejecutó el ejemplo
  con `--run` y verificó extracción, selección de especialista, aprobación
  y lectura del resultado completado.
  ChatApp pasa 55 pruebas offline, 25 (ExAgent) + 17 (Jido 2.4.0) en paridad y
  10 pruebas durables + recuperación Lifeline en PostgreSQL 17.4.
  Medición bajo el mismo estímulo (ExAgent TAR vs Jido 2.4.0 en lock aislado):
  (S1 ráfaga de 5 envíos con actor bloqueado) ExAgent rechaza 4 con `:busy`,
  acota el buzón a 1 y descarta el expirado (`0` aplicados) frente a Jido con 5
  `:ok`, buzón en `6` y `5` aplicados; (S2 llamada síncrona con plazo `30 ms`)
  ExAgent devuelve `{:error, :delivery_unconfirmed}` en `31 ms` sin aplicar
  tras reanudar (`0`) frente a Jido `{:exit, :timeout}` en `31 ms` con efecto
  aplicado tras reanudar (`1`); (S3 4 activaciones concurrentes con fallo de
  almacén) ExAgent hace `1` lectura compartida (`{:error, :storage_down}`)
  frente a Jido con `4` lecturas (`{:error, {:thaw_failed, :storage_down}}`);
  (S4 durante el guardado) el TAR anterior devolvió `:hibernating` y Jido
  devolvió el PID en cierre. A1 encontró que el TAR podía devolver ese PID
  después del guardado. En el checkout B1, una barrera tras retirar la
  encarnación verifica que activación e Ingress siguen viendo
  `:hibernating` hasta la salida. La sonda original devolvió el PID antiguo
  en 0 de 200 ensayos.
  Las 29 pruebas de `event_actors_test.exs` pasaron en diez semillas
  registradas. La suite offline pasó 4.682 pruebas y 15 propiedades
  (521 exclusiones). Dialyzer del núcleo pasó con los 30 avisos cubiertos
  por filtros vigentes y cero filtros obsoletos. La verificación de
  distribución y el nuevo TAR quedan para el cierre de la vertical.
  En el alcance de B1 quedaban fuera los Pods declarativos, los pools de
  workers precalentados, el auto-idle y el bus con middleware y journal/replay.
  R1 amplía el ciclo de vida.
  [Diseño §12](../architecture/design.md#2026-12-05--cierre-de-holds-en-coordinationactors-vigilancia-ligada-a-ejecución-encarnación-lógica-y-compuerta-acotada)

- **Piloto de coordinación durable por eventos (2026-12-05).** Receta y
  ejemplos ejecutables en el consumidor ChatApp (`exAgentTest/chat_app`).
  Diez pruebas con PostgreSQL 17.4, Oban y el modelo de prueba cubren
  reentregas concurrentes, rollback, recuperación de una tool C7 con estado
  de conciliación visible en el pedido, verificación de un envío confirmado
  por el transportista simulado, entregas simultáneas mientras una reserva
  sigue en curso y agrupación de avisos de cámaras con temporizadores
  persistidos. Después de reiniciar
  Repo y Oban, las colas activas entregan los efectos pendientes y devuelven
  al pedido el resultado del trabajo C7 aprobado. Una prueba adicional
  mata la BEAM tras el commit del transportista y recupera el mismo envío
  con Lifeline en una segunda VM. El transportista registra una reserva.
  ChatApp sobre ExAgent y Jido 2.4.0 ejecutan el mismo contrato de 17 escenarios
  de señales, supervisión lógica, sensores, temporizadores, particiones,
  activación por clave, hibernación y trabajo en segundo plano. Las regresiones propias
  de ChatApp cubren adopción con política de reinicio, sustitución de hijos,
  admisión durante hibernación, cron inválido y continuidad del actor
  durante un trabajo de modelo bloqueado. Jido usa un proyecto Mix aislado
  con su propio lock.
  [Receta](../guides/recipes/framework-integrations.md#coordinate-a-long-lived-entity-from-domain-events)

- **Publicación de `3.1.0` (2026-12-04).** Incluye F6–F14, el workflow semanal
  de mantenimiento y la retirada de `W-01a`. Los paquetes compañeros conservan
  su ciclo de publicación independiente.
  [Release](https://github.com/akorda-software/exagent/releases/tag/v3.1.0) ·
  [Hex](https://hex.pm/packages/exagent/3.1.0) · [HexDocs](https://hexdocs.pm/exagent/3.1.0/).

- **Revisión de dependencias para `3.1.0` (2026-12-04).** Los cinco locks pasan
  `mix hex.audit`. Se adoptan JSV 0.28.3 y Ecto/Ecto SQL 3.15.0 en los grafos
  correspondientes. La integración candidata Ash requiere 3.39.1 por las
  correcciones upstream y su lock resuelve yaml_elixir 2.13.0. ReqLLM stock
  1.31.0 y llm_db 2026.11.6 siguen siendo las últimas versiones disponibles.
  Elixir 1.18.4/OTP 28 pasa 92 pruebas focales. PostgreSQL 17.4 privado pasa
  439 pruebas y 4 propiedades del núcleo, más 4 pruebas de Dashboard.
  La suite offline en nueve particiones pasa 4.653 pruebas y 15 propiedades.
  Dialyzer pasa en los cuatro proyectos y el TAR coincide con el de la suite.
  El perfil `gen-live` pasa sus 62 comprobaciones con el lock de Phoenix
  actualizado.
  [Dependencias](dependencies.md) · [Cambios de validación](../changelog.md#maintenance).

- **Mantenimiento de dependencias (2026-11-30).** El núcleo delega las cotas de
  longitud a JSV. Las pruebas directas con JSV 0.28.1 y la inspección de ReqLLM
  1.31.0 justifican conservar W-01b y W-11. El workflow semanal audita los locks
  y prueba ReqLLM main sin llamadas a modelos. [Ledger y regresiones](dependencies.md#ledger-de-retirada-de-workarounds)

- **F14 — Decodificación restringida para tools de función (2026-11-30, implementado en `3.1.0`, candidato).**
  `strict_tools: true` comprueba el perfil y la proyección de todas las tools
  de función. El wire de Responses usa `strict: true` para cada una. Frame 3
  admite la política en la raíz y los delegados con sus huellas lógicas.
  Composition y Flow durables la rechazan. Verificación integral F11–F14
  (`.exagent-local/f11-f14-verify-report.md`): `bin/check --partitions 9` **19/19**
  (4.644 pruebas + 15 propiedades, 4 Dialyzer 0 sin filtrar / 0 obsoletos, 53/53
  `documentation_probe.exs`, TAR idéntico y manifiesto 100 % aditivo desde `v3.0.0`),
  PostgreSQL 17.4 **439 pruebas + 4 propiedades** del núcleo + **4 pruebas** de Dashboard,
  Kino 15/15, Dashboard 37/37 y `bin/check-livebook`. Revisión final independiente de
  Claude Fable 5.2 (`xhigh`, `.exagent-local/coordination/REVIEW-f11-f14-final-fable52.md`):
  **APTO CON AJUSTES** (0 P1, 3 P2, 6 P3); todos los ajustes de código, tests y guías se
  cerraron en `.exagent-local/f11-f14-polish-report.md` (617 pruebas + 3 propiedades focales,
  Dialyzer y ExDoc limpios, sin segunda revisión). Cualificación en vivo (2026-11-30,
  `.exagent-local/f11-f14-live-receipt-2026-11-30.md`): `openai:gpt-6-luna` aprobó
  `strict_tools: true` con dos llamadas paralelas `deftool` en un mismo turno (incluyendo
  opcional anulable `{"enum": [null]}`) en buffered y stream (`parallel_per_step=[2, 0]`,
  `nil` entregado al callback). Quedan pendientes Azure Responses y la salida nativa en
  Ollama y LM Studio.
  [Diseño](../architecture/design.md#2026-11-30--decodificación-restringida-para-tools-de-función-f14-310) · [Spec](specs/F11-F14-blocks-a-d.md)

- **F13 — Optimizador reflexivo acotado tipo GEPA (`ExAgent.Optimize`, 2026-11-30, implementado en `3.1.0`, candidato).**
  Añade `ExAgent.Optimize.reflect/3` y `ExAgent.Optimize.Result` sobre trazas
  capturadas vía hook privado de `Eval.run/3` (sin tocar `%Eval.Result{}` ni JSON v1),
  frontera de Pareto acotada con `:rand` funcional determinista, holdout opcional,
  edición en memoria de `:instructions` (una parte estática) y `{:tool, name}` propias
  (rechazando capabilities/skills/toolsets/MCP) y presupuesto `requests`/`cost_cents`
  con parada `:unknown_cost` (`unknown != 0`). Pasaron 320 pruebas focales offline y
  binding MCP (`.exagent-local/f13-report.md`).
  El ajuste final valida el tamaño del texto base y los nombres del holdout
  antes de evaluar y corrige la deduplicación de tools de skills que pasan por
  `Toolset` (`.exagent-local/f11-f14-polish-report.md`). Cualificación en vivo
  (2026-11-30, `.exagent-local/f11-f14-live-receipt-2026-11-30.md`): `openai:gpt-6-luna`
  alcanzó `:perfect_score` en 1 iteración mejorando el holdout de `0.0` (0/2) a `1.0` (2/2)
  con `diff` estructurado y contabilidad separada `target`/`reflection`.
  [Diseño](../architecture/design.md#2026-11-30--optimizador-reflexivo-acotado-tipo-gepa-exagentoptimize-f13-310) · [Spec](specs/F11-F14-blocks-a-d.md)

- **F12 — Subagentes declarativos, transcript acotado y profundidad volátil (2026-11-30, implementado en `3.1.0`, candidato).**
  Añade `:max_depth` relativo y volátil en `ExecutionScope` (sin tocar `%UsageLimits{}`),
  `history: :none | :transcript` compartiendo la vista acotada de `Handoff` (prompt
  íntegro garantizado, sin `ToolCall` huérfano ni razonamiento firmado) y
  `ExAgent.Coordination.subagent_tool/2` (1..32 especialistas con esquema cerrado
  compatible con strict y rechazo en admisión C7). Pasaron 278 pruebas focales offline
  (`.exagent-local/f12-report.md`).
  [Diseño](../architecture/design.md#2026-11-30--subagentes-declarativos-transcript-acotado-y-profundidad-volátil-f12-310) · [Spec](specs/F11-F14-blocks-a-d.md)

- **F11 — Override de salida por ejecución/turno, Kino v2.1 y Dashboard (2026-11-30, implementado en `3.1.0`, candidato).**
  Añade siete opciones candidatas de override de salida fuera de `@run_options` para
  `run/3`, `run!/3`, `run_stream/3`, `preview_request/3` y `Server` (`chat/3`,
  `send_message/3`, `regenerate/2`), con fallo cerrado en continuaciones y Servers de
  texto no guardados (`:output_override_unguarded`), `KinoExAgent.playground/2` con
  reparación en `:tool`, `output_strict` y modo `:stream` en `Task`, métricas
  `exagent.output.checks.*` en `Telemetry.metrics/0` y `cache_hit_ratio` pull-only en
  `exagent_dashboard`. Pasaron 497 pruebas + 3 propiedades del núcleo, 15 de Kino, 37
  de Dashboard y Dialyzer de Dashboard (`.exagent-local/f11-report.md`).
  `Server.regenerate/2` valida el override antes del fork en un origen vivo y
  descarta una rama sin uso si el destino rechaza el override (`.exagent-local/f11-f14-polish-report.md`).
  Cualificación en vivo (2026-11-30, `.exagent-local/f11-f14-live-receipt-2026-11-30.md`):
  `Server.chat/3` con override `:tool` en turno 1 seguido de turno 2 normal sin `final_result`
  aprobó en `openai:gpt-6-luna` y `anthropic:claude-haiku-5-5`.
  [Diseño](../architecture/design.md#2026-11-30--override-de-salida-por-ejecuciónturno-kino-v21-y-dashboard-f11-310) · [Spec](specs/F11-F14-blocks-a-d.md)

- **F10 — Medición de salida estructurada: Eval, caché, prefijo estable y `qualify` (2026-11-29, implementado en `3.1.0`, candidato).**
  Añade los evaluadores candidatos `Eval.output_checks/1`, `Eval.tool_sequence/2`
  (`:exact | :in_order | :any_order`) y `Eval.budget/1` (`unknown != 0`), la función
  pura `Message.Usage.cache_hit_ratio/1` (sin alterar `%Eval.Result{}` ni el JSON v1
  de `Eval.Report`), la aserción offline `ExAgent.Case.assert_stable_prefix/2..3` y
  la suite opt-in `mix exagent.qualify --suite structured_output | all` (matriz de
  5 esquemas con recibo `--json` y techo de consentimiento por perfil). Pasaron 360
  pruebas y 2 propiedades offline, incluyendo loopback HTTP de OpenAI Responses (56
  celdas aprobadas / 64 inaplicables, 57 peticiones reales) y texto (`--suite all`),
  con `priv/api-stability.exs` 100 % aditivo respecto a `v3.0.0`. Verificación integral
  F8–F10 (`.exagent-local/f8-f10-verify-report.md`): `bin/check --partitions 9` **19/19**
  (4.573 pruebas + 15 propiedades, 4 Dialyzer 0 sin filtrar, 49/49 `documentation_probe.exs`),
  PostgreSQL 17.4 **443/443**, Kino 12/12 y `bin/check-livebook`. Revisión final independiente
  de Claude Fable 5.2 (`xhigh`, `.exagent-local/coordination/REVIEW-f8-f10-final-fable52.md`):
  **APTO CON AJUSTES** (0 P1, 3 P2 y 10 P3); los 3 P2 y P3-1/2/3/6/7/8 se corrigieron tras la
  revisión con verificación focal + Dialyzer + ExDoc, sin segunda revisión independiente.
  Cualificación en vivo (`mix exagent.qualify --suite structured_output`, 2026-11-29): detectó y
  permitió corregir `allow_text_output: false` en uniones `:prompted` (`HTTP 400` por
  `tool_choice: "required"` en OpenAI Responses); tras el arreglo aprobaron al primer intento
  `openai:gpt-6-luna` **56/56** (18/18 strict, `:compact` −41,1 % bytes),
  `anthropic:claude-haiku-5-5` **46/46** (8/8 strict) y `google:gemini-3.5-flash-lite` **19/19**
  celdas sin `HTTP 429` (11 con 429 de cuota gratuita). Pendiente cualificación en vivo en OpenAI
  Chat y servidores locales.
  [Diseño](../architecture/design.md#2026-11-29--medición-de-salida-estructurada-evaluadores-eval-ratio-de-caché-prefijo-estable-y-suite-qualify-f10-310) · [Spec](specs/F8-F10-structured-output-complete.md)

- **F9 — Cierre de la reparación de salida (2026-11-29, implementado en `3.1.0`, candidato).**
  Las tools de salida admiten `output_repair: :lenient` tras R1.2, comprobando
  JSV y Ecto antes de alinear tipos y aliases. El historial y los spans
  conservan los argumentos originales. Frame 3 liga la política y rechaza
  el rollback incompatible antes de mutar Store. El escáner y las previews
  prompted comparten el filtro de un bloque `<think>` inicial. El escáner
  exige escapes de controles en claves, el Builder valida tipos de enum y
  la telemetría de checks lista los nombres fallidos y con error. Pasaron
  567 casos offline y 443 en PostgreSQL 17.4 privado. Responses buffered
  acredita el rechazo de duplicados que stock expone a R1.2. Evidencia en
  `.exagent-local/f9-report.md`.
  [Diseño](../architecture/design.md#2026-11-29--cierre-de-la-reparación-de-salida-f9-310) · [Spec](specs/F8-F10-structured-output-complete.md)

- **F8 — Decodificación restringida para la salida (2026-11-29, implementado en `3.1.0`, candidato).**
  `output_strict: true` activa la proyección interna de salida para OpenAI
  Responses (`:native` y `:tool`), Chat de OpenAI y Anthropic Messages
  (`:native`). La admisión comprueba el modo y el esquema en cada hoja de
  Fallback. Frame 3 enlaza la política en la raíz y en delegados. Frame 10 y
  11 la rechazan antes de reclamar un registro. Los canarios loopback
  verifican el wire de ReqLLM 1.31, y ETS y PostgreSQL privado ejercitan la
  pausa, el rollback y la reanudación. La selección final aprobó 445 casos
  offline y 14 casos en PostgreSQL 17.4. La pasada integrada de PostgreSQL
  aprobó 442 casos. La evidencia se recoge en `.exagent-local/f8-report.md`.
  [Diseño](../architecture/design.md#2026-11-29--decodificación-restringida-para-la-salida-f8-310) · [Spec](specs/F8-F10-structured-output-complete.md)

- **F7 — Salida estructurada BAML SOTA en Elixir (Bloques A–D, 2026-11-29, implementado en `3.1.0`, candidato).**
  Spec revisada previamente por Claude Opus 5.5 `high` ([F7](specs/F7-baml-sota-structured-output.md),
  `.exagent-local/coordination/REVIEW-f7-prereview-opus55.md`, dictámenes B1–B10) e implementada
  en dos oleadas por Codex `gpt-6.2-sol max` (`.exagent-local/f7-wave1-report.md`,
  `.exagent-local/f7-wave2-report.md`):
  - **Bloque A (Frame 3 + SAP consolidado + aliases):** Frame 3 (raíz y delegado) y `ExAgent.Catalog`
    admiten `:output_repair`, `:compact_output_schema`, `:prompted_union` y `:output_checks`
    ligando `"policy"` dentro de `output_descriptor` solo cuando no es por defecto (`Store.Format.@latest`
    permanece en `1`; defaults de 3.0.0 idénticos byte a byte; rollback simulado a 3.0.0 falla
    cerrado con `:continuation_output_changed` en ETS y PostgreSQL 17.4). `OutputRepair` añade
    `:unescaped_control_chars`, `:unescaped_quotes` (7 reglas estrictas con validación de puntero
    JSV), `:string_to_boolean` y `exagent_field_aliases/0` en Ecto/embebidos (incluidos campos
    opcionales; conflictos o remapeos inválidos caen a la vía estricta preservando monotonía).
    Composition y Flow (Frame 10/11) mantienen el rechazo.
  - **Bloque B (uniones `:prompted` + `output_checks`):** uniones de ≥2 esquemas estructurados en
    `:prompted` con envoltorio explícito `{"<rama>": {...}}` y selección O(1) en `Result.output_name`;
    checks blandos no bloqueantes `output_checks` ejecutados tras `guard_output` y antes de
    `Writer.output_resolution`/`finish`, veredictos en vivo en `Result.output_checks` y evento
    `[:exagent, :output, :checks]` sin contenido.
  - **Bloque C (`OutputSchema.Builder` + `output_stream`):** constructor puro e inmutable de mapas
    JSON Schema (`new/0`, `from_schema/1`, `put_field/4`, `drop_field/2`, `put_enum/3`,
    `add_enum_values/3`, `put_description/3`, `build/1`, `build!/1`) con JSV y techo de 64 KiB;
    streaming semántico `output_stream: [stream_text_fields: [...], not_null: [...]]` y borradores
    tolerantes en `:prompted` sin tocar contratos de `Event`/`Server`/`Chat`.
  - **Bloque D (Kino v2 + E2E + manifiesto + guías LLM):** `KinoExAgent.playground/2` (0.2.0) muestra
    `output_name`, `output_checks`, uniones `:prompted` y esquemas de `Builder`; recorrido E2E de
    aprobación+reanudación en ETS y PostgreSQL 17.4; manifiesto `priv/api-stability.exs` 100 %
    aditivo sobre `v3.0.0`.
  Verificación (`.exagent-local/f7-verify-report.md`): `EXAGENT_OFFLINE=1 bin/check --partitions 9`
  **19/19 etapas** (4.523 pruebas + 15 propiedades offline, 4 Dialyzer con 0 avisos sin filtrar,
  225 HTML / 224 MD con 0 errores, TAR 525 archivos idéntico), suite completa PostgreSQL 17.4
  **440/440** (436 pruebas + 4 propiedades), `kino_exagent` **12/12**, `bin/check-livebook` y
  `documentation_probe.exs`. Limitaciones conocidas: sin mediciones contra modelos locales reales
  ni proveedores de pago. Las previews no aplican `exagent_field_aliases/0`.
  F9 cerró la emisión prematura de borradores de un bloque `<think>` inicial.
  Revisión final independiente de
  Claude Opus 5.5 `high` (`.exagent-local/coordination/REVIEW-f7-final-opus55.md`): **APTO CON
  AJUSTES** (0 P1, 2 P2 y 8 P3); los 2 P2 y los P3-1/P3-2/P3-3/P3-4/P3-5/P3-8 se cerraron tras la
  revisión con verificación focal, sin segunda revisión independiente conforme a
  `execution-flow.md`. [Diseño](../architecture/design.md#2026-11-29--salida-estructurada-baml-sota-en-elixir-frame-3-vía-descriptor-sap-consolidado-aliases-uniones-prompted-checks-blandos-builder-y-streaming-semántico-f7-310)

- **F6 — Salida estructurada al estilo BAML (U1–U5, 2026-11-29, implementado en `3.1.0`, candidato).**
  Spec revisada previamente por Claude Opus 5.5 `high` ([F6](specs/F6-structured-output.md))
  e implementada por Codex `gpt-6.2-sol max`:
  - **U1 (`output_repair: :lenient`):** reparación léxica O(n) + conversiones alineadas con esquema
    solo en `:prompted`/`:native` con `finish_reason: :stop`, `Result.output_repair` y
    `[:exagent, :output, :repaired]`. Corpus sintético (74 casos): `:prompted` 11→50 aceptadas,
    `:native` 7→50, 24/24 prohibidos con error estricto idéntico y monotonía verificada con
    StreamData. Rechazado en Frame 3/10/11 y `Catalog` (ETS y PostgreSQL 17.4).
  - **U2 (`output_schema_format: :compact`):** renderizador compacto determinista en `:prompted`
    (`Small` 267→120 B, `InvoiceDraft` 1.174→600 B, `NestedOrder` 1.379→682 B) con rechazo en
    frontera ante construcciones no representables y rechazo en Frame 3/10/11 y `Catalog`.
  - **U3 (`exagent_field_descriptions/0`):** descripciones validadas en Ecto y embebidos; 9/9
    capturas HTTP loopback preservan `"description"` en OpenAI Responses/Chat, Anthropic Messages y
    Gemini (pendiente cualificación en vivo con proveedores reales).
  - **U4 (`ExAgent.preview_request/2..3` y `KinoExAgent.playground/2`):** vista previa sin IO
    compartiendo proyección con `Run.Loop`, widget lado a lado en `kino_exagent 0.2.0` con
    exportación `Eval.Case` y grabación `Fixture` (pasan 9 tests de Kino y `bin/check-livebook`).
  - **U5:** nota de diseño en la spec (no priorizada en 3.2).
  Limitaciones conocidas: sin mediciones contra modelos locales reales ni proveedores de pago;
  sin soporte duradero en Frame 3 en 3.1. Revisión final independiente de Claude Opus 5.5 `high`
  (`.exagent-local/coordination/REVIEW-f6-final-opus55.md`): **APTO PARA INTEGRAR** (0 P1; P2-1 y
  P3-1/P3-4/P3-8 cerrados tras la revisión sin segunda revisión independiente). [Diseño](../architecture/design.md#2026-11-29--salida-estructurada-al-estilo-baml-reparación-tolerante-esquema-compacto-descripciones-y-playground-f6-310)

- **Publicación oficial de `3.0.0` (G4 cerrado, 2026-11-29).** Publicada en
  [GitHub Release v3.0.0](https://github.com/akorda-software/exagent/releases/tag/v3.0.0),
  [Hex.pm](https://hex.pm/packages/exagent/3.0.0) y
  [HexDocs 3.0.0](https://hexdocs.pm/exagent/3.0.0/) desde `f1b8ba8f` vía
  [run 46252278105](https://github.com/akorda-software/exagent/actions/runs/46252278105)
  (success, 2m 53s). Tarball verificado en vivo: 518 ficheros, 11/11 skills,
  SHA-256 externo `129b852c38178783ec708f7ee54dcadb1b78b7c60413745c2a249422b6c23100`,
  inner `CHECKSUM` `e72ca48222d52a055788e9c489e18dc5f38fb2b2785a081a5365074f549673bf`.
  Ramas documental humana + LLM (`llms.txt` 34,8 KB, `llms-full.txt` 367,2 KB)
  servidas en HTTP 200 tras doble revisión independiente (Opus 5.5 + GPT-6.2-Sol)
  y `EXAGENT_OFFLINE=1 bin/check --partitions 9` en verde (4.455 tests offline,
  46/46 `documentation_probe.exs`, 0 fugas en `gitleaks`).

- **Cierre de la ventana 3.0 (ola 31, propuesta 1).** Clave de catálogo única,
  edición con el catálogo del Server, una forma de error para el input
  generado y páginas y eventos de presupuesto coherentes. Se retira la
  opción de velocidad reservada y el gate local comprueba avisos Hex y
  entradas sobrantes del lock. [Migración](../guides/migration.md#update-the-final-30-candidate-contracts)

- **Libro de gasto (ola 31, propuesta 5).** Saldo candidato en ETS y
  PostgreSQL, recibos paginados con atribución, eventos de liquidación y
  avisos reclamados una vez por ventana y umbral. Los instala la
  migración unificada 1. El panel de Usage conserva la cobertura.
  Con PostgreSQL privado y cinco ráfagas por tamaño, la mediana del p95
  reserva más liquidación pasó de 196,7 a 185,7 ms con 64 intentos y de
  699,0 a 700,6 ms con 256. Se verificaron saldo sin bloqueo, migración
  del esquema de desarrollo, atribución, paginación y avisos entre réplicas.
  [Migración](../guides/migration.md#read-the-spend-ledger)

- **Esperas temporizadas durables (ola 31, propuesta 9).** Frame3 conserva
  el plazo en la diferida. El reloj del Store y el CAS arbitran la señal
  temprana y el vencimiento. Recovery entrega la revisión lista y Oban
  conserva la entrega hasta el próximo plazo. Chat, AG-UI y el inventario
  exponen el plazo. [Migración](../guides/migration.md#schedule-durable-timer-deferrals)
- **Bifurcación y regeneración (ola 31, propuesta 4).** Las APIs candidatas
  copian el prefijo cerrado y reenvían el último prompt o una edición.
  ETS y PostgreSQL inline y segmentado preservan el historial de tools,
  empiezan un diario independiente y borran origen y ramas juntos.
  La prueba de contrato incluye carreras de creación y borrado y
  reutilización tras caducar la lápida. Haiku 5.5 y GPT-6 Luna aceptaron
  el prefijo tras retirar un bloque de razonamiento en cada modelo.
  Ocho peticiones en dos ejecuciones, 0,0003866 USD a tarifas publicadas.
  [Migración](../guides/migration.md#fork-and-regenerate-conversations)

- **Pausas de entrada en Chat (ola 30, propuesta 3).** Proyección por tipo,
  formulario plano revisado por guardrails y entrega por Oban. AG-UI 1.0.5
  ejercita el sobre, el interrupt y SSE en Node 26. Las pruebas cubren
  el enlace de respuestas a C7, el recorrido generado con PostgreSQL
  y la ronda volátil sobre un peer MCP local. La cualificación de modelo
  real sigue pendiente.
  [Migración](../guides/migration.md#expose-paused-input-at-the-chat-boundary)

- **Borrado e inventario por sujeto (ola 30, propuesta 5).** Recibo
  ordenado para agentes, Sessions y workflows, con referencias para
  borrado por el host en el proveedor y cobertura de Eval durable.
  El inventario lee las referencias conservadas por cada sujeto.
  La caducidad opcional se arma al confirmar la limpieza local.
  [Migración](../guides/migration.md#erase-a-conversation-by-subject)
- **QA de la ola 29a (ola 30, H1–H5).** MRTR aísla el cupo por principal y
  conserva el consumo único entre réplicas. OAuth exige S256 y la pausa
  MCP distingue entre respuestas de formulario y denegación local. Las
  huellas incluyen ajustes raíz y verifican candados previos. El encoder
  AG-UI genera un ID por intento. Regresiones sobre ETS, PostgreSQL privado,
  un peer MCP local y un Server C7.
  [Migración](../guides/migration.md#apply-the-wave-29-qa-fixes)
- **Elegibilidad Flex y canario Gemini (ola 30, propuesta 6).** LLMDB
  2026.11.6 alimenta la admisión de Flex. Una prueba de transporte comprueba
  la cascada de un 429 a Standard y el binding C7 común. Doctor muestra
  retiradas del catálogo y el fin de `fast` y `priority` para los modelos
  afectados en la UE. Contra ReqLLM main pasan el orden de resultados
  paralelos y el candidato vacío en `:object`. Con stock 1.31.0, Gemini
  invirtió los resultados fuera de orden y aceptó el turno después
  de cancelar las tools aunque stock los fusionó con el texto de usuario.
  El ensayo de Luna sirvió Flex y luego Standard ante un 429 local.
  [Migración](../guides/migration.md#check-flex-eligibility-and-eu-service-tiers)

- **Huella y candado de despliegue (ola 29, propuesta 1).** API candidata
  para derivar referencias de agentes y verificar las versiones protegidas
  con Mix, Doctor y el chat generado. El worker registra la versión
  ausente al vencer su plazo y permite reentregar la revisión aprobada.
  [Migración](../guides/migration.md#lock-durable-agent-definitions-before-deployment)

- **Permisos por argumento (ola 28, propuesta 5).** Admisión por globs de
  argumentos validados, última coincidencia y referencia de la regla
  que solicitó aprobación. El suelo versionado se conserva en C7.
  Casos offline de shell, SQL y HTTP, restauración de 2.3 y matriz de
  reanudación con dos nodos, ETS y PostgreSQL privado.
  [Migración](../guides/migration.md#adopt-argument-based-permission-rules)

- **Comparadores de permisos (ola 30, propuesta 8).** API candidata para
  prefijos de argv, orígenes HTTP(S) y directorios. C7 restaura la política v3
  en agente, Composition y Flow sobre ETS y PostgreSQL. Las ediciones del
  agente respetan la regla original. Propiedades de entradas adversarias y
  doce llamadas de modelo cualificadas con shell y HTTP sintéticos.
  [Migración](../guides/migration.md#use-structured-permission-comparators)

- **Borrado por sujeto y diagnóstico de leases (ola 28, propuesta 8 y QA H2).**
  La API candidata confirma una lápida, drena el dueño y emite un recibo por
  almacén. La incertidumbre C7 se conserva para conciliación. ETS y
  PostgreSQL inline y segmentado ejercitan la limpieza y el rechazo de
  escrituras tardías. Oban cancela entregas retiradas. Recovery avanza
  después de una proyección huérfana y Doctor identifica su clave.
  [Migración](../guides/migration.md#erase-a-conversation-by-subject)
- **Doctor y sobre de contenido (ola 28, propuestas 9 y 10).** Doctor
  presenta la versión, fecha, antigüedad y redirecciones conocidas de
  proveedor. La receta del canario conserva los SHAs probados. §8
  inventaría el control que SQL necesita para un códec del host en 3.x.
  El códec queda en diseño. [Verificación](verification.md#canario-de-reqllm-main)
- **Catálogo y censo de versiones (ola 28, propuesta 2).** Resume,
  Recovery, Jobs, workflows y administración resuelven bindings exactos.
  Con PostgreSQL privado, el chat generado reanuda una aprobación tras
  cambiar sus tools y adopta el historial cerrado mediante un recibo autorizado.
  Las cabeceras cuentan referencias por estado en ETS y PostgreSQL. Doctor
  informa de bindings ausentes y cabeceras sin clasificar. Queda pendiente
  la adopción en consumidores desplegados.
  [Migración](../guides/migration.md#deploy-versioned-definitions-and-recovery-policies)

- **Matriz C7 y propiedades del reductor (ola 26, riesgo 2).**
  La admisión de agente, delegado, Composition y Flow comparte
  disponibilidad y códigos. Un test coteja la tabla publicada. Las
  propiedades ejercitan acuses, leases, recuperación y referencias con
  ETS y una muestra sobre PostgreSQL privado inline y segmentado.
  [Matriz](../guides/support.md#persistent-execution-by-frame)
- **QA de la ola 25 e integración (ola 26).** C7 revisa respuestas
  conciliadas antes de entregar la salida. ETS y PostgreSQL inline y
  segmentado comparten el rechazo de fence sustituido. Chat y AI SDK 7
  exponen fallos públicos y permiten deduplicar narración. Las regresiones
  cubren unidades y límites, protección del baseline, saldo heredado
  del clasificador y finalización de WAV buffered. La matriz offline
  y el cliente oficial de AI SDK ejercitan los contratos.
  [Migración](../guides/migration.md#apply-the-wave-25-qa-fixes)

- **Clasificadores de decisión (ola 26, propuesta 7).** La API candidata
  usa ReqLLM stock y Nx Serving opcional. Un guard vivo consume una
  admisión y su uso entra en el árbol. Eval conserva el uso de evaluación.
  Flow recibe una etiqueta confirmada. C7 registra los intentos a través de
  la tool y conserva los efectos inciertos. Evidencia offline con OpenAI y
  Gemini en loopback, ETS y PostgreSQL privado. Pendiente G3 de proveedor.
  [Guía](../guides/models-and-limits.md#classify-with-a-decision-model)
- **Programas de tools y umbral de heap (ola 26, propuesta 12).**
  `Tool.CodeMode` encadena funciones JSON ofrecidas en sync y stream.
  Cada paso conserva la admisión y el cómputo ordinarios. C7 rechaza el
  programa a la entrada. El umbral opcional `Tool.max_heap_bytes` cubre
  las tareas ordinarias y durables. Tests de permisos, plazos y resultados
  retenidos, con matriz de acuses en ETS y PostgreSQL privado.
  La ola 36 conserva la capacidad candidata y documenta la ruta durable
  mediante llamadas ordinarias y conciliación.
  [Guía](../guides/tools-and-output.md#chain-tools-in-a-program)

- **Estabilidad de la API (ola 25, punto 2).** §3, la guía de soporte y
  los moduledocs distinguen estable, candidata e interna. ExDoc agrupa las
  dos superficies públicas mediante los metadatos del módulo. Una prueba
  recorre los módulos compilados y verifica su etiqueta. El mapa usa los
  ensayos de adopción, la evidencia de backends y G3. La promoción exige
  ambos recibos para el mismo contrato. Composition, Flow, Sandbox y
  Eval.Online.Durable quedan en nivel candidato con evidencia parcial.
  [Política](../guides/support.md#api-stability)

- **QA de la ola 24 (ola 25).** La admisión de tools en workflows mide
  la reserva JSON del diario y explica su cota. Los dueños C7 adoptan el
  cierre confirmado por un operador. Eval separa el informe incluso
  durante el arranque. La suite de Store comprueba la CAS de Session y
  Jobs comparte la verificación de Doctor. Las etiquetas de modelo
  tienen la misma cota. Pasaron 82 casos con PostgreSQL privado, incluidas
  cancelaciones vivas en ETS, PostgreSQL inline y segmentado.
  [Migración](../guides/migration.md#handle-durable-workflow-tool-batches-and-cancellation)
- **Reductor de chat y transportes de UI (ola 25, propuesta 5).**
  Las API candidatas `ExAgent.Chat` y `Chat.Reader` sustentan el chat generado. Respuesta y
  narración se recuperan con el cursor del dueño y el mismo guard de
  salida. SSE reproduce páginas retenidas y vincula admisión y cancelación
  con los recibos del Server. AI SDK 7 tiene un encoder de UI Message
  Stream v1. Pruebas por particiones, Plug local y gen-live con y sin auth
  sobre PostgreSQL privado. [Migración](../guides/migration.md#adopt-the-shared-chat-view)
- **Recuperación C7 (auditoría de la ola 25, puntos 1–4).** Retry de modelo
  con preflight posterior a la autorización, referencia v1 común, códec
  completo por hoja de Fallback y horizonte público del lease. ETS y
  PostgreSQL 17.4 privado inline y segmentado cubren las regresiones.
  La entrega durable verifica la recuperación de Jobs con Oban.
  [Migración](../guides/migration.md#migrate-continuation-recovery-calls)

- **Recuperación supervisada (ola 26, propuesta 3).**
  Worker optativo por ámbito con reloj del Store, política versionada y
  comandos C7 autorizados. El drenaje local espera el turno activo y
  confirma la cancelación de la cola. Pruebas con ETS y PostgreSQL privado
  inline y segmentado. La reanudación queda a cargo del host.
  [Migración](../guides/migration.md#adopt-supervised-continuation-recovery)

- **Contabilidad de uso (ola 25, puntos 5–7).** La petición lógica, el
  intento, el run, Jobs y Event v2 comparten cobertura. C7 proyecta las
  admisiones y el uso del frame al confirmar una cancelación con el dueño
  original o restaurado. El límite por ejecución se aplica también en
  el núcleo y al reanudar. Pruebas offline de ausencia, ceros, subtotales
  y límites guardados. La carrera con finish y la restauración se cubren
  con ETS y PostgreSQL inline y segmentado.
  [Migración](../guides/migration.md#read-qualified-usage-and-tighten-run-limits)
- **Contrato de efecto de tools (ola 25, punto 1).**
  Frames 3, 10 y 11 guardan clase y clave desde el primer despacho.
  Un operador autoriza otro intento de lectura o la conciliación de una
  escritura por su clave. Los bindings históricos conservan semántica de
  escritura. MCP importa la pista de lectura y Sandbox clasifica sus consultas.
  La matriz focal pasa 184 pruebas con ETS y PostgreSQL 17.4 privado,
  inline y segmentado. Cubre la interrupción del dueño y el acuse repetido.
  [Migración](../guides/migration.md#declare-tool-effects-and-recover-by-key)

- **Guardrail de stream (ola 25, propuesta 4).** `:stream` revisa ventanas
  de respuesta y narración acotadas por bytes y plazo. Un veto cancela la
  petición y C7 confirma el fallo con uso cualificado. El borrador revisado
  se conserva en el owner para lectores activos y remounts. Pruebas con
  ReqLLM sobre loopback, cassettes, OTel, reanudación en ETS y PostgreSQL
  privado e integración LiveView. Con 50 muestras de TestModel por grupo,
  la mediana hasta el primer delta pasó de 38 a 55 µs al llenar la ventana
  por bytes y a 50,47 ms con plazo de 50 ms y proveedor detenido.
  [Migración](../guides/migration.md#enable-reviewed-stream-drafts)

- **Suite de contrato para Stores propios (ola 24, punto 8).**
  `ExAgent.Store.ContractCase` verifica snapshots, namespaces, borrado,
  colisiones CAS y cabeceras con cursor según el descriptor.
  ETS, PostgreSQL 17.4 privado y el Store mínimo sin CAS pasan los casos.
  El doble con CAS anunciado falla al aceptar una revisión obsoleta y dos
  candidatos concurrentes. C7 se cualifica en los adaptadores integrados.
  [Guía](../guides/durability-and-approvals.md#test-a-custom-store)
- **Correcciones de QA de la ola 23.** El cancel y finish de C7 conservan
  el desenlace confirmado. La reconciliación externa libera el turno, el
  parcial cuenta las admisiones y el lease tolera rechazos transitorios
  confirmados. Un dueño restaurado lista y cancela su turno por ID.
  Las peticiones nuevas reciben el error de bloqueo antes de su admisión.
  El chat muestra el bloqueo en cada vista y MCP stdio
  responde a peticiones malformadas. Regresiones en ETS, PostgreSQL 17.4
  inline y segmentado y chats auth y no-auth.
  [Migración](../guides/migration.md#cancel-an-agent-turn-with-a-lost-model-response)
- **Fases de OpenAI Responses (ola 24, punto 3).** El loop distingue
  narración de respuesta en JSON y SSE de ReqLLM stock. C7 reanuda
  desde la fase guardada en ETS y PostgreSQL 17.4 privado. Cassette
  v4 y LiveView generado cubren el replay y los borradores de
  respuesta. Las anotaciones sin atribución y las
  fases tardías tienen límites documentados. Cuatro casos G3 pasan en
  loopback y registran la falta de evidencia si el proveedor omite la fase.
  Pendiente la cualificación con `openai:gpt-6-luna` real.
  [Migración](../guides/migration.md#consume-assistant-narration-separately)
- **Acuses de tools y plazas por lote (ola 24, puntos 2 y 5).** Un veto
  de tool conserva estado y uso con `content_withheld`. La sonda cubre
  progreso, Event, Runtime, cassette y OTel con contenido. ETS y PostgreSQL
  17.4 privado conservan la evidencia C7. `:max_concurrent_tools` acota
  cada grupo con un pico igual en dos y ocho schedulers. El deadline
  frena la admisión tardía y C7 registra el intent al abrir la plaza.
  [Acuses](../guides/migration.md#read-withheld-tool-returns) ·
  [Plazas](../guides/migration.md#limit-parallel-tool-calls)

- **Cancelación de modelo y reintento de Flow (ola 23, adopción 1 y 3).**
  Server cierra turnos con incertidumbre solo de modelo y conserva la
  historia aceptada. Flow reintenta una rama con aceptación expresa y
  conserva trabajo confirmado y coste desconocido. Cobertura de la
  carrera del outcome y del reintento en ETS y PostgreSQL 17.4 privado
  inline y segmentado. [Cancelación](../guides/migration.md#cancel-an-agent-turn-with-a-lost-model-response) ·
  [Reintento](../guides/migration.md#retry-a-lost-flow-branch-request)

- **Renovación del claim C7 (ola 23, adopción P1.2).** El writer de
  agente, Flow, Composition o Jobs mantiene un claim vivo sin alargar
  el plazo del run. ETS y PostgreSQL inline y segmentado cubren el
  horizonte renovado, la valla y la recuperación sin repetir intents.
  PostgreSQL 17.4 local escribe 132 B de JSON y 229–240 B de WAL
  por latido en la sonda secuencial. El diario queda intacto.
  [Migración](../guides/migration.md#use-independent-continuation-deadlines)
- **Reloj del Store para C7 (ola 24, punto 4).** El CAS concede y renueva
  con duración relativa. El writer cuenta la vigencia desde el envío con
  su reloj monotónico. Las pruebas desplazan la hora del Store en ambos
  sentidos con ETS y PostgreSQL 17.4 privado inline y segmentado.
  También verifican topes UTC, acuses tardíos y comandos históricos.
  [Migración](../guides/migration.md#use-independent-continuation-deadlines)
- **Carga de latidos C7 (ola 25, carga 4).** PostgreSQL pasa de siete a
  cuatro sentencias por latido caliente. Con 500 escritores y pool de 32,
  el p95 caliente pasó de 64,6 a 52,3 ms en inline y de 52,7 a 41,2 ms en
  segmentado. El primer latido se reparte según el claim y la cadencia
  posterior es de media ventana. PostgreSQL 17.4 privado verificó la
  visibilidad tras el lock, la caducidad y el rechazo confirmado.
  [Mediciones](../guides/observability.md#continuation-lease-renewals)
- **Carga de Flow y reanudación C7 (ola 26, carga 1 y 5).** El frame
  proyecta cada hoja desde una sola validación del ledger. El CAS
  reutiliza la validación del diario bloqueado. Con 32 ramas, el primer
  llenado bajó de 40,1 a 9,7 s en ETS. En 1.000 reanudaciones inline, el
  p95 bajó de 418 a 380 ms con siete UPDATE por turno. Las pruebas
  comprueban la capacidad exacta de cierre, los acuses y los formatos
  publicados. [Mediciones](../guides/observability.md#continuation-transition-load)
- **Carga de cuota y escritores C7 (ola 22, puntos 1 y 2).** La admisión
  SQL combina ocupación e inserción tras el lock. En cuatro pools y un
  bucket el p95 de adquisición pasó de 360,1 a 301,1 ms. La compactación
  antes de esperar al efecto bajó la mediana de 962 a 88,75 MB en 1.000
  escritores. PostgreSQL 17.4 privado verificó visibilidad, caducidad,
  liquidación y los límites certificados. Pico de 31 esperas en ambos
  builds. [Cuota](../guides/models-and-limits.md#offline-limiter-measurements)
  · [Memoria C7](../guides/observability.md#optional-segmented-store)
- **Recibos y cancelación C7 (ola 22, carga 3–4).** SQL 5 y ETS
  indexan los recibos con watermark y TTL bajo el mismo CAS. Los diarios
  v1/v2 siguen restaurando. La cancelación reutiliza el historial validado.
  PostgreSQL 17.4 privado mide 398 B de JSON por cancelación con 1 o 128
  recibos y verifica el upgrade con Doctor.
  [Migración](../guides/migration.md#postgresql-turn-admission-receipts) ·
  [Medición C7](../guides/durability-and-approvals.md#add-a-conversation-checkpoint)
- **Identidad de cassettes (ola 21, punto 6).** V3 liga cada petición a
  la ruta declarada y a un ordinal por huella. Las raíces independientes
  admiten una etiqueta. V1 y v2 reproducen huellas únicas y Eval rechaza
  ambigüedad. Pruebas con terminación invertida en Flow y streams raíz,
  ruta de Composition y reanudación de una rama.
  [Migración](../guides/migration.md#use-stable-cassette-paths)
- **Autoridad de la precarga (ola 21, punto 4).** Las notas editables se
  proyectan como datos si se habilita la precarga. La guía de sistema usa
  un ámbito del operador y una tool de solo lectura. TestModel verifica
  roles, presupuesto, compactación, fixtures y traspasos. ETS y PostgreSQL
  privado verifican la política C7 v1 y la restauración con aprobación.
  [Migración](../guides/migration.md#preload-memory-at-user-authority)
- **Correcciones de QA (ola 20).** El CAS de cancelación de un turno
  reanudado conserva la historia aceptada y los efectos del diario. Un
  suministro que cierra la cancelación emite su terminal. La admisión y
  Doctor detectan el esquema de cuota parcial y la migración repone
  `usage_quality`. Los Jobs con preparación sin certificar registran el
  rechazo acotado y conservan el claim. Regresiones en ETS y PostgreSQL
  17.4 privado, incluidas restauración y ejecución de Oban.
  [Migración](../guides/migration.md#cancel-turns-by-receipt-and-bound-cold-activation)

- **Operación y validación (ola 20, puntos 3, 6 y 8).** La admisión de cuota
  y el reset informan de una ausencia confirmada del esquema SQL 1. Doctor
  comprueba su Repo bajo petición. Los controles OTP comparten el plazo
  de espera. El manager y la fixture validan sus argumentos antes de
  abrir recursos. Evidencia de no despacho, pérdida de acuse y C7 sin
  intent en ETS y PostgreSQL 17.4 privado.
  [Migración](../guides/migration.md#handle-process-and-mcp-acknowledgements)
- **Recuperación de modelos en workflows (ola 20, puntos 1 y 6).** Flow y
  Composition pueden reconciliar la respuesta de una hoja tras recuperar
  el claim. El cierre con incertidumbre solo de modelo conserva los pasos
  confirmados hasta la poda. Las pruebas matan al dueño durante la petición
  y comprueban ETS y PostgreSQL privado inline y segmentado.
  [Migración](../guides/migration.md#recover-or-close-a-lost-workflow-model-request)

- **Veto de salida en Flow (ola 19, punto 1).** Una cadena pura versionada
  puede vetar la salida estructurada de una petición confirmada. El CAS
  cierra la rama drenada y conserva el error para `:collect`. `:fail_fast`
  frena la admisión desde el veto. Reinicio probado en ETS y PostgreSQL
  privado inline y segmentado. [Migración](../guides/migration.md#certify-flow-output-vetoes)
- **Replay exacto de streams (ola 19, punto 7).** Cassette v2 optativa
  con eventos normalizados, límites y política de contenido. El lector
  conserva v1 y C7 exige el terminal. Regresiones de previews estrictas,
  aprobación y reanudación en ETS y PostgreSQL, y chat generado.
  [Migración](../guides/migration.md#replay-exact-stream-sequences)
- **Enlaces de traza C7 (ola 19, punto 6).** El host puede guardar los IDs
  del span en el CAS de pausa. La reanudación tiene su propio padre y un
  enlace al span pausado. Las pruebas cubren agente, stream, Server,
  Composition y Flow con SDK local, OTLP controlado y PostgreSQL privado.
  [Migración](../guides/migration.md#link-paused-and-resumed-traces)

- **Guardrails en destinos C7 (ola 18).** El CAS de traspaso liga
  el destino a su política y a la decisión sobre la vista de entrada.
  Las pruebas ejercen los certificados por fase, la reanudación tras
  perder el acuse, la deriva de política y las filas aceptadas.
  `Continuation.get/2` permite elegir la configuración con las referencias.
  Evidencia con ETS, PostgreSQL inline y segmentado y registros 2.3.0.
  [Migración](../guides/migration.md#version-guardrail-policies-for-c7)
- **Diagnóstico SQL 4 y referencia pública Store (ola 18, puntos 7 y 11).**
  C7 distingue la columna o índice pendiente de un diario sin proyección.
  Doctor y el verificador muestran el ámbito e ID lógico de esa fila.
  Server y el panel exponen la acción de recuperación. HexDocs y las reglas
  de uso documentan los codecs, la lectura C7 y el ACK. La evidencia cubre
  PostgreSQL privado, restauración ETS, panel y sondas de documentación.
  [Migración](../guides/migration.md#postgresql-continuation-run-headers)

- **Correcciones de QA (ola 17).** C7 raíz confirma el final validado.
  ETS lista cabeceras con el escritor ocupado. La admisión valida Base64
  sin decodificar. MCP espera evidencia de subida antes de informar
  incertidumbre. El vencimiento OTLP y el arbitraje de Server se
  sincronizan por señales. Las regresiones cubren las dos revisiones MCP,
  las filas C7 legadas y el límite exacto de Gemini.

- **Guardrails C7 (ola 16, punto 4).** Frame3 liga la política al intent y al
  retorno, conserva el acuse del efecto y certifica la salida en `finish`.
  Un veto conserva las filas anteriores del chat. Las pruebas cubren
  ediciones, recuperación, traspaso, compatibilidad 2.x y PostgreSQL privado.
  [Migración](../guides/migration.md#version-guardrail-policies-for-c7)

- **Historial aceptado de chat (ola 16, punto 2).** El snapshot v4
  guarda filas aceptadas acotadas. C7 confirma la proyección en
  `finish` y recupera el mismo comando tras perder el acuse. La vista
  sigue ocultando candidatos sin evidencia. Las pruebas cubren retención,
  traspaso, restauración 2.3.0, PostgreSQL segmentado y LiveView generado.
  [Migración](../guides/migration.md#phoenix-chat-and-job-integrations)

- **Segundo ensayo de migración 2.3 a 3.0 (ola 16).** La guía ordena
  las comprobaciones antes del corte y muestra los patrones de adopción.
  `Server.receipt/2` distingue la ausencia de un recibo local. PostgreSQL
  17.4 privado verifica el reinicio con snapshot y con C7, Doctor con ambos
  descriptores y el job de 2.3 restaurado. El job conserva su worker, sus
  argumentos y su run. La entrega duplicada conserva la revisión y el
  conteo de efectos. La sonda ejecuta los bloques de admisión y reanudación.
  [Migración](../guides/migration.md#rehearse-before-cutover)
- **Cabeceras C7 (ola 16, punto 3).** ETS y PostgreSQL confirman la cabecera
  con la revisión del diario. El listado y el dashboard conservan el
  cursor y acotan la lectura de datos a las cabeceras de la página.
  SQL 4, backfill y Doctor cubren los registros inline y segmentados.
  Las pruebas verifican restauración 2.3.0, revisión, replay y rollback.
  La página de 16 baja de 2,25 MB a 2,6 kB en PostgreSQL privado.
  [Medición de bytes y p95](../guides/durability-and-approvals.md#find-work-across-runs)
  [Migración](../guides/migration.md#postgresql-continuation-run-headers)

- **Correcciones de QA (ola 15).** El texto de Eval pide opt-in de
  contenido. El chat guarda y recupera la clave en la pestaña antes de
  admitir otro turno. El reenvío con clave respeta el presupuesto de
  entrada. Flow sincroniza los claims antes de emitir su lease y observa
  el fin de la rama drenada. Los Repos de prueba heredan la conexión
  configurada. Evidencia en `eval_test.exs`, `server_admission_test.exs`,
  las dos suites de Flow, PostgreSQL privado y `gen-live`.
- **Quinto ensayo de adopción (ola 15).** Las guías siguen `call_ref` y
  el recibo de admisión. Eval une el span con el terminal de Server.
  Los ejemplos comprueban las unidades de Jobs, los montajes y el arranque
  de Docker, el sobre MCP, los terminales de TestModel y el resumen de CI.
  Evidencia en la sonda de documentación y en tests con PostgreSQL privado,
  Docker local y el cliente MCP. Se mantienen los contratos de Jobs y Sandbox.

- **Identidad de invocación (ola 14, punto 1).** `call_ref` liga run,
  petición al modelo y llamada. Los eventos, el dashboard y la
  observabilidad comparten la referencia. C7 reconstruye las referencias
  desde el diario. Sin vínculo de petición, lee la referencia heredada.
  Las pruebas cubren ID de proveedor repetido, revisión, traspasos, Eval y
  restauración 2.3.0.
  [Migración](../guides/migration.md#correlate-tool-invocations)
- **Contratos de Eval y Sandbox (ola 14, puntos 7, 9–11).** Eval admite el
  terminal nativo de Session y la cancelación de cola con ID reservado.
  La entrega OTLP y el resultado comparten ID y versión de proyección.
  Los informes de mapa y la CLI requieren opt-in de contenido. Sandbox
  usa milinúcleos y errores etiquetados con huella C7 estable.
  Regresiones en `eval_online_test.exs`, `eval_online_durable_test.exs`,
  `eval_fixture_test.exs` y `sandbox_test.exs`. Cualificado con un
  Collector real el 2026-11-26 (ver la entrada de esa fecha).
- **Lecturas C7 y descriptores v3 (ola 14, puntos 3 y 5).** Las páginas usan
  keywords y cursores ligados a Store, namespace y consulta. El cuerpo
  requiere diagnóstico explícito. PostgreSQL aplica el límite dentro del
  ámbito. Server, Session y Jobs validan el descriptor en su configuración.
  Las pruebas de Store cubren cursores y SQL privado. Las pruebas de Jobs
  comprueban el diagnóstico en lecturas y tools de operación.
- **Resultado estructurado MCP y descubrimiento público (ola 14, puntos 4 y 12).**
  El cliente importa el esquema de objeto y valida el mapa correlacionado.
  Las regresiones offline cubren ambos transportes, los acuses y las
  huellas C7 anteriores con esquema ausente o nulo. ExDoc y las reglas de
  uso enlazan las APIs públicas.
  [Migración](../guides/migration.md#consume-mcp-structured-results)
- **Admisión y demanda (ola 14, puntos 2 y 6).** `chat` espera el resultado.
  `send_message` y `steer` devuelven un recibo uniforme. Los 256 recibos
  vigentes cubren chat y avisos. Las nuevas claves de chat duran 15 minutos
  por defecto. `server_admission_test.exs` comprueba 65 turnos con sus avisos
  y el reintento de un `chat` histórico. `server_demand_test.exs` comprueba
  lectura expirada, acuse repetido y recuperación por página. `gen-live`
  comprueba recuperación de lectura sin actividad nueva. El buffer sigue
  siendo volátil. [Migración](../guides/migration.md#recover-a-turn-admission)

- **Cuarto ensayo de adopción (ola 13).** El Store identifica un descriptor
  inline ante un cuerpo segmentado. El procedimiento comprueba escritura
  y lectura por réplica. MCP muestra el nombre y la causa al rechazar
  esquemas y rutas inválidas. La sonda compila el montaje de la guía con
  Plug 1.20.4. Eval exige `:ok` y la receta verifica HTTP 200 y 503 por
  loopback. PostgreSQL 17.4 verifica el descriptor y el acuse durable sin
  reenvío. Las guías aclaran cursores expirados, recompilación con Oban,
  retención de IDs de Sandbox y guardas de destinos. El Collector real
  quedó cualificado el 2026-11-26. [Migración](../guides/migration.md#upgrade-from-2x-to-30)

- **Traspaso persistido (ola 13).** Frame3 confirma catálogo, destino,
  argumentos y evidencia del lote en el mismo CAS. Siguen el mismo run
  la aprobación en Server y Jobs, el ledger y las imágenes autorizadas.
  `continuation_handoff_test.exs` verifica pérdida de dueño y acuse,
  reconciliación explícita y rechazo de catálogos cambiados.
  `postgres_segments_test.exs` cubre Jobs en PostgreSQL 17.4 segmentado.
  `handoff_test.exs` cubre los dos hallazgos de QA. Los workflows y el
  chat persistido de Session conservan su rechazo.
- **Ejecución aislada (ola 13, punto 5).** `Sandbox` genera tools aprobables
  y devuelve una referencia por ámbito. C7, Jobs y el adaptador comparten
  ID. `sandbox_test.exs` prueba la conciliación sin repetir. El gate
  `:docker` verifica Docker 29.8.2 local, cgroup v2, red cerrada, límites,
  capturas y eliminación de contenedores. El ejemplo se ejecuta con memoria
  y Docker. Las fixtures stock cubren Responses, Messages y Gemini 3+.
  La retención local es volátil y Docker comparte el kernel del host.
  [Guía](../guides/tools-and-output.md#run-code-in-an-isolated-sandbox)

- **Evaluación muestreada (ola 12, punto 8).** `Eval.Online` admite
  terminales confirmados de run, Server, Session y C7. La cola limita
  admisión y deduplica por ámbito, run y versión. Exporta telemetría y
  un LogRecord OTLP correlacionado. `eval_online_test.exs` comprueba
  saturación, privacidad, juez, acuses y HTTP por loopback.
  En PostgreSQL 17.4, `eval_online_durable_test.exs` verifica la migración
  de admisiones previas y una reserva de exportación por ID aun tras
  reinicios, dos colas o un fallo del callback. Una interrupción puede
  dejar el envío incompleto. Cualificado con un Collector real el 2026-11-26.
- **Traspaso solicitado por el modelo (ola 12, punto 7).** El catálogo
  declara destinos y el especialista responde dentro del mismo run volátil.
  `handoff_test.exs` comprueba cierre de lote, permisos, plazo, ledger,
  imágenes, contexto firmado por HTTP local, stream, Server y Session.
  `examples/model_handoff.exs` ejecuta una transferencia sin proveedor real.
  La persistencia del traspaso entró en la ola 13.
- **Segmentos PostgreSQL (ola 12, punto 6).** El DDL v3 y `segments: true`
  activan escrituras incrementales para C7, Jobs y snapshots de Server y
  Session. En 42.000 transiciones con PostgreSQL 17.4, el tamaño físico pasó
  de 1.341 a 418 MB y el WAL de 1.501 a 587 MB. El p95 de la tercera ola fue
  43,6 y 46,5 ms. Las pruebas con PostgreSQL verifican lectura 2.x, ledger
  cualificado, CAS concurrente, poda por ámbito y Jobs con acuse perdido.
  Las regresiones de QA verifican rechazo de tipos v3 incompatibles y
  sucesores con NUL escapado bajo bloqueo en ambos layouts.
  [Mediciones y límites](../guides/observability.md#optional-segmented-store).

- **Entrega por demanda en el chat (ola 12, punto 2).** El Server coalesce
  avisos por lector y lee por cursor con límite de eventos y bytes. Con
  4.096 deltas y ocho eventos retenidos, el buzón detenido pasó de 4.101
  mensajes a uno. `server_demand_test.exs` y `gen-live` comprueban el
  borrador raíz, el final visible y la recuperación de un aviso de Jobs con
  su recibo. La entrega cubre el buffer volátil y la historia autorizada.
- **Migración 2.3 a 3.0 (ola 11).** El ensayo anterior pasó 9/9 con
  la aplicación migrada y restauró registros publicados. La guía cubre el
  autorizador C7, los contadores de fin de run, la lectura SQL antes y
  después del DDL y la resolución de stdio. Las cabeceras indican que
  esperan un mapa cuando reciben otro tipo. Evidencia en la sonda de
  documentación, `store/headers_test.exs` con PostgreSQL 17.4 privado y
  `mcp/client_e2e_test.exs` con un servidor local.
- **Revisión de citas y salida estructurada (ola 11).** Corregidos los seis
  hallazgos. `structured_output_projection_test.exs` comprueba encoders por embed
  y límites de terminal e historial. `citation_test.exs` cubre redacción,
  terminales incompletos con uso y vía de salida. Las fixtures HTTP y SSE de
  `req_llm_citations_test.exs` cubren referencias sin rango cuando Responses
  pierde la procedencia. Restauraciones 2.x y R1.2 verificados offline.
  **Ola 18.** Preparados seis casos opt-in en `real_providers_test.exs`.
  El runner `--suite citations` selecciona HTTP y SSE de Responses, Gemini
  y Messages. La compilación, las exclusiones y la selección pasan offline.
  La sonda por loopback cubre procedencia, proyección, exportación y C7.
  La ejecución real queda pendiente del titular.
  [Comando y coste](../../test/support/live_qualification/README.md#document-citations)
- **Ensayo OTP y CLI (ola 11).** Eval requiere opt-in para guardar extractos
  y razones. El constructor de respuestas identifica el campo de uso inválido.
  La guía aclara la retención de adjuntos, el compromiso de fallback por uso y
  el terminal raíz. Las sondas ejecutan citas verificadas, Plan con delegación
  multimodal, atribución de rutas y agotamiento de pasos. La prueba de CLI
  usa Ctrl-C en un PTY real y un plazo de lote. Evidencia offline en
  `documentation_probe.exs`, `cancellable_batch_signal_test.py`,
  `eval_fixture_test.exs`, `custom_usage_contract_test.exs` y
  `fallback_model_test.exs`. La suite del 2026-11-25 pasó 3.018 pruebas
  offline con 115 exclusiones.
- **Citas de documentos (ola 10, punto 8).** Implementadas las citas tipadas
  de la respuesta y la proyección del resultado aceptado. Las fixtures en
  `req_llm_citations_test.exs` comprueban Responses y Gemini en HTTP y SSE,
  y documentan la pérdida de citas de Anthropic Messages en ReqLLM stock
  1.31. `citation_test.exs` verifica límites, transformaciones, exportación
  sin contenido, snapshots y aprobación C7 con imagen y efecto confirmado.
  Pendientes la retención upstream de Anthropic y la cualificación real.
- **Carga y memoria en PostgreSQL (ola 10).** La página sin ámbito salta el
  prefijo reservado, la poda de resultados busca las víctimas por clave primaria
  y las notas de Memory poseen sus binarios. En PostgreSQL 17.4, la página de
  50 cabeceras entre 40.065 filas pasó de 19.917 a 23 bloques, la poda con
  1.065 resultados de 73 a 43, y una nota de 128 bytes de 98.476 a 128 bytes
  referenciados. Se midieron 1.000 Conversations, 42.000 transiciones C7,
  admisión con reintento, avisos Oban y poda. El tamaño físico de C7 incluye
  las versiones de fila pendientes de reclamación. Las lápidas de Jobs retienen
  una clave por ID para mantener el cierre tras un retroceso de reloj.
  [Medidas y reproducción](../guides/observability.md#postgresql-load-measurements).
- **Ensayo Phoenix multiempresa (ola 10).** Doctor resuelve el Repo compilado
  en frío y comprueba la proyección v2 en el Repo activo. Los Jobs identifican
  la tabla C7 ausente. Las guías cubren inventario del host, restauración de
  destinos desalojados, límites ETF, montaje MCP y métricas por intento. Las
  regresiones de Doctor, Jobs y cabeceras se verificaron con PostgreSQL 17.4
  privado. El listado de chats C7 y la reactivación quedan en el host.

- **Ensayo de adopción (ola 9).** Corregidos el diagnóstico del códec y el
  terminal JSON de salida Ecto. Guías y skills cubren admisión, reanudación,
  Jobs por ámbito y memoria. Evidencia en `server_history_page_test.exs`,
  `event_test.exs`, `continuation_server_test.exs` y el harness con
  `documentation_probe.exs` y `examples/supervised_approval.exs`. El ejemplo
  reactiva el dueño con ETS y TestModel locales.
- **Correcciones de la revisión de la ola 8 (ola 9).** El cierre del stream
  ordena la salida de ReqLLM antes de matar al productor. La vista proyecta
  toda salida estructurada aceptada, respeta la política del snapshot y
  publica el valor al confirmar un guardado pendiente. El chat generado
  refresca tras la cancelación raíz. PostgreSQL borra el cuerpo validado sin
  publicarlo en Ecto. En PostgreSQL 17.4, `EXPLAIN (ANALYZE, BUFFERS)` sobre
  12.000 claves reservadas redujo de 2.794 a 6 los bloques compartidos de
  una página vacía sin ámbito. El guion con uso desconocido conserva el
  timeout sin parcial. Evidencia en las regresiones de Server, ReqLLM, Store,
  Models.Test y Memory, el arnés `gen-live` y las restauraciones publicadas.
  Las caídas internas de ReqLLM tienen sus propias rutas de diagnóstico.

- **Guiones de streaming (ola 8, punto 7).** Implementado `Models.Test.stream/2`.
  Evidencia en `test_model_stream_test.exs`, `steering_test.exs`, el LiveView
  generado y `examples/stream_failure.exs`. Los timeouts son simulados.
- **Avisos de Jobs (olas 8–9).** Aviso tipado del host y consulta del resultado por ámbito, tanto en memoria como con Oban. El chat distingue la actividad. Evidencia en `jobs_test.exs`, `durable_jobs_test.exs` con PostgreSQL, `continuation_server_test.exs`, fixtures 2.x y la prueba generada de LiveView. Los perfiles offline de Anthropic, Gemini, OpenAI Responses y OpenRouter comprueban la restauración JSON y el rol en la petición stock. La entrega incierta requiere reconciliación del host.
- **Admisión idempotente (olas 8–9).** Implementadas la clave de cliente con caducidad,
  la huella de entrada y la consulta del run reservado en Server, Conversations
  y avisos Jobs. El alta limita la caducidad, una consulta vencida confirma la
  poda y la marca de reloj, y los eventos de cola muestran el run reservado.
  `server_admission_test.exs` verifica la admisión en ETS por identificador de
  tabla y en PostgreSQL 17.4 privado, incluida la concurrencia y el reinicio.
  El arnés `gen-live` comprueba la consulta del recibo tras remontar desde la
  URL con un nuevo Server. Un recibo sin ejecución
  C7 tras caída del dueño exige conciliación.
- **Listado de conversaciones por metadatos (ola 8).** Implementado en Store, Scope,
  ETS supervisado y PostgreSQL. La migración SQL v2 proyecta filas anteriores
  sin alterar sus cuerpos. `store/headers_test.exs` cubre aislamiento, cursor,
  errores, CAS y migración en PostgreSQL 17.4. Con ocho historiales con imágenes,
  dos cabeceras transfirieron 201 bytes de campos SQL frente a 2.811.064 del
  inventario íntegro. La coherencia entre páginas sigue la visibilidad de cada lectura.
- **Revisión de la API pública (ola 8).** Corregidos los diez hallazgos de
  exportación, inventario, historial, lecturas SQL, Eval y generadores.
  `public_values_test.exs` y `store_test.exs` comprueban la retención en
  las tres salidas privadas. `durable_jobs_test.exs` cubre los bloqueos
  independientes del recibo y C7 en PostgreSQL. Compatibilidad publicada
  cubierta por `published_continuation_restore_test.exs`.

- **Rendimiento bajo carga (ola 7).** Pila constante entre pasos, liberación del
  modelo privado al cerrar la petición y progreso bajo demanda. Cuatro regresiones
  en `run_load_test.exs` y siete escenarios en `test/support/load_probe.exs`.
  Los totales del ledger y las listas cronológicas aún requieren recorridos
  repetidos. [Medidas offline y límites](../guides/observability.md#offline-load-measurements).
- **Rendimiento bajo carga (olas 7–8).** Pila constante, progreso bajo demanda
  y totales incrementales por ancestro. `incremental_totals_test.exs` contrasta
  los precios con el fold histórico y seis fixtures C7. Los precios sensibles
  al orden y las exportaciones aún recorren operaciones. La lista cronológica
  pública también requiere materializar su prefijo.
  `run_retention_lifecycle_test.exs` acota los bytes del hook rechazado, de
  los recibos y de los hijos cerrados, incluido el uso parcial tras muerte.
  Sonda `load_probe.exs long`, 50/200/800 pasos, medianas de tres pares
  alternados sobre el mismo host compartido: antes 896/971/1017 µs y
  28,0k/27,7k/27,4k reducciones por paso, después 869/859/838 µs y
  28,3k/28,2k/27,7k. En ambas versiones, 105 palabras de pila y
  1790/7190/28790 bytes de binarios referenciados por el ledger en el paso final.
  [Medidas offline y límites](../guides/observability.md#offline-load-measurements).
- **Inventario de snapshots e instancias ETS (ola 7).** Implementados el listado
  etiquetado por ámbito y los propietarios ETS con nombre e ID de hijo por instancia.
  `store_test.exs`, `store_repo_contract_test.exs` y `runtime_namespace_test.exs`
  cubren corrupción, ausencia, fallos de lectura y supervisión. Las siete pruebas
  de `store/postgres_test.exs` pasaron sobre PostgreSQL 17.4 local, incluidos
  aplicación del filtro y fallo de tabla ausente. Restauración de 2.x en
  `published_continuation_restore_test.exs`.
- **Valores públicos (ola 7).** Implementadas las invariantes de ModelSettings, Message y Server.Snapshot, las causas cerradas del lector de historial y las conversiones de mapas Eval. Event y Runtime.info proyectan el uso cualificado y descartan extensiones de payload en los campos anidados. Evidencia offline en `public_values_test.exs`, `event_stream_contract_test.exs` y `published_continuation_restore_test.exs`.
- **Acuses de procesos y MCP (ola 7).** Implementados en Server, Conversations y MCP.Client. Las pruebas offline distinguen PID/nombre ausente, montaje suspendido y pérdida de acuse tras despacho, con llamada directa, tool y C7. La plantilla informa al visor y conserva el envío deshabilitado. Verificación de HTTP por loopback y restauración 2.x. La reconciliación remota requiere evidencia del host.
- **Revisión de Jobs durables y deferral (ola 7).** Corregidos los nueve
  hallazgos reproducidos en PostgreSQL 17.4 privado y MCP offline. Las pruebas
  de Jobs cubren rollback, reinicio y cambio de Repo, unicidad, telemetría,
  plazo C7, rechazo del Server y validación del resolver. La poda conserva
  el ID frente a retrocesos del reloj. El host conserva y protege esas marcas.
- **Revisión de imágenes, replay y Bedrock (ola 7).** Corregidos el preflight y
  el despacho directo de grupos mixtos, la sustitución de funciones de salida,
  la retención MCP y la comprobación MIME por firma. Evidencia offline en
  `fallback_capabilities_test.exs`, `strict_tool_fixture_test.exs`,
  `mcp/client_test.exs` y `tool_image_result_test.exs`. El rechazo C7 conserva
  la revisión aprobada. La cualificación ante proveedores reales sigue pendiente.

- **Lecturas y chat, revisión de ola 6 (puntos 3–6).** Corregidos respaldo de
  binarios, borrador de raíz, plazo remoto y proyección Ecto. Evidencia en
  `server_history_page_test.exs`, `conversations_cluster_test.exs`, la prueba
  de dos lectores del chat generado y la VM sin Ecto. Los hosts deben aplicar
  el filtro de linaje a las vistas que ya generaron.

- **Tools en Bedrock Converse (ola 6).** Evaluación offline cerrada con rechazo
  del perfil en ReqLLM 1.31.0. `req_llm_bedrock_test.exs` verifica SigV4, ida
  y vuelta individual con Claude 3 Haiku, pérdida de sobre, identidad y
  autoridad, rechazo previo al efecto y C7, errores HTTP y uso cualificado.
  Pendientes corrección upstream, reevaluación offline y cualificación real.
- **Exportación de eventos y constructores estrictos (ola 6).** Implementadas la selección explícita de metadata y la validación de claves antes de construir. Evidencia offline en `event_test.exs`, `configuration_boundary_test.exs`, `skills_test.exs` y `published_continuation_restore_test.exs`. Corresponde al host elegir qué valores completos se pueden exportar.
- **Tools que requieren deferral (ola 6).** Implementada la admisión previa al
  despacho en agentes, Server, hijos, MCP y hojas de Composition/Flow. Las
  pruebas de deferral y de workflow contrastan efectos y estado persistido. En
  la integración Jobs/Oban aplicar el flag cuando el callback que encola
  devuelve `{:defer, meta}` y necesita que el host aporte el resultado.
  `Jobs.background/2` rechaza al construir una tool con `requires_deferral`,
  porque su job corre fuera de cualquier bandeja de continuación
  (`jobs_test.exs`).
- **Imágenes en resultados de tools (ola 6).** Retorno tipado, límite previo y capacidad por perfil, MCP y restauración probados offline. `req_llm_profiles_test.exs` y `req_llm_gemini_test.exs` inspeccionan el cuerpo HTTP del segundo turno en tres modos. `tool_image_result_test.exs` y `tool_result_restore_test.exs` cubren guardrails, proyecciones y no-replay de Frame3/10/11. Pendientes los endpoints reales y la cualificación independiente de nuevos perfiles.
- **Trabajos durables con Oban (ola 6).** Implementados agente y tool versionados,
  presupuesto independiente, deduplicación, consulta, notificación y caducidad.
  `durable_jobs_test.exs` cubre PostgreSQL y Oban manual con fallos de entrega,
  recuperación C7 y reinicio del supervisor. La autenticación del operador y
  la planificación de poda quedan en el host.
- **Lecturas y chat Phoenix (ola 6).** Contrato etiquetado, páginas con revisión,
  proyección de salida aceptada y carga bajo demanda. Evidencia offline en
  `server_history_page_test.exs`, HTML de ambos estados del guardrail en el
  host Phoenix generado y `history_remount_probe.exs` con ocho lectores.
  El histórico durable de valores finales aceptados queda en el host.
- **Revisión del runtime vivo (ola 6).** Frame3 conserva el claim al rechazar admisión. Frame10/11 ligan la causa al nodo, intento y propietario. La opción de overflow se comprueba en la admisión durable. Los tests offline de contexto, continuación y Flow verifican uso de Gemini/Fallback, diagnóstico de stream, steering y cierre de paso. Pendiente la cualificación de overflow ante proveedores reales.
- **Revisión de JSON Schema y Plan (ola 6).** Corregidos los siete hallazgos en validación completa/parcial, presupuesto de salida, cualificación Responses y preflight o aprobación de Frame10/11. Evidencia offline en `json_schema_output_test.exs`, `output_preview_test.exs`, `prompted_output_test.exs`, `workspace_and_plan_test.exs`, `req_llm_profiles_test.exs` y fixtures 2.x. La cualificación de endpoints reales sigue pendiente.
- **Revisión de MCP, Eval, ResultStore y doctor (ola 6).** Corregidos diez hallazgos,
  incluida la carrera de revisores reproducida con una barrera tras el commit de pausa.
  Evidencia en `server_exchange_test.exs`, `server_plug_test.exs`, `eval_scenario_test.exs`,
  `tool_result_postgres_test.exs` y `exagent_doctor_test.exs`. Verificación por loopback,
  Store ETS y PostgreSQL local. Los perfiles reales siguen pendientes de cualificación.

- **Ventana de contexto del proveedor (ola 5).** Error tipado y recuperación
  opcional de un solo reintento en runs vivos. Fixtures offline de OpenAI,
  Anthropic, Gemini y OpenRouter y pruebas de cuota, contabilidad, guardrails y
  streaming en `context_overflow_test.exs`. Frame3/10/11 rechazan la opción
  antes del despacho. Pendiente la cualificación con proveedores reales.

- **Resultados de tools en PostgreSQL (ola 5).** Implementados el adaptador por ámbito, la migración optativa y el mantenimiento por lotes. `tool_result_postgres_test.exs` y `tool_result_restore_test.exs` ejercitan cuotas concurrentes y recuperación Frame3/10/11 con PostgreSQL 17.4 local. La instalación del Repo, el barrido de caducados y la política de backups corresponden al host.
- **Conversaciones de evaluación (ola 5).** Implementados turnos guionizados,
  límite previo a IO y revisión/reanudación C7 por intento. Evidencia offline
  en `eval_scenario_test.exs` y `examples/conversation_eval.exs` con ETS,
  contador externo, judge, replay, pass^k e informe JSON. La simulación del
  usuario por modelo y los perfiles reales quedan fuera de esta evidencia.

- **Plan en Composition y Flow (ola 5).** Implementada la proyección por nodo en Frame10/11. `workspace_and_plan_test.exs` cubre dos pausas, edición y borrado, evidencia alterada y no-replay. `published_continuation_restore_test.exs` cubre lectores 2.x. La compactación activa sigue fuera del contrato estructural.
- **Correcciones en vivo (ola 5).** Implementadas para Server, run, stream y
  delegación volátil. `steering_test.exs` verifica orden de tools y acuses,
  cierre concurrente, límites, guardrails, compactación, Plan y aislamiento
  del hijo. C7 rechaza el buzón efímero antes de acceder al Store.
- **Cierre de ramas antes del IO (ola 5).** Implementado el rechazo certificado de admisión en Composition y Flow y la liberación del claim intacto en Frame3. Evidencia offline en `flow_runtime_test.exs`, `sequence_run_test.exs` y `continuation_runtime_test.exs`. Un intento abierto mantiene la recuperación explícita.
- **Diagnóstico y Livebook de aprobación (ola 5).** Implementados `mix exagent.doctor` y `examples/durable_approval.livemd`. Evidencia offline en `exagent_doctor_test.exs` (CLI consumidora, salida CI y recursos locales) y `durable_approval_notebook_test.exs` (edición, pausa y dos entregas con un efecto). La validez de credenciales, los endpoints y PostgreSQL real requieren cualificación externa.

- **Ecto opcional (ola 4).** Implementada la salida Ecto opcional con rechazo en la definición si falta la dependencia. Sonda reproducible `elixir test/support/without_ecto.exs` para texto, tools, MCP, Server, Jobs y Frame3. Los mapas JSON Schema como `:output` quedan para evaluación en 3.x.
- **JSON Schema como salida (ola 5).** Implementados los tres modos, uniones y funciones en modo tool, previews parciales con JSV, exportación MCP e identidad durable. Evidencia en `json_schema_output_test.exs`, fixtures de perfiles, tests de preview, MCP y reanudación, y `without_ecto.exs`. La cualificación de proveedores reales sigue pendiente.
- **Revisión de terminal, previews, plan y workspace.** Corregidos los ocho
  hallazgos en `after_run_test.exs`, `output_preview_test.exs` y
  `workspace_and_plan_test.exs`. FS insensible a mayúsculas verificado con
  `bin/check-casefold` (tmpfs casefold en un namespace sin privilegios, 19/19).
  Queda sin verificar el comportamiento de un proveedor real con firmas.

- **Identidad de workflow (ola 4).** Frame y StructuralSnapshot validan la identidad persistida con `Coordination.WorkflowBinding`. `workflow_binding_test.exs` contrasta las huellas y los errores con las fixtures 2.3.0 de secuencia y flujo.
- **Revisión de guardrails y servidor MCP.** Correcciones implementadas en
  historial reutilizable, ACK, política de argumentos, hooks, incertidumbre,
  admisión, páginas y diagnóstico. Regresiones en `guardrail_test.exs`,
  `mcp/server_test.exs` y `mcp/server_plug_test.exs`. Restauración publicada
  en `published_continuation_restore_test.exs`. La cuota por actor entre
  sesiones/instancias sigue en el host.
- **Plan y workspace (ola 3).** Implementados el checklist por run, la proyección
  acotada, los seis comandos, los cuatro backends y la recuperación desde C7.
  Evidencia offline en `workspace_and_plan_test.exs`: backend nativo Elixir/OTP
  en POSIX local, cambio de raíz, enlace intermedio y contención de escritura.
  Composition/Flow conservan el límite de proyección del plan.
- **Revisión de cuota, referencias y edición de contexto (ola 3).** Corregidos los nueve hallazgos con regresiones offline sobre pérdida y demora del ACK, cooldown desbordado, preflight, Frame3/10/11, progreso acotado, cassette y razonamiento. La cuota sigue siendo local al nodo y la estimación sigue siendo aproximada.

- **Cuota local por proveedor (ola 3).** Implementada la admisión opcional
  RPM/TPM/concurrencia y el cooldown compartido, también por hoja de Fallback.
  Evidencia offline en `rate_limiter_test.exs`, `req_llm_gemini_test.exs` y
  `continuation_runtime_test.exs`. La coordinación entre nodos queda fuera.

- **main:** candidata 3.0.0, solo commits locales. La última versión publicada
  es 2.3.0.
- **Revisión final de la candidata (2026-11-24):** siete revisores independientes
  (K6, F3, F4, F5/K8/K7.6, F1/F2, K5/K7 y documentación) confirmaron con sondas
  4 P1 de código más el gate `--baseline`, una docena de P2 y varios P3. Las
  correcciones de código están unidas; cada sonda pasó a ser una regresión que
  falla sin la corrección. `bin/check --partitions 9` en
  `.exagent-local/checks/20261124T155808Z-2870630/`: 2.452 pruebas, 36
  exclusiones, 0 fallos, con todos los gates (ExDoc, enlaces, identidad del TAR,
  aislamiento). La documentación y la coherencia de API van en una segunda ola.
- **Conocido:** `isolated_http_transport_test.exs:130,151` y el caso de VM nueva
  de `delegation_runtime_test.exs` agotan su plazo con la carga de la máquina
  por encima de ~30; pasan aislados y en las suites completas con la máquina
  descargada (`20261124T145127Z-2500065`, `20261124T155808Z-2870630`).
- **Límite upstream:** ReqLLM 1.31 de serie no conserva si OpenAI informó los
  tokens de caché, así que su coste sale `partial` (subtotal como cota superior).
- **G2 sobre las fuentes finales (2026-11-24):** `bin/check --partitions 9
  --package-consumers` en `.exagent-local/checks/20261124T163316Z-3049722/`:
  2.457 pruebas, 36 exclusiones, 0 fallos; todos los gates en 0 y 8/8 en los
  cuatro grafos de consumidores (none, api, sdk, exporter), con
  `runtime_contracts` en `passed`. `package-consumers` sale con 1 solo por el
  diagnóstico estricto: 38 avisos de compilación de `websockex` y `toml`
  upstream; ExAgent compila limpio. gen-live 8/8 con PostgreSQL 17.4 y limpieza
  confirmada (`.exagent-local/checks/claude-genlive/gen-live-w8ei75cm/`).
- **Cierre de C6 y dependencias (2026-11-24):** demo de aprobación completa
  (ver K6). `db_connection` de test sube a 2.10.3 por EEF-CVE-2026-133555 (HIGH)
  en `mix.lock` y en el lock del esqueleto de gen-live; no es dependencia del
  paquete, así que los consumidores no la heredan. `mix hex.audit` limpio.
  `bin/check --partitions 9` en `.exagent-local/checks/20261124T164419Z-3122554/`:
  2.457 pruebas, 36 exclusiones, 0 fallos, todos los gates; gen-live 8/8
  (`.exagent-local/checks/claude-final2/`). Desde la matriz de consumidores
  solo cambiaron documentación, ejemplos y locks de test, no `lib/`.
- **G3, perfiles de la biblioteca contra APIs directas (2026-11-24):** el arnés
  pasa a `test/support/live_qualification/` y cualifica cada perfil de K7 contra
  su API con claves directas (`OPENAI_API_KEY`, `ANTHROPIC_API_KEY`; OpenRouter
  solo si se elige). OpenAI `openai:gpt-6-luna` (`:openai_responses_v1`, effort
  `low`) 14/14 con 17 admisiones; Anthropic `anthropic:claude-haiku-5-5`
  (`:anthropic_messages_v1`, reasoning desactivado) 12/12 con 15. Con effort
  `low` Luna no devolvió reasoning, así que el reenvío se cualifica aparte con
  `--reasoning-effort high`: el proveedor aceptó el reasoning cifrado reenviado
  (OpenAI, `tools_sync` y `tools_stream`) y el thinking firmado (Anthropic,
  `tools_sync`, `tools_stream_text` y `tools_stream`). Un diagnóstico con un
  problema que exige razonar mostró reasoning reproducible en `sync`,
  `stream_text` y `stream` en ambos: los casos sin reasoning eran decisión del
  modelo, no pérdida. `real_providers_test.exs` 15/15 (8 OpenAI, 7 Anthropic),
  incluidos el camino de getting started (`model: "provider:id"` con la clave del
  entorno) y un historial restaurado desde JSON entre dos turnos reales. La suite
  devolvía `{:skip, _}` desde `setup`, que ExUnit 1.20 trata como fallo: ahora
  usa tags `skip`. Tokens de reasoning `available` en Responses; Anthropic no
  los informa y el coste de OpenAI queda `partial` (límite upstream ya
  documentado). Coste del arnés: unos 16.800 tokens de entrada y 1.500 de
  salida (≈ USD 0,003). Evidencia en `.exagent-local/checks/g3-live/20261124T174641Z/`.
  La migración de ChatApp destapó dos huecos de contrato, ya cerrados:
  `prompt_cache` se valida contra el provider en `Models.ReqLLM.new/1`
  (`ArgumentError`, antes un `RequestError` en la primera petición) y PDF llega a
  OpenAI en `:openai_responses_v1` como `input_file` stock. El caso real
  `PDF document input` pasa con OpenAI y Anthropic directos: la suite queda en
  17/17 sin OpenRouter (9 OpenAI, 8 Anthropic).
  **ChatApp (35 escenarios) contra las APIs directas:** ola final con una huella
  única. Luna 23/23 smoke, 4/4 skills, 4/4 features y 4/4 complex. Haiku 22/22
  smoke (08 no aplica: sin salida nativa), 4/4 skills, 3/3 features (el 33 no
  aplicaba entonces; pasa 1/1 al añadir `prompt_cache` de Anthropic) y complex
  4/4 tras corregir el arnés. La migración destapó tres defectos más de la biblioteca, corregidos con
  regresión y caso real:
  - Luna omitía el sobre de tools en llamadas paralelas sin `strict` (0/18 en
    sondas). Ahora Responses envía `strict: true` cuando el schema lo admite.
  - Con una instrucción que restringía tools, Luna no cargaba la skill (0/3).
    `Skills.Gate` añade una línea constante (3/3).
  - Anthropic respondía 400 a un `image_url` con URL `data:`. El adapter lo envía
    ahora como bytes.

  Correcciones del arnés, sin tocar oráculos:
  - el 27 admite las tres ramas antes de la pausa paralela (`max_concurrency: 3`);
  - la entrada de los pasos mapeados es un dato, no una orden: con «Process the
    verified order value.» Haiku seguía el turno de usuario y no la instrucción
    del paso (1/8 en sonda, con el `system` presente; 8/8 con la entrada nueva).

  Todos los intentos rojos quedan registrados. Reserva de los ledgers: 1.015
  admisiones (USD 10,15 a 0,01; no es factura). Escaneo de claves en 912
  artefactos: 0 valores. `real_providers_test.exs` 23/23 (12 OpenAI, 11
  Anthropic; los 22 casos de OpenRouter, saltados), con un caso nuevo de K3:
  `{:tool_error, _}` vuelve como resultado de error (`is_error` en Anthropic) y
  los dos proveedores lo aceptan. Offline, `bin/check --partitions 9` da 2.460
  pases y 59 exclusiones. Evidencia en
  `.exagent-local/checks/g3-chatapp-20261124T194853Z/`.
  **F1.4 con modelo real:** gen-live sobre estas fuentes pasa en 58 s con la
  caché de dependencias caliente. Un test opt-in recorre el LiveView generado
  con el codec ReqLLM: streaming, y pausa por aprobación con remontaje,
  reanudación por Oban, un único efecto y segunda entrega inerte. Pasa 2/2 con
  Luna (primer turno en 2,6 s) y 2/2 con Haiku (1,6 s). No se mide la descarga en
  frío ni el tiempo humano. Evidencia en `.exagent-local/checks/g3-genlive/`.
  **MCP stdio con servidores reales (K2):** `@modelcontextprotocol/server-everything`
  2.2.1 y `mcp-server-time` 2026.11.4, oficiales, en bubblewrap sin red, sin home
  y sin `/run`, pasan el arnés `test/support/mcp_real_servers/` (descubrimiento,
  schemas reales, llamadas, `isError`, permisos, validación local sin IO y
  clientes enlazados en `2025-06-18` y `2024-11-05`). Con esa evidencia stdio pide
  `2025-06-18` y valida el `initialize` (design §12). El arnés del SDK oficial,
  que seguía esperando `{:error, texto}` para `isError` desde A7, se corrigió y
  pasa 5/5. Evidencia en `.exagent-local/checks/mcp-real-servers/`;
  `bin/check --partitions 9` pasa con 2.463 pruebas y 59 exclusiones.
  **OpenRouter:** `:chat_tools_v1` con `openai/gpt-6-luna` por la URL de
  OpenRouter pasa 3/3 (`tools_sync`, `tools_stream`, `native_sync`; 5 admisiones).
  En `real_providers_test.exs`, el agente OpenRouter usaba un mapa sin
  capacidades de catálogo y ExAgent rechazaba las tools antes de IO (17 rojos):
  ahora usa la cadena `openrouter:<slug>`, y `EXAGENT_LIVE_OPENROUTER_MODELS`
  acota los slugs. Con `openai/gpt-5.4-nano` y `google/gemini-3.1-flash-lite`
  pasan los 5 casos seleccionados. Evidencia en `.exagent-local/checks/g3-openrouter/`.
- **Fase actual:** revisión final y segunda ola (documentación y API) unidas;
  G2 repetida sobre las fuentes finales. G3 de proveedores hecha con las APIs
  directas de OpenAI y Anthropic (perfiles de K7, ChatApp y chat generado), MCP
  stdio con servidores oficiales y OpenRouter. G4 espera autorización. Por
  decisión del titular (2026-11-24), `prompt_cache` de Anthropic y Gemini (K7.5)
  entran en 3.0, y la 3.0 no aplaza lo previsto para 3.1.
- **`prompt_cache` de Anthropic (2026-11-24, hecho):** `true` o `[ttl:]` activa
  las opciones stock de ReqLLM (breakpoints en la última tool, el system y el
  último mensaje). Prueba del cuerpo enviado offline;
  `real_providers_test.exs` lee caché en un turno posterior con OpenAI y
  Anthropic directos (25/25); ChatApp 33 con Haiku pasa con lecturas de 1994 y
  2080 tokens (USD 0,09 reservados). El oráculo de su primer turno acepta ahora
  «6,95» y «entre 4 y 6»: Haiku dio los datos de la política en formato
  castellano. Evidencia en `.exagent-local/checks/prompt-cache-live/`;
  `bin/check --partitions 9` pasa con 2.464 pruebas y 61 exclusiones
  (`.exagent-local/checks/20261124T213748Z-734091/`).
- **Gemini `:gemini_v1` (K7.5, 2026-11-24, offline hecho):** Google resuelve a
  un perfil con tools, stream y ambos modos sobre la Gemini API stock. Cierra
  seis huecos de stock medidos con sondas: tool_choice con nombre mandado como
  `AUTO`, penalties descartadas, terminal sin `finishReason` leído como stop,
  firma perdida sustituida por el placeholder, firmas de texto y thought
  perdidas en el reenvío nativo y copia cruda `google_tool_history` en la
  continuación. `req_llm_gemini_test.exs` (28 pruebas: R1.2 en `:buffered`,
  `:stream` y `:fragmented`, firmas byte a byte y manipuladas, primera llamada
  sin firmar sin efectos, usage, `ANY` con nombre, `thinkingLevel`, binding y
  migración desde `:text_v1`). Sale también un arreglo común de contabilidad: sin
  dimensión facturable disponible el coste es `unavailable`, no `partial` con
  subtotal 0. Los arneses live (`real_providers_test.exs` y
  `live_qualification`) ya aceptan `google`. `bin/check --partitions 9` pasa
  con 2.492 pruebas y 73 exclusiones
  (`.exagent-local/checks/20261124T220031Z-863383/`).
  Revisión independiente (una, sin cadena): tres defectos de firma y uno de
  esfuerzo, reproducidos y corregidos. Las firmas de texto y thought van ligadas
  a un SHA-256 de su contenido, los thoughts salen de los reasoning details de
  stock y `reasoning_effort` solo admite niveles que stock no remapea
  (design §12, «Firmas de Gemini ligadas a su contenido»; 34 pruebas;
  `bin/check --partitions 9` con 2.509 pruebas y 73 exclusiones,
  `.exagent-local/checks/20261124T223518Z-1065692/`).
- **Gemini real (K7.5/G3, 2026-11-25):** `google:gemini-3.5-flash-lite` con
  `:gemini_v1` y reasoning `low` pasa la puerta de perfil 12/12 (texto, tools y
  Ecto en sync, `stream_text` y stream; Ecto vacío; longitud) con 15 admisiones.
  Con `--reasoning-effort medium`, 4/4 y evidencia de reenvío de firmas en
  `tools_sync`, `tools_stream_text` y `tools_stream`: Gemini devolvió firmas y
  aceptó la segunda petición. Dos intentos previos de esa ola pararon en su
  primera petición con 503 y 429 del proveedor (concurrencia 1, sin reintentos;
  directorios nuevos, oráculos sin cambiar). `real_providers_test.exs` con
  `google`: 10/12 en paralelo (un 503 y un 429); repetidos en serie, la salida
  por tool pasa y la caché implícita no se observó (0, 0 y 0 tokens cacheados
  en tres turnos sobre un prefijo de unas 1.500 palabras; stock lee
  `cachedContentTokenCount`, así que es comportamiento del proveedor, en
  known-limits). Evidencia en `.exagent-local/checks/g3-gemini-20261125T095803Z/`.
- **G3 y Collector real sobre `68c65ab` (2026-11-26):** perfiles directos
  aceptados con oráculos sin cambiar: `openai:gpt-6-luna` 14/14 (17
  admisiones), `anthropic:claude-haiku-5-5` 12/12 y
  `google:gemini-3.5-flash-lite` 12/12 (15 cada uno). `--suite integration`
  con OpenAI, Anthropic y Google: 36/38; los dos fallos son de Gemini, un 503
  del proveedor (repetido en serie, pasa) y la caché implícita sin lecturas
  (0, 0 y 0, ya en known-limits). El caso `:gemini_audio` pasó 1/1. El
  Collector oficial 0.162.0 (binario con SHA-256 verificado) cualificó la ruta
  de spans de la receta y la exportación de logs de `Eval.Online`: éxito,
  rechazo parcial, 503, timeout y parada con petición activa se interpretan
  como documenta la receta, sin contenido por defecto y con la traza unida.
  Las tres precisiones de documentación que dejó están en `testing.md` y en
  la receta del Collector. Evidencia en
  `.exagent-local/checks/g3-20261126-68c65ab/` y
  `.exagent-local/checks/otelcol-real-20261126/`.
- **G3 multimedia (ola 26, 2026-11-26).** Cuatro casos live sobre ReqLLM
  1.31.0. Whisper y el preprocesador enviaron un WAV de 1.570 ms por vía.
  TTS-1 devolvió 22 caracteres medidos y WAV por referencia aislada; el
  arnés finalizó las longitudes RIFF para la decodificación estricta. GPT-Image-2
  produjo un PNG de baja calidad con coste stock estimado de USD 0,00596.
  Haiku 5.5 reenvió PDF, texto y PNG alojados tras la pausa C7 en buffered y
  stream y confirmó los tres borrados. Vertex Mistral OCR queda sin verificar
  en vivo por falta de credenciales regionales. La corrida final estimó
  USD 0,0076579 en once peticiones de modelo y media.
  Recibos en `.exagent-local/checks/lane-g3media26/runs/`.
  [Casos](../guides/models-and-limits.md#qualify-media-providers)
- **Verificación conjunta de K6 y F4 en main (2026-11-24):**
  `bin/check --partitions 9` pasó con 2.371 pruebas y 36 exclusiones.
  ExDoc estricto, enlaces, comparación byte a byte del TAR y aislamiento
  pasaron en `.exagent-local/checks/20261124T105853Z-795943/`.
- **Verificación de F4 en main (2026-11-24):** `bin/check --partitions 9`,
  2.347 pruebas pasadas, 36 excluidas, incluidos los casos de Flow que
  fallaron en la copia. ExDoc, enlaces, identidad y aislamiento del paquete
  pasaron. Logs en `.exagent-local/checks/20261124T105106Z-732171/`.
- **Verificación anterior de K4 (2026-11-24):**
  `bin/check --partitions 9` en `.exagent-local/checks/20261124T002447Z-900677`:
  2.268 pruebas, 36 exclusiones y 0 fallos. Pasan compilación, sondas,
  documentación, enlaces, paquete y aislamiento. La verificación anterior, sin
  K4, dio 2.280 pruebas (`20261123T233019Z-524128`). K4 migró o fusionó tests de
  hooks 2.x.

| Unidad | Estado |
|---|---|
| 3.2.1 · Dependencias y actualización | Se actualizaron los cinco locks y los mínimos de los paquetes que se instalan desde Hex. El [procedimiento](../guides/migration.md#upgrade-from-320-to-321) incluye el paso de descarga necesario al partir de un checkout vacío. |
| 3.2.1 · Aprobaciones y evaluación | Judge rechazó las etiquetas contradictorias, respetó el plazo de revisión y dejó pendiente la decisión sin confirmar. Se cubren cuotas, permisos, reproducción de fixtures y comparaciones v1 con revisión de puntuación 2. Ver `verdict_test.exs`, `eval_judge_test.exs` y `continuation_guardrail_test.exs`. |
| 3.2.1 · Reanudación y plazos | Un flujo real de seis pasos con modelo simulado falló tras aprobar el cuarto. La revisión 48 se acepta con el plazo guardado y se rechaza al ampliarlo 1 ms. Con el ajuste pasaron las 256 repeticiones en PostgreSQL 17 y 18 y Elixir 1.18 y 1.20. Ver `frame10_admission_test.exs` y `case24verified-r17.json`. |
| 3.2.1 · Herramientas y trabajos | Se distingue la pérdida de un trabajador antes y después del despacho. Las pruebas de admisión, callbacks de secuencias y Jobs cubren efectos inciertos, reentregas y cambios de entrada. Los cortes de una base privada confirman que una respuesta tardía no sustituye un resultado conciliado. Ver `tool_admission_test.exs`, `durable_jobs_test.exs` y `late-db-r18.json`. |
| 3.2.1 · Uso y presupuesto | Una actualización sin cobertura conservó el subtotal que impedía otro efecto. Los contadores, alias, precios y métricas se verifican en `qualified_accounting_test.exs` y `execution_scope_test.exs`. |
| 3.2.1 · Adaptadores y streams | Se retienen los resultados terminales y se rechazan respuestas incompletas antes de ejecutar herramientas. Pruebas de memoria tras decodificar, metadatos de Anthropic, hooks y validación de roles en `retention_contract_test.exs`, `model_terminal_contract_test.exs` y `capability_v2_test.exs`. |
| 3.2.1 · Coordinación | Un mensaje inválido ya no borra el historial del Journal. Los actores conservan el temporizador anterior ante cambios rechazados y esperan el intervalo completo. Ver `coordination_signal_test.exs` y `actors_calendar_actor_test.exs`. |
| 3.2.1 · Integraciones | Comprobados el arranque en frío, los hosts generados, la negociación HTTP de MCP, stdio y la exportación local de telemetría. [Alcance y avisos](../status.md#321-verification). |
| L4 · Razonamiento con Sonnet 5.5 | D2 permanece cerrado. ReAct obtuvo 50/60 frente a 47/60 del mejor de tres. En las 120 tareas nuevas la no inferioridad a menor coste quedó sin demostrar (nativo 72, ReAct 87, IC95 simultáneo −25 a 0 pp). D6 logró 10/10 por lado a 0,789× de coste ExAgent/Jido. El adaptador selecciona herramientas por capacidad tras reproducir el HTTP 400 de Sonnet. No se identificó una redacción concreta que explique los rechazos. Cota de gasto US$24,746040 sobre US$45. [Comparación por modelo](../guides/recipes/reasoning.md#compare-reasoning-recipes-by-model) |
| L3 · Salida nativa del selector D6 | Haiku 5.5 eligió el primer código confirmado en 10/10 casos, con el enum exacto en el esquema nativo. Las veinte peticiones de ExAgent costaron US$0,0010590, frente a US$0,0011190 de los recibos Jido de L2 (0,946×). La prueba offline cubre compactación y la alternativa con herramienta. [Receta y desglose](../guides/recipes/reasoning.md#restrict-the-next-answer-to-observed-tool-values) |
| L2 · Remedición de razonamiento y coste | En 120 tareas nuevas el nativo cumplió el margen de no inferioridad de 10 puntos a menor coste que ReAct (73/120 y 68/120, IC95 simultáneo de −6,67 a +15). En las 60 tareas W9, refine y plain acertaron 36 y best3 acertó 43. El coste relativo de D6 bajó a 1,47×. Jido 2.4.0 + parche local de uso obtuvo 0/60 en ToT y 15/40 en el soporte común de TRM. D2 mantiene §11. [Decisión y límites](../architecture/design.md#2026-12-06--no-inferioridad-a-igual-o-menor-coste-y-búsqueda-de-jido-l2) |
| W9 · Razonamiento y ajuste del turno (D2, D6) | Cinco recetas y una de enum dinámico con pruebas. Dos pasadas sobre 60 tareas con Haiku 5.5. En las 40 sin herramientas, la ventaja de CoT frente al enrutador pasó de +5 puntos a empate. D2 mantiene las estrategias en el host. D6 obtuvo 10/10 por lado. Coste conocido US$1,1953352 y cota US$1,2909512 sobre US$12. Matrices, intervalos y recibos en `.exagent-local/coordination/w32-jido/W9-report.md`. [Decisión](../architecture/design.md#2026-12-06--recetas-de-razonamiento-y-umbral-d2-w9) |
| W8 · Cola volátil de Jobs (D1, E-o2) | `max_queued` optativo en el store, con plazo desde admisión, reserva de aviso y retirada por token para actores. La prueba de ráfaga comprueba 64/64 con ocho plazas y FIFO. La sonda local compara la misma carga con los dos plazos de WorkerPool: Jido completa 56/64 con su préstamo por defecto de 5 s y empata (64/64, 6,4 s) con 120 s. Evidencia en `.exagent-local/coordination/w32-jido/W8-report.md`. [Contrato](../architecture/design.md#2026-12-06--cola-fifo-optativa-de-jobs-w8-d1) |
| S3 · Estabilidad del gate offline | En un host de 24 CPUs, el perfil B1 habilitaba ocho schedulers en cada una de nueve VMs. El gate limita cada VM a su parte de las CPUs y registra la configuración efectiva. [Reproducción y criterio de publicación](verification.md#criterio-de-publicación) |
| U1 · Dependencias de 3.2.0 | ReqLLM stock 1.32.0, complex 1.1.0 y ex_aws_auth 1.8.0. Con Haiku 5.5 pasan G3 (12/12), integración, citas, replay, coordinación y los dos casos de carga seleccionados. Estrés pasa 59/61 oráculos. Con el mismo cuerpo HTTP de 390.107 tokens, el modelo recuperó 0/4 valores frente a 4/4 en 1.31.0. En nueve particiones pasan 4.896/4.908 casos offline. Los 12 fallidos pasan al ejecutar sus ubicaciones aisladas. [Versiones y bloqueos del resolver](dependencies.md) |
| W7 · DX, pruebas sin procesos y recetas (U20, U22, U24, E-o1, recetas G2) | `Coordination.Testing` (`run_handler/3`, `assert_signal/3`) y `mix exagent.gen.actor` sin sobrescritura. Evento `[:exagent, :actor, :topology, :reconcile]` y series de W1–W6 en `metrics/0`. El inventario de telemetría recorre `lib/`. `retry_effect/4` conserva su error y registra el motivo en debug. Nueve recetas, cada una con su prueba. Ocho mutaciones hacen fallar sus pruebas. La sonda frente a Jido 2.4.0 compara S-4, pods anidados por partición y la FSM. Evidencia en `.exagent-local/coordination/w32-jido/W7-report.md`. [Contrato](../architecture/design.md#2026-12-06--pruebas-sin-procesos-generador-de-actores-inventario-de-telemetría-y-recetas-w7) |
| W6 · Bus con memoria (U05, U16–U19) | Journal por secuencia, límites por entradas y bytes, caducidad explícita, consultas y aviso de una vez. La política cubre la directiva del actor y el Bus directo. Recuperación desde checkpoint en PostgreSQL y outbox con Oban probados. [Contrato](../architecture/design.md#2026-12-06--journal-volátil-y-política-de-publicación-w6) |
| W5 · Señales hacia fuera (U14 y U15) | Códec CloudEvents candidato con límite previo a la decodificación y POST único con plazo, HMAC y conciliación por ID. La sonda local compara el fixture y los recuentos de peticiones con jido_signal 2.3.2. Las recetas de la guía se prueban contra el Bus, HTTP loopback y C7 en ETS. [Contrato](../architecture/design.md#2026-12-06--cloudevents-y-entrega-de-webhooks-w5) |
| W4 · Procesos vivos y jobs al parar (U11, U12, L1-F1) | Los procesos OTP se retiran con el actor y el relevo comprueba su generación. La parada ordenada cancela la ejecución de cada job volátil del actor. Las regresiones cubren seis salidas del dueño, reemplazo con PubSub y un modelo bloqueado. La prueba comparativa usa Jido 2.4.0. [Contrato y migración](../architecture/design.md#2026-12-05--procesos-supervisados-y-cancelación-de-jobs-de-actores-w4) |
| W3 · Persistencia de actores (U13) | Implementado en 3.2.0. ETS y PostgreSQL usan revisión y token por escritor. En PostgreSQL 18 por socket privado, 20 guardados con igual revisión producen 1 éxito y 19 conflictos y la réplica obsoleta sale al primer intento. Migración unificada 2, nivel de formato 1, códecs ETF y JSON del host. [Contrato](../architecture/design.md#2026-12-05--persistencia-compartida-de-actores-w3-u13) |
| W2 · Ciclo de vida de actores (U06–U10) | Implementado en 3.2.0. Parada al final del lote y receta de fallos, recuperación desde checkpoint, limpieza acotada de actores y fuentes e inventario paginado por partición. Nueve regresiones incluyen el relevo de una fuente de ID fijo que aún se está retirando y el inventario tras 1.000 altas y 500 bajas. La sonda local compara cuatro criterios con Jido 2.4.0. Almacén de las pruebas en memoria. |
| W1 · Acciones sin modelo (U01–U04) | Implementado en 3.2.0. Ejecución volátil, lotes y cadenas con compensación, hoja estricta en Composition/Flow y compatibilidad del trabajo Oban v1. Las regresiones verifican el número de efectos, la muerte del dueño y la reanudación en ETS. Sondas comparativas con jido_action 2.4.0 y recibos de verificación en `.exagent-local/coordination/w32-jido/W1-report.md`. [Contrato](../architecture/design.md#2026-12-05--componer-acciones-sin-modelo-w1) |
| B2 · Correcciones de la revisión V1 3.2.0 | Implementado en el checkout, sin segunda revisión independiente. Corrige los 19 hallazgos de V1: 16 con cambios de código y 3 de documentación (F10, F17 y F19). Los hallazgos de V1 pasan 18/18. 21 regresiones permanentes están etiquetadas por hallazgo, y 20 mutaciones que deshacen cada fix las hacen fallar. Las pruebas de coordinación pasan en diez semillas (211 por semilla). Las sondas A1 y las comparativas de V1 conservan las ventajas frente a Jido. Pasan Dialyzer del núcleo y ExDoc estricto. Suite offline: 4.837 pasadas (22 propiedades y 4.815 pruebas), 521 excluidas. [Contrato](../architecture/design.md#2026-12-05--correcciones-de-la-revisión-v1-b2) |
| R2 · Topologías de equipos de actores 3.2.0 | Implementado en el checkout. Plan puro de oleadas, reconciliación eager, activación lazy, adopción por el padre real con presupuesto de recursos y revisión por equipo. P7–P9 se compararon con `Jido.Pod` 2.4.0. 70 pruebas y 4 propiedades por semilla en diez semillas en el worktree. [Contrato](../architecture/design.md#2026-12-05--topología-y-reconciliación-de-equipos-de-actores-r2) |
| R4 y R7 · Fuentes y presupuestos del actor 3.2.0 | Implementado en el checkout. `validate/1` opcional, arranque previo con un ID distinto y descarte de relays de fuentes retiradas. Presupuestos opcionales de lote, recursos y bytes de checkpoint. P10 y P14 se compararon con Jido 2.4.0. 14 pruebas propias más event/lifecycle en diez semillas (55/55). Suite offline: 4.771 pasadas. [Contrato](../architecture/design.md#2026-12-05--reemplazo-seguro-de-fuentes-y-presupuestos-opcionales-del-actor-r4-y-r7) |
| S2 · Bus local de coordinación 3.2.0 | Implementado en el checkout. Suscripciones en ETS con monitores; el publicador enruta y entrega con un plazo único y un recibo por destino. SP3, SP4 y SP8 se compararon con el Bus de jido_signal 2.3.2. Suite offline: 4.768 pasadas. [Contrato](../architecture/design.md#2026-12-05--fan-out-local-desde-el-publicador-coordinationbus-s2-320) |
| S1 · Señal y enrutador de coordinación 3.2.0 | Implementado en el checkout. `Signal` sin átomos dinámicos y `Router` con un único matcher para `*` y `**`, orden total y `:max_routes`. Cero discrepancias en las sondas frente a los defectos P1a–P1f de jido_signal 2.3.2. [Contrato](../architecture/design.md#2026-12-05--sobre-de-señal-y-enrutador-puro-de-coordinación-coordinationsignal-y-coordinationrouter-s1-320) |
| R5 · Calendario cron/TZ 3.2.0 | Implementado en el checkout con `crontab` optativo. Pliegue de hora repetida explícito, hora saltada disparada una vez y expresiones por segundo. Comparado con el cron de Jido 2.4.0. [Contrato](../architecture/design.md#2026-12-05--calendario-crontz-optativo-para-coordinationactors-r5) |
| R1 · Raíces gestionadas 3.2.0 | Implementado en el checkout. P1–P3 y el apagado se compararon con Jido 2.4.0. Las 12 regresiones propias y las 29 de B1 pasaron en diez semillas. La suite offline pasó 4.694 pruebas y 15 propiedades. Dialyzer del núcleo y ExDoc pasaron. [Contrato](../architecture/design.md#2026-12-05--raíces-gestionadas-y-reposo-por-inactividad-r1) |
| Ola 41 · Correcciones de QA-w40 | La bandeja valida la autorización del chat, usa Oban nombrado y salta páginas sin pendientes. El ciclo de captura y reset queda probado. C7 conserva el recibo sin metadatos del inspector al rozar el límite y rechaza el suministro que lo desborda. [Diseño](../architecture/design.md#2026-11-27--correcciones-de-qa-w40-ola-41) |
| Ola 42 · Dialyzer y calidad del host (Q7) | Se corrigen specs y accesos a tipos opacos. `bin/check` y la CI manual analizan el núcleo y los tres compañeros. La prueba con un spec incompatible detuvo `bin/check` en Dialyzer. `gen-live` incorpora las tareas de calidad del host con chat, agente y bandeja. [Diseño](../architecture/design.md#2026-11-27--dialyzer-y-calidad-del-host-phoenix-ola-42-q7) · [Rutina](verification.md#rutina-local-bincheck) |
| Ola 42 · Estabilidad del recorrido de adopción (Q3) | Promoción para 3.0 de los generadores, las opciones de instalación y catálogo, la regeneración, el kit de pruebas y Eval básico y el contrato de efectos. Goldens y sonda sobre las reglas y las ocho skills contrastan el manifiesto. QA-w42 H4–H5 cubre los retornos de regeneración y comprueba con mutaciones que un switch o una opción literal desconocidos fallan la sonda. Adopción con PostgreSQL y Oban en `gen-live` y QA-w40, y desde el TAR en Q6. La fase G3 conserva el recorrido final pendiente de autorización. [Diseño](../architecture/design.md#2026-11-27--estabilidad-del-recorrido-de-adopción-q3) |
| Ola 40 · Bandeja de aprobaciones generada (VISION-w36 P4) | Candidato implementado en el host. La sesión autenticada lista pausas raíz y Frame3 de los ámbitos concedidos. La revisión exacta, el conflicto y el actor auditado usan C7. Los workers generados conservan la entrega. Pruebas de generación y perfil `gen-live` con PostgreSQL privado. [Diseño](../architecture/design.md#2026-11-27--bandeja-de-aprobaciones-generada-ola-40-p4) · [Guía](../guides/getting-started.md#generate-an-approvals-inbox) |
| Ola 40 · Captura de fallos y TARs locales (adopt40 F1, F5, F6) | Captura candidata con retención diagnóstica optativa. Cuatro regresiones rojas en la base reproducen el veto de salida y el fallo de tool en ETS y PostgreSQL. P9 obtiene 5/5 con el TAR en `vendor/exagent` y ambos layouts. Una app Phoenix de prueba resuelve núcleo, dashboard y Ash desde los tres TARs. [Diseño](../architecture/design.md#2026-11-27--captura-de-fallos-y-adopción-de-tars-locales-ola-40-f1-f5-y-f6) · [Receta](../guides/testing.md#capture-a-persisted-turn-for-ci) |
| Ola 38 · Correcciones de QA-w36b (H1–H6) | Implementadas. El upgrade recuerda el backfill y su verificación en cada tabla con diarios C7 de 2.x. PostgreSQL 17.4 comprueba el listado y el censo tras reconstruir cabeceras y ejecuta la consulta de la guía con Store SQL 2. En una sonda con diarios emitidos por 2.3.0, Recovery vio cero candidatos antes del backfill y tres después. Un Store propio prueba el censo `:unclassified` y Doctor. [Diseño](../architecture/design.md#2026-11-27--backfill-de-diarios-2x-y-censo-ola-38-qa-w36b) |
| Olas 39–43 · Skills y marcador para agentes de código (P9 y Q6) | UsageRules 1.3.1 sincroniza las reglas y ocho skills del TAR. En las once tareas comunes, Luna low pasó de 6/11 a 10/11 y Sol medium obtuvo 11/11 en ambas rondas. La ronda 2 añade Ollama en loopback y alcanza el umbral del 80 % con 10/12 para Luna y 12/12 para Sol. El control offline conserva 5/5. El seguimiento ejecuta los ejemplos del filtro de autoconcesiones y de `Tool.new/1` con un argumento requerido y añade la prueba de `cc` al preflight. [Diseño](../architecture/design.md#2026-11-28--segunda-ronda-ciega-desde-el-tar-ola-43-q6) · [Marcador](../../test/support/skills_scorecard/README.md) |
| Ola 39 · Aprobación durable en Ash (VISION-w36 P7) | Candidato `exagent_ash` 0.1.0. Lote de acciones públicas con revisión de escrituras, autorización Ash con actor y tenant del host e instalador de Store para AshPostgres. La prueba de ambos TARs usa una app generada con Igniter, comprueba un destroy tras reiniciar el BEAM y una negativa de política que llega al modelo. Preparación de Hex local. [Diseño](../architecture/design.md#2026-11-27--aprobación-durable-de-acciones-ash-ola-39-p7) · [Migración](../guides/migration.md#offer-ash-actions-with-durable-approval) |
| Ola 39 · Pausas de hijos Frame3 (VISION-w36 P2) | Candidato implementado. La raíz recibe aprobaciones, resultados diferidos y formularios MCP con ruta derivada del diario. Conserva el nodo y el presupuesto compartido al reanudar. Las regresiones cubren una ruta de dos saltos, una edición previa a la ronda MCP y el identificador de actividad de AG-UI. [Diseño](../architecture/design.md#2026-11-27--pausas-de-hijos-frame3-ola-39-p2) |
| Ola 40 · Correcciones de QA-w39 | Implementadas. La admisión de Frame3 rechaza una delegación revocada después de la pausa y respeta los argumentos preparados y revisados al continuar el hijo. Recovery autoriza un temporizador con la definición y política del hijo. Ash devuelve un error corregible ante la validación previa de una escritura aprobada. Las sondas confirman que el suministro y la conciliación no repiten efectos. [Diseño](../architecture/design.md#2026-11-27--correcciones-de-qa-w39) |
| Ola 38 · División interna de Transition y Frame (U7) | Implementada. El mayor archivo ocupa 633 líneas y coinciden las exportaciones BEAM y el manifiesto. El gate offline pasó 4.188 de 4.189 casos. El caso que falló por los permisos de la copia pasó en la repetición focal. Una ronda de caos pasó por separado. PostgreSQL 17.4 pasó 409 de 411 casos. Los dos fallos se reprodujeron en la base. P2 parte del recorrido existente de aprobación de hijos Frame3. [Diseño](../architecture/design.md#2026-11-27--división-interna-de-transition-y-frame-ola-38-u7) |
| Ola 38 · Arranque del chat durable (VISION-w36 P1) | Candidato implementado. `--chat` compone Oban y las tasks existentes, usa Models.Test por defecto y supervisa Recovery. `gen-live` pasa ambas variantes con PostgreSQL 17.4. La sonda final registra 81,65 s con caché caliente desde `phx.new` hasta reanudar la aprobación en otro BEAM y comprueba el refresco de la tarjeta. Se verificó la reversión de las tres migraciones de un host nuevo. [Diseño](../architecture/design.md#2026-11-27--arranque-del-chat-durable-en-un-comando-ola-38-p1) · [Guía](../guides/getting-started.md#generate-a-phoenix-chat) |
| Ola 39 · Generador de agente de fondo (VISION-w36 P5) | Candidato implementado. `mix exagent.gen.agent` genera una escritura revisada con límites, worker Oban y Recovery, goldens y una Eval con cassette. La prueba reinicia la cola durante la pausa y fuerza la pérdida de la respuesta a una escritura confirmada. El perfil `gen-live` cubre Phoenix y Mix con PostgreSQL privado. [Diseño](../architecture/design.md#2026-11-27--generador-de-agente-de-fondo-ola-39-p5) · [Guía](../guides/recipes/continuation-jobs.md#generate-a-background-agent) |
| Ola 36 · Programas acotados de tools (RECAP-w34 §2.3) | Candidato implementado. Comprueba la oferta directa, limita los valores para bindings futuros y correlaciona efectos en stream, eventos, Telemetry y OTel. ETS y PostgreSQL 17.4 inline y segmentado verifican el rechazo C7 y una cadena ordinaria que reanuda tras conciliar una escritura incierta. [Diseño](../architecture/design.md#2026-11-27--programas-acotados-de-tools-ola-36) · [Guía](../guides/tools-and-output.md#chain-tools-in-a-program) |
| Ola 36 · Clasificador con Nx Serving local (U3) | Implementación candidata con Nx `~> 0.5 or ~> 1.0` opcional y lock 1.1.0. En Elixir 1.20.0 y OTP 29 pasan la compilación sin Nx y los siete casos con Nx 0.5.0, 0.9.0 y 1.1.0 en consumidores del TAR. Cubren resultados acotados, lotes, plazos y fallos de un serving local real. La primera verificación pasó 29 focales y 4.157 casos de `bin/check --partitions 9`. Los cuatro grafos sin Nx pasan los contratos de runtime. El diagnóstico estricto salió 1 por los avisos upstream de TOML, WebSockex y gproc. La receta de Bumblebee queda fuera de CI. [Diseño](../architecture/design.md#2026-11-27--clasificador-con-nx-serving-local-ola-36) · [Guía](../guides/models-and-limits.md#classify-with-an-nx-serving) |
| Ola 36 · Transportes de chat (RECAP-w34 R5 y U3) | Implementados como candidatos. SSE valida opciones del host por turno y proyecta controles y actividad. ETS y PostgreSQL cubren la pausa, reapertura, borrador y terminal C7. El parser oficial de AI SDK 7.0.183 comprueba once secuencias con replay, tools, resúmenes y aprobaciones. [Diseño](../architecture/design.md#2026-11-27--contratos-candidatos-de-sse-y-ai-sdk-ola-36) |
| Ola 38 · Correcciones de QA-w36a | Las tools de Media y Embeddings conservan el uso desconocido ante un 503. AI SDK reconstruye el mensaje con los resultados retenidos antes de cada pausa C7. El parser oficial 7.0.183 verifica catorce fixtures, incluido un turno con dos pausas. El host refresca la página si pierde el prefijo de eventos. [Diseño](../architecture/design.md#2026-11-27--uso-incierto-y-reanudación-en-ai-sdk-qa-w36a) |
| Ola 36 · División interna de Writer y MCP.Client (U7) | Writer queda en 542 líneas y MCP.Client en 704. Las exportaciones BEAM, el manifiesto y las pruebas coinciden con la base. Los focales de continuación y MCP con PostgreSQL privado pasan tras repetir el caso de lease afectado por la carga. El gate de nueve particiones y caos queda pendiente en `main` tras dos intentos con el host saturado. [Diseño](../architecture/design.md#2026-11-27--división-interna-de-writer-y-mcpclient-ola-36-u7) |
| Ola 36 · Estabilidad del bloque operativo (U5) | Promovidos el adaptador OTel, catálogo, Chat y sus lectores y formularios, Guardrail, diferidas y recuperación C7, adopción y censo, conciliación de escritura, cuentas de gasto y retención. El manifiesto registra opciones, callbacks y extensiones candidatas. Pasan 471 focales con PostgreSQL 17.4, incluidas las goldens que conservan la garantía de regeneración. La calificación previa usa adopción Phoenix, pérdida de réplica, Collector y G3 de Luna, OpenRouter y Haiku según el contrato. [Evidencia](../architecture/design.md#2026-11-27--estabilidad-del-bloque-operativo-ola-36-u5) · [Soporte](../guides/support.md#api-stability) |
| Ola 36 · Formatos iniciales de 3.0 (RECAP-w34 U4) | Implementado. El esquema unificado v1 incluye seguimientos, timers y Budget. `exagent.install` y `exagent.upgrade` generan pines v1/0. Informes, cassettes, cabeceras C7, watermarks y avisos de Jobs usan v1. Se conservan los lectores de formatos publicados. Pasan 359 focales en PostgreSQL 17.4, incluida la adopción de 2.2.x. La CLI verifica instalación nueva, upgrade desde 2.3.0 y reversión en ambos casos. El gate offline pasa 4.153 de 4.154 casos. El arranque MCP que agotó su plazo en una partición pasa aislado. Queda la validación integrada en main. [Diseño](../architecture/design.md#2026-11-27--formatos-iniciales-de-30-ola-36-u4) · [Migración](../guides/migration.md#upgrade-postgresql-and-roll-out-a-store-format-level) |
| Ola 37 · Livebook de aprobación y caída (P8) | Candidato implementado. El cuaderno restaura la revisión aprobada, confirma una publicación tras dos entregas y muestra el saldo de Budget ETS. Pasan cinco pruebas de Kino. El check de CI ejecuta el cuaderno desde los TARs de ExAgent y KinoExAgent. La celda opcional comprueba el perfil de catálogo offline. Perfil Hex de `kino_exagent` preparado para publicación posterior. [Recorrido](../guides/durability-and-approvals.md#choose-what-must-survive) |
| Ola 37 · Captura de incidentes de C7 para CI (VISION-w36 P6) | Implementación candidata. Una suite autorizada exporta el caso redactado y la cassette con uso cualificado. ETS y PostgreSQL privado reproducen el incidente con revisión, sustitutos estrictos y una mutación que cambia el veredicto. Las regresiones cubren autorización, redactor, evidencia purgada y diferidas resueltas. La pasada integrada obtuvo 4.153 de 4.154 por el modo local de una canaria que pasó focalmente después. [Diseño](../architecture/design.md#2026-11-27--captura-de-incidentes-de-c7-para-ci-ola-37-propuesta-6) · [Receta](../guides/testing.md#capture-a-persisted-turn-for-ci) |
| Ola 35 · Reversión generada y validación de configuración (RECAP-w34 R2, R6–R8) | Implementadas. El archivo que genera Igniter desde 2.3.0 revierte a 0 con PostgreSQL 17.4 y conserva Store y Memory. Las regresiones cubren el pin de v2 y v3, el nombre reservado desde v4, la ausencia real de IDNA y la validación y el registro de Maintenance. [Diseño](../architecture/design.md#2026-11-27--reversión-generada-y-validación-de-configuración-ola-35) |
| Ola 35 · Pruebas del host y ejemplos del TAR (U2 de G4) | Implementado. Goldens de 145 líneas con auth y 141 sin auth. `gen-live` pasa 7 pruebas del host con auth y 6 sin auth, más 43 regresiones por variante, con PostgreSQL privado y fuentes del TAR. Se conservan los 33 casos originales con auth y los 32 sin auth. La garantía pasa de 25 a 16 llamadas candidatas. Hex enumera las recetas y el gate rechaza los scripts de auditoría y los ejemplos retirados. `bin/check --partitions 9` pasa con los mismos 4.146 casos ejecutados. [Diseño](../architecture/design.md#2026-11-27--pruebas-del-host-y-ejemplos-del-tar-ola-35) · [Migración](../guides/migration.md#update-a-generated-phoenix-chat) |
| Ola 35 · División interna de Server (U7) | Implementada. El GenServer conserva el enrutado de mensajes y delega las operaciones en módulos internos. El archivo principal queda en 1.136 líneas. Compilación estricta, manifiesto regenerado idéntico y 452 focales con PostgreSQL 17.4. Pasan 4.146 casos en nueve particiones y una ronda de caos de clúster. [Diseño](../architecture/design.md#2026-11-27--división-interna-de-server-ola-35-u7) |
| Ola 34 · Correcciones de QA-w34a (H1–H2) | Implementadas. Chat sigue el run activo desde una página con o sin borradores hasta el terminal exitoso o fallido. La reanudación C7 actualiza la actividad AG-UI del mismo hijo. Las tres regresiones reproducen los hallazgos en `67df33b`. Pasan 168 focales con PostgreSQL privado, y AG-UI 1.0.5 acepta siete secuencias y actualiza una sola actividad tras reabrir al dueño y reanudar. [Diseño](../architecture/design.md#2026-11-27--correcciones-de-qa-w34a) |
| Ola 34 · Fricciones de adopción del chat durable (ADOPTION-w34 F1–F6) | Implementadas. Frame3 emite actividad con el linaje del delegado al iniciar y reanudar. Chat admite la página sin borrador, el constructor de seguimientos conserva la huella con o sin ámbito y el recibo de borrado enumera los IDs eliminados por la barrera. Pasan 165 focales en PostgreSQL privado y ETS, incluidas las goldens, y 149 pruebas de la app Phoenix de adopción regenerada. [Diseño](../architecture/design.md#2026-11-27--adopción-del-chat-durable-ola-34) · [Receta](../guides/recipes/framework-integrations.md#schedule-follow-ups-in-the-generated-chat) |
| Ola 33 · Correcciones de QA-w33a (H1–H5) | Implementadas. Las regresiones cubren el ciclo indirecto por Job tras restaurar al dueño, Budget agotado con ETS y PostgreSQL, y abandono por ID de un fallo de modelo con efecto incierto. Comprueban el filtrado de diferidas en ambos modos y durante el reintento C7, los códigos de salida de pass^k y la supresión de resúmenes con guardrail de stream. [Diseño](../architecture/design.md#2026-11-27--correcciones-de-qa-w33a) |
| Ola 33 · Modo puente para la búsqueda de tools (propuesta 1) | Candidato implementado. Search mantiene fija la lista ofrecida y emite el nombre y descriptor internos en C7 y Chat. El loopback comprueba los bytes del array, el thinking firmado y un solo efecto tras la aprobación. G3 obtuvo 4.655 tokens de caché en Haiku 5.5 y 2.798 en Luna en la petición posterior a la búsqueda. Ocho peticiones, 0,001387675 USD a tarifas publicadas. [Guía](../guides/tools-and-output.md#keep-tool-declarations-fixed-with-bridge-mode) · [Sonda](../../test/support/live_qualification/README.md#fixed-tool-bridge-wave-33) |
| Ola 33 · Fiabilidad, argumentos y simulación en Eval | Implementado como candidato. Report v4 con pass@k y pass^k por caso y suite, gate `--min-pass-all` y crédito por campo. TestModel en ambos roles reproduce cassettes v3/v4. Pasan 203 focales con PostgreSQL privado y 4119 casos de `bin/check --partitions 9`. G3 con Haiku 5.5 como usuario y TestModel como target grabó dos peticiones y reprodujo los mismos intercambios por 0,0000589 USD estimados. [Diseño](../architecture/design.md#2026-11-27--fiabilidad-argumentos-y-simulación-en-eval-ola-33) · [Guía](../guides/testing.md#simulate-the-user) |
| Ola 33 · Contratos de migración y del código generado | Implementado. Migración unificada estable con DDL fijo por versión publicada. Los instaladores SQL deprecados tienen retirada en 4.0. Las goldens verifican las llamadas emitidas. Pasan 206 focales con PostgreSQL privado, incluido el esquema Store y Memory de 2.3.0, y 148 pruebas del host Phoenix generado. `bin/check --partitions 9` pasa con 4.106 casos, `docs-links` y `package-match`. El índice del TAR enlaza al diseño en GitHub. [Diseño](../architecture/design.md#2026-11-27--estabilidad-de-la-migración-y-del-código-generado-ola-33) · [Soporte](../guides/support.md#api-stability) |
| Ola 33 · Heap transitorio al reanudar C7 (LOAD-w26, hallazgo 3) | Implementado. Server y worker liberan el diario temporal antes del efecto, reutilizan el historial validado y el Writer hiberna tras tramitar el intent Frame3. En PostgreSQL 17.4 privado en disco, el delta VM durante la espera pasó de 113 a 38 MB a 128 resumes y de 500 a 181 MB a 512. El alcance de la medida es TestModel y un turno aprobado con una tool. [Diseño](../architecture/design.md#8-persistencia-y-continuaciones-c7-aprobación-y-continuación-persistidas) |
| Ola 32 · Correcciones de QA-w32a (H1–H5) | Implementadas. La regresión de Budget sincroniza dos esperadores con el propietario del lock en SQL Sandbox. El pool ordinario cubre el rechazo inmediato dentro de la transacción y conserva las cotas. Regresiones para diagnósticos de catálogo, MCP local sin pin, entrega de timers en ETS y PostgreSQL y bandejas mixtas en el chat generado. [Sandbox](../guides/testing.md#settle-a-development-budget) · [Recovery](../guides/migration.md#schedule-durable-timer-deferrals) |
| Ola 33 · Seguimientos programados (propuesta 3) | Implementación candidata en ETS y PostgreSQL con migración unificada 1. `follow_ups_test.exs` comprueba chat activo, restauración del dueño, dos entregas para una referencia, Budget, límites y borrado. Una app de prueba en PostgreSQL 17.4 espera el vencimiento con el reloj real. [Migración](../guides/migration.md#enable-scheduled-follow-ups) |
| Ola 32 · Presupuesto y ventanas de stream (LOAD-w26, hallazgos 2 y 4) | Implementado. Budget acota la entrada al pool por cuenta y prepara las reservas por conexión. PostgreSQL privado en disco comparó 256 recibos con cargos, subtotales, liberaciones y retenciones desconocidas. Con pool 32 se observaron hasta dos esperas al lock asesor frente a 32 en la base. StreamGuard agrupa las actualizaciones SHA-256 con el mismo protocolo de ventanas. En 16 turnos de 64 deltas con ventana de 32 B, las actualizaciones bajaron de 1.040 a 144. [Presupuesto](../guides/models-and-limits.md#isolate-budget-database-connections) · [Carga de stream](../guides/observability.md#reviewed-stream-load) |
| Ola 32 · Adopción de catálogo, Budget y continuaciones (F2, F4–F6, F11–F14) | Diagnóstico del callback del lock, conexión MCP fijada candidata al arrancar y controles en `deftool/3`. El barrido de timers cuenta confirmación y entrega por separado. Guías de borrado por sujeto, recordatorios y coste estimado en TestModel. Regresiones con ETS, MCP local y PostgreSQL privado. Comparadores de importes para 3.x. [Migración](../guides/migration.md#update-adoption-checks-and-fixtures) |
| Ola 32 · Instalación y chat Phoenix (ADOPTION-w32 F1–F3, F7–F10, F15) | Implementado. App Phoenix 1.8 con PostgreSQL 17.4 privado y TestModel, compilación estricta tras instalación y tras generación, reversión del esquema nuevo y Doctor desde la CLI. La suite distingue el demo y el perfil del repositorio conserva las sondas de timeout. Se comprueban Recovery con el dueño parado y el catálogo de actualización. [Secuencia](../guides/getting-started.md#generate-a-phoenix-chat) · [Migración](../guides/migration.md#update-a-generated-phoenix-chat) |
| Ola 32 · Rendimiento de Recovery (LOAD-w26, hallazgo 1) | El barrido revoca claims con una lectura previa al CAS y reutiliza la sentencia de página de PostgreSQL. Sonda LOAD-w26 con PostgreSQL 17.4 en disco, 10.000 claims, 100 vencidos, tres réplicas y 600 páginas. Lecturas de diario 792 → 532, sentencias por página 4,87 → 4,32, CPU SQL 866 → 424 ms, p95 por página 1,87 → 1,43 ms y mediana de reducciones por página activa 8,77 M → 5,63 M. Los 100 vencidos conservan recibos idénticos entre pasadas. El p95 global incluye las páginas vacías. |
| Ola 31 · Correcciones de QA-w31a (H1–H8) | Implementadas. Regresiones de AG-UI con una bandeja mixta, cupo y descarte de ramas en ETS y PostgreSQL, historial de fallos sin C7, guardia de downgrade y preflight del índice, diagnóstico de Budget v2 y espacios Unicode. [Migración](../guides/migration.md#apply-the-wave-31-qa-fixes) |
| Ola 31 · Cierre de la ventana 3.0 (propuesta 1) | Implementado en la copia de la ola. Contratos candidatos, manifiesto y plantillas alineados. Focales con ETS y PostgreSQL privado y consumidor `gen-live` con y sin autenticación. Hex verificado con caché disponible y vacía. [Migración](../guides/migration.md#update-the-final-30-candidate-contracts) · [Gate local](verification.md#rutina-local-bincheck) |
| Ola 31 · Esperas temporizadas (propuesta 9) | Implementación candidata en ETS y PostgreSQL con migración unificada 3. Pruebas de subida desde v2, vencimiento al límite, suministro temprano, borrado, paginación y dos réplicas. El escenario de caos mata el nodo iniciador y reanuda tras la partición. Recovery entrega desde el acuse fresco o el recibo de la misma revisión lista en un barrido posterior. [Migración](../guides/migration.md#schedule-durable-timer-deferrals) |
| Ola 30 · Borrado e inventario por sujeto (propuesta 5) | Implementado con contrato candidato. ETS y PostgreSQL inline y segmentado cubren barreras, inventario y caducidad. Eval conserva el acuse de exportación pendiente. La sonda de caos borra un Flow y verifica el cerco desde otra réplica. [Migración](../guides/migration.md#erase-a-conversation-by-subject) · [Arnés G3](../../test/support/live_qualification/README.md#erasure-while-a-provider-request-is-in-flight) |
| Ola 28 · Manifiesto de API estable (propuesta 1) | Inventario v1 generado de módulos estables, aridades, defaults y campos, callbacks, validadores seleccionados y Telemetry. ExDoc y la suite verifican las anotaciones por función. El ensayo de despliegue y el caso G3-w28 de Luna con Lifeline respaldan `Jobs.Durable.recovery/2`. El catálogo, las reglas por argumento y las demás variantes con evidencia parcial conservan el nivel candidato. [Diseño](../architecture/design.md#3-mapa-de-módulos-y-estabilidad) · [Migración](../guides/migration.md#check-the-api-stability-tier) |
| Ola 29 · AG-UI (propuesta 10) | Codificador puro candidato, fijado a AG-UI 1.0. Secuencias completas, propiedades de orden y privacidad y reanudación con un Server C7 offline. Cliente oficial 1.0.5 en Node 26 sobre el SSE de la receta. Pendiente la adopción en consumidores desplegados. [Receta](../guides/recipes/framework-integrations.md#serve-ag-ui-from-phoenix) |
| Ola 33 · Actividad y resúmenes AG-UI (propuesta 2) | Implementación candidata. Chat proyecta los hijos observados y los Jobs. El redactor de resúmenes se habilita por intento. Pasan 271 focales con PostgreSQL privado y siete streams SSE con el cliente oficial 1.0.5, incluida la pausa C7 con un resumen final. ReqLLM stock cualificado en loopback con respuestas completas y SSE fragmentado. [Migración](../guides/migration.md#render-ag-ui-activity-and-summaries) |
| Ola 29 · Huella y candado de despliegue (propuesta 1) | Implementado. Regresiones offline de huella, lock y entrega Oban con aprobación heredada. La adopción con un proveedor real queda pendiente. [Migración](../guides/migration.md#lock-durable-agent-definitions-before-deployment) |
| Ola 30 · Declaraciones MCP fijadas (propuesta 2) | Candidato implementado. El lock reproduce la huella offline y la conexión diagnostica la deriva. ETS y PostgreSQL privado reanudan la aprobación tras un cambio de descripción. El SDK TypeScript 2.4.0 en loopback comprueba dos cambios entre tres arranques. Pendiente la adopción en despliegues propios. [Guía](../guides/mcp.md#pin-an-mcp-tool-catalogue) · [Sonda](../../test/support/mcp_sdk_interop/README.md#pinned-catalogue-drift) |
| Ola 29 · Negociación y formularios MCP en C7 (propuesta 2) | El cliente HTTP sondea julio y negocia con peers anteriores. C7 liga la revisión, confirma cada ronda y autoriza un único reenvío con estado opaco. El Plug de julio consume aprobaciones autenticadas por CAS en un Store compartido. OAuth aporta helpers candidatos de descubrimiento, PKCE e identidad del emisor. Loopback cubre el SDK TypeScript 2.4.0 en dos direcciones, cambios de réplica y pérdida de acuse con ETS y PostgreSQL privado. [Migración](../guides/migration.md#migrate-mcp-http-negotiation-and-input) · [Sondas](../../test/support/mcp_sdk_interop/README.md#input-rounds-on-july-2026) |
| Ola 28 · Correcciones de QA-w28c | Implementadas para borrado con tareas externas, claims de fallos confirmados, edición de aprobaciones, validación de catálogo, límites estrictos, MCP y tooling. Regresiones con ETS, PostgreSQL privado y HTTP local. La renovación caliente de un agente con ámbito usa cinco sentencias en PostgreSQL, incluido el bloqueo de la lápida. [Migración](../guides/migration.md#apply-the-wave-28-qa-fixes) · [Carga de renovaciones](../guides/observability.md#continuation-lease-renewals) |
| Ola 29 · Nivel de servicio, TTL y canario Background (propuestas 6 y 7) | Implementado en la copia de la ola. OpenAI admite niveles y TTL compatibles sobre ReqLLM 1.31.0. Embeddings acepta una tarifa del host. G3 obtuvo HTTP 200 en Luna Flex y Priority, con niveles devueltos `flex` y `fast` y un coste estimado de USD 0,000009. Anthropic `speed` requiere soporte de envío en stock. `bin/check --partitions 9 --chaos` pasó con 3.964 casos offline y una ronda de caos. El canario `285f467` pasó R1.2 (9), Background (3) y la suite offline. [Migración](../guides/migration.md#configure-provider-pricing-options) · [Canario](verification.md#canario-de-reqllm-main) |
| Ola 29 · Migración unificada y nivel de formato (propuesta 3) | Implementado. La migración reúne los adaptadores PostgreSQL. El instalador y upgrade generan la misma entrada y Doctor muestra el esquema pendiente. El nivel 1 incluye todo el formato de 3.0.0. StreamData prueba el límite de escritura y el rechazo de lectura con una característica futura sintética. PostgreSQL verifica instalaciones frescas y heredadas de SQL 5 y 6, segmentos y el CAS auditado. [Migración](../guides/migration.md#upgrade-postgresql-and-roll-out-a-store-format-level) |
| Ola 28 · Autorización HTTP y API Tasks en MCP (propuesta 6 y QA-w28a H1) | Implementado. El cliente devuelve desafíos Bearer tipados y el Plug sirve metadatos RFC 9728 con autorización del host. Finch, Mint y el SDK oficial de Python 2.2.0 en loopback cubren el desafío y la rotación explícita. `MCP.Client.Tasks` distingue IDs olvidados. M2 conserva la incertidumbre tras cancelar y la cierra por CAS con evidencia independiente y un solo despacho. [Migración](../guides/migration.md#handle-mcp-authorization-challenges) · [Conciliación](../guides/mcp.md#reconcile-a-task-the-peer-no-longer-knows) |
| Ola 28 · Embeddings y rerank (propuesta 7) | API candidata sobre stock con una reserva por petición, uso cualificado y trazas GenAI. Loopback con OpenAI, Google y Cohere, tools sync y stream con TestModel, y restauración C7 en ETS y PostgreSQL privado. G3 pasó una petición en OpenAI y otra en Google. Subtotal stock de USD 0,000001 y un coste desconocido. Rerank real queda pendiente de una credencial compatible. [Cualificación](../guides/models-and-limits.md#qualify-embeddings-and-rerank) |
| Ola 28 · Catálogo y censo de versiones (propuesta 2 y ensayo de adopción) | API candidata. Chat generado, Jobs y workflows usan la versión guardada. Se prueban versiones ausentes, binding incompatible, adopción explícita y censo de varios ámbitos. [Migración](../guides/migration.md#deploy-versioned-definitions-and-recovery-policies) |
| Ola 27 · Correcciones de adopción de la ola 26 (1–3, 5–8 y 10–12) y QA-w26b (P3-2 y P3-4) | Implementadas. Regresiones de Jason sin Decimal, conciliación Ash, techo del plan con PostgreSQL privado, cierre CAS del Server, dependencias y admisión del chat generado, proyectores de Classifier, efectos confirmados de CodeMode y captura C7. Las recetas cubren tres réplicas, AI SDK y Livebook. [Migración](../guides/migration.md#apply-the-wave-26-adoption-fixes) |
| Ola 27 · Correcciones QA de la ola 26 | Implementado. Regresiones de admisión y recuperación C7, headroom de WrapUp, prefijo por JSON y Server, cobertura del clasificador, avisos de Doctor y recetas. Evidencia offline con ReqLLM stock y el Store de pruebas. [Migración](../guides/migration.md#apply-the-wave-26-qa-fixes) |
| Ola 27 · Retirada de modelos en Doctor (propuesta 11) | Implementado. La fila opcional `model.lifecycle` usa el estado efectivo y las fechas de LLMDB. Regresiones de retirada ya efectiva, fecha futura desde la config del host, alias, modelo activo y privacidad. [Diagnóstico](../guides/troubleshooting.md#inspect-an-installation) |
| Ola 27 · Canario de ReqLLM main (propuesta 12) | Implementado. El 2026-11-26, `285f467` pasó la compilación estricta, R1.2 (9/9) y la suite offline (3788 pases, 355 exclusiones). Se verificaron los hashes del pin y lock del checkout. [Verificación](verification.md#canario-de-reqllm-main) |
| Ola 27 · Respuestas de modelo diferidas (propuesta 5) | future. Diseño C7 de envío con acuse, consulta por ID y espera de Jobs con `retry_at`. Pendiente de una versión oficial de ReqLLM con ambas APIs y de su cualificación. [Diseño](../architecture/design.md#respuestas-de-modelo-diferidas-future) |
| Ola 27 · Veredictos y cierre (propuestas 8 y 10) | APIs candidatas implementadas. La segunda opinión comparte acciones entre Judge, guardrails de clasificador y Eval. C7 registra la evidencia del actor en su CAS de aprobación y reanuda sin revisión. WrapUp proyecta un cierre sin tools de función en sync, stream y C7 raíz ante los límites efectivos. El guard de proyección se mantiene en Composition y Flow durables. Pruebas offline de los límites duros, reanudación y pérdida de acuse. Adopción y cualificación de proveedor pendientes. [Revisión](../guides/durability-and-approvals.md#automate-a-persisted-approval) · [Cierre](../guides/models-and-limits.md#close-before-a-run-limit) |
| Ola 27 · Céntimos y cobertura del presupuesto compartido (propuesta 3) | Implementado como API candidata. Pruebas offline de Media, tools en sync y stream y rechazos C7 con ETS. PostgreSQL privado comprueba una cuenta compartida, reservas inciertas y saldos anteriores. A 256 intentos, una sentencia de reserva y una liquidación sin lock de cuenta para cargos dentro de la reserva redujeron el p95 directo de 405 a 218 ms. El pool de Budget de cuatro conexiones acotó los esperadores a cuatro. Pendiente evidencia de facturación real. [Migración](../guides/migration.md#enable-a-shared-spend-budget) |
| Ola 27 · Prefijo del razonamiento preservado (propuesta 1) | Implementado para Claude Messages con thinking preservado y GPT-6.2+ Responses. Loopback reproduce 400 y descarte con stock ReqLLM. G3 de la ola 27 confirmó el 400 y su corrección en Haiku 5.5, más Luna como control. [Migración](../guides/migration.md#preserve-prefix-bound-reasoning) |
| Ola 28 · Ampliación G3 (propuesta 4) | 17 casos reales sobre la base `996a66d` con el arreglo del schema vacío. GPT‑6.2 Sol devolvió `prefix_mismatch` en JSON y SSE. Fable 5.2 aceptó Search, Skills y Summary, con 400 en el control de prefijo obsoleto. Decisions con Luna. Judge, WrapUp y CodeMode con Luna, Haiku y Gemini. Guardrail SSE y Lifeline sobre una petición de Luna. Budget PostgreSQL concuerda con el cargo de OpenRouter. La revisión de factura queda manual. MCP Tasks pasó con el SDK oficial local y SSE. [Arnés G3](../../test/support/live_qualification/README.md#wave-28) |
| Ola 27 · MCP Tasks sobre el contrato de efecto (propuesta 7) | Cliente candidato opt-in en HTTP `2026-07-28`. Loopback prueba negociación, fallback síncrono, cancelación y cortes. C7 raíz concilia por ID remoto con ETS y PostgreSQL privado inline y segmentado. Si se pierde el acuse inicial no hay ID que recuperar. Pendientes la cualificación con un peer externo y la publicación desde un backend de Jobs. [Guía](../guides/mcp.md#call-long-running-mcp-tools) |
| Ola 27 · Asignaciones en C7 y guard de stream (LOAD-w26, 3–4) | Implementado. La raíz recibe el ID del claim, el ámbito comparte la proyección inicial de uso y el guard calcula huellas sobre ventanas aceptadas. Con PostgreSQL 17.4 privado y 1.000 conversaciones, el heap transitorio del worker y del scope bajó a 22,0 y 13,7 kB. Las pruebas de control, admisión y cuota de media sincronizan las fronteras de plazo. [Censo y cargas](../guides/observability.md#continuation-transition-load) |
| Ola 27 · Política de recuperación, Jobs e índice (propuesta 6, LOAD-w26 y ADOPTION-w26) | Implementado. Política v1 con autorización C7, intento vinculado de lectura, consulta de escritura y cierre de incertidumbre solo de modelo. Lifeline reanuda la misma entrega tras perder el nodo. Una espera desconocida de gasto inicial se vuelve a comprobar sin intervención. Recovery rota ámbitos y despierta revisiones listas con autorización. ETS y PostgreSQL inline y segmentado verifican índice SQL 6, expiración y despertar tras reinicio. A 10.000 claims, 100 vencidos y tres réplicas, el barrido pasa de 30.267 a 563 lecturas de diario. Las entregas descartadas y la preparación sin evidencia quedan para el operador. [Migración](../guides/migration.md#enable-automatic-recovery-for-oban-jobs) |
| Ola 26 · Integraciones Ash, Broadway y Livebook (propuesta 11) | Implementado en el checkout. `exagent_ash` adapta acciones públicas con actor y tenant del host. `kino_exagent` renderiza resultados y usa el reductor de chat. Broadway liga la demanda al presupuesto y confirma la admisión durable antes del ACK. Pruebas con Ash 3.38.1 y ETS, Kino 0.19.1 con Server y TestModel, y Broadway 1.3.1 con Oban y PostgreSQL 17.4 privado. Paquetes candidatos, pendientes de adopción. [Guía](../guides/recipes/framework-integrations.md#livebook-and-ash) |
| Ola 26 · Presupuesto monetario compartido (propuesta 8) | Implementado como API candidata. Las pruebas cubren admisión previa a C7, intentos de Fallback, subtotales de streaming, reservas pendientes entre ventanas, dos pools PostgreSQL 17.4 privados y aplazamiento de Jobs con Oban. Precio de factura y adopción real pendientes. [Migración](../guides/migration.md#enable-a-shared-spend-budget) |
| Ola 25 · Casos de regresión desde producción (punto 10) | Implementado. `Eval.Case.from_run/2` proyecta el terminal confirmado con redactor explícito. `ExAgent.Case` usa TestModel y aserciones cualificadas. Las pruebas cubren run y stream, una muestra de Eval Online y un registro C7. La sonda de guía reproduce el fallo de aplicación y su corrección con el mismo cassette v4. [Guía](../guides/testing.md#turn-a-production-failure-into-a-ci-case) |
| Ola 25 · OpenTelemetry GenAI v0.1.0 (propuesta 6) | Implementado. Pruebas de spans y métricas en memoria y OTLP por Collector 0.162.0 local cubren workflows, compactación, Fallback, recuento por despacho y privacidad. Memory y Plan tienen pruebas de spans. Los totales de tokens sin evidencia se omiten. [Migración](../guides/migration.md#move-dashboards-to-genai-v0-1-0) |
| Ola 24 · Reanudación ligada a la aprobación (punto 1) | Implementado. La transacción encola la referencia v1 de la decisión. Server y el CAS del claim comprueban su identidad. ETS y PostgreSQL 17.4 privado inline y segmentado reproducen A después de aprobar B. Gen-live prueba el descarte de A y de jobs sin referencia con y sin autenticación. [Migración](../guides/migration.md#bind-queued-chat-resumes-to-their-approval) |
| Ola 24 · Flow con manifiesto (punto 7) | Implementado. El CAS de creación confirma los elementos en orden. ETS y PostgreSQL 17.4 privado inline y segmentado reabren tras matar al dueño y reintentan solo la hoja perdida. Las pruebas cubren la pérdida del ACK de creación, IDs y tamaño inválidos, cassette v4, veto, cancelación y lectura de Frame11 previo. [Migración](../guides/migration.md#map-a-flow-over-a-list) |
| Ola 24 · Telemetry por intento de modelo (punto 6) | Implementado. Las regresiones cubren hojas y reintentos en buffered, stream y C7 con ETS, además de cassette, disponibilidad del uso, cancelación y series con el reader OTel local. [Migración](../guides/migration.md#measure-model-attempts) |
| Ola 24 · Noveno ensayo de adopción (2–11) | Límites por turno persistibles, uso cualificado en Jobs, namespace en telemetría, Doctor para Jobs, codec de Fallback, errores de salida, Eval con destino, uso honesto de TestModel y recetas de recuperación, presupuesto y SSE. Las regresiones cubren el guard de C7, ETS y PostgreSQL 17.4 privado. [Migración](../guides/migration.md#operate-tenant-jobs-and-http-turns) |
| Ola 23 · Correcciones de QA de la ola 22 | Implementadas. PostgreSQL 17.4 privado verifica que el cargo vivo mantiene TPM, que Doctor y los limitadores detectan la deriva de `settled` y que la reparación mantiene la concurrencia. Los perfiles normalizan MIME en los dos modos. Stdio devuelve `-32601` y HTTP conserva las reglas de cada revisión. La guía de Memory distingue los frames sin política persistida. [Migración](../guides/migration.md#share-provider-quotas-in-postgresql) |
| Ola 23 · Chat y adopción offline (4–9) | Implementado. `Server.turns/2` proyecta cola y turno vivo sin contenido. El chat cancela por ID y recupera recibos tras remontar. Se prueban la proyección, ambas goldens, PostgreSQL privado, labels de hijos, cuota por hoja y rechazo de referencias antes de IO. Las guías muestran caché MCP y notas versionadas. [Migración](../guides/migration.md#phoenix-chat-and-job-integrations) |
| Ola 22 · Plazo y saturación de activación (auditoría 6) | Implementado. `ensure/3` y `call/4` acotan el lookup y la activación. El reintento de `call/4` usa el plazo original. Las regresiones comprueban la limpieza de la consulta, el plazo del reemplazo y los acuses de saturación. El 2026-11-26 pasaron 3.486 pruebas offline en nueve particiones. [Migración](../guides/migration.md#handle-conversation-activation-limits-and-deadlines) |
| Ola 22 · Cassettes, MCP y memoria (auditoría 5, 9 y 10) | Implementado. Cassette v4 prueba replay en orden inverso y conserva lectores v1–v3. Veinte llamadas MCP comparten una lectura paginada en loopback. Se prueba el aislamiento de credenciales y la recuperación de la lectura. La cota incluye todo el bloque de memoria. ETS y PostgreSQL 17.4 privado verifican que C7 rechaza la deriva desde una política vacía y los registros publicados se restauran. |
| Ola 22 · Cancelación y parada ordenada (puntos 1 y 2) | Implementadas. Cola, turno activo y pausa publican su estado de cancelación. La parada confirma la salida y las cancelaciones vigentes. Las regresiones cubren recibos reabiertos y un efecto activo en ETS y PostgreSQL, más Eval Online y el chat generado. [Migración](../guides/migration.md#read-cancellation-and-orderly-stop-acknowledgements) |
| Ola 21 · Cancelación de cola recuperable (punto 1) | Implementada. El CAS deja un terminal con revisión en el recibo hasta su caducidad. ETS y PostgreSQL 17.4 privado cubren la reapertura y ambos órdenes de cancelar y arrancar. Se prueban acuses ambiguos, diarios v1 y v2, Eval Online y el chat generado. [Migración](../guides/migration.md#recover-a-queued-cancellation-by-its-admission-key) |
| Ola 21 · Esperas de activación (punto 3) | Implementado. Con 257 llamantes y la factoría detenida se midieron 128 esperas y 129 monitores. Las pruebas pierden el acuse con OTP en cola e inicializando. Dos peers conectados comprueban la consulta del dueño durante restore. `bin/check --partitions 9` pasó 3.412 pruebas offline. [Migración](../guides/migration.md#cancel-turns-by-receipt-and-bound-cold-activation) |
| Ola 22 · Referencias, despacho y cuota por hoja (auditoría 7–8 y QA A) | Implementado. Perfiles de adaptadores y TestModel, MIME canónico, admisión de toda la rama en buffered y stream, y códec stock verificado por loopback. OTel comprueba redacción, entrada al adaptador y bridge. Cuota local inmediata opt-in respeta FIFO. ETS y PostgreSQL 17.4 privado cubren C7. El caso real de PDF sigue opt-in. [Migración](../guides/migration.md#use-gemini-provider-file-references) |
| Ola 21 · Fallback por cuota y trazas (2 y 5) | Implementado para buffered y stream. Denegaciones confirmadas, acuses ambiguos, Jobs con Oban y PostgreSQL privado y enlaces C7. Exportador OTel local y ReqLLM stock por loopback. [Migración](../guides/migration.md#route-fallback-around-quota-refusals) |
| Ola 21 · Caché de declaraciones MCP (punto 7) | Implementada en el cliente, con límites de bytes y entradas y aislamiento por sesión y credencial. Dos llamadas de julio a tres páginas hacen tres listados y dos llamadas. Loopback HTTP y stdio verifican rotación e invalidación. ETS y PostgreSQL privado cubren el cambio de huella C7 desde un cliente con caché activa. [Migración](../guides/migration.md#use-mcp-tool-catalogue-caching) |
| Ola 21 · Referencias a archivos de proveedor (punto 8) | Implementado para PDF de Gemini. HTTP y SSE stock verifican URI y MIME. La admisión comprueba Fallback y el modelo efectivo. Traspasos y C7 verifican permiso, procedencia y restauración en ETS y PostgreSQL 17.4 privado inline y segmentado. El caso real de Gemini queda opt-in. [Migración](../guides/migration.md#use-gemini-provider-file-references) |
| Ola 22 · Recuperación C7 y cuota (auditoría 3/4 y QA B P3) | Implementado. La lectura de un efecto proyecta el binding de su hoja. La referencia terminal conserva los pasos y sirve para leer por `resume/3`. Los Jobs muestran causa tipada y hora de reintento, y retienen el claim si falta SQL 1. ETS y PostgreSQL 17.4 privado cubren autorización, lecturas terminales, Oban y reparación de columnas e índices con Doctor. [Migración C7](../guides/migration.md#recover-or-close-a-lost-workflow-model-request) · [Migración Jobs](../guides/migration.md#defer-durable-jobs-on-provider-quota) |
| Ola 20 · Eval, terminales y telemetría (2, 5 y 7, y adopción 4) | Implementado. Cobertura de notas emitidas y gate pareado con evidencias. JSON v1–v3, JUnit y stderr verifican cobertura y diagnóstico de replay. Event v2 conserva la rama en PubSub y el búfer con ETS y PostgreSQL privado. Store, cuota y traspaso tienen series acotadas. [Migración](../guides/migration.md#evaluation-baselines) |
| Ola 20 · Jobs, TestModel y Flow (3, 5, 7) | Implementado. Jobs C7 aplaza el primer rechazo de cuota certificado y expone la causa. PostgreSQL 17.4 privado con Oban verifica la espera, la caducidad y la seguridad al repetir entregas. TestModel declara audio en traspasos C7. El error de preflight nombra el callback y Flow documenta opciones y validadores puros. [Migración](../guides/migration.md#defer-durable-jobs-on-provider-quota) |
| Ola 19 · Estabilidad de la verificación | Fixtures de ReqLLM, Eval y OTel sincronizados por señales. Tres checks de nueve particiones consecutivos en tmpfs, uno con dos schedulers. Cada uno registra 3.373 pases y 186 exclusiones. Los TAR tienen distinto orden. Las regresiones rechazan cambios de contenido, cabeceras, inventario, metadatos y checksum. [Verificación](verification.md#rutina-local-bincheck) |
| Ola 19 · Correcciones de QA | Se reintenta la liquidación compartida con el mismo ID, backoff acotado y telemetría. Flow explica cuándo falta declarar pureza. Los namespaces de pruebas PostgreSQL usan IDs aleatorios. La guía de traspaso precisa presupuesto y nombres. Pasan 34 pruebas focales, dos pasadas de 16 casos sobre la misma base PostgreSQL 17.4 privada y ocho sondas offline de audio. |
| Ola 19 · Audio en traspasos | Implementado. Permiso explícito por destino y presupuesto de adjuntos compartido. C7 certifica permiso y vista. Pruebas del WAV en HTTP y SSE stock, Fallback, alteración del diario y recuperación en ETS y PostgreSQL 17.4 privado inline y segmentado. El caso real de traspaso queda pendiente de ejecución opt-in. [Migración](../guides/migration.md#grant-audio-on-a-handoff) |
| Ola 19 · Catálogo MCP por principal (punto 2) | Implementado en los dos perfiles HTTP. La política acotada rige listado, lectura y despacho. Los cursores se validan entre dos réplicas con la vista actual. Las pruebas cubren revocación, rotación de credenciales, rechazo confirmado y conciliación C7 con ETS y PostgreSQL 17.4 privado. [Guía](../guides/mcp.md#authorize-the-catalogue-per-principal) |
| Ola 19 · Cuota de proveedor entre réplicas | Implementada. Dos limitadores Registry con pools independientes comparten RPM, TPM, concurrencia y cooldown en PostgreSQL 17.4 privado. ETS y PostgreSQL verifican plazo, ACK antes del intent C7 y conservación de uso. Fallback reserva por intento en ambos modos. El host instala el esquema y limpia caducados. [Migración](../guides/migration.md#share-provider-quotas-in-postgresql) |
| Ola 18 · Correcciones de QA | Implementadas. Eval informa reclamos no confirmados. Sandbox acota la consulta y confirma el error en C7. Igniter usa directorios del host y Doctor comprueba SQL 4 sin leer diarios. Ocho regresiones rojas en la base, 176 pruebas focales con PostgreSQL 17.4 privado y 25 del consumidor `gen-live` con Node. |
| Ola 18 · Carga de Eval y limpieza del puente ReqLLM | Implementado. El índice resuelve la saturación sin recorrer plazas ocupadas. A 256 plazas, el p95 de rechazo baja de 26,53 ms a 2 µs. El drenaje con OTLP local pasa de 11,94 a 9,17 ms. Las regresiones verifican la reserva y el acuse acotado. El test del puente espera la muerte del worker de petición antes de cerrar el socket. [Medición](../guides/observability.md#online-evaluation-under-load) |
| Ola 18 · Identidad y evidencia de Eval | Implementado. El gate usa notas y errores confirmados. Las pruebas de estadística y CLI cubren abstenciones y JSON v1–v3. ETS y PostgreSQL 17.4 verifican la partición C7 de origen, la rotación de caducidad y las reservas de exportación heredadas. Migraciones y límites en la guía. |
| Ola 18 · Sexto ensayo de adopción (1–2, 6–12) | Los generadores resuelven módulos por identidad y comunican fallos de CLI. El chat guarda el índice de TestModel. Regresiones de rutas, goldens y `gen-live` con PostgreSQL privado. Las guías cubren dos réplicas, veto de salida durable, actor dentro del tenant, alcance del listado C7, exportación y gate Eval y retención de audio. |
| Ola 18 · Contratos operativos (3, 8–10) | Consultas de Sandbox confirmadas como error de tool, proyección única de Jobs, espera positiva, plazos OTP de control y audio en el perfil efectivo. Regresiones en Sandbox C7 y Jobs con ETS y PostgreSQL 17.4 privado, admisión de Server, limitador suspendido y perfiles Gemini y Fallback offline. |
| Ola 18 · Cuota y páginas de eventos | Implementado. Esperas FIFO indexadas, un temporizador de vencimiento y paginación por secuencia. Pruebas de carreras, huecos y límites de página. Registry permite cuotas dinámicas por tenant con reapertura C7. Con la lista compacta y promoción al árbol, la VM en barrera baja de 206,4 a 186,0 kB por conversación. Tres pares de sondas offline. [Medición de Server](../guides/observability.md#offline-load-measurements) · [Cuotas](../guides/models-and-limits.md#share-a-provider-quota-across-runs) |
| Ola 18 · Escrituras C7 protegidas | Implementado. El CAS reutiliza el JSON validado y estabiliza el primer corte del historial serializado. El `finish` segmentado baja de 9.575 a 5.297 B y el WAL por CAS de 29,51 a 28,58 kB. Tres pares en PostgreSQL 17.4 privado, lectura del manifiesto v3 en ambos sentidos, rebuild y Doctor. [Medición](../guides/observability.md#optional-segmented-store) |
| Ola 16 · Plazo de cuota | Implementado en el scope común. Pruebas de limitador suspendido, permisos vencidos, liquidación tardía, varios intentos de Fallback y recuperación C7 en `rate_limiter_test.exs`, `flow_runtime_test.exs` y `continuation_model_recovery_test.exs`. Cuota local al nodo. |
| Ola 16 · Comparabilidad de Eval | Hecho. JSON v3 vincula casos y evaluadores versionados. El gate usa pares comprobados y distingue falta de evidencia de una regresión. Tests de estadística, fixtures, escenarios y Eval.Online cubren cambios de criterio, pares parciales y baselines heredados. Migración en la guía de evaluación. |
| Ola 14 · Espera y aviso de Jobs | Ambos backends publican `Jobs.Job`. El host elige los avisos y los lectores observan el resultado. `jobs_test.exs` cubre lectores concurrentes. PostgreSQL 17.4 privado verifica el recibo y la entrega por Oban en 35 pruebas de Jobs, Store segmentado y Eval durable. `gen-live` pasa 21 pruebas con actividad del aviso en el chat. |
| Ola 12 · MCP HTTP sin sesión | Perfil opt-in `2026-07-28` con discovery, actor por petición, cabeceras cotejadas y versión ligada a C7. `modern_http_test.exs`, `continuation_binding_test.exs` y la sonda TypeScript 2.4.0 cubren dos réplicas y ambos sentidos. La ola 27 añade Tasks al cliente una vez acreditado el ID remoto. |
| Ola 18 · Acuses y retorno MCP (K2, K3) | Implementado en stdio y ambos perfiles HTTP. Los tests de Client, Server, Plug y Trace distinguen pérdida de acuse, proyección por nombre y rechazo local del esquema. C7 concilia el efecto una sola vez en ETS y PostgreSQL 17.4 privado. [Migración](../guides/migration.md#handle-process-and-mcp-acknowledgements) |
| Ola 16 · Credenciales y trazas MCP (6–7) | Implementado. El callback HTTP rota el token en el cliente vivo con plazo y cotejo del principal. Las trazas W3C respetan la confianza del actor autenticado. Receta en ambos perfiles, reconciliación C7, pruebas de plazos y trazas por loopback, y sonda TypeScript 2.4.0 mediante su API de metadata. TLS y OAuth quedan en la integración del host. |
| Ola 12 · QA funcional | Corregidos los seis hallazgos en resultados de Composition/Flow, recuperación y reconciliación C7, guardrails, chat generado y terminales documentados. Regresiones en esquema, demanda, Jobs, restauración publicada y el arnés `gen-live` con PostgreSQL privado. |
| Ola 11 · Adopción OTP y CLI | Hecho. Informes Eval privados por defecto y diagnóstico de Usage por campo. Guías ejecutadas con TestModel. La CLI conserva el archivo anterior con Ctrl-C real y al vencer el plazo. |
| Ola 8 · Salida aceptada en el chat | Hecho. La página visible y el chat esperan el resultado de validadores, funciones y guardrails de salida. Dos lectores, reconexión, reintentos, Session y restauración C7 cubiertos en las pruebas del generador, `server_history_page_test.exs` y `output_function_test.exs`. La evidencia de presentación dura mientras la conserve el dueño. |
| Ola 8 · Procedencia y privacidad de memoria | Hecho. Lectura por tool en sync, stream y C7, precarga explícita y restauración de una aprobación de la versión previa en `memory_capability_test.exs`. `memory_postgres_test.exs` verifica los dos canales de Ecto con PostgreSQL 17.4 local. El host fija la política de sus definiciones activas antes de actualizar. |
| Ola 8 · Acuses de procesos y MCP | Corregidos los ocho hallazgos en parada, resolución remota, steering, stdio/HTTP, C7 y chat generado. Evidencia en `conversations_test`, `conversations_cluster_test`, `mcp/client_test`, `mcp/continuation_binding_test` y las goldens de `exagent.gen.live`. |
| Ola 7 · Jobs, telemetría y CLI | Implementados `Durable.status/2` y `wait/3`, `:max_wait_seconds`, `delay_ms`, categorías de error acotadas, rechazo de opciones repetidas y ayuda con `Chat`. Evidencia offline en `durable_jobs_test.exs`, `fallback_model_test.exs`, `telemetry_metrics_test.exs`, `eval_fixture_test.exs`, `exagent_install_test.exs` y restauración 2.x. |
| Ola 6 · Replay estricto de tools | Hecho. `strict_tool_fixture_test.exs` comprueba callbacks por nombre tras validación y permisos, hijos, streams y C7 con bindings y Store de prueba. Los hooks del host se ejecutan. |
| Ola 4 · Contabilidad, Finch y ExDoc | Hecho. El xref de Run, RunContext y Server.Snapshot apunta a `message/usage.ex`. JSON y defaults conservan desconocido y cero. Arranque y HTTP local de ReqLLM y MCP verificados sin `ExAgent.Finch`. `ExecutionScope` queda interno en ExDoc. |
| Guardrails de entrada, salida y tools | Hecho. `guardrail_test.exs` y restauración publicada prueban el contrato síncrono, stream, delegación y los subconjuntos durables de Frame3/10/11. Sin modo especulativo. |
| Resultados por referencia y edición de contexto | Implementados. ETS por run con TTL y cuotas, lectura/grep, Frame3/10/11 y limpieza previa a Summary con ahorro estimado. Evidencia offline en `tool_result_store_test`, `tool_result_restore_test` y `compaction_test`. La recuperación ante overflow explícito del proveedor (`:context_overflow`) está implementada; evidencia en `context_overflow_test`. |
| N1 Documentación normalizada | hecho |
| Servidor MCP (olas 3 y 5) | Implementados tools y agentes por POST/SSE, progreso numérico, aprobación opt-in ligada al actor y la sesión, recursos y prompts estáticos. Evidencia en `server_exchange_test.exs`, `server_plug_test.exs` y sonda Python oficial 2.2.0 con aprobación y lectura por loopback. Sesiones locales sin reanudación del stream. |
| K0 Retirada de legado | hecho |
| N2 Higiene del código | hecho |
| K1 Frontera de configuración | hecho (callbacks de streaming en `deps` retirados en K5) |
| K2 Vocabulario de resultados y errores | hecho (errores administrativos de Continuation: hechos en K6; MCP stdio en `2025-06-18` con `initialize` validado y servidores oficiales reales, G3) |
| K3 Contrato de tools y validación | hecho, C4 incluido (admisión con plazo propio antes del despacho). Globs por argumento validado y suelo C7 (ola 28). |
| K4 Capability v2 | hecho, cortes 1–4, 10–11 y precarga acotada de `Memory.capability/2` en datos u operador (ola 21) |
| K5 Event v2, stream tipado y telemetría | hecho, cortes 5–11 y métricas, observador terminal, previews estructuradas e identidad de tools proyectada en origen (ola 11). Progreso incremental de stream y asignaciones de intentos (ola 25). |
| K6 Aprobación e interrupciones v2 | hecho, cortes C1–C6. Claim y renovación C7 con el reloj del Store (ola 24). |
| Reserva previa al efecto C7 (ola 4) | Hecho. `continuation_outcome_reservation_test.exs` comprueba el límite de bytes, efectos simultáneos, incertidumbre y el token v1. |
| K7 Modelos multiproveedor | hecho, K7.1–K7.6, K7.6b funciones de salida, native en Anthropic y salida `:prompted` (K7.5 Gemini offline: `:gemini_v1` con R1.2 en los tres modos); K7.7 real: perfiles Responses y Anthropic cualificados contra sus APIs (G3), con `prompt_cache` de Anthropic; `:gemini_v1` cualificado contra la Gemini API (G3 12/12, reenvío de firmas 4/4). Q1 y QA-w42 H1 cualificados en loopback para siete rutas Chat, cuatro Azure y Vertex y Bedrock Claude InvokeModel. Solo Responses buffered conserva los argumentos crudos para detectar duplicados. Converse conserva el rechazo por pérdida de identidad y propiedad. G3 pendiente para las nuevas rutas. |
| K7 Modelos multiproveedor | hecho, K7.1–K7.6, K7.6b funciones de salida, native en Anthropic y salida `:prompted` (K7.5 Gemini offline: `:gemini_v1` con R1.2 en los tres modos); K7.7 real: perfiles Responses y Anthropic cualificados contra sus APIs (G3), con `prompt_cache` de Anthropic; `:gemini_v1` cualificado contra la Gemini API (G3 12/12, reenvío de firmas 4/4) |
| Q5 Cualificación de endpoints | Tarea candidata con consentimiento, siete filas, conteo HTTP y cota de coste. Loopback de Responses, Messages y Chat, con negativos del sobre, la identidad paralela y el truncado sin evidencia de argumentos. P1 en Inkling-2-Mini obtiene 3/7 casos y un resultado global `fail`. [Guía](../guides/troubleshooting.md#qualify-a-model-endpoint) |
| Ola 45 · Corrección del sobre R1.2 (P2) | El lote inválido queda bloqueado antes de los efectos y el modelo puede corregir la forma con el presupuesto existente. Matriz buffered/SSE de cinco perfiles, replay JSON y Frame3 raíz y delegado en ETS y PostgreSQL. QA verificó el hook de error y la telemetría ante el rechazo terminal, y el estado del diario en Frame3 y Frame10/11. Inkling-2-Mini corrigió `final_result`, una llamada de función en streaming y un lote paralelo con una instrucción de reenvío en el prompt. El replay en proveedores hosted sigue pendiente de G3. `qualify` conserva cero reintentos. [Diseño](../architecture/design.md#2026-11-28--corrección-del-sobre-r12-p2-ola-45) |
| Audio por turnos (ola 16, punto 8) | `:gemini_v1` con `:audio` de entrada. `req_llm_gemini_test.exs` comprueba MIME y bytes en buffered y SSE, historial JSON, límites, R1.2 y C7 con aprobación y reconciliación. `real_providers_test.exs` deja el caso `:gemini_audio` opt-in; cualificado contra la Gemini API el 2026-11-26 (1/1). |
| Multimedia y uso (olas 25 y 36) | `Media`, unidades en `Usage` y artefactos por referencia. La ola 36 comprueba aborto sin worker huérfano, cuota heredada, 429 con cooldown también en embeddings y rerank, C7 incierto en 5xx y transporte, y trazas con uso cualificado. Ejemplo offline con `Models.Test`. G3 cualificó Whisper, TTS-1, GPT-Image-2 y Files API con C7 en Messages el 2026-11-26. La ola 36 obtuvo un PNG 1024 × 1024 y una transcripción de 1,57 s con G3 parcial por el cotejo de frase y el coste de imagen desconocido. Vertex Mistral OCR queda en loopback. [Guía y casos](../guides/models-and-limits.md#run-bounded-media-operations) |
| Terminales de modelo (ola 12, punto 1) | Implementada la admisión común. Evidencia offline de run, stream, Server, Session, delegación, C7, cassettes y ReqLLM en `model_terminal_contract_test.exs`, `continuation_model_recovery_test.exs`, `req_llm_none_test.exs` y `req_llm_profiles_test.exs`. Restauración 2.3 cubierta. |
| K8 Workflows | W1–W6 implementados. `unknown_tool` con una corrección en 10/11 (punto 7). Recuperación y cierre de peticiones de modelo perdidas (ola 20). |
| K9 Runtime con estado | hecho, incluida la cancelación observable y la lectura de reanudación C7 |
| F1–F5 Funciones de adopción | F1.1–F1.4 implementados; F1.4 medido con Luna y Haiku reales (G3). F2 (Runtime v1 y página `exagent_dashboard` 0.1 verificada con la candidata), F3.1–F3.4, F4 E1–E5 y F5 implementados |
| Olas 37, 39 y 40 · P3 inspector de runs | Inspector con pausas de hijos Frame3, ruta y estado, bifurcación de turnos guardados y captura redactada de runs C7 raíz. LiveViewTest en ETS y PostgreSQL y consumidor de ambos TARs. Publicación pendiente. [Configuración](../guides/migration.md#enable-the-run-inspector) |
| Ola 41 · Soak Q8 | Implementado el gate de 20 minutos en `--chaos-long`. Semilla 41008 con 314 casos y 14 fallos inyectados. Memoria dentro del umbral, cero efectos duplicados o perdidos sin marca de incierto. Pendientes SQL de 16,855 filas/min en snapshots y 3,745 en Jobs, por encima del tope de 3. Tres cortes dejaron la revisión reconciliada lista con `:checkpoint_pending` en la reanudación generada. [Verificación](verification.md#caos-de-clúster) |
| Ola 42 · Correcciones Q8 | El host generado limpia lápidas finitas vencidas y condensa las nuevas admisiones ordinarias podadas de Jobs con un watermark persistente. El dueño acepta la revisión conciliada exacta al observar el fence anterior revocado. El soak de 20 minutos pasó con 42042 y 41008. La repetición de 41008 midió 1,010 filas/min en snapshots y −0,010 en Jobs. Sus tres cortes PostgreSQL terminaron con una escritura y recibo de incertidumbre por caso. El gate completo `bin/check --partitions 9 --chaos-long` pasó con 4.266 casos offline y ocho semillas de caos. [Diseño](../architecture/design.md#2026-11-27--retención-y-recuperación-del-soak-ola-42-q8) |
| Ola 43 · Mantenimiento y reanudación de PostgreSQL | Índices en la migración unificada 1, cursor de enlaces, retroceso y telemetría de fallo. El hijo supervisado queda en el manifiesto y Doctor avisa si faltan índices. El chat generado acota la espera de un checkpoint a 900 s desde la inserción del job. Regresiones con PostgreSQL privado y el worker generado. [Diseño](../architecture/design.md#2026-11-28--mantenimiento-de-postgresql-y-límite-de-la-reanudación-generada) |
| Ola 43 · Esquema y diagnóstico de una tool delegada | Migración unificada 1 para instalaciones y upgrades. Doctor detecta SQL 6 y 7 ausentes incluso en tablas vacías. ETS y PostgreSQL verifican la causa precisa del rechazo antes del despacho y conservan la incertidumbre de una escritura sin acuse. `MigrationTest` cubre replay, upgrade y rollback de 2.2/2.3. [Diseño](../architecture/design.md#2026-11-28--esquema-postgresql-y-rechazo-confirmado-de-una-tool-delegada) |
| Ola 44 · Correcciones QA-w44 | ETS y PostgreSQL cubren la causa delegada con una escritura sin acuse o una diferida abierta. La región Bedrock de instancia se valida en el constructor. `qualify` identifica el destino de la credencial y exige HTTPS fuera de loopback. Retention recupera el error interno para un Store sin ámbito. G3 de Bedrock sigue pendiente. [Diseño](../architecture/design.md#2026-11-28--propagación-c7-y-destinos-de-modelo-qa-w44) |
| Ola 44 · Soak Q8 de seis horas | Recovery entrega el turno Frame3 cuya escritura inicial se confirmó antes del primer claim. ETS y PostgreSQL reproducen el corte y comprueban la aprobación delegada con una sola escritura. La semilla 41009 completó 5.654 casos y 254 fallos, con una escritura para `turn-2512` y cero incidencias del libro. Las pendientes de snapshots y Jobs fueron 1,129 y 0,000 filas/min. El gate salió con código 1 por el arranque de una VM a 1,010 MiB/min. [Diseño](../architecture/design.md#2026-11-28--recuperar-el-turno-frame3-antes-de-su-primer-claim-q8) |
| G1–G4 Puertas de publicación | G1/F1.4 cerrado. G2 funcional el 2026-11-27 sobre `1ba78b0` y repetida tras la ola 32 sobre `06cc728` tras las correcciones de QA-w32a sobre `43c5e71` , tras release33 y heap33 sobre `06b35bf` y tras las features de la ola 33 y QA-w33a sobre `df965e8`: tres `bin/check --partitions 9` seguidos (con `--chaos`, 4.103, 4.105, 4.106 y 4.141 casos; dos schedulers con `--package-consumers`; por defecto), cero fallos y `runtime_contracts` en los cuatro grafos y solo avisos upstream (`websockex`, `toml`; antes también `gproc`) en el diagnóstico estricto. G3 de proveedores hecho: perfiles de K7 y ChatApp (35 escenarios con Luna, 33 con Haiku y 2 no aplicables) contra OpenAI y Anthropic directos; chat generado con modelo real (F1.4); MCP stdio con dos servidores oficiales en sandbox y SDK oficial 5/5 (K2); OpenRouter con `:chat_tools_v1` (3/3) y `:openrouter_chat_tools_v1` (5/5). Repetido el 2026-11-26 sobre `68c65ab`: Luna 14/14, Haiku 12/12, Gemini 12/12, audio Gemini 1/1 y Collector OTLP real. G3 base repetida el 2026-11-27 sobre `22cf307`, `06cc728`, `43c5e71`, `06b35bf` y `df965e8`: Haiku 12/12, Gemini 12/12 y Luna 16/18 (los dos casos `phase_continue` sin evidencia por respuesta solo de comentario, como en olas previas). G4 pendiente de autorización. |

### Revisión final de la candidata (2026-11-24)

Evidencia por área (regresiones en los tests citados):

- **K6:** cancel por solicitud ligado al run vigente, cierre cancel/expire definitivo, diferidas tras reconcile en bandeja, replay de supply_result, list_runs/prune_page keyword (C4c–C4g, decisions/structural_admin/inbox).
- **F3.1–F3.3:** no entrega al parar (idle/superseded/stopped), expulsión con buzón vacío, valla en espera, parada ordenada `:stopped` y adopción del intento propio; regresiones en `conversations_test.exs` y `continuation_server_test.exs`.
- **F4:** huella v1 con binding, fixture en workflows/approver/compaction, grabación de fallos deterministas, `denials/0` y salida 2, `reasons:`, `from_json` en VM nueva; 12 tests nuevos en `eval_fixture_test.exs`.
- **K8/F5/K7.6:** max_steps de paso/rama confirmado con node_fail (collect sigue, relectura workflow_failed), motivo vivo de rama en Flow, step_result.output_name, claves de Coordination.Result declaradas y prefijo final_result reservado en Toolset; límites antes del IO, validador {:fail} y fallos de modelo siguen claimed (known-limits).
- **F1/F2:** estado fuera de los informes de caída, Conversations antes de Oban con reintento transitorio del worker, denegación sin motivo, topic canónico, `Agents` ajeno, Igniter añadido más tarde e identidad por petición en `Runtime.pending`. Las regresiones están en `runtime_test`, `continuation_server_test`, `exagent_install_test` y el consumidor generado (8/8, offline, PostgreSQL 17.4 privado).
- **K5/K7:** uso ReqLLM con evidencia por dimensión y semántica por perfil, coste `partial` con dimensiones desconocidas, diagnóstico acotado en `[:run, :exception]` y `strip_content/1`, y `:stop` ante terminal incompleto; regresiones en `req_llm_profiles_test` y `event_stream_contract_test`.
- **API (ola 2):** campos `output`/`model_settings`, instrucciones como funciones del `RunContext` sobre `instructions/2` (C7 sin cambios), `Session.handoff/3` como única entrada y destino documentado de `stream_text` sin PubSub; regresiones en `capability_v2_test`, `output_schema_contract_test`, `structured_output_test`, `coordination_test` y `server_test`.
- **Documentación (ola 2):** README de 681 a 126 líneas, `testing.md` de 558 a 315, guía de Jobs de 154 a 30; textos de 2.x y jerga interna retirados; migración 2.x → 3.0 primero. Sonda 18/18, ExDoc estricto sin avisos, enlaces sin errores, 8 ejemplos offline con salida 0.

## Orden y dependencias

```text
N1 → K0 → N2 → K1 → K2 → K3 → K4 → K5 → K6 ─┐
                       └→ K9   K7 (tras K3) ├→ F1…F5 → G1…G4
                              K8 (tras K2) ─┘
```

- K0 va primero: retirar legado reduce la superficie que cambian las demás.
- N2 parte `lib/exagent.ex` antes de que K1–K5 lo toquen a fondo.
- K1–K3 fijan las fronteras sobre las que se apoyan K4–K6.
- K4 y K5 se diseñan juntas: los hooks y los eventos comparten vocabulario.
- Las funciones van después de la ventana de contratos, salvo las partes que
  necesitan un contrato nuevo, que entran en su K.

## Fase N — Normalización

### N1. Documentación normalizada — hecho (2026-11-23)

- `design.md` pasa de 10.538 a ~1.230 líneas de contratos vigentes; el
  historial está en `docs/archive/2026-v2-development/design-history.md`.
- El roadmap v2 y los documentos de implementación R4–R7, el handoff, el alcance
  y la aceptación de producción v2 quedan archivados en el mismo directorio;
  `docs/prompts` y `docs/orchestration` pasan a `docs/archive/`.
- Las siete recetas de `docs/development/` pasan a `docs/guides/recipes/`.
- `AGENTS.md`, `docs/README.md` y `status.md` se reescriben con la política
  y las rutas actuales. También se reescriben como guías vigentes
  `verification.md` (174 líneas), `dependencies.md` (96), `real-consumer-e2e.md`
  (94) y `known-limits.md` (102); sus versiones completas se conservan como
  `*-history.md` en el archivo v2.
- El paquete Hex excluye los documentos internos de desarrollo.

### N2. Higiene del código — hecho (2026-11-23)

- `lib/exagent.ex` pasa de 3.947 a 434 líneas. Conserva la API pública con
  sus `@doc`/`@spec` y los seis puntos de entrada `@doc false` que usan otros
  módulos.
- El loop se reparte en 12 módulos internos de `lib/exagent/run/` (`Run`,
  `Lifecycle`, `Loop`, `ModelRequest`, `ModelStream`, `ToolBatch`,
  `ToolExecution`, `DurableToolExecution`, `Output`, `Result`, `Restore` y
  `Composition`), con 165–506 líneas cada uno.
- **Equivalencia:** una comparación del AST de las 202 cláusulas originales
  solo encuentra tres cambios intencionados (opciones ya validadas y el
  argumento por defecto de `run_composition_step`).
- **Evidencia:** `bin/check --partitions 9` termina con exit 0, 2.243 pruebas y
  36 exclusiones (`.exagent-local/checks/20261123T210443Z-3572325`).
- **Pendiente:**
  - revisar el tamaño de `Continuation.Writer`, `Frame` y `Transition` (2.906,
    2.346 y 2.229 líneas) cuando cierre la línea B;
  - mover `ToolEvidence.reservation_*` a `test/support`, ya que solo lo usan
    los tests;
  - posibles fallos latentes: `prepare_flow_restore` no comprueba que
    encuentre el paso y `prepare_composition_tree` solo acepta el frame 10. Se
    tratan en K8. El error de `run_child` sin `RunError` se cerró en K2.

## Fase K — Ventana de contratos 3.0

Aquí se concentran las rupturas, agrupadas por concepto para no encadenar
cambios pequeños (diseño §2.2.6). Cada unidad deja una entrada en el registro
de decisiones de `design.md` y su migración en el changelog.

Las propuestas de diseño previas a implementar están en [specs/](specs/), con
las decisiones del coordinador al final. Al cerrar la unidad, su contenido
vigente pasa a `design.md` y la propuesta se archiva.

### K0. Retirada de legado — hecho (2026-11-23)

- Retirados los lectores y la escritura de los frames de prototipo nunca
  publicados (Frame1/2, abort1, Frame4–9 y lifetimes 7/8/9) en `Frame`,
  `Writer`, `Transition`, `Record`, `ToolEvidence`, `CompositionRestore`,
  `OutputResolution`, `ScopeLedger`, `ExecutionScope` y `ExAgent`
  (≈ −3.200/+150 líneas en `lib/`). Los tags v2.0.0–v2.3.0 solo escriben
  record 1/2, Frame3 (hijo con scope 1), Frame10, Frame11 y abort2, que se
  mantienen; el resto falla cerrado (`:invalid_continuation_frame` o
  `:invalid_record`) (A5).
- Jobs sin protocolo mixto: fuera los mensajes 2.x de start/wait, el timer
  previo al upgrade y el filtrado de `list/2` en el cliente remoto (A6).
- Capas de hot-upgrade 2.x retiradas: política booleana de `Files.run/4`,
  cláusula legacy de `Memory.ETS`, alias `input_schema` de MCP,
  `Projection.partition/2` y `old_indices/2`, índice 2.3.x de `Tool.Search`,
  lectores de informes Eval 2.x, atajos `opencode:`/`zai:`, campo `received`
  de Test y clase `:session` de los registros atómicos (A2–A7).
- **Conservado frente a la auditoría:** `:thinking` en la allowlist de
  `provider_options`, porque no es un shim: permite que el guard de Anthropic
  responda `{:unsupported, :anthropic_reasoning_continuation}` (el cambio de
  error pertenece a K7). `Event.agent_topic/1`/`session_topic/1` tampoco son
  alias puros: con nil dan `"exagent:agent"` y aceptan IDs que `/2` rechaza, y
  los usan `examples/` y el README. La proyección `session:` de los scans de
  Storage/Postgres se queda porque salta snapshots de Session reales.
- **Evidencia:** `published_continuation_restore_test.exs` restaura y reanuda
  bytes escritos por el tag v2.3.0 (agente Frame3 con hijo, Frame10, Frame11
  y abort2); los mismos escenarios generados con v2.0.0 también pasan.
  `bin/check --partitions 9` en verde (exit 0): 2.243 tests, 36 excluidos,
  0 fallos (`.exagent-local/checks/20261123T204138Z-3452322`).
- **Supuesto:** ningún consumidor guardó registros con builds candidatas
  anteriores a 2.0.0, que nunca se publicaron.

### K1. Frontera de configuración — hecho

**Hecho (2026-11-23):** `ExAgent.Options` es la frontera única de
constructores y llamadas. `Run.Config` valida la definición en `new/1` y las
opciones de run antes de cualquier IO. Server y Session validan `start_link` en
el llamante, y Server valida los valores de cada petición con la misma regla
que `run/3`. `:approve` se rechaza con `:continuation`, también en un Server con
continuación. Se retiran el alias `:output_type`, `usage_limits` como opción de
run y el `:protocol_version` stdio. El catálogo de `RunError` está en
`guides/models-and-limits.md` y la migración en `guides/migration.md`.
Evidencia: `configuration_boundary_test.exs`, y los tests de Server y de
continuación, con el check de la sección Estado.
**Cerrado con K2 (2026-11-23):** `run/3`, `run_stream/3`, `resume/3`,
`resume_stream/3` y `run_child/4` rechazan `parent_context`,
`observability_operation`, `prepend_instructions`, `run_id` y `on_event` con
`ArgumentError`; Server, `run_child/4` y `RunStream` usan las entradas internas
`*_internal` (`@doc false`). `run_child/4` valida las opciones del llamante y,
en un run durable, rechaza con `RunError` en lugar de descartar (A1). Los
callbacks de streaming en `deps` se retiraron en K5.

- Un solo helper de opciones: lista keyword y `ArgumentError` que nombra la
  clave sin su valor. Hoy conviven `Keyword.validate`, `Options.unique` y
  `struct!` (A2).
- `new/1` valida todos los valores de la definición, y `run/3` todos los
  estáticos: `permissions`, `deadline`, límites, retención y `estimate_cost`.
  `RunError` queda para fallos operacionales y para lo que solo se conoce en
  runtime (A1).
- `Models.ReqLLM.new/1`, `Compaction.Summary` (con un constructor que valida),
  `MCP.Client` (opciones por transporte), la configuración de continuación del
  agente y `Server`/`Session.start_link` aplican la misma disciplina. La
  configuración inválida deja de salir como `{:restore_failed, _}` (A3, A4, A5,
  A7).
- Se eliminan del `run/3` público las opciones internas `parent_context`,
  `observability_operation`, `prepend_instructions`, `run_id` y `on_event`.
  Así se cierra el bypass del guard de `run_child/4` (A1).
- Los callbacks de streaming salen de `deps` y pasan a opciones explicitas.
- Una sola clave `:output`, sin el alias `:output_type`.
- `:approve` junto con `:continuation` se rechaza.
- K1 retiró la opción de run `usage_limits`. Desde la ola 25 se admite
  como estrechamiento de los límites en la llamada.
- Eval rechaza nombres de evaluador duplicados (A6).
- Server rechaza las opciones que no aplican a cada función (A4).
- **Cierre:** un test por superficie prueba que una clave o un valor inválidos
  fallan sin IO. La guía documenta el catálogo de razones de `RunError`.

### K2. Vocabulario de resultados y errores — hecho

Propuesta y decisiones: [specs/K2-vocabulary.md](specs/K2-vocabulary.md).

**Hecho con K9:** las llamadas sin respuesta usan un solo vocabulario
(`ServerCall`), los errores de Session son coherentes, y las lecturas de Jobs
devuelven `:unavailable`.

**Hecho (2026-11-23):** cualquier modelo que termina con `:length`,
`:content_filter`, `:unknown`, `:incomplete` o `:error` da
`{:incomplete_response, finish}`, con la respuesta solo en `pending_response`,
antes de los hooks after-model y de las tools. La capa Model devuelve siempre
`%RequestError{}` (`provider: nil` si ExAgent envolvió la razón, `:fallback` en
los fallos propios de Fallback) y los mismatch son
`{:continuation_mismatch, :target | :routing | :mode}`; Fallback salta los tres.
Composition, Flow, sus pasos y ramas, y Eval usan `:succeeded`.
`Server.abort/1` da `:cancelled`. `RunError` es excepción, `run!/3` la levanta y
una pausa levanta `ExAgent.RunPaused`; se retira `UnexpectedModelBehavior` y se
aplanan los reintentos agotados. MCP comparte `{:jsonrpc_error, code}`,
`:invalid_jsonrpc`, `:invalid_tool_result` y `ArgumentError` para valores de
opción en stdio y HTTP. Sin formatos persistidos nuevos: los registros 2.x
siguen reanudando (`published_continuation_restore_test.exs`). Evidencia:
`result_vocabulary_test.exs`, los tests de MCP, Fallback, retención y
ReqLLM actualizados, y el check de la sección Estado.
**Revisión independiente y correcciones (2026-11-24):** la revisión encontró
seis hallazgos (uno medio y cinco bajos), corregidos en el carril `lane-rk2`
sin segunda revisión independiente:
- el preflight `validate_resume/4` de un run persistido termina como
  `{:model_request_failed, %RequestError{}}`, igual que un run sin continuación
  (también un Fallback con todos los candidatos en mismatch); solo
  `:model_continuation_preflight_required` e
  `:invalid_model_continuation_preflight` son propias, y
  `Continuation.reconcile_model/5` no cambia;
- un incompleto de un modelo propio mayor que `max_payload_bytes` da
  `{:incomplete_response, f}` con la carga omitida, como el de un adapter; en
  streaming manda la cota `:stream` para todos;
- `:step_options` de Composition y Flow y las opciones de un loader de
  delegación son las de `run/3` que no fija el workflow, validadas con
  `Run.Config` (fuera `:on_event`, `:prepend_instructions` y
  `:permission_floor*`);
- el guard de `run_child/4` pregunta al `ExecutionScope`, que el Writer marca
  al abrir, en vez de a `ctx.continuation`;
- la proyección de errores conserva la clase de la excepción de un adapter;
- la guía MCP, el changelog y el catálogo de `RunError` se alinean con el
  código.
Evidencia: regresiones en `result_vocabulary_test.exs`,
`delegation_runtime_test.exs` y `event_error_projection_test.exs` (fallan sin
las correcciones), tests de Fallback y Server actualizados y
`bin/check --partitions 9` en
`.exagent-local/checks/lane-rk2/20261124T095212Z-266340/` (2274 tests en
verde; `package-match` falló solo por los metadatos de `hex.build` en tmpfs,
con miembros y modos iguales, y `package-isolation` pasó a mano).
**Pendiente:** los errores administrativos de `Continuation` se cerraron en K6. El perfil de
protocolo stdio pasó a `2025-06-18` con `initialize` validado tras la evidencia con
servidores reales (G3, design §12). La rama fallida de un
Flow proyectada como `"running"` y el `ArgumentError` para opciones de workflow
pasan a K8.

- **Terminal incompleto único:** `{:incomplete_response, finish}`, con la
  respuesta en `pending_response`, para ReqLLM y para los modelos propios (A1).
- **Errores de la capa Model:** siempre `%RequestError{}`, y
  `{:continuation_mismatch, :target | :routing | :mode}` con Fallback saltando
  las tres variantes (A3).
- **Éxito:** `:succeeded` en todas las proyecciones públicas, también
  Composition y Flow con sus pasos y ramas (A6).
- **Llamadas sin acuse:** `:unavailable` (no enviada),
  `{:delivery_unconfirmed, request_id}` y `:result_unconfirmed`, iguales en
  Server, Session, Jobs, BoundedProcessor y Maintenance. Las lecturas de Jobs
  devuelven `{:error, :unavailable}` en lugar de salir con exit (A4, A6).
- **Cancelación:** una sola razón.
- **`RunError` como excepción:** `run!/3` la levanta, con un caso propio para
  la pausa. Se aplanan los `{:unexpected_model_behavior, …}` (A1).
- **Session:** errores coherentes entre funciones.
- **Continuation:** errores administrativos propios de cada operación (A4, A5).
- **MCP:** taxonomía de errores común a stdio y HTTP (A7).
- **Cierre:** tipos y guías actualizados. Un consumidor genérico (Eval, una UI)
  necesita un solo `case` por concepto.

### K3. Contrato de tools y validación — hecho (2026-11-23)

**Ola 12, esquema de retorno.** JSV comprueba el valor tras los hooks y antes
de proyectar referencias. El rechazo es un `:tool_error` confirmado con un
aviso fijo. C7 liga nuevas definiciones al esquema y restaura huellas previas.
Evidencia en `tool_result_schema_test.exs`, `mcp/server_test.exs` y
`durable_jobs_test.exs`. La cualificación de proveedores queda en G3.

Propuesta: [specs/K3-tools.md](specs/K3-tools.md), con las decisiones P1–P5 del
coordinador.

**Hecho (cortes C1–C3):**
- `Tool.result()` cerrado y normalizado en `Tool.Result`, compartido con Jobs.
  Una forma fuera de contrato da `:unknown` con
  `{:invalid_tool_result, n, :unsupported_return}`. Se retira el `%ModelRetry{}`
  devuelto, también en los validadores de salida (P3).
- Estado `:tool_error` (P2): lo ve el modelo, no gasta `max_retries`, reinicia la
  cuenta y es un efecto confirmado en record 1/2 y Frame10/11, sin formato nuevo.
  Lo usan MCP `isError`, Memory, Skills, Advisor (cuenta en `max_uses`) y Jobs.
- `:failed` y `:unknown` llevan un aviso fijo y la causa solo en `RunError`
  (P1), también en la delegación y en el timeout de lote.
- ReqLLM valida solo el sobre (R1.2 intacto); el schema lógico y la tool
  desconocida vuelven al reintento en el core (P4). Presupuesto de la tool
  desconocida: el de `Tool` (1), 0 en frame 10/11 porque su huella lo fija.
- JSV antes del changeset en `final_result` para `:tool` y `:native`;
  `{:invalid_tool_schema, name, errs}`.

**C4 (2026-11-24, hecho en 3.0):** la admisión (hook before, validación,
permisos, `:approve`) tiene un presupuesto igual al timeout de la tool y el
efecto cuenta desde su despacho, que el owner acusa antes de que empiece; una
tarea parada antes da `:not_executed` con `{:tool_admission_timeout, n}`
(`tool_admission_test.exs`, design §12; `bin/check --partitions 9` con 2.497
pruebas y 73 exclusiones, `.exagent-local/checks/20261124T221504Z-939573/`).
`is_error` en proveedores reales: aceptado en G3 (caso real
`tool error result continues the run` con OpenAI y Anthropic, y caso 19 de
ChatApp).

**Evidencia:** `tool_result_contract_test.exs` (tool_error sin gastar
reintentos, tabla fuera de contrato, causa fuera del historial y del turno
siguiente), `req_llm_envelope_test.exs` y `req_llm_loss_boundary_test.exs`
(reintento lógico y tool desconocida con fixture; el sobre roto sigue fatal),
`structured_output_test.exs` (JSV antes del changeset con Test y un modelo
propio), reanudación con `tool_error` en `continuation_runtime_test.exs`, MCP
`isError` en `client_test.exs` y `continuation_binding_test.exs`, y
`published_continuation_restore_test.exs` en verde. `bin/check --partitions 9` en verde (exit 0):
2.267 tests, 36 excluidos, 0 fallos
(`.exagent-local/checks/20261123T230053Z-230078`).

**Revisión independiente (única, 2026-11-23):** sin bloqueantes ni hallazgos
importantes, y cinco menores. Se corrigieron cuatro sin una segunda revisión:
- `{:tool_error, no_texto, %Usage{}}` conserva el uso (`Tool.Result`).
- Jobs no pasa al modelo mapas ni listas de una razón (`:details_withheld`).
- El changelog y el diseño describen bien qué hacía 2.x.
- El ejemplo LangChain usa `:tool_error`.
K8 W6 resolvió el quinto punto con errores de schema acotados en Frame10/11.

**Diseño de partida:**

- `Tool.result()` documentado y cerrado: las tuplas desconocidas pasan a ser un
  resultado inválido (A1, A2).
- Estado nuevo de **error de ejecución corregible**: el modelo lo ve y el run
  continúa. Lo usan `isError` de MCP, los errores de Memory y los de Skills.
  `{:error, r}` sigue siendo fatal (A2, A7).
- Un argumento o una salida que incumplen el esquema lógico, con el sobre bien
  formado, vuelven a la ruta de reintento también con ReqLLM. El rechazo fatal
  del sobre y del JSON, que es el guard R1.2, se mantiene. Se decide cómo se
  proyecta en el historial la call rechazada (A2).
- El mismo pre-check JSV para `final_result` en los modos `:tool` y `:native`.
  `{:invalid_tool_schema, …}` nombra la tool (A2).
- Una aprobación síncrona se resuelve antes de lanzar la tarea de la tool. Una
  espera larga queda `:not_executed`, no `:unknown` (A1).
- **Cierre:** un test por backend (ReqLLM con fixture, Test y uno propio)
  demuestra la autocorrección. La guía de tools coincide con el código.

### K4. Capability v2 — hecho, cortes 1–4 (2026-11-23)

Propuesta: [specs/K4-K5-capability-events.md](specs/K4-K5-capability-events.md),
con las decisiones del coordinador (hooks por fases, inventario estricto en
`new/1`, `%ModelRequest{}` público).

**Hecho (cortes 1–4):**
- Behaviour v2 con callbacks opcionales: paquete (`tools/1`, `settings/1`,
  `instructions/2`) y hooks `before_model_request/3`, `after_model_request/4`,
  `on_model_request_error/4`, `before_tool_call/3` y `after_tool_call/4` que
  devuelven `{:ok, v}` o `{:error, r}`. `before_*` en orden de lista, `after_*`
  y `on_*_error` al revés. `ExAgent.ModelRequest` público con cuatro campos
  escribibles; el runtime de fases es `ExAgent.Run.Capabilities`.
- Política fuera de la cadena: identidad inmutable, revalidación de args,
  autoridad tras todos los `before_tool_call`, `tools ⊆ inventory`, límites y
  retención. Un campo de lectura cambiado, una tool ajena o un retorno inválido
  dan `{:capability_failed, mod, hook, r}` (sustituye a `{:tool_hook_failed, …}` y
  `:tool_call_identity_changed`). Guard 2.x: `CompileError` con `use` y
  `ArgumentError` en `new/1` y en la frontera del run.
- Inventario único en `new/1` (idéntico se deduplica; mismo nombre con otro
  struct, `ArgumentError`); settings capabilities < agente < run < hook;
  `instructions/2` una vez por intento, solo en la proyección.
- Search, `Skills.Gate`, OutputLimit, RepeatGuard, `Skills.Restore` y
  Compaction migrados; ninguno referencia `ExAgent.Run`. Compaction v2:
  `compact/3` con `ctx`, `Compaction.capability/2` validado y
  `[:exagent, :compaction, :stop]`. `RunContext.deadline` aditivo.
- Sin formatos persistidos nuevos: huellas de `definition/1` iguales y código
  persistido `"tool_hook_failed"` conservado.

**`Memory.capability/2` (2026-11-24, hecho):** la tool de `tool/2` más un
preload por intento en `instructions/2`, que corrige «`preload` queda fijado en el
primer turno de un Server»; ámbito irresoluble como `:capability_failed`, backend
caído degradado con `command: :preload` en la telemetría
(`memory_capability_test.exs`, design §12; `bin/check --partitions 9` con 2.503
pruebas y 73 exclusiones, `.exagent-local/checks/20261124T222406Z-990477/`).

**Corte 10 (2026-11-24, hecho):** `{:skip, response}` en `before_model_request`,
`{:recover, response}` en `on_model_request_error` (que pasa a correr tras cerrar
la petición fallida) y `{:skip, {:deny, msg}}` en `before_tool_call`, con
`"capability_denied"` en frames 10/11; skip y recover durables dan
`{:unsupported, _}` (`capability_answers_test.exs`, design §12; `bin/check
--partitions 9` con 2.519 pruebas y 73 exclusiones,
`.exagent-local/checks/20261124T225416Z-1219724/`). Seguimiento de la revisión
independiente: el recover conserva la contabilidad de la petición fallida y la
respuesta aportada es solo texto, también tras `after_model_request` (design §12
corte 10; `bin/check --partitions 9` con 2.532 pruebas y 73 exclusiones,
`.exagent-local/checks/20261124T232943Z-1507555/`).

**Corte 11 (2026-11-24, hecho):** `RunContext.emit/4` con `:tool_data`
(256 emisiones por call, `transient` fuera del buffer del Server) y
`child_events: :all`, que da a los hijos de `run_child/4` el sink del padre como
`{:child, linaje, elemento}` (`tool_data_test.exs`, design §12; `bin/check
--partitions 9` con 2.524 pruebas y 73 exclusiones,
`.exagent-local/checks/20261124T230720Z-1328988/`).

`agent` en la metadata de
`[:compaction, :stop]` quedó hecho en K5.
La preparación del intento usa `instructions/2`. Al cierre, el observador
`after_run/2` de K5 recibe el terminal.

**Evidencia:** `capability_v2_test.exs` (orden A→B/B→A en modelo y tool; args
cambiados a denegados quedan `:denied` sin invocar; tool fuera del inventario
sin IO; guard 2.x; pausa y reanudación en otro proceso de una tool de
capability y de Search solo en `capabilities:`; inventario estricto;
`instructions/2` una vez por intento; OutputLimit primero; módulos sin
`ExAgent.Run`; Compaction v2 con opción desconocida, resumidor fallido con
`status: :error` y `ctx.deadline`), suites existentes migradas y
`published_continuation_restore_test.exs` en verde. `bin/check --partitions 9`
(2026-11-24, evidencia `.exagent-local/checks/lane-k4/20261124T001546Z-839233`):
compile, formato, docs, c0, r3, evals y load en verde; suite 2267/2268 con 36
excluidas (`:postgres`, `:integration`). El único fallo era una aserción de
`test/support/native_otlp_scenario_probe.exs` que esperaba la forma 2.x
`{:execution_failed, _}` de un after-hook que lanza; se corrigió a
`{:capability_failed, Observe, :after_model_request, _}` y
`native_otlp_scenario_test.exs` pasa (3/3). No se repitió la ejecución completa.

**Revisión y correcciones (2026-11-24, sin segunda revisión independiente):**
una revisión de K4 encontró cinco hallazgos, que su sonda reprodujo y que se
corrigieron en el carril `lane-rk4`:
1. Al reanudar se perdían los `model_settings` del run. Ahora Frame3 guarda en
   `settings` la base del run, y cada petición conserva los suyos en
   `request_data`, que son los que envía el reintento persistido. No hay versión
   persistida nueva y los registros 2.0–2.3 restauran igual.
   `:rehydrate_tools` solo completa el lote o el reintento restaurados, y luego
   se ofrece el inventario 3.0; está documentado en la guía de durabilidad.
2. Una petición durable reescrita en Frame10/11 (`instructions/2`, compactación,
   aviso de `on_max_steps: :final` o `Tool.Search`) se rechaza antes del intent
   con `{:unsupported, :composition_request_projection | :composition_request_change}`
   en lugar de `{:invalid_record, _}`. El registro queda `claimed` sin intent,
   como en cualquier fallo previo al IO. Dejarlo en terminal exige una
   transición nueva del reducer (K6). El límite está en known-limits y en la
   guía de coordinación.
3. El guard 2.x y el de inventario se aplican también en `Composition.new/1`,
   `Flow.new/1`, `delegation_tool/2` y los builders durables, mediante
   `Run.Config.capability_package!/1`.
4. Re-ofrecer el struct de `tools/1` usa la igualdad de `new/1`.
5. Los `settings` de un hook se validan con `ModelSettings.new/1`. Se
   documentan el arrastre del `model` y el cambio del código persistido de
   `:tool_call_identity_changed` (`"runtime_error"` → `"tool_hook_failed"`), y se
   corrige el texto de `Compaction.capability/2`, que valida con el
   `validate/1` opcional.

La evidencia de la revisión son cinco tests nuevos y uno ampliado, en
`capability_v2_test.exs`, `continuation_retry_test.exs`, `sequence_run_test.exs`,
`composition_definition_test.exs` y `continuation_tree_test.exs`. Cada uno
falla con la versión de `main` de su cambio, y la sonda se borró. La ejecución
de `bin/check --partitions 9` (`20261124T094703Z-202750`, copia en
`.exagent-local/checks/lane-rk4/`) dio 2.273 pruebas, 36 excluidas y 0
fallos, con compilación, formato, sondas, docs, enlaces y paquete en verde.
`package-match` falló solo por las cabeceras de `hex.build` en tmpfs (mismos
miembros y modos), y `package-isolation`, ejecutado a mano, pasa.

**Diseño de partida:**

- **Una capability como paquete:** callbacks opcionales para tools,
  instrucciones y settings. Hooks por fases (`before_*`, `after_*`,
  `on_*_error`) para el run, la petición al modelo y la tool, que pueden
  devolver `{:skip, v}` o `{:recover, v}`. Los `before_*` corren en el orden de
  la lista; los `after_*` y los `on_*_error`, en orden inverso
  (I:pydantic-ai 1–2, I:harnesses 1).
- **Fases, no `wrap_*` con `next`:** el journal durable corta cada etapa entre
  preparar y ejecutar, y un cierre no se puede reanudar a medias tras un crash
  o una pausa. Los hooks reciben un `%ModelRequest{}` público en lugar de
  `%Run{}`. Propuesta completa en
  [specs/K4-K5-capability-events.md](specs/K4-K5-capability-events.md).
- **Política fuera de la cadena:** permisos, límites, autoridad y revalidación
  de argumentos no se pueden saltar desde un wrap. Ante varias decisiones gana
  la más restrictiva. Una excepción sigue dejando la tool `:not_executed`.
- **Inventario único:** se resuelve una vez, así que continuaciones y
  `:rehydrate_tools` ven también las tools de las capabilities.
- Skills, `Tool.Search`, Memory, Compaction, Advisor, OutputLimit y RepeatGuard
  pasan a esta forma. El behaviour `Compaction` recibe `ctx` con `deadline` y
  `params` (A7).
- **Compactación observable:** `[:exagent, :compaction, :stop]` lleva el estado
  `:compacted | :no_change | :error`.
- **Cierre:** las extensiones incluidas usan solo la API pública de
  Capability. `Tool.Search` se configura en un único sitio.

### K5. Event v2, stream tipado y telemetría — hecho, cortes 5–9 (2026-11-24)

Propuesta: [specs/K4-K5-capability-events.md](specs/K4-K5-capability-events.md)
(§2.2–2.4 y decisiones del coordinador); decisión en design §12 (2026-11-24).

**Hecho (cortes 5–9):**
- **Stream tipado:** `run_stream/3` da `{type, data}` con claves explícitas
  (`run_started`, `run_step_started`, `text_delta`, `thinking_delta`,
  `tool_call_delta` solo con `tool_call_deltas: true`, `model_response`,
  `tool_call_started`, `tool_call_finished`, `approval_requested`,
  `run_step_finished` con `outcome`) y un terminal `{:result, r}` o
  `{:error, %RunError{}}`. Todo paso iniciado termina una vez, también en fallo
  y pausa. Un sink interno (`RunEvent`) recibe del run y de sus tareas de tool;
  `RunStream` es un broker de una entrega por demanda y emisor, con el worker
  bloqueado hasta la primera demanda. Se retiran `Server.stream/3` (usar
  `send_message(stream_text: true)`), `deps.on_text_delta`/`on_tool_call_delta`
  y `on_event` en hojas de delegación y composición.
- **Event v2:** linaje en el sobre (los runs de Server son raíz), payload por
  tipo en `Event.payload/2` y `strip_content/1` con una cláusula por tipo (K6
  añade las suyas), `run_finished` sin `messages` ni `steps`,
  `Event.cursor/1`/`after?/2`, `event_buffer` acotado por cuenta y
  `external_size` y `Server.events_since/2` con `{:cursor_expired, actual}`.
  Session usa el mismo sobre.
- **Telemetría:** sin `prompt`; linaje en `[:exagent, :run, *]`; `run_id` y
  `call_ref` en `[:tool, :stop]`; `[:exagent, :model, :request, *]` con
  tokens solo si se informaron; `agent` en `[:compaction, :stop]`.
- **Rendimiento (LOAD-w25, 2, 3 y 6).** El guardián reconstruye el parcial
  por fases al perder al worker. Telemetry prepara los intentos con menos
  asignaciones. En 1.000 chats, la VM en la barrera del censo pasó de
  +124,7–125,5 a +78,5–108,3 MB. Con 4.096 deltas por fases, la mediana por
  demanda pasó de 359 a 51 ms.
  [Sondas offline](../guides/observability.md#model-attempt-and-stream-load)
- **OTel de K5 (sustituido por el perfil de ola 25):** semconv fijada al commit
  `371eb36a5258cfef7d80328755d5ef65251c2145` (2026-11-05), spans
  `invoke_agent`/`chat`/`execute_tool`, contenido opt-in en los atributos
  `gen_ai.*` con datos del esquema de mensajes; sin `exagent.content.*` ni
  emisión dual.
- **Persistencia:** la forma única de `persistence` en `health/1` y terminales,
  `:checkpoint_pending` en los dos modos y `checkpoint/1 :: :ok | {:error, r}` ya
  existían; quedan cubiertos por tests. Sin formatos persistidos nuevos.

**Pendiente:**
- Cortes 10 y 11 hechos en 3.0 (ver K4).
- En 3.0 se anticiparon `Telemetry.metrics/0`, `after_run/2` y
  `{:output_partial, _}`. Evidencia en `telemetry_metrics_test.exs`,
  `after_run_test.exs`, `output_preview_test.exs` y fixtures stock offline de
  Anthropic, Responses y Gemini. Para 3.x quedan el buffer y el log durable
  de Session y `tool.start`.
- El cierre «Langfuse u Opik reconocen entrada y salida sin mapeo propio» solo
  tiene evidencia offline (fixture de la semconv); los arneses remotos de
  aceptación se actualizaron a las claves `gen_ai.*` pero no se ejecutaron.

**Evidencia:** `event_stream_contract_test.exs` (secuencia exacta de un paso con
tool y uno final; `step_finished(:failed)` antes de `{:error, _}`; sin demanda
el worker y las tareas de tool se bloquean tras una entrega; previas opt-in;
`events_since` k+1..n sin hueco y `{:cursor_expired, _}` de otro emisor y de un
buffer superado; `strip_content/1` sobre el catálogo; canario de prompt en toda
la metadata y medidas `[:exagent | _]`; un `model.request.stop` por petición con
reintento de output y claves ausentes con uso desconocido; `persistence` igual
en `health` y terminal en los tres modos), `open_telemetry_test.exs` contra
`test/fixtures/otel/exagent_gen_ai_v2.json` (spans, tipos y atributos; sin
contenido no hay `gen_ai.*.messages`; con redactor el JSON cumple el esquema y
`:drop` quita el campo), suites migradas y
`published_continuation_restore_test.exs` en verde.
`bin/check --partitions 9` (2026-11-24, evidencia
`.exagent-local/checks/lane-k5/20261124T101642Z-454470`): whitespace, formato,
sondas, documentación, enlaces y paquete en verde; suite 2.280 pruebas, 36
excluidas y 0 fallos. `package-match` falló solo por las cabeceras del archivo
(«Member contents and modes match», orden de directorio en tmpfs);
`package-isolation` se ejecutó a mano y pasó.

### K6. Aprobación e interrupciones v2 — hecho, cortes C1–C5 (2026-11-24)

Propuesta: [specs/K6-approvals.md](specs/K6-approvals.md).

**Hecho:**
- **C1. Bandeja y retorno.** `Continuation.pending/2` (sustituye a
  `pending_approvals/2`) devuelve `ApprovalRequest` y `DeferredCall` de una
  revisión, con binding por item: las solicitudes de una lectura se deciden en
  cualquier orden (escritura nueva con la revisión leída, replay con la del
  recibo). Toda mutación devuelve `admin_reply` (`status revision replayed
  continuation pending`; `record`/`receipt` con `diagnostics: true`);
  `:approved` sale del último recibo. `Server.pending/1`, `Server.decide/4` (item
  o `:run`) y `Server.supply_result/4`, con `:stale_request` sin IO para un item
  ajeno. Opciones inválidas → `ArgumentError`.
- **C2. Frame10/11.** Deny por llamada (con mensaje), cancel, expire y poda de
  raíces canceladas o expiradas; `reconcile`, `reconcile_model`, `retry_effect`
  y `reset_snapshot` → `:unsupported_operation`. La evidencia estructural
  acepta el estado `cancelled`.
- **C5. Proyección y compactación.** `get/2` añade `effects` tipados sin args
  (incluidos los de modelo), `kind`, `revision`, `record_id`, `run_id` y
  `pending`. Recibos ≤1024 por run; `start` conserva el último de los 64 runs
  anteriores más recientes y rechaza sus IDs (`:invalid_start`).
- **C3. Decisiones ricas.** `{:approve, args:}` (con `tool:`; nombre, fingerprint,
  validación, normalización y `max_payload_bytes`), `{:deny, message:}` y
  `:cancel`; `decisions` declara lo admitido. La decisión persistida lleva
  `args`/`args_hash` o `message`, liga el intent a los args aprobados y se
  revalida al reanudar (`{:tool_approval_failed, n, {:invalid_args, _}}` y
  `:not_executed`). Deny por llamada no termina el run, tampoco en registros 2.x.
  El callback síncrono `:approve` y `Permissions.resolve/3` aceptan las mismas
  decisiones.
- **C4. Diferidas.** `{:defer, meta}`/`{:defer, meta, kind:}` en un run de agente
  raíz con continuación; `supply_result/4` liga el resultado por
  `deferred_hash` y el callable no se repite; cancelar una `:external` abierta
  deja `:uncertain`. Sin continuación o en un hijo: `{:deferral_unsupported, n}`
  y llamada `:unknown`. Eventos `:approval_decided` (`action`, `approval_id`,
  `call_id`, `tool_name`), `:deferred_result_supplied` y `pending` en
  `:approval_requested`, sin args, mensajes, meta ni resultados.
- Sin versiones nuevas de record, execution ni frame. Fixtures 2.3 nuevas
  generadas con el código 2.3.0 publicado: `agent.json` (Frame3 `pending` con dos
  aprobaciones) y `receipts.json` (Server con 1020 recibos, el último registro
  completado antes de que 2.3.0 falle por `:receipt_limit`; 1024 exactos no se
  alcanzan por la reserva de limpieza). La Flow `pending` ya existía.

**C6. Demo.** `examples/approval_demo` edita los argumentos de una llamada,
deniega otra con un mensaje que el modelo guionizado refleja y aporta un
resultado `:external` diferido tras reiniciar VM y PostgreSQL;
`EXAGENT_DEMO_SELFTEST=1 bash examples/approval_demo/run.sh` lo comprueba sin
navegador (exit 0) y un recorrido por el websocket real del LiveView confirmó
los formularios con dos reinicios. Queda fuera del gate offline porque descarga
dependencias y arranca PostgreSQL. F1.4 sustituyó la receta LiveView por el chat generado y su perfil
`gen-live` (evidencia en F1). Fuera de alcance (3.x): `notify_model`, editar en Frame10/11,
diferidas en Composition/Flow, `Tool.new(kind: :external)`, `Tools.ask_user/1`,
`expires_at` por solicitud, `decide_many` y aprobación MCP durable. La ola 5 implementa elicitación durante una llamada viva.

**Evidencia:** `continuation_decisions_test.exs` (C3a: manipular
`decision.args` sin y con digest falla antes de IO, bytes intactos; C3b: lote
editar/denegar/permitir tras reinicio de Store y tools, args editados una vez;
C3c: validación de ediciones y de la decisión persistida),
`continuation_deferral_test.exs` (C4a–d), `continuation_inbox_test.exs` (C1,
C5a con 2.000 turnos de Server, C5b, C5d), `structural_admin_test.exs` (C2) y
`published_continuation_restore_test.exs` (2.3 Frame3 y árbol con deny, Flow
y Sequence con deny, cancel/expire/poda de Flow, Server con 1020 recibos que
arranca turno). El catálogo Event v2 y el stream tipado conservan el origen de
los argumentos y los identificadores de la bandeja; la prueba de redacción
comprueba mensajes, args, meta y resultados. La suite focal de siete archivos
pasó 73 pruebas. En la prueba de delegación entre VMs se reprodujo
`:unconfirmed_continuation_worker` con un lease de 1 s: antes de la ola 23,
el lease limitaba el plazo del worker y podía vencer antes de `call_wrap`. La fixture
usa 30 s y espera la expiración real antes de recuperar. El archivo pasó
aislado dos veces (7/7) y dentro de la suite particionada.

`bin/check --partitions 9`, carril `lane-k6b`, evidencia en
`.exagent-local/checks/lane-k6b/20261124T105030Z-724505/`: 2.365 pasadas, 36 excluidas,
cero fallos en las nueve particiones. Formato, compilación y sondas pasaron.
El comando salió con 1 en ExDoc por tres referencias al tipo oculto de Store.
Se corrigieron a `Store.scoped()` y se declaró `:deferred` en el tipo
`ToolReturn.status()`. Después pasaron 35 pruebas, formato, ExDoc estricto,
enlaces y aislamiento del paquete. La comparación con un snapshot corregido
dio igualdad de miembros, contenido y modos, con orden distinto en el tar y
la lista de ficheros de los metadatos de Hex en tmpfs.

### K7. Modelos multiproveedor — hecho, K7.1–K7.6 (2026-11-24) y K7.6b (2026-11-25)

- **Auditoría, ola 4.** `ReqLLM.HistoryCodec` reconstruye el contexto stock desde historiales v1–v5. `req_llm_history_codec_test.exs` comprueba sin transporte identidad de endpoint, firmas y sobre R1.2.

Propuesta: [specs/K7-models.md](specs/K7-models.md), con las decisiones del
coordinador (credenciales del entorno solo en la forma de una línea, reasoning
resuelto y explícito, Gemini solo si pasa sus fixtures, límites del stream sin
cambios).

**Hecho (K7.1–K7.4):**
- **Contrato base (K7.1):** `ModelProfile` podado a `supports_tools`,
  `supports_json_schema_output` y `accounting_quality`; `output_mode` en
  `:text | :tool | :native`. `reasoning_mode :disabled | :enabled` resuelto
  desde el catálogo y guardado; `reasoning_effort` string. Un `total_timeout`
  de 120 s en buffered y stream (1..300 000), sin heredar `config :req_llm`.
  Regla única de continuación con `{:continuation_mismatch, :target | :routing
  | :mode}`, que Fallback salta, y texto sin continuación aceptado.
- **`:auto`, binding v2 y continuación v5 (K7.2):** perfil por proveedor y wire
  declarado, nunca por nombre; capacidades estáticas en `ExAgent.new/1`;
  credenciales por petición en la forma de una línea; binding ReqLLM/Fallback
  v2 con v1 canonicalizado; continuación v5 con `profile` y `reasoning`
  tipado, lectores v1–v4.
- **Anthropic Messages (K7.3):** tools, stream y thinking firmado/redacted
  reenviado byte a byte; `auto` con thinking; presupuesto que no cabe →
  `{:unsupported, :thinking_budget}`; `{:thinking_delta, _}` en stream.
- **OpenAI Responses (K7.4):** `store: false`, `include` cifrado, sin
  `previous_response_id`; `strict: false` aunque el catálogo marque strict;
  native con `text.format`. Dos guards nuevos del propio K7: `max_tokens` viaja
  como `max_completion_tokens` (stock fallaba con `on_unsupported: :error` en
  los modelos de reasoning) y un `status` distinto de `completed` es terminal
  incompleto (stock lo leía como stop y habría ejecutado la tool).

- **Salida y resultado (K7.6).** `structured_output_test` cubre ramas, texto, colisiones y terminales.
  `continuation_runtime_test` verifica la huella y el struct al reanudar. En el carril aislado,
  2.341 pruebas offline pasaron y 36 quedaron excluidas. ExDoc, enlaces y aislamiento del paquete
  pasaron. `package-match` difirió por el orden de entradas del TAR en tmpfs.
- **Funciones de salida (K7.6b, 2026-11-25).** `Output.function/4` con la API de
  K7 §2.5: corre una vez tras los validadores; retry en `output_retries`;
  `{:output_function_failed, name, r}`; JSON exacto con continuación o
  `{:output_not_persistable, name}`; rama `"kind": "function"` en el descriptor
  v2. Evidencia: `output_function_test.exs` (7 pruebas, 8 sondas; design §12,
  «Funciones de salida (K7.6b)»).
- **Native en Anthropic (2026-11-25).** `output_config.format` por la opción stock
  si el catálogo declara `json.schema`, con un schema reducido a lo que expresa
  la decodificación restringida y validación local completa. Gemini sigue sin
  native (la operación `:object` de stock reabre los huecos de K7.5). Evidencia:
  `req_llm_profiles_test.exs` y `req_llm_profile_contract_test.exs` (6 sondas;
  `bin/check` 2542/73; design §12, «Salida native en Anthropic; Gemini sin native (K7)»).
- **Salida `:prompted` (2026-11-25).** Un módulo Ecto sin tools ni native: el
  esquema viaja en una instrucción de la proyección y el modelo recibe una
  petición `:text`; el texto entero o un único fence es el objeto, validado con
  JSV y el changeset. Sirve en Gemini, OpenRouter y `:text_v1`; las composiciones
  durables lo rechazan. Evidencia: `prompted_output_test.exs`, pruebas de cable en
  Anthropic y Gemini y un resume C7 por el preflight del adapter (7 sondas;
  `bin/check` 2550/73; design
  §12, «Salida prompted (K7)»).

- **Q1 corte A (2026-11-27).** Ollama, LM Studio, vLLM, Groq, DeepSeek,
  Mistral y xAI seleccionan `:chat_tools_v1` en Chat Completions. En
  `req_llm_chat_providers_test.exs` las capturas de ReqLLM 1.31.0 acreditan
  el sobre obligatorio, identidad de llamadas paralelas y cierre HTTP y SSE. Ollama
  reanuda una aprobación en ETS y PostgreSQL privado. Cerebras conserva
  `:text_v1` por la reescritura de stock. Queda pendiente la aceptación
  de los nuevos endpoints de inferencia reales.
  [Perfiles](../guides/models-and-limits.md#profiles)

- **Q1 corte B (2026-11-27).** Azure OpenAI Chat y Responses y Vertex
  Gemini y Claude pasan las pruebas del sobre obligatorio HTTP y SSE y los siete casos
  de `mix exagent.qualify` en loopback. Azure Chat reanuda una aprobación
  en ETS y PostgreSQL. G3 de Azure y Vertex queda pendiente.
  [Configuración y límites](../guides/models-and-limits.md#azure-vertex-bedrock)

- **Q1, QA-w42 H1 (2026-11-28).** Las 11 rutas Q1 y OpenAI Chat
  rechazan un sobre inválido antes de cualquier efecto, también en un
  solo delta SSE. Azure Responses buffered rechaza claves duplicadas;
  en las demás rutas de la matriz stock conserva la primera aparición.
  Bedrock Claude Haiku 4.5 en InvokeModel conserva IDs paralelos y pasa
  la matriz de Vertex Claude, incluidos los siete casos de cualificación
  y la reanudación en ETS y PostgreSQL. Converse sigue en `:text_v1`
  por la fusión de llamadas paralelas y la pérdida de propiedad.
  G3 de InvokeModel queda pendiente. [Sobre y duplicados](../guides/models-and-limits.md#tool-argument-envelope)

- **Q1 y Q5, ola 45 (2026-11-28).** Chat conserva el pensamiento de
  texto, lo separa de la salida y lo omite al proyectar historial. Las
  pruebas HTTP y SSE incluyen el rechazo de detalles opacos y las
  aprobaciones de Ollama con pensamiento reanudadas una vez en ETS y
  PostgreSQL. La resolución de IDs no catalogados de Ollama, LM Studio
  y vLLM se verifica con cero avisos. La matriz de Q5 cubre pensamiento,
  sobres inválidos y un fin por longitud con sobre completo.
  P1 en Inkling-2-Mini (llama.cpp por la ruta vLLM) conservó 200/200
  sobres válidos y pasó de 0/200 a 200/200 runs con un efecto y recibo
  correcto. Ninguno de los 200 reprodujo la frase exigida por el oráculo.
  La cualificación completa del endpoint sigue pendiente (3/7 casos).
  [Decisión](../architecture/design.md#2026-11-28--pensamiento-de-texto-en-chat-completions-ola-45)

**Pendiente:**
- K7.5 Gemini: hecho offline (design §12, «Perfil `:gemini_v1` en 3.0») y
  cualificado contra la Gemini API el 2026-11-25 (ver «Gemini real» arriba).
- K7.7 cualificación real por perfil: `:openai_responses_v1` y
  `:anthropic_messages_v1` cualificados contra sus APIs, con reenvío de
  reasoning, getting started validado con OpenAI y Anthropic, y ChatApp entero
  sobre los dos (ver el estado de G3). `:chat_tools_v1` y `:openrouter_chat_tools_v1` no se han repetido
  contra APIs reales en 3.0 (sus recibos son de 2.x, vía OpenRouter).
- Eventos y spans con `exagent.model.profile`/`exagent.reasoning_mode`: K5.

**Evidencia:** `req_llm_profile_contract_test.exs` (Fallback salta `:routing`
y `:mode` sin IO; historias v1/v3/v4 de 2.x; continuación nil por perfil;
mismo `RequestError` lento en buffered y stream; `:auto` sin IO y sin nombre;
Anthropic native → `ArgumentError`; C7 pausado con binding v1 reanuda con un
efecto; clave por petición nunca guardada; texto 2.x con `profile: :text_v1`) y
`req_llm_profiles_test.exs` (suite R1.2 por perfil en `:buffered`, `:stream` y
`:fragmented`, estados Responses no completados, `signature` y `data` byte a
byte, `tool_choice` con thinking, límite de chunks con cero efectos,
`encrypted_content` sin `previous_response_id`, `strict: false` de
`gpt-4o-mini` y native de ida y vuelta). Suites ReqLLM migradas,
`published_continuation_restore_test.exs`. `bin/check --partitions 9` del
carril en `.exagent-local/checks/lane-k7/20261124T094120Z-147510`: 2.306
pruebas, 36 exclusiones y 0 fallos; pasan formato, sondas (documentación
incluida), ExDoc, enlaces y paquete. `package-match` solo difiere en las
cabeceras del archivo (miembros y modos iguales: orden de directorios en
tmpfs) y `package-isolation`, lanzado a mano sobre ese paquete, pasa
(`package-isolation.manual.log`).

### K8. Workflows — implementado

[Contrato y cortes](specs/K8-workflows.md). W1, W2, W4 y W5 implementados:
Composition y Flow estables con SemVer, frontera de opciones antes del Store,
callbacks etiquetados, Eval por paso y restauración defensiva. Los workflows en
código con pasos journalizados quedan para 3.x.
Evidencia offline: `composition_definition_test`, `flow_runtime_test`, `sequence_run_test`,
`eval_test` y `published_continuation_restore_test` (Frame10/11 de 2.3).
W3/W6 añaden el resultado estructural, la relectura de estados terminales y errores
de schema acotados con validación del raw. Evidencia en `flow_runtime_test`,
`delegation_runtime_failure_test` y las fixtures publicadas. El harness, ExDoc,
enlaces, paquete byte a byte y aislamiento pasaron en el carril. Nueve particiones:
2.371/2.378 pruebas pasadas y 36 exclusiones; cuatro expectativas migradas y
tres timeouts de transporte pasaron al repetir los casos afectados. En main,
con F3.2 integrado, pasaron las 2.382 pruebas y hubo 36 exclusiones. Todos
los gates de `bin/check --partitions 9` salieron con 0. Evidencia en
`.exagent-local/checks/20261124T112047Z-978090/`.

El punto 7 entró en 3.0 (2026-11-25): una tool no ofrecida da una corrección en
Composition y Flow durables, como en un run. El lote persiste el presupuesto 1;
un lote abierto por 2.x conserva su 0 porque el run lee los límites persistidos.
Evidencia offline en `durable_unknown_tool_test.exs` (Composition y Flow) y cuatro
sondas; `bin/check --partitions 9`: 2565 pruebas, 73 exclusiones, todos los pasos en verde.

Las pruebas de drenaje de Flow (ola 14) ordenan las dos ramas mediante señales
de progreso. El reintento de checkpoint precede al vencimiento explícito del
lease en el Store de prueba. La reproducción y la traza bajo contención de CPU
están en `.exagent-local/checks/lane-deflake14/`.

El veto de salida de Flow (ola 19) usa un certificado de la petición
confirmada y el cierre de rama existente. `flow_output_veto_test.exs`
cubre las políticas, el rechazo de evidencia inválida, el drenaje
y el reinicio entre veto y cierre. La evidencia de la copia está en
`.exagent-local/checks/lane-flowveto/`.

### K9. Runtime con estado — hecho

**Ola 20 (2026-11-26).** Cancelar por ID una pausa C7 emite el evento
correlacionado una vez confirmado el CAS. El snapshot conserva el
historial anterior y la cola vuelve a avanzar tras resolver los efectos.
La lectura de una aprobación o un run listo entrega la referencia de
reanudación. Las regresiones cubren demanda, PubSub, Eval Online, ACK
perdido, restauración y conciliación. El Store se verifica en ETS y
PostgreSQL privado inline y segmentado.
[Migración](../guides/migration.md#cancel-turns-by-receipt-and-bound-cold-activation)

**Hecho (2026-11-23):**

- `child_spec` de Session con id `{:exagent_session, id}` y reinicio
  `:transient`.
- `:timeout` en los controles con IO y en las mutaciones.
- Persistencia con una sola forma, `%{mode, status, revision, error}`, y
  `:checkpoint_pending` en ambos modos.
- Máquina de estados de Server documentada en su `@moduledoc`.
- `Record` y `Checkpoint` internos. El Store atómico propio queda declarado
  como no soportado.

Evidencia: los tests de contrato de Server, Session, Jobs y continuación, con
el check de la sección Estado.

- `Session.child_spec/1` con un id por `session_id` y la misma estrategia de
  reinicio que Server (A4).
- `:timeout` en los controles que hacen IO y en las mutaciones de Session.
- Máquina de estados de Server documentada; `continuation_abort_run_id` sale
  de `health`.
- Ocultar `Continuation.Record` y `Checkpoint`, quitar «experimental» de Store
  y Postgres, y exponer o declarar el reducer para Stores atómicos propios (A5).

**Ola 19, puntos 3 y 4.** `abort_run/3` cancela por el ID reservado, libera bytes
de cola y coteja run y revisión en la pausa C7. `Conversations` agrupa las
activaciones en frío, preserva el lookup previo y limita las claves nuevas.
Las regresiones cubren ambos órdenes de arranque y cancelación, pérdida de
ACK, CAS en ETS y PostgreSQL inline y segmentado, y 24 esperas concurrentes.
[Migración](../guides/migration.md#cancel-turns-by-receipt-and-bound-cold-activation)

## Fase F — Funciones de adopción

La investigación coincide en que adoptar ExAgent cuesta más que su calidad. Lo
que más movería la adopción, por orden (I:elixir-ecosystem §2). Propuestas con
decisiones del coordinador: [F1](specs/F1-installer.md), [F2](specs/F2-dashboard.md),
[F3](specs/F3-conversations.md), [F4](specs/F4-evals.md) y [F5](specs/F5-toolsets.md).

**F3.2 hecho.** Valla al abrir/reanudar y CAS de snapshots en ETS y Postgres.
Evidencia en `continuation_server_test.exs` (dos escritores, carrera de create,
cancelación de cola y resume directo), `store_test.exs` y `store/postgres_test.exs`
(revisión obsoleta e idempotencia).

**F3.4 hecho (2026-11-24).** `registry: :global | {módulo, opts}` en
Conversations con el behaviour `ExAgent.Conversations.Registry`; un registro de
clúster exige continuación durable en un Store atómico y durable, y al sanar una
partición el dueño descartado termina su run, cancela la cola y para con
`{:shutdown, :superseded}` (`conversations_cluster_test.exs` con tres peers,
design §12; `bin/check --partitions 9` con 2.529 pruebas y 73 exclusiones,
`.exagent-local/checks/20261124T232441Z-1463506/`).

En main, `bin/check --partitions 9` pasó con 2.375 pruebas y 36 exclusiones,
incluidos los gates de documentación y paquete
(`.exagent-local/checks/20261124T111618Z-942430/`). Las siete pruebas del
adaptador pasaron también contra PostgreSQL 17.4 local en el carril F3.2.

- **F1. Instalador Igniter y generador LiveView.** `mix igniter.install
  exagent` y `mix exagent.gen.live`: chat con streaming, aprobación durable,
  worker de Oban y migraciones. **Cierre:** una app nueva funciona en 5
  minutos. F1.1–F1.3 aportan la DDL versionada, dos árboles golden y el
  perfil `gen-live` con Models.Test, Oban manual y PostgreSQL privado.
  En el carril, el perfil pasó cinco pruebas con PostgreSQL 17.4, verificó
  la idempotencia y el guard de producción. En el check de nueve particiones
  fallaron dos golden bajo una ruta oculta. Tras cargar las fixtures
  explícitamente, la partición afectada pasó sus 178 pruebas. ExDoc, enlaces y
  aislamiento pasaron por separado. Los TAR difirieron en orden de miembros.
  En main, `bin/check --partitions 9` pasó completo: 2.405 pruebas, 36
  exclusiones, TAR idéntico y aislamiento verificado. Evidencia en
  `.exagent-local/checks/20261124T122457Z-1529990/`. El recibo del
  consumidor generado, contrastado con las fuentes y plantillas integradas,
  está en `.exagent-local/checks/lane-f1/gen-live-b_cfsu7t/report.json`.
  La revisión de la candidata añade regresiones de DOM al terminar y remontar,
  ACK perdido, límite combinado de cassette, gate Mix del juez y caducidad.
  El índice del TAR distribuye el destino de diseño. Evidencia en el informe
  del carril `lane-g-fixes/REPORT-g-fixes.md`.
  F1.4 retira las macros y sus perfiles y documenta el chat generado. Medida
  con modelo real en G3: gen-live en 58 s con caché caliente y el chat generado
  2/2 con Luna y con Haiku (`.exagent-local/checks/g3-genlive/`).
- **F2. Depurador en vivo.** Core implementado: estado OTP redactado,
  listado acotado y Runtime v1 con eventos y pendientes en el nodo de origen.
  Evidencia offline en `runtime_test.exs`, `continuation_server_test.exs` y
  `store/ets_cluster_test.exs`. La página `exagent_dashboard` 0.1 (F2.3) está
  en `dashboard/`, pendiente de autorización para publicar. La ola 10
  alinea eventos sin contenido, acuses inciertos y uso cualificado, y permite
  paginar cabeceras guardadas por ámbito. Las pruebas LiveView verifican esos
  caminos, el buffer, los pendientes y la paginación de continuaciones.
  `bin/check` invoca `bin/check-dashboard --no-deps-get` contra el core local.
  La etapa registra formato, compilación estricta y tests en
  `.exagent-local/checks/dashboard-*`. El job `dashboard` de CI verifica el
  paquete por separado.
  La ola 11 corrige los siete hallazgos de revisión. La sesión firmada lleva
  una referencia a la configuración, se revalida el namespace y se liga el
  cursor al Store resuelto. El refresco usa un plazo compartido de un segundo
  y conserva la procedencia de tokens. `dashboard_test.exs` cubre la revocación,
  el cambio de Store, la privacidad y la muestra de 501 dueños.
  `dashboard_data_test.exs` verifica la pérdida del nodo y la retención
  de eventos. `dashboard_check_test.exs` exige el recibo de ExUnit.
  La ola 37 añade el inspector candidato por namespace, con actor, efectos
  sin confirmar y evidencia de reconciliación. `dashboard_inspector_test.exs`
  verifica el recorrido en ETS y PostgreSQL privado. `dashboard/bin/check-package`
  ejecuta esas pruebas desde los TARs compilados en un consumidor Phoenix.
  La ola 39 añade las acciones candidatas al historial guardado. Las pruebas
  comparan los bytes de origen, descartan bifurcaciones con efectos abiertos
  y reproducen el caso y la cassette redactados sin repetir la tool original.
  La ola 40 proyecta la ruta y el estado de las pausas de hijos Frame3.
  La matriz del inspector cubre una nieta con aprobación, diferida y dos
  rondas MCP, la conciliación de una diferida incierta y el rechazo de ambas
  acciones sobre el corte afectado. El consumidor monta la página de los
  TARs y repite los recorridos por ETS y PostgreSQL.
  Los TARs también pasan en una app de Phoenix 1.8.17 con LiveDashboard
  0.8.7 y la única ruta del dashboard detrás de la autenticación del host.
  `event_stream_contract_test.exs`, `open_telemetry_test.exs` y
  `published_continuation_restore_test.exs` cubren referencias de observación
  y registros de 2.3 restaurados. Evidencia offline, publicación pendiente.
  En main con F5, `bin/check --partitions 9` pasó con 2.391 pruebas y 36
  exclusiones; ExDoc, enlaces, identidad y aislamiento del TAR pasaron en
  `.exagent-local/checks/20261124T114507Z-1184620/`.
- **F3.1 y F3.3 implementados.** Activación local, hibernación, adjuntos y
  parada por inactividad. Evidencia en `conversations_test.exs` (100 llamadas
  concurrentes, crash, cola y timeout), `continuation_server_test.exs`
  (restauración pausada y reintento tras valla), `server_checkpoint_contract_test.exs`
  (checkpoint pendiente) y `runtime_test.exs` (proyección). Registro global F3.4 hecho en 3.0 (abajo).
  En main, `bin/check --partitions 9` pasó con 2.400 pruebas y 36 exclusiones.
  Pasaron ExDoc, enlaces, comparación byte a byte del TAR y aislamiento del
  paquete (`.exagent-local/checks/20261124T120146Z-1337631/`). Sigue F1.
- **Bifurcación en F3.** Bifurcación de la frontera confirmada y regeneración
  con una nueva admisión. La primera escritura C7 confiere un diario nuevo
  a la rama. El Store conserva la pertenencia para inventario y borrado.
  [Contrato y pruebas](../guides/runtime-and-events.md#fork-and-regenerate-conversations).
- **F4. Evals para CI.** E1–E4 y prompt implementados: cassette en Model, replay con guard, runner, informe v1, gate de baseline y estadística pareada `beta_paired_v1` con `pass^k` (E4, 2026-11-25: el gate falla por `verdict` o regresión significativa; 7 sondas; `bin/check` 2556/73; design §12, «Estadística pareada y pass^k en Eval (F4 E4)»). E5 (2026-11-25): uso del juez en `Result.grading` y `summary.grading` con cobertura, `:model` en `Eval.evaluator/3`, aviso `judge_same_model` y `Eval.calibration/3` con intervalos `beta_uniform_v1`; 9 sondas; `bin/check` 2561/73; design §12, «Uso del juez, aviso de modelo compartido y calibración (F4 E5)». Evidencia offline: `test/exagent/eval_fixture_test.exs`, `test/exagent/eval_test.exs`, `test/exagent/eval_statistics_test.exs` y `test/exagent/eval_judge_test.exs`. Límite: el aviso compara `{system, name}`, y un evaluador propio sin `:model` que no devuelve su uso queda fuera del grading.
- **F5. Toolsets componibles.** `prefix/2`, `filter/2`, `rename/2` y
  `require_approval/2`, que resuelven los nombres duplicados entre servidores
  MCP (I:pydantic-ai 5). Implementado el suelo de aprobación y la identidad
  remota en el binding v1. Evidencia offline en `toolset_test.exs`,
  `mcp/continuation_binding_test.exs` y `delegation_runtime_test.exs`. Quedan
  para 3.x los predicados por argumentos y las anotaciones MCP.
  Verificación en main: 2.386 pruebas pasadas por particiones, 36 excluidas.
  La primera ejecución de `bin/check --partitions 9` salió con 2 (dos plazos
  HTTP y un lease de Flow vencido). Las dos particiones afectadas pasaron
  completas al repetir con el mismo snapshot y semilla. ExDoc, enlaces, TAR
  idéntico y aislamiento pasaron. Logs en
  `.exagent-local/checks/20261124T113607Z-1101323/` y `recovery/`.

## Fase G — Puertas de publicación 3.0

Las seis correcciones de la revisión única se verificaron con las regresiones
del lote y sin segunda revisión independiente. En main, `bin/check --partitions 9`
pasó completo con 2.407 pruebas y 36 exclusiones, incluido el TAR idéntico y
su aislamiento (`.exagent-local/checks/20261124T124543Z-1707946/`). El perfil
gen-live pasó seis pruebas con Models.Test y PostgreSQL 17.4; sus fuentes y
plantillas coinciden con main. Recibo en
`.exagent-local/checks/lane-g-fixes/gen-live-w1_s7vj5/report.json`.

- **G1. Documentación implementada.** README y getting started comparten un
  ejemplo de hasta diez líneas ejecutado en `documentation_probe.exs`. La
  migración 2.x cubre API, defaults, registros en vuelo y módulos ya generados.
  El changelog agrupa la candidata y conserva el historial publicado. La receta
  describe las plantillas verificadas por `gen-live`; la demo C6 se cerró después.
  En lane-g1 pasaron las 22 pruebas de documentación y la receta de dispatch.
  `bin/check --partitions 9` pasó con 2.407 pruebas y 36 exclusiones, ExDoc,
  enlaces, identidad del TAR y aislamiento. Recibo del carril en
  `.exagent-local/checks/lane-g1/20261124T125322Z-1773623/exits.txt`.
  En main se verificaron las mismas 2.407 pruebas, 36 exclusiones y todos los
  gates hasta aislamiento del TAR (`.exagent-local/checks/20261124T125805Z-1821679/`).
  En la ola 45 el bloque tipado del README se ejecuta offline por sí solo.
  La sonda de documentación pasa 43 casos y el sitio ExDoc verifica sus
  enlaces. Las regresiones de CLI cubren la ayuda de `qualify` y el resumen
  de Doctor. [Diseño](../architecture/design.md#2026-11-28--primer-recorrido-y-diagnóstico-de-modelos-ola-45)
- **G2. Verificación offline.** `bin/check` completo, el paquete con su TAR
  verificado y las integraciones de framework.
  El perfil `--chaos` verifica la partición real de tres nodos, la valla C7 y
  el rescate de la entrega con Lifeline sobre PostgreSQL privado.
  La ola 29 añade operaciones intercaladas, un historial comprobable por
  semilla y reservas de Budget y RateLimiter que sobreviven al corte y al
  reemplazo de la réplica. `--chaos-long` amplía la muestra y añade el soak
  de 20 minutos de la ola 41 sobre una app generada. El gate comprueba
  el libro externo de efectos, la pendiente de memoria por VM y las filas
  SQL con la retención en marcha.
  [Escenarios y reproducción](verification.md#caos-de-clúster).
  La [verificación de publicación](verification.md#criterio-de-publicación)
  exige tres pasadas consecutivas de nueve particiones, una con dos schedulers.
  El perfil gen-live de estas fuentes pasó sus seis pruebas con Models.Test y
  PostgreSQL 17.4, incluida la regeneración idéntica y el cierre del clúster
  (`.exagent-local/checks/g2-framework/gen-live-js9n2p5z/report.json`).
  El TAR integrado (SHA-256 `94e0256535c03aad08cb5e80f5cdb725cde0e891e672233152ed9784c0d37359`)
  pasó los ocho casos del manifiesto en cada grafo (none/API/SDK/exporter,
  semilla 771506, Elixir 1.20.0/OTP 29, cero exclusiones). Los 201 módulos
  de ExAgent en cada grafo proceden de esos bytes. C7 pasó con la sonda original;
  SDK y exporter verificaron 13 spans cada uno, con OTLP en loopback para exporter.
  La sonda 2.x de streaming se reprodujo en `.exagent-local/checks/g2-framework/consumer-stream-before.log`.
  Se actualizaron las expectativas de stream, ReqLLM y nombres de spans.
  El runner final sale 1: cada grafo registra 19 avisos de TOML 0.7.0 y 19 de
  WebSockex 0.5.1 en `compile-edge`; exporter añade 9 de gproc 1.2.0 en
  `compile`. Recibo archivado en main, `.exagent-local/checks/lane-g2/consumers/summary.term`.
  La [verificación](verification.md#consumidores-de-bytes-del-paquete) describe los artefactos.

  El 2026-11-27, pkg31 alineó la sonda ReqLLM con la cobertura que introdujo
  `12fbf0f` y añadió una regresión en la suite principal. Sobre la base
  `22cf307`, con `ERL_FLAGS='+S 2:2'`, `bin/check --partitions 9 --package-consumers`
  pasó 4.092 pruebas y propiedades con 469 exclusiones. El TAR coincidió
  byte a byte con el de las particiones. Los grafos none, api, sdk y exporter
  dieron 8/8 y `runtime_contracts: :passed`. El diagnóstico estricto salió 1 por avisos
  de `websockex` y `toml` en los cuatro grafos y de `gproc` en exporter.
  Evidencia en `.exagent-local/checks/lane-pkg31/20261127T052052Z-1377871/`.
- **G3. Aceptación real.** ChatApp con proveedores reales y los perfiles de K7.
  Requiere la autorización del usuario porque tiene coste. Por defecto usa las
  APIs directas: OpenAI `openai:gpt-6-luna` y, opcional, Anthropic
  `anthropic:claude-haiku-5-5`; las claves van en el `.env` de la raíz (0600).
  La suite opt-in de multimedia cualificó tres operaciones OpenAI y Files API
  de Anthropic. Vertex OCR necesita credenciales regionales.
  [Matriz multimedia](../guides/models-and-limits.md#qualify-media-providers)
  Para Q3, F1.4 ya ejercitó el chat generado con Luna y Haiku y `fork31`
  cualificó el prefijo conservado al bifurcar. El G3 opt-in del recorrido
  generado final incluye regeneración, agente de fondo, bandeja raíz y
  conciliación. Queda pendiente sobre las fuentes integradas y requiere
  autorización de gasto.
- **G4. Publicado (`v3.0.0`, 2026-11-29).** Commit `f1b8ba8f` en `main`, tag
  `v3.0.0`, [GitHub Release](https://github.com/akorda-software/exagent/releases/tag/v3.0.0),
  [workflow 46252278105](https://github.com/akorda-software/exagent/actions/runs/46252278105)
  (`success`), [Hex.pm](https://hex.pm/packages/exagent/3.0.0) (518 ficheros,
  11/11 skills, SHA-256 `129b852c38178783ec708f7ee54dcadb1b78b7c60413745c2a249422b6c23100`)
  y [HexDocs 3.0.0](https://hexdocs.pm/exagent/3.0.0/) verificados en vivo.
  Recibo archivado en `.exagent-local/coordination/EVIDENCE-w25.txt` (`w47-publish`).

## Backlog 3.x (aditivo)

Ordenado por valor estimado; ninguno necesita romper contratos.

- Resultados grandes por referencia con vista previa, y edición del contexto
  antes de resumir (I:harnesses 2, 4).
- Limitador global por proveedor (RPM/TPM, `Retry-After`) (I:elixir-ecosystem 7).
- Guardrails con tripwire en entrada, salida y tools; depende de K4.
- Catálogo declarativo de subagentes y dirigir el trabajo en curso
  (I:harnesses 6–7).
- Livebook/Kino: smart cell.
- Baterías: tool de plan/todo y workspace virtual con backends enchufables
  (I:harnesses 3, 9).
- Caché de prompt portable, evaluación online muestreada, simulación
  multiturno y salida strict (I:evals-observability 7–11).
- Transporte SSE integrado para AG-UI, fork/time travel y artefactos por referencia
  (I:orchestration 9–11).
- Optimizador reflexivo tipo GEPA; no portar DSPy entero
  (I:evals-observability 12).
