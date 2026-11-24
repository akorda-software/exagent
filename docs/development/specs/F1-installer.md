# F1 — Instalador Igniter y generador LiveView (propuesta de diseño)

Base: `main` tras K4 y K9. Las plantillas usan contratos de K5 (stream tipado,
`send_message(stream_text: true)`, `Server.events_since/2`, `run_finished.new_messages`), K6
(`Server.pending/1`, `Continuation.decide/4` con `{:deny, message:}`, `admin_reply.continuation`), K7
(`model: "anthropic:…"` con `profile: :auto`) y F3 (corte 3, `ExAgent.Conversations`). Sin
dependencia de K8.

## 1. Problema y objetivo

La aprobación durable, que es lo que distingue a ExAgent, cuesta hoy horas de integración:

- Hay que **copiar a mano** tres recetas a la aplicación (`examples/continuation_integrations/
  README.md:1-11`, `docs/guides/recipes/framework-integrations.md:9-13`). Son macros
  (`use ExAgent.Examples.ContinuationLive, host: …`) que piden un módulo host con seis callbacks
  (`framework-integrations.md:40-49`).
- La receta LiveView **lee el JSON del registro** para reconstruir el binding de la decisión
  (`live_view.ex:95-96`, `:265-311`); K6 lo sustituye por la bandeja tipada.
- El demo necesita **14 líneas de configuración de continuación** para un modelo sin estado
  (`examples/approval_demo/demo.exs:61-74`) y una transacción `decide` + `Oban.insert!` escrita a mano
  (`:139-152`).
- No existe ninguna tarea Mix (no hay `lib/mix/`), el paquete no incluye `priv` (`mix.exs:42-48`) y
  no hay dependencia de Igniter (`mix.exs:54-85`).
- La tabla del Store se crea llamando a `Store.Postgres.migrate/2` (`postgres.ex:190-201`), sin
  versión ni `down`, de modo que una migración Ecto no puede evolucionar.

**Objetivo (criterio del roadmap): una app Phoenix nueva funciona en 5 minutos.** Debe tener un
chat LiveView con streaming, aprobación durable que sobrevive a reiniciar la VM, un worker de Oban
que reanuda y las migraciones. Todo con la API pública de ExAgent y sin dependencias nuevas en
runtime:

```sh
mix igniter.new my_app --with phx.new --install exagent,oban && cd my_app
mix phx.gen.auth Accounts User users       # o --no-auth para uso local
mix exagent.gen.live Chat
mix ecto.setup && ANTHROPIC_API_KEY=… iex -S mix phx.server   # http://localhost:4000/chat
```

## 2. Diseño propuesto

### 2.1 Paquete y dependencias

**Dentro de `exagent`.** `mix igniter.install exagent` busca la tarea `exagent.install` en el
propio paquete, así que el instalador tiene que vivir allí. Las dos tareas
(`lib/mix/tasks/exagent.install.ex` y `exagent.gen.live.ex`) se compilan dentro de
`if Code.ensure_loaded?(Igniter)`. En caso contrario, una tarea de reserva imprime «añade
`{:igniter, "~> 0.8", only: [:dev]}` y repite» y sale con código 1 sin escribir nada.

`{:igniter, "~> 0.8", optional: true}` entra en `deps`. Las plantillas viven en
`priv/templates/exagent.gen.live/` y `mix.exs` añade `priv` a `files:`.

**El código generado pertenece a la aplicación** (como `phx.gen.auth`): ExAgent no depende de
Phoenix, LiveView ni Oban en runtime, y el `package-isolation` sigue compilando sin ellos. Coste
aceptado: las plantillas siguen las convenciones de Phoenix 1.8 (`core_components`,
`Layouts.app`, `current_scope`, Tailwind y daisyUI), se fijan a las versiones del perfil e2e
(`test/support/framework_integrations/run.py:22`) y un cambio de generadores en Phoenix exige
actualizarlas.

**Contrato:** los nombres de las tareas, sus flags, la idempotencia, el código de salida de la
reserva y la API pública que usan las plantillas. **No es contrato:** el código ya generado, que
es de la aplicación, ni las rutas exactas de los archivos.

### 2.2 `mix exagent.install`

Es idempotente: una segunda ejecución no cambia nada. Pasos:

1. Detecta el Repo (`Igniter.Libs.Ecto`), el PubSub del endpoint y Oban. Flags: `--repo`,
   `--pubsub`, `--table`.
2. Crea `priv/repo/migrations/<ts>_add_exagent.exs`:
   ```elixir
   def up, do: Enum.each(ExAgent.Store.Postgres.migration_sql(:up, version: 1), &execute/1)
   def down, do: Enum.each(ExAgent.Store.Postgres.migration_sql(:down, version: 1), &execute/1)
   ```
3. Crea `lib/my_app/agents.ex`, la frontera de autoridad del host: `store(namespace)` (devuelve
   `Store.scoped({Store.Postgres, MyApp.Repo}, ns)`), `pubsub/0`, `namespace(scope)` y
   `server_options(key)` para F3.
4. Añade `{ExAgent.Conversations, name: MyApp.Agents.Conversations, server: {MyApp.Agents,
   :server_options, []}}` en `application.ex`, justo después del Repo y antes de Oban. Un `MyApp.Agents` existente sin `server_options/1` es un issue.
5. Con Oban, añade la cola `exagent: 4`. Sin Oban, avisa de `mix igniter.install oban`.
6. Sin Repo, configura `store: :ets` y emite un aviso de «efímero».

**API nueva en el core (aditiva):**

```elixir
@spec ExAgent.Store.Postgres.migration_sql(:up | :down, version: pos_integer(), table: String.t()) ::
        [String.t()]
```

No requiere `ecto_sql` en ExAgent: devuelve el SQL que ejecuta la migración del host. La versión
1 es exactamente la DDL actual y `migrate/2` delega en ella. El SQL de una versión publicada no
cambia nunca, así que 3.x añade índices como versión 2 o posterior.

### 2.3 `mix exagent.gen.live Chat`

Requiere el instalador y Oban. `--model` (por defecto el ejemplo de K7), `--scope` (se detecta
`MyApp.Accounts.Scope`) y `--no-auth` son los únicos flags. Dos variantes, dos árboles golden.

| Archivo generado | Contenido |
|---|---|
| `lib/my_app/agents/chat.ex` | `agent(scope)`: modelo desde la config, una tool de demostración con `:ask` y `continuation/0` (refs `"1"`, códec sin estado, `lease_ms`, `expires_at: nil`) |
| `lib/my_app/chat.ex`, `chat/conversation.ex` y una migración | Contexto mínimo del host: tabla `exagent_chat_conversations(id uuid, owner_id, title, timestamps)`, `create/list/get!(scope, …)` con comprobación de propietario |
| `lib/my_app/agents.ex` (parche) | `decide(scope, key, request, decision)`: transacción `Continuation.decide/4` + `Oban.insert!` si hay `reply.continuation`; `authorize/3` |
| `lib/my_app_web/live/chat_live/{index,show}.ex` | Lista y chat. Streaming, tarjetas de aprobación, reconexión |
| `lib/my_app/agents/resume_worker.ex` | Worker de Oban `queue: :exagent`, args `%{"conversation" => id}` |
| Router (parche) | `live "/chat"` y `"/chat/:id"` dentro del `live_session` autenticado; con `--no-auth`, en `:browser` |
| `test/…/chat_live_test.exs`, `resume_worker_test.exs` | Tests con `ExAgent.Models.Test`: el usuario arranca verde y sin credenciales |

**Semántica que fijan las plantillas:**

- **Autoridad.** El namespace sale de `current_scope` mediante `MyApp.Agents.namespace/1`. El `id`
  del parámetro solo selecciona la conversación: `get!` comprueba el propietario antes de cualquier
  llamada a ExAgent, y `authorize/3` lo vuelve a comprobar en cada decisión. `--no-auth` genera un
  actor local fijo, y `MyApp.Agents` lanza en `:prod` salvo `allow_unauthenticated_chat: true`.
- **Streaming y reconexión** (K5 §2.2). En el mount conectado: `Conversations.ensure` y
  `Server.attach` (F3), suscripción al topic, `events_since(pid, nil)` para reconstruir los deltas
  del run en curso y deduplicación con `Event.after?/2`. `{:cursor_expired, _}` relee `history/1`.
  Los mensajes van con `stream/3` de LiveView; el texto provisional, en un assign que
  `run_finished.new_messages` sustituye.
- **Aprobación durable** (K6). Tras `:run_paused`, o al montar en `:paused`, `Server.pending/1`
  pinta una tarjeta por `ApprovalRequest`: aprobar, denegar con mensaje y editar args (solo si
  `:edit in request.decisions`). La decisión pasa por `MyApp.Agents.decide/4`, en una transacción
  con el Oban de la misma base (como `demo.exs:139-152`). Reanuda siempre el worker, nunca el
  navegador.
- **Worker.** Resuelve el propietario y el namespace desde su tabla (la referencia no autoriza) y
  ejecuta `Conversations.call(…, &Server.resume(&1, opts), create: false)`. `:busy` → `{:snooze,
  5}`; registro terminal → `:ok` (entrega duplicada); `:unavailable`, `{:start_failed, _}` y
  `{:restore_failed, _}` → `{:error, reason}`, que Oban reintenta con backoff (`max_attempts:
  20`; la reentrega es segura bajo C7); otro error → `{:cancel, reason}`. Tras reiniciar la VM, la siguiente entrega reactiva la
  conversación desde el Store.

```elixir
def handle_event("send", %{"prompt" => text}, %{assigns: %{key: key}} = socket) do
  case Conversations.call(MyApp.Agents.Conversations, key,
         &Server.send_message(&1, text, stream_text: true)) do
    {:ok, request_id} -> {:noreply, assign(socket, request_id: request_id, draft: "")}
    {:error, reason} -> {:noreply, put_flash(socket, :error, MyApp.Agents.explain(reason))}
  end
end
def handle_info({:exagent_event, %Event{type: :text_delta} = e}, socket),
  do: {:noreply, socket |> track(e) |> update(:draft, &(&1 <> e.payload.text))}
```

### 2.4 Cómo se prueba sin red ni Phoenix en el core

Hay tres capas. La primera y la segunda entran en `bin/check`; la tercera es opt-in y es
obligatoria en G2.

1. **Golden con Igniter.Test** (suite del core). Un esqueleto Phoenix 1.8 congelado como texto
   (salida de `phx.new` y `phx.gen.auth` en `test/fixtures/phx_skeleton/`, sin compilar) se carga
   con `Igniter.Test.test_project(files: …)`; `phx_test_project/1` sirve si no exige el archivo
   `phx_new`. Se aplican `install` y `gen.live` con `apply_igniter!` y el árbol se compara con
   `test/fixtures/gen_live/golden/{auth,no_auth}/`. Se regenera con `EXAGENT_UPDATE_GOLDEN=1` y el
   diff se revisa en el PR.
2. **Contrato plantilla↔API** (suite del core). Cada `.ex`/`.exs` generado pasa
   `Code.string_to_quoted!/1`. Un recorrido del AST extrae las llamadas remotas `ExAgent.*` y
   exige que cada `{mod, fun, aridad}` esté exportada y documentada (`Code.fetch_docs/1` sin
   `:hidden`). Así, una ruptura de API en K5–K7 o F3 rompe un test del core sin compilar Phoenix.
3. **Perfil e2e `gen-live`**, junto a `liveview` y `oban-postgres` en
   `test/support/framework_integrations/run.py`. Copia el esqueleto, añade `{:exagent, path: core}`,
   ejecuta `install` y `gen.live`, y después `mix compile --warnings-as-errors` y `mix test`, con el
   clúster PostgreSQL privado y las versiones fijadas del harness.

Golden y e2e no son alternativas: el golden detecta cambios no intencionados de forma barata, y el
e2e demuestra que el código funciona.

## 3. Alternativas descartadas

- **`mix ash_ai.gen.chat --live` (Ash AI).**
  - Qué hace: genera recursos y dominio de chat, `ChatLive`/`ChatComponent`, responders con
    `AshAi.ToolLoop.stream/2` y PubSub. Exige Ash, AshPostgres, AshOban, un recurso de usuario y
    daisyUI, con OpenAI por defecto.
  - Se copia: un generador después del instalador, la ruta `/chat`, la lista de conversaciones,
    el streaming por PubSub y exigir un usuario.
  - No se copia: la dependencia de un framework de dominio y la tabla de mensajes. Aquí el Store
    es la única fuente de la historia; una tabla de mensajes diverge tras compactar o resetear.
- **`mix sagents.setup` (Sagents).**
  - Qué hace: genera el contexto de persistencia (Conversation, AgentState, DisplayMessage y su
    migración), `Agents.Factory` y `Agents.Coordinator` (arranque bajo demanda y Presence).
    `sagents.gen.live_helpers` va aparte.
  - Se copia: separar infraestructura y UI, y la fábrica (`Chat.agent/1`).
  - No se copia: generar el coordinador, porque la lógica de runtime copiada en cada app no recibe
    correcciones (aquí es F3, en la librería), ni `DisplayMessage`, que duplica la historia.
- **Paquete runtime `exagent_phoenix` con componentes (`<.exagent_chat>`).** Se actualiza por Hex,
  pero acopla ExAgent a las versiones de LiveView y dificulta personalizar la UI. Opción para 3.x,
  cuando la forma de los eventos esté probada en apps reales.
- **Sin Igniter** (`Mix.Generator` más instrucciones impresas): no añade dependencias, pero pierde
  `mix igniter.install exagent`, el parche del router y de `application.ex`, y la idempotencia.
- **Mantener las macros `use ExAgent.Examples.*`:** esconden el código, piden seis callbacks y
  leen el JSON crudo. Se retiran (pregunta 4).

## 4. Plan por cortes

Orden: F1.1 → (F3.3) → F1.2 → F1.3 → F1.4. Cada corte deja la suite verde.

- **F1.1 Instalador y migración versionada.** Puede empezar antes de K5/K6. El hijo
  `Conversations` se añade cuando se una F3.3; hasta entonces, solo la migración y `MyApp.Agents`.
  Tests: (a) sobre el esqueleto, crea la migración y `agents.ex`, y parchea `application.ex` con el
  hijo tras el Repo; (b) una segunda ejecución da `assert_unchanged`; (c) en `package-isolation`,
  sin Igniter, `mix exagent.install` sale con 1, muestra la instrucción y no crea archivos;
  (d) `migration_sql(:up, version: 1)` produce la DDL de `migrate/2`, que delega en ella.
- **F1.2 Plantillas y golden.** Se puede redactar ya, pero el golden final espera a que K5
  (cortes 5–6) y K6 (C1, C3 y C5) estén en main. Tests: (a) árboles golden `auth` y `no_auth`;
  (b) todo el Elixir generado parsea; (c) toda llamada `ExAgent.*` es pública y existe; (d) sin
  Repo, `gen.live` falla con un mensaje y sin escribir.
- **F1.3 Perfil e2e `gen-live`**, que cierra el criterio. Tests en la app generada:
  (a) compila con `--warnings-as-errors`; (b) chat con `Models.Test`: deltas y después el texto
  final; pausa → tarjeta → deny con mensaje → el modelo recibe el mensaje; (c) approve en
  transacción → job Oban en `testing: :manual` → `perform_job` → `:completed`, con la tool
  ejecutada una vez; una segunda entrega no cambia nada; (d) parar la conversación
  (`Conversations.stop` o un proceso nuevo), montar de nuevo y ver la tarjeta pendiente.
- **F1.4 Documentación y retirada.** Getting started con el camino de 5 minutos,
  `framework-integrations.md` reescrita sobre el código generado y retirada de las macros de
  `examples/continuation_integrations/`; los perfiles del harness pasan a `gen-live`. La medida
  real (5 minutos con un proveedor real) se registra en G3, con la autorización del usuario.

**Imprescindible para 3.0:** F1.1–F1.3. F1.4 se cierra en G1.
**3.x:** editar args con un formulario por esquema (en 3.0, un textarea JSON validado por K6),
`--no-oban`, componentes empaquetados, organizaciones o tenants en el scope y partes `tool_data`
(K5 corte 11) en la UI.

**Lo que más valor da:** F1.3, porque es la demo que vende la aprobación durable. El parcheo fino
del instalador es secundario.

## 5. Riesgos y preguntas abiertas

**Riesgos:**
- Igniter es 0.x: puede cambiar su API y chocar en Hex con los requisitos de Ash. Se mitiga con
  `optional: true` y `~> 0.8`, y con la capa 1 de tests contra la versión resuelta.
- Las plantillas son texto sin tipos. Las capas 2 y 3 las mantienen honestas.
- El criterio de «5 minutos» depende de la red y del proveedor. En offline solo se demuestra la
  corrección; el tiempo se mide en G3.

**Preguntas:**

1. **¿Dentro de `exagent` o en un paquete aparte?** Recomiendo dentro: tareas y plantillas, sin
   runtime de Phoenix. Es la única forma de que funcione `mix igniter.install exagent`.
2. **¿`Store.Postgres.migration_sql/2` como API pública nueva?** Recomiendo que sí. Es aditiva,
   la necesita cualquier migración Ecto del host y evita `ecto_sql` en el core. `migrate/2` se
   queda; su entrada va al registro §12.
3. **Autenticación.** Recomiendo exigir un scope y que `--no-auth` falle cerrado en `:prod`, porque
   el ejemplo no puede enseñar a aprobar sin actor.
4. **¿Retirar las macros `ContinuationLive` y `ContinuationWorker` y sus perfiles del harness?**
   Recomiendo que sí (un solo diseño). `job_dispatch.ex` queda como receta para runs sin Server.
5. **Orden con F3.** Recomiendo F3.3 antes de F1.2: sin `ensure`, el generador emitiría unas 25
   líneas de Registry y `start_agent` que F3 dejaría obsoletas.
6. **¿Tabla de conversaciones generada?** Recomiendo que sí, mínima y del host: da propiedad,
   lista y título sin duplicar la historia, que vive en el Store.
7. **Códec del modelo sin estado.** El generador emite la función identidad. En 3.x,
   `Models.ReqLLM.codec/0` público quitaría esas líneas de cada app.

## Decisiones del coordinador (2026-11-24)

- Se aceptan las siete recomendaciones: instalador y generador dentro de `exagent` con Igniter
  opcional; `Store.Postgres.migration_sql/2` pública (entrada §12 al implementarla); scope de
  autenticación obligatorio y `--no-auth` que falla cerrado en `:prod`; se retiran las macros de
  `examples/continuation_integrations/` y sus perfiles (queda `job_dispatch.ex` como receta); F3.3
  antes de F1.2; tabla mínima de conversaciones del host.
- `Models.ReqLLM.codec/0` público entra en F1.2 si K7 ya está en main y cabe en un corte pequeño;
  si no, 3.x.
- Añadir Igniter como dependencia opcional cambia `mix.lock`: se hace cuando no haya carriles en
  paralelo que compartan `deps`, y sin tocar la configuración global de Hex
  (`docs/development/environment.md`).
- Orden: F1.1 tras las uniones de K5/K6/K7; F1.2 tras F3.3; F1.3 cierra el criterio offline y la
  medida de 5 minutos con proveedor real queda en G3, con autorización.
