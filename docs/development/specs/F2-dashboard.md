# F2 — Depurador en vivo: introspección en el core y página de LiveDashboard

Estado: propuesta. Depende de K5 (cortes 5–6: Event v2, buffer acotado, `events_since/2` y
`Event.strip_content/1`) y de K6 C1 (`Server.pending/1`, `Continuation.pending/2`, `list_runs/2`
con `pending`). Toma `idle_ms` y `attachments` de F3.1 cuando exista. No depende de K7 ni de K8.

## 1. Problema y objetivo

El roadmap pide una «página de LiveDashboard con runs, eventos, uso, aprobaciones pendientes y
continuaciones» (`roadmap.md:500-501`). Hoy un operador no puede verlo sin leer contenido privado:

- **No hay forma de enumerar los procesos vivos.** `AgentSupervisor` es un DynamicSupervisor sin
  índice (`agent_supervisor.ex:27-45`), y los Servers que el host arranca en su propio árbol con
  `child_spec/1` (`server.ex:172-180`) ni siquiera están ahí. El único Registry del core es el de
  PubSub local (`application.ex:29`). Sessions y Jobs tampoco se pueden listar.
- **`health/1` se queda corto** (`server.ex:537-549`): estado, cola, persistencia, ids y
  referencia de continuación, pero ni run en curso ni uso ni tamaño de la historia. `history/1`
  y `usage/1` (`server.ex:270-271`) devuelven la historia entera, así que un panel que la pida
  copia todo el contenido a su proceso y, entre nodos, por la red.
- **Fuga en `:sys` y en los crash reports.** Server, Session y Jobs no implementan
  `format_status/1`. `:sys.get_status/1` y los crash reports vuelcan `history`, la cola `pending` (prompts) y `metadata` (`server.ex:92-124`),
  `shared_state` y `participants` (`session.ex:41-63`) y los resultados de Jobs
  (`jobs.ex:691-705`). Writer y BoundedProcessor ya redactan (`writer.ex:530`,
  `bounded_processor.ex:318`).
- **El contenido viaja por defecto.** Los Events llevan contenido completo y clasificado (K5,
  decisión 3), y `broadcast/4` añade la `metadata` del Server (`server.ex:1568-1595`). La
  telemetría `[:exagent, :run, :start]` lleva `prompt` en sus metadatos (`telemetry.ex:18`), de
  modo que un recolector ingenuo guardaría contenido.
- **Continuaciones.** `Continuation.list_runs/2` (`continuation.ex:30-78`) pagina por Store con
  alcance, pero no hay vista que lo use.

**Objetivo.** El host monta una página en una línea y ve, por nodo: Servers, Sessions y Jobs; el
run en curso; los eventos recientes sin contenido; el uso cualificado y el coste (desconocido ≠
0); las aprobaciones pendientes y las continuaciones por namespace. Ningún contenido sale del
nodo de origen sin opt-in explícito, y el camino caliente no paga nada.

## 2. Diseño propuesto

### 2.1 Reparto entre paquetes

- **Core `exagent`:** `ExAgent.Runtime` (índice local, `list/1`, `info/2`, `pending/2`) y
  `format_status/1` en Server, Session y Jobs. Sin dependencias nuevas.
- **Paquete `exagent_dashboard`**, en el mismo repo bajo `dashboard/`, con versión propia y
  dependencias `phoenix_live_dashboard ~> 0.8` y `exagent ~> 3.0`. Contiene solo la página y no
  es puerta de exagent 3.0.0.
- **Coste.** Un `mix.exs`, un job de CI y una publicación más por release. A cambio, el core no
  compila Phoenix ni HEEx, `package-isolation` no cambia y el ritmo de LiveDashboard no fuerza
  releases del core. La API del core se testea sin Phoenix; la página, con LiveViewTest en su
  paquete.

### 2.2 API de introspección (core)

```elixir
@type kind :: :server | :session | :jobs
@type entry :: %{version: 1, kind: kind(), pid: pid(), node: node(),
                 namespace: term() | nil, id: String.t() | nil, started_at: integer()}
@type content :: false | {:redact, {module(), atom(), list()}}

@spec ExAgent.Runtime.list(kind: kind() | [kind()], namespace: term(), node: node(),
        limit: 1..10_000) :: {:ok, [entry()]} | {:error, :unavailable}
@spec ExAgent.Runtime.info(pid(), content: content(), events: 0..256,
        after: ExAgent.Event.cursor() | nil, timeout: timeout()) ::
        {:ok, map()} | {:error, :unavailable | :timeout | {:cursor_expired, term()}}
@spec ExAgent.Runtime.pending(pid(), content: content(), timeout: timeout()) ::
        {:ok, [map()]} | {:error, :unavailable | :timeout | term()}
```

Valores por defecto: `limit: 500`, `events: 0`, `content: false`, `timeout: 1_000` y
`node: node()`.

- **Índice.** `ExAgent.Runtime.Registry` es un Registry `keys: :duplicate`, particionado por
  schedulers, que arranca `ExAgent.Application`. Server, Session y Jobs se registran en `init/1`
  con la clave `kind` y el valor `%{namespace, id, started_at}`; la baja es automática al salir.
  Cuesta un insert ETS por arranque. `list/1` usa `Registry.select/2` con límite.
- **`info/2`.** Es una llamada dedicada que lee solo el estado en memoria: no hace IO de Store, no
  cambia el estado ni cuenta como actividad para el temporizador de inactividad de F3. El Server
  la atiende durante un run, porque el run vive en otro proceso. Si el proceso no existe da
  `:unavailable`; si no responde a tiempo, `:timeout`. Nunca se usa `:sys.get_state/1`.
- **Mapa `info` del Server** (`version: 1`):
  - `status`, `agent_id`, `emitter_id`, `namespace`, `persistence` y `continuation`, como en
    `health/1`;
  - `pending: %{count, bytes}`;
  - `current: nil | %{run_id, request_id, kind, step, started_at}`;
  - `usage`: el `Usage` cualificado tal cual, con su coste y su calidad;
  - `history: %{count, bytes, last_role}`;
  - `events: %{items, cursor}`, desde el buffer de K5 tras `after`;
  - `process: %{memory, message_queue_len, reductions}`;
  - `idle_ms` y `attachments` desde F3.1; antes de F3.1 valen `nil`, nunca `0`.

  Session expone `status`, `participants` (cuenta), `current`, `revision`, el tamaño de
  `shared_state` y `events`; Jobs
  expone `running`, `max_running`, `finished` y por job `id`, `name`, `status` y `started_at`,
  sin `result`.
- **`pending/2`.** Lee `Server.pending/1` (K6) solo cuando el operador abre el detalle: hace IO de
  Store, pero bajo demanda. Devuelve por petición `id`, `tool`, `decisions`, `expires_at` y
  `args`, aplicando la política de contenido.
- **Entre nodos.** `list(node: n)`, `info/2` y `pending/2` sobre un pid remoto se ejecutan en el
  nodo de origen con `:erpc.call/5`. La redacción ocurre allí, de modo que por la red solo cruza
  el resultado ya redactado.

**Política de contenido.** Es contrato del core:

- `content: false` (por defecto) quita texto de mensajes, prompts, args y resultados de tools y
  la `metadata` del Server. Los eventos pasan por `Event.strip_content/1` y pierden `metadata`.
- `content: {:redact, {m, f, a}}` llama a `apply(m, f, [clase, valor | a])` en el nodo de origen,
  con la clase de contenido de la tabla de K5, y sustituye el valor por lo que devuelve. Una
  excepción deja el campo en `:redaction_failed`, nunca en el valor crudo.
- Una función anónima lanza ArgumentError: no es estable entre nodos ni entre versiones de
  código, y oculta en un closure qué se envía.
- `info/2` nunca devuelve mensajes de la historia, solo su resumen. Leer la conversación es
  trabajo de la aplicación con `history/1` y su propia autorización.

**`format_status/1`.** Server, Session y Jobs lo implementan:

- la historia pasa a `{:redacted, count}`, la cola a su longitud, `metadata` y `shared_state` a
  sus claves y los resultados de Jobs a `:redacted`;
- se aplica a `:sys.get_status/1` y a los crash reports; `:sys.get_state/1` sigue devolviendo el
  estado crudo, y la guía lo advierte;
- es un cambio observable de contrato, con entrada en el decision log (§12) y en el changelog.

### 2.3 Página (`exagent_dashboard`)

```elixir
live_dashboard "/dashboard",
  additional_pages: [
    exagent:
      {ExAgent.Dashboard,
       continuations: [scope: {MyApp.Agents, :store, []},          # apply(m, f, [ns | a])
                       namespaces: {MyApp.Agents, :namespaces, []}],
       content: false}
  ]
```

- **Arranque.** `init/1` devuelve `{:ok, session, [modules: [ExAgent.Runtime]]}`. `menu_link/2`
  da `{:disabled, "ExAgent", "requiere exagent ≥ 3.0 en este nodo"}` donde falta el módulo. No
  se copia código a nodos remotos como hace Broadway Dashboard: el core ya está en todo nodo que
  ejecuta agentes.
- **Pestañas** (`live_nav_bar`):
  - **Conversaciones.** `live_table` con `row_fetcher` sobre `Runtime.list(kind: :server, node:)`:
    id, namespace, estado, cola, run, tokens, coste, historia, memoria y mailbox. El detalle
    muestra `info(events: 50)` y un botón «pendientes» que llama a `Runtime.pending/2`.
  - **Sesiones** y **Jobs**, con la misma forma.
  - **Continuaciones.** Por namespace elegido, `Continuation.list_runs(scope, %{status:, limit:
    50, after:})`, de solo lectura. Si falta `continuations:`, la pestaña no aparece.
  - **Uso.** Agrega el `Usage` de los procesos listados. Lo desconocido se muestra «—» y una suma
    con partes desconocidas, «≥ x»; nunca se suma un desconocido como cero.
- **Refresco.** `handle_refresh/1` usa el refresher de LiveDashboard. En el detalle, el cursor de
  eventos se pasa como `after:`; ante `{:cursor_expired, _}` la página indica «eventos perdidos» y
  reinicia. No hace falta PubSub: la página funciona igual con `PubSub.None`.
- **Solo lectura en 3.0.** Sin decide, abort, reset ni stop desde la UI. La autorización es la del
  pipeline del host: la guía exige montar el dashboard tras autenticación de operador.
- **Contenido.** `content: false` por defecto; `content: {:redact, mfa}` es opt-in en el router y
  se pasa tal cual a `Runtime`. HEEx escapa todo lo que se pinta.

**Contrato y no contrato.**

- Contrato del core 3.0: `list/1`, `info/2` y `pending/2` con sus errores; mapas `version: 1`
  que evolucionan solo añadiendo claves (el consumidor ignora las que no conoce, y quitar o
  cambiar el significado de una clave es ruptura); la política de contenido; la redacción de
  `format_status/1`.
- No contrato: el nombre y el valor del Registry, el mensaje de la llamada, la UI y los
  intervalos del paquete, y el almacenamiento del Recorder.

## 3. Alternativas descartadas

- **sagents_live_debugger.** Paquete aparte con macro de router propia (`sagents_live_debugger
  "/debug/agents"`); descubre agentes por Presence y enseña la conversación completa, con poca
  guía de autorización.
  - Se copia: paquete aparte y detalle por agente.
  - Se descarta: la macro propia (LiveDashboard ya da pipeline, selector de nodo y refresher), el
    descubrimiento por Presence (exige PubSub de Phoenix) y el contenido por defecto.
- **jido_live_dashboard.** Páginas de LiveDashboard sobre el runtime de Jido. Confirma el
  vehículo, no la política de contenido.
- **Broadway Dashboard.** Paquete aparte que copia sus módulos a nodos remotos que no lo tienen.
  Aquí no hace falta: `Runtime` vive en el core.
- **Oban Web.** Paquete aparte con acciones protegidas por un resolver. Se copia la idea del
  resolver para las acciones de 3.x.
- **Solo OpenTelemetry**, como Pydantic AI con Logfire o LangChain con LangSmith. Las trazas son a
  posteriori, salen del nodo y no muestran colas, pausas ni bloqueos vivos. Son complementarias:
  K5 ya emite `gen_ai.*` sin contenido.
- **Ash AI.** No ofrece vista de procesos vivos; sus conversaciones son recursos persistidos.
- **`:sys.get_state/1`.** Copia todo el estado, se bloquea y no es contrato.
- **Índice con `:pg`.** Añade tráfico de pertenencia en todo el clúster por cada Server; basta un
  índice local con `:erpc` por nodo.

## 4. Plan por cortes

- **F2.1 Índice, `list/1`, `info/2` y `format_status/1`** (core). Puede empezar antes de K5/K6,
  sin eventos ni `pending/2`.
  - Tests:
    - (a) un Server en `AgentSupervisor`, otro en un árbol propio, una Session y un Jobs aparecen
      en `list/1` con su `kind` y su namespace, y desaparecen al parar;
    - (b) con un `Models.Test` bloqueado a mitad de run, `info/2` responde dentro del timeout con
      `current.run_id`, y un Store que falla en cualquier llamada no se invoca;
    - (c) con un secreto en la historia y en la `metadata`, ni `inspect(info)` ni
      `:sys.get_status/1` lo contienen;
    - (d) `content: {:redact, fn …}` lanza ArgumentError.
  - Cierra: enumeración y estado vivo del criterio.
- **F2.2 Eventos y pendientes** (tras K5 cortes 5–6 y K6 C1).
  - Tests:
    - (a) `info(events: 10, after: c)` devuelve los eventos posteriores a `c`, sin contenido;
    - (b) con otro `emitter_id`, da `{:cursor_expired, _}`;
    - (c) `pending/2` devuelve args `:redacted`; con MFA, la salida del MFA; si el MFA lanza,
      `:redaction_failed`;
    - (d) un `info/2` remoto con `:peer` (tag `:distributed`) aplica el MFA en el nodo de origen.
  - Cierra: eventos y aprobaciones pendientes del criterio.
- **F2.3 Paquete `exagent_dashboard`** (LiveViewTest dentro del paquete).
  - Tests:
    - (a) la página lista un Server vivo y su detalle muestra los eventos;
    - (b) en un nodo sin `ExAgent.Runtime`, el enlace del menú sale desactivado;
    - (c) con `content: false`, el HTML no contiene el texto de ningún mensaje;
    - (d) sin `continuations:`, la pestaña no aparece; con ella, pagina `list_runs`.
  - Cierra F2.
- **F2.4 Recorder de uso** (3.x, opcional). `ExAgent.Dashboard.Recorder` se engancha a
  `[:exagent, :run, :stop]` y `[:exagent, :model, :request, :stop]` y guarda en ETS un anillo
  acotado (10 000 entradas o 15 min) con uso, duración, modelo y `agent_id`. Nunca guarda el
  `prompt` de `:run, :start`.

**Prioridad.** Lo que más vale es F2.1, y en concreto `format_status/1`: cierra hoy una fuga de
contenido en crash reports y `:sys` con o sin dashboard. Lo imprescindible para 3.0 es
`format_status/1`, y conviene que entren `Runtime.list/1` e `info/2`, aunque al ser aditivos no
necesitan la ventana. F2.2 sigue a K5/K6. F2.3 sale como `exagent_dashboard 0.1` después de
3.0.0 y no la bloquea. F2.4 y las acciones son 3.x.

## 5. Riesgos y preguntas abiertas

1. **¿`ExAgent.Runtime` es contrato 3.0?** Añadir un módulo es compatible en 3.x; el único cambio
   que necesita la ventana es `format_status/1`. *Recomiendo* fijar `version: 1` en 3.0 si F2.1
   llega a tiempo, sin bloquear 3.0.0.
2. **Paquete aparte o dentro.** *Recomiendo* `exagent_dashboard` aparte en el mismo repo: meter
   LiveDashboard opcional en el core obliga a compilación condicional de HEEx y a Phoenix en sus
   tests.
3. **Escala del listado.** Con 100 000 Servers, `list/1` con límite y paginación de `live_table`
   bastan; el Registry particionado evita la contención. *Recomiendo* `limit: 500` por defecto y
   un filtro por namespace.
4. **Mailbox saturado.** `info/2` pasa por la cola del Server, así que un Server atascado tarda.
   *Recomiendo* timeout de 1 s y mostrar «sin respuesta» con `message_queue_len` leído por
   `Process.info/2`, que no pasa por la cola.
5. **Política de redacción.** Un MFA que devuelve el contenido es decisión del host. *Recomiendo*
   documentar que solo `content: false` garantiza que nada sale del nodo.
6. **Acciones desde la UI.** *Recomiendo* dejarlas para 3.x: decide, abort y reset tras un
   `authorize: {m, f, a}` obligatorio, al estilo del resolver de Oban Web, siempre vía `admin_reply`
   de K6.
7. **`idle_ms` y `attachments`** dependen de F3.1. *Recomiendo* `nil` hasta entonces, nunca 0.

## Decisiones del coordinador (2026-11-24)

- `format_status/1` en Server, Session y Jobs es imprescindible para 3.0: cierra una fuga de
  contenido en `:sys.get_status/1` y en los crash reports, con o sin dashboard.
- `ExAgent.Runtime` (`list/1`, `info/2`, `pending/2`) entra en 3.0 con `version: 1` si F2.1 llega a
  tiempo; si no, es aditivo en 3.x. No bloquea 3.0.0.
- Se aceptan las demás recomendaciones: `exagent_dashboard` aparte en el mismo repo (sin romper
  `package-isolation` de `exagent`), `limit: 500`, timeout de 1 s con `message_queue_len`, solo
  `content: false` garantiza que nada sale del nodo, acciones de UI en 3.x e `idle_ms` a `nil`
  hasta F3.1.
- Publicar `exagent_dashboard` en Hex es un paso aparte que necesita autorización expresa del
  autor, igual que la 3.0.0.

## Entró en 3.0 (2026-11-24)

F2.3 se adelanta a la ventana 3.0 como `exagent_dashboard` 0.1.0 en `dashboard/`, sin publicar.
Ajustes frente a §2.3, decididos al implementar:

- Depende de `phoenix_live_dashboard ~> 0.8.7 or ~> 0.9` y declara LiveView 1.x.
  La versión 0.8.7 resuelve la restricción de Phoenix 1.8 generado. La
  página requiere `[module: ExAgent.Runtime]`, el formato que valida
  LiveDashboard. El enlace desactivado lleva la URL de la documentación del paquete.
- El contenido de las pestañas se pinta junto a la barra de navegación, no en sus slots: el
  componente de la barra no repinta un slot cuando solo cambian las asignaciones de la página.
- El detalle de un proceso va en el parámetro `entry` de la URL (el pid codificado), que solo se
  decodifica para el nodo seleccionado; `Runtime` responde `:unavailable` a cualquier proceso que
  no esté en su índice. El cursor de `list_runs/2` se queda en el servidor, como pide su contrato.
- Las filas se resumen con `content: false` siempre, en paralelo y con 500 ms por proceso; un
  proceso que no responde sale como «no reply» con el mailbox leído de la VM. El detalle lee
  páginas de 256 eventos tras el cursor hasta ponerse al día (como mucho 8 por refresco) y guarda
  los últimos 50.
- La pestaña de uso suma las primeras 500 conversaciones del nodo y lo dice si hay más.
