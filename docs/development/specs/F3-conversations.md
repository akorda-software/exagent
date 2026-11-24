# F3 — Conversaciones como procesos: obtener o arrancar por clave, inactividad y registro

Estado: propuesta. Se apoya en K9 (hecho). El corte F3.2 toca `writer.ex` y va detrás de K6 C1.
`:server_stopped` entra en el catálogo de K5. No depende de K7 ni de K8. F1 (cortes 2–3) y F2
(`idle_ms`, `attachments`) dependen de esta propuesta.

## 1. Problema y objetivo

- **Cada host monta su propio registro.** El host arma un Registry y un via-name a mano
  (`runtime-and-events.md:62-67`), y eso solo garantiza «un dueño por nombre en el nodo local».
  No hay obtener-o-arrancar ni parada por inactividad: un Server vive para siempre
  (`server.ex:172-180`, `restart: :transient`). Bajo `AgentSupervisor`, los bucles de reinicio de
  un Server cuya restauración falla gastan el presupuesto compartido de 100 reinicios en 5 s
  (`agent_supervisor.ex:27-45`).
- **La activación perezosa ya existe a trozos.** `init` restaura desde el Store: el registro
  atómico en `server.ex:1294-1334` y el snapshot en `server.ex:1544-1566`. Pending o ready pasan
  a `:paused`, y claimed o uncertain a `:blocked`.
- **Pérdida de actualización entre turnos** (el hallazgo clave). En modo atómico, el Writer que
  abre un turno nuevo relee el registro actual y escribe `start` sobre su revisión
  (`writer.ex:667-683`). El Server no pasa ninguna revisión esperada: sus claves de runtime son
  `on_writer`, `request_id`, `snapshot_base_usage` y `snapshot_metadata` (`server.ex:963-973`).
  Con dos Servers sobre la misma clave (dos nodos tras un netsplit, un proceso viejo y uno nuevo
  tras una cura de `:global`, o un host que llamó a `ExAgent.resume` directamente), el viejo abre
  un turno encima del que confirmó el otro, con su historia en memoria desfasada (`server.ex:96`,
  revisión en `:115`), y su commit gana sin error. El CAS de C7 solo protege dentro de un run.
- **Modo snapshot.** `RuntimeCheckpoint.commit/5` incrementa la revisión
  (`runtime_checkpoint.ex:7-10`), pero el guardado es un upsert donde gana la última escritura
  (`postgres.ex:205-215`, `ets.ex:246-259`). El contrato del Store dice «keep one logical writer
  per key… does not provide distributed locking» (`store.ex:40-45`).

Un registro distribuible sin valla multiplicaría ese riesgo.

**Objetivo.** `Conversations.ensure(name, key)` devuelve el único dueño y lo activa desde el
Store; una conversación inactiva para y libera memoria. Entre nodos nunca hay dos escritores que
confirmen turnos sobre la misma continuación: como mucho uno confirma cada turno, y el otro para
sin IO de modelo ni de tools.

## 2. Diseño propuesto

### 2.1 Ciclo de vida del Server (core, contrato §7)

```elixir
# Nuevas opciones de arranque de ExAgent.Server
idle_timeout: timeout()        # :infinity por defecto: sin cambio para hosts actuales
hibernate_after: timeout()     # se pasa a GenServer.start_link/3
missing: :create | :error      # :create por defecto
@spec ExAgent.Server.attach(GenServer.server(), pid()) :: :ok | {:error, :too_many_attachments}
@spec ExAgent.Server.detach(GenServer.server(), pid()) :: :ok
```

- **Parada por inactividad.** El Server para con `{:shutdown, :idle}` cuando está en `:idle` o
  `:paused`, sin run en curso ni cola, con la persistencia confirmada (sin checkpoint pendiente y
  en un modo distinto de disabled), sin adjuntos y tras `idle_timeout` desde la última actividad.
  No escribe nada al parar: ExAgent ya confirma tras cada turno. `:blocked` y `:reset_required`
  no paran, porque exigen acción explícita.
- **Actividad.** Cuentan las admisiones y finalizaciones, `decide`, `resume`, `abort`, `reset`,
  `checkpoint` y `set_model`, y los cambios de adjuntos. Las lecturas (`history`, `health`,
  `events_since`, `Runtime.info` de F2) no cuentan.
- **`attach/2`.** Monitoriza el pid con un límite de 1024. `detach/2` o el `:DOWN` lo quitan.
- **`missing: :error`.** Si no hay registro ni snapshot, `init` para con `:not_found` y
  `start_link` devuelve `{:error, :not_found}`.
- **ArgumentError** con `idle_timeout` finito sin Store: parar perdería la historia.
- **Evento `:server_stopped`**, sin contenido, con `payload.reason :idle | :superseded`. Se emite
  antes de salir.

### 2.2 Valla de un solo escritor (core, extensión de C7)

- **Clave de runtime.** El Server pasa al Writer una nueva clave `snapshot_fence: %{record_id,
  revision} | :absent`: el `record_id` y la `snapshot.revision` que confirmó o restauró por
  última vez.
- **Comprobación al abrir** (`writer.ex:667-683`). `not_found` exige `:absent`; un registro
  terminal exige el mismo `record_id` y la misma `snapshot.revision`; un conflicto de CAS en
  `create` o `start` cuenta igual. Si algo no coincide, el resultado es `RunError{reason:
  :superseded}` antes de cualquier IO de modelo o de tools. Es una razón nueva del vocabulario de
  K2.
- **`resume`** ya relee el registro (`server.ex:608-631`). La valla añade que su `snapshot` sea el
  que el Server tiene en memoria; si no, el resultado es `:superseded`.
- **Transiciones de administración.** `decide`, `expire` y `cancel` cambian la revisión del
  registro, no su snapshot, así que no disparan la valla.
- **El Server superado** responde al llamante con el error, cancela su cola
  (`server_request_cancelled` con `reason: :superseded`), emite `:server_stopped` y para con
  `{:shutdown, :superseded}`. La siguiente activación restaura el estado vigente.
- **CAS de snapshot** en los adaptadores incluidos (ETS, Postgres y Session por el mismo helper).
  `save` acepta solo la clave ausente, una revisión guardada igual a la candidata − 1, o bytes
  idénticos con la misma revisión (reintento tras un ACK perdido). En otro caso devuelve
  `{:error, :superseded}`, que llega como CheckpointError y para el Server. En Postgres es un
  guard jsonb sobre `revision` en el `ON CONFLICT`. Esto detecta, no previene: el turno ya
  ejecutó sus tools. `Store.capabilities/1` anuncia `snapshot_cas: true`, y los adaptadores de
  terceros no están obligados.

### 2.3 `ExAgent.Conversations` (core)

```elixir
@type key :: {namespace :: term(), id :: String.t()}
@spec child_spec(name: atom(), server: {module(), atom(), list()} | (key() -> keyword()),
        registry: :local | :global | {module(), keyword()}, idle_timeout: timeout(),
        hibernate_after: timeout(), partitions: pos_integer()) :: Supervisor.child_spec()
@spec ensure(atom(), key(), create: boolean(), timeout: timeout()) :: {:ok, pid()} |
        {:error, :not_found | {:restore_failed, term()} | {:start_failed, term()} | :unavailable}
@spec whereis(atom(), key()) :: pid() | nil
@spec call(atom(), key(), (pid() -> result), keyword()) :: result | {:error, term()}
      when result: term()
@spec stop(atom(), key(), term()) :: :ok | {:error, :not_found}
@spec via(atom(), key()) :: {:via, module(), term()}
```

Por defecto: `registry: :local`, `idle_timeout: 900_000`, `hibernate_after: 15_000`,
`partitions: System.schedulers_online()`, `create: true` y `timeout: 5_000`.

```elixir
children = [{ExAgent.Conversations, name: MyApp.Chats, server: {MyApp.Agents, :server_options, []}}]

key = {scope.org_id, conversation.id}
{:ok, pid} = ExAgent.Conversations.ensure(MyApp.Chats, key)
:ok = ExAgent.Server.attach(pid, self())
ExAgent.Conversations.call(MyApp.Chats, key, &ExAgent.Server.send_message(&1, text, stream_text: true))
```

- **Opciones del Server.** `server:` devuelve las opciones de arranque del Server para la clave:
  agent, store, continuation y pubsub. Conversations fija `agent_id`, `namespace`, `name: via`,
  `idle_timeout`, `hibernate_after` y `missing` (`:create` si `create: true`). Si el MFA devuelve
  otro `agent_id` u otro `namespace`, lanza ArgumentError.
- **Supervisión.** Los hijos van con `restart: :temporary` bajo un PartitionSupervisor de
  DynamicSupervisors. Reemplaza el reinicio por la activación perezosa: un crash no entra en bucle
  ni gasta el presupuesto compartido, y la siguiente `ensure` restaura, en `:blocked` si había un
  efecto en vuelo.
- **`ensure/3`.** Primero `whereis`; si no hay proceso, `start_child` en la partición de la clave,
  y `{:already_started, pid}` se convierte en `{:ok, pid}`. Los errores de `init` se mapean a
  `:not_found` (con `create: false`), `{:restore_failed, r}` (fallo de Store o snapshot inválido)
  y `{:start_failed, r}` (cualquier otra cosa); el registro inalcanzable da `:unavailable`.
- **`call/4`.** Hace `ensure` y aplica la función. Reintenta una sola vez, con un `ensure` nuevo,
  solo tras `exit :noproc` (la llamada no se entregó: el proceso había parado por inactividad) o
  `RunError :superseded` (sin IO por construcción). Nunca reintenta un timeout,
  `:result_unconfirmed`, `delivery_unconfirmed` ni `CheckpointError :superseded`, porque pudo
  haber efectos.

### 2.4 Registro y dos nodos

```elixir
@callback child_specs(name :: atom(), opts :: keyword()) :: [Supervisor.child_spec()]
@callback via(name :: atom(), key()) :: {:via, module(), term()}
@callback whereis(name :: atom(), key()) :: pid() | nil
@callback scope() :: :node | :cluster
```

- **`:local`**, el defecto: un Registry único y particionado, de alcance `:node`.
- **`:global`** usa `:global` con una resolve function que, tras la cura, conserva un pid y avisa
  al otro en vez de matarlo. El avisado para con `:superseded` cuando no tiene run en curso, o al
  terminar o rechazar el que tenga.
- **`{mod, opts}`** es un adaptador del host. Horde queda como receta en 3.x, sin dependencia.
- **`scope: :cluster`** exige `continuation:` y un Store atómico y durable
  (`Store.capabilities/1`); si no, lanza ArgumentError al arrancar. Solo el CAS de C7 arbitra de
  verdad: el CAS de snapshot detecta cuando los efectos ya ocurrieron. La colocación es en el nodo
  que llama.

| Situación | Resultado |
|---|---|
| A y B hacen `ensure` a la vez con el clúster sano | `:global` serializa: hay un proceso y el otro recibe su pid remoto |
| Netsplit con la clave activada en ambos lados | Hay dos procesos y arbitra el CAS del registro: como mucho uno confirma cada turno y el otro recibe `:superseded` sin IO y para |
| Cura del netsplit | La resolve function conserva uno, y el otro para con `{:shutdown, :superseded}` |
| El nodo muere a mitad de turno | El registro queda claimed; la siguiente `ensure` restaura `:blocked` hasta que expira el lease y el host ejecuta `Continuation.recover/3`. Nunca se repite el efecto |
| Un worker llama a `ExAgent.resume` directo sobre un id con Server | El Server queda superado al abrir su siguiente turno. Los workers deben usar `Conversations.call/4` |

**Contrato y no contrato.** Son contrato: la API de Conversations con sus errores y la forma de
`key`; las opciones de Server `idle_timeout`, `hibernate_after` y `missing`, más `attach/2` y
`detach/2`; `:server_stopped`, `RunError :superseded` y las razones de salida `{:shutdown, :idle
| :superseded}`; la semántica de la valla, el CAS de snapshot en los adaptadores incluidos, el
behaviour de registro y el requisito de `:cluster`. Todo lleva entrada en el decision log (§12) y
migración en el changelog. No son contrato las particiones, la forma del árbol, el mensaje de
aviso del resolve ni los tiempos de reintento.

## 3. Alternativas descartadas

- **Jido InstanceManager.** Ofrece `get/3` (obtiene o arranca, y descongela del storage),
  `lookup/3`, `stop/3`, un `idle_timeout` que hiberna al storage y para, y `attach(pid)`, que
  impide la parada. Usa Registry y DynamicSupervisor y no aborda la distribución. Se copia
  obtener-o-arrancar, attach e inactividad; no se copia la escritura al parar (ya hay checkpoint
  por turno), y se añade la valla que le falta.
- **Sagents.** Arranca con `start_link_sync`, árbol `:rest_for_one`, hijos `:temporary`,
  `inactivity_timeout` de 5 min, parada condicionada por Presence y un `ProcessRegistry` sobre
  Registry o Horde. Horde redistribuye «best effort» y `ensure_running/3` recrea desde el estado
  persistido. Se copia `:temporary` con recreación y la inactividad atenta a espectadores, pero con
  `attach` en lugar de Presence para no depender de Phoenix. Sin valla, sus duplicados escriben
  con la última escritura ganadora.
- **Orleans y Akka.** La activación única de Orleans es «best effort» y la consistencia la da el
  etag del storage: es justo este modelo (registro best effort más CAS del Store como árbitro).
  Akka Cluster Sharding da un escritor fuerte, pero exige split-brain resolver y downing:
  demasiado peso.
- **Horde como base.** Es eventualmente consistente y mata duplicados con `{:name_conflict, …}`,
  incluso a mitad de un turno con efectos en vuelo. Además es una dependencia. Queda como receta
  de 3.x.
- **Locks o leases en la base de datos.** Una conexión retenida o un bucle de renovación por
  conversación, y además específico de Postgres. El CAS de C7 por turno ya basta.
- **`:pg`.** No garantiza unicidad.
- **LangChain, Pydantic AI y Ash AI.** Sin proceso por conversación: la conversación son datos
  del host o recursos Ash con jobs de Oban. Sin estado vivo no hay latencia baja ni streaming
  reanudable.

## 4. Plan por cortes

- **F3.1 Ciclo de vida.** Independiente de K5/K6; el evento se añade al catálogo vigente en main,
  coordinado con K5 corte 5. Tests: (a) un Server confirmado e inactivo para con `{:shutdown,
  :idle}` y emite el evento; con un run en curso, una petición en cola, un pid adjunto o un
  checkpoint pendiente, no para; (b) las lecturas no reinician el temporizador y `send_message`
  sí; (c) tras el `:DOWN` del adjunto, para pasado el timeout; (d) `missing: :error` con el Store
  vacío da `{:error, :not_found}`, e `idle_timeout` finito sin Store lanza ArgumentError.
- **F3.2 Valla y CAS de snapshot.** Tras K6 C1. Tests: (a) con dos Servers sobre el mismo id y un
  Store atómico, A confirma un turno y B recibe `:superseded`: `Models.Test` no recibe ninguna
  petición, la tool no se ejecuta y B para; (b) cada petición encolada en B emite
  `server_request_cancelled`; (c) en ETS y Postgres, guardar con una revisión vieja da `{:error,
  :superseded}`, y los mismos bytes con la misma revisión dan `:ok`; (d) tras un
  `ExAgent.resume` directo sobre el id, el siguiente turno del Server da `:superseded`. Cierra el
  requisito de un solo escritor.
- **F3.3 Conversations local.** Tests: (a) 100 `ensure` concurrentes sobre una clave dan un solo
  pid; (b) una `ensure` tras la parada por inactividad restaura la historia, y un registro pending
  vuelve en `:paused`; (c) `call/4` reintenta una vez tras `:noproc` o `:superseded` y nunca tras
  un timeout (el contador de `Models.Test` queda en 1); (d) un crash no reinicia el Server, la
  siguiente `ensure` restaura, y un `server:` con otro namespace lanza ArgumentError. Cierra
  obtener-o-arrancar, activación perezosa e inactividad.
- **F3.4 Registro global**, con tests `:peer` etiquetados `:distributed`: (a) dos peers con
  `ensure` concurrente dan un proceso; (b) desconectados, ambos activan y envían, y solo se
  confirma un turno por revisión base: el otro queda `:superseded` sin llamadas al modelo; (c) al
  reconectar queda uno; (d) `:cluster` sin Store atómico lanza ArgumentError. Cierra «registro
  distribuible».

**Prioridad.** Lo que más vale es la valla atómica de F3.2: corrige hoy una pérdida de
actualización silenciosa, con o sin Conversations. F3.3 es lo que necesita la adopción (F1
depende de ella), y F3.1 es su base. Imprescindible para 3.0: F3.1, F3.2 y F3.3. F3.4 entra en
3.0 si hay tiempo; si no, va en 3.1, porque es aditivo. Para 3.x quedan la receta de Horde,
Sessions bajo Conversations, la recuperación automática, la colocación por hash y Jobs
distribuidos.

## 5. Riesgos y preguntas abiertas

1. **¿Qué hace un Server superado: parar o recargar?** *Recomiendo* parar. Recargar en sitio
   ocultaría el duplicado y complicaría la cola; la siguiente `ensure` ya recarga.
2. **¿CAS de snapshot en 3.0?** *Recomiendo* que sí en los adaptadores incluidos, porque cambia su
   semántica y debe entrar en la ventana. Con la capacidad `snapshot_cas`, sin obligar a terceros.
3. **¿`:temporary` o `:transient`?** *Recomiendo* `:temporary` para los hijos de Conversations.
   Los Servers sueltos mantienen `:transient`.
4. **Valores por defecto.** *Recomiendo* `:infinity` en el Server y 15 min con hibernación a
   15 s en Conversations.
5. **Recuperación automática tras la muerte de un nodo.** *Recomiendo* que no en 3.0: un
   `Continuation.recover` explícito, porque la incertidumbre se reconcilia de forma explícita.
6. **Revisión de referencia de la valla mientras hay un registro pending.** El implementador debe
   fijar qué `snapshot.revision` guarda el registro entre la apertura y la reanudación. El test
   F3.2 (d) lo falsa. *Recomiendo* que la valla compare contra el snapshot base del turno.
7. **Carrera entre la parada por inactividad y una `ensure`.** El reintento con `:noproc` la
   cubre. *Recomiendo* reevaluar la condición al recibir el mensaje del temporizador.
8. **Sessions bajo Conversations.** *Recomiendo* dejarlas para 3.x, compartiendo ya el helper de
   CAS.

## Decisiones del coordinador (2026-11-24)

- **F3.2 (valla de un solo escritor y CAS de snapshot) es una corrección de seguridad, no una
  función de adopción:** se implementa justo después de unir K6 (los dos tocan `writer.ex`), antes
  del resto de la fase F. Verificado en main: `open` carga la revisión actual y escribe `start`
  encima con la historia en memoria del Server (`writer.ex:667-683`); el CAS solo cubre la ventana
  entre lectura y escritura, así que un Server obsoleto o un `ExAgent.resume` directo pisa en
  silencio un turno confirmado por otro.
- Se aceptan las ocho recomendaciones: el Server superado para; CAS de snapshot en 3.0 en los
  adaptadores incluidos, declarado con la capacidad `snapshot_cas`, sin obligar a terceros; hijos
  `:temporary` en Conversations; `:infinity` en el Server y 15 min con hibernación a 15 s en
  Conversations; sin recuperación automática tras la muerte de un nodo (la incertidumbre se
  reconcilia de forma explícita); la valla compara contra el snapshot base del turno; la condición
  de inactividad se reevalúa al recibir el temporizador; Sessions bajo Conversations en 3.x.
- Imprescindible para 3.0: F3.1, F3.2 y F3.3. F3.4 (registro global) entra si no retrasa la
  ventana; si no, 3.1. Entró en 3.0 el 2026-11-24 (roadmap, fase F).
