# K8 — Workflows: Composition y Flow estables (propuesta de diseño)

Base: `main` @ `63698e7` (K0–K4, K9). Depende de K1 (`ExAgent.Options`) y de K2 (`:succeeded`,
`RunError` como excepción). Coordina con K6 (administración de Frame10/11, §5.1) y con K7
(`%ExAgent.Result{}`). No añade versiones persistidas.

## 1. Problema y objetivo

- **Estabilidad sin decidir.** «Pendiente» en `design.md:132`, «experimental» en
  `coordination.md:26`, que remite a una referencia inexistente (`:309`). `Flow.new/binding/run/resume`
  no tienen `@doc` ni `@spec` (`flow.ex:59,117,211,244`); `Composition.run/resume`, sin `@spec` (`:62,111`).
- **Fuera de la frontera K1.** `Composition.new/1` devuelve `{:error, atom}` (`composition.ex:719`),
  `Flow.new/1` reduce todo fallo, también el de tamaño, a `:invalid_flow_definition`
  (`flow.ex:101-103,197`) y una opción inválida da `RunError :invalid_composition_options` (`:286`).
- **Vocabulario disjunto.** Flow recibe `:branches`, pero struct y binding usan `steps` (`flow.ex:69,86`);
  sus fases son solo `:select|:merge|nil` (`:611-616`) y no fija `error_step_id`, `:cancelled` ni uso
  parcial (`:639-646`, frente a `composition.ex:521-545`). El `{:error, r}` del mapper se pierde como
  `:invalid_composition_input` (`writer.ex:1613-1624`); `select`/`merge` devuelven el valor a secas
  (`flow.ex:361-368,532-549`).
- **Resultado con forma de run ficticia.** `model: nil, messages: [], new_messages: []`
  (`composition.ex:638-640`): `tool_called(times: 0)` sin `:step` aprueba siempre y `judge` recibe una
  transcripción vacía (`eval.ex:673-674,866-874`). `steps` no lleva `error`, un paso fallido sale
  `:running` (`composition.ex:581-587`) y Flow los duplica en `branches` (`flow.ex:574-580,621`).
- **Reanudación asimétrica.** Un Flow `failed` devuelve el mapa portable crudo (`flow.ex:626-637`) y una
  secuencia `failed`, `:unsupported_composition_boundary` (`composition_restore.ex:244-272`), no el error
  guardado que promete `design.md:1046-1047`. Si no es reanudable, Flow da `:continuation_conflict`
  (`composition_restore.ex:55-57`) y Composition la frontera (`delegation_runtime_failure_test.exs:440`).
- **Latentes de N2** (`roadmap.md:104-108`). `prepare_flow_restore` no comprueba su `Enum.find`
  (`run/composition.ex:95-102`) y un paso `nil` lanza en `:147`; `Flow.resume_claim` solo tiene
  `try/after` (`flow.ex:264-304`), sin el `safe_restore` de `composition.ex:474-489`;
  `prepare_composition_tree` solo acepta el frame 10 (`:20-31`). `run_child` ya lo cerró K2.
- **Schema en 10/11** (`known-limits.md:104-114`). `reject_tool10` persiste «Tool batch control
  failed.» con `details: nil` (`durable_tool_execution.ex:100-106`) y `host_raw10` hace con él el
  contenido (`tool_evidence.ex:379-395`): el modelo no ve el `{"errors":[…]}` de Frame3
  (`tool_execution.ex:97-107,383-389`).

**Objetivo:** congelar Composition y Flow como una superficie coherente con §2.3: frontera K1, un
solo vocabulario de resultado, error y fase, callbacks `{:ok, v} | {:error, r}` y Eval sin aprobados
silenciosos. Además, decidir dónde van los workflows en código, sin tocar guards ni formatos 2.x.

## 2. Diseño propuesto

### 2.1 Estabilidad: estables con SemVer desde 3.0.0

**Contrato:** `new/1`, `binding/1`, `validate_binding/2`, `run/3`, `resume/3`, `result()`, las
razones de §2.3–2.5, la identidad portable (`*_definition_version: 1`) y la lectura de Frame10/11.
**Límites:** 255 pasos, 32 ramas, 64 KiB y un nivel son mínimos garantizados; subirlos es aditivo.
**Internos:** Writer, Frame, Transition, `Run.Composition` y el frame que se escribe, para que un
núcleo 3.x pueda servir a esta API sin cambiarla (§2.8).

### 2.2 API pública

```elixir
# ExAgent.Coordination: tipos compartidos
@type phase :: :open | :prepare | :mapping | :select | :execute | :merge | :checkpoint
@type step_status :: :not_started | :running | :paused | :succeeded | :failed | :cancelled
@type portable_error :: %{String.t() => term()}   # "code" "message" "details" "omitted"
@type step_result :: %{id: String.t(), index: non_neg_integer(), run_id: String.t() | nil,
        status: step_status(), input: term(), output: term(), output_omitted: map() | nil,
        error: portable_error() | nil, messages: [ExAgent.Message.t()]}
@type result :: %{status: :succeeded | :paused | :failed | :cancelled, output: term(),
        output_omitted: map() | nil, steps: [step_result()], run_id: String.t() | nil,
        root_run_id: String.t() | nil, usage: Usage.t(), usage_status: :complete | :partial,
        request_count: non_neg_integer(), tool_calls: non_neg_integer(), cost_cents: number() | nil,
        cost_status: :known | :unknown, continuation: Continuation.reference() | nil,
        continuation_checkpoint: term() | nil, attempt_id: String.t() | nil,
        error_step_id: String.t() | nil, error_phase: phase() | nil}  # + claves de checkpoint
# Composition y Flow, mismas firmas
@spec new(keyword()) :: t()                     # ArgumentError
@spec binding(t()) :: map()                     # ArgumentError si se alteró la struct
@spec validate_binding(t(), term()) :: :ok | {:error, :invalid_composition_binding | :composition_definition_changed}
@spec run(t(), term(), keyword()) :: {:ok, Coordination.result()} | {:error, RunError.t()}
@spec resume(t(), Continuation.reference(), keyword()) :: {:ok, Coordination.result()} | {:error, RunError.t()}
```

`Continuation.reference()` viene de K6. Las claves de checkpoint (`max_checkpoint_bytes`,
`continuation_retention`, `effect_attempts`, `historical_uncertainty`) solo salen con token pendiente.

### 2.3 Definición y opciones (frontera K1)

`new/1` lanza `ArgumentError` con la ruta y sin valores (`steps[2].model_codec`), también por encima
de 65 536 bytes JSON; desaparecen `:invalid_*_definition` y `*_too_large`. `:branches` pasa a
`:steps` (el binding ya usaba `"steps"`: el fingerprint 2.x no cambia). `run/3`/`resume/3` lanzan
antes del Store ante claves desconocidas o repetidas, `:root_options`/`:step_options` inválidos,
retención, `usage_limits` o `:delegate_definitions` inválidos, o un tipo equivocado. Siguen como
`RunError` un `:continuation` inválido (como en el agente), el Store y los datos persistidos.

### 2.4 Callbacks del host: `{:ok, v} | {:error, reason}`

`input/2`, `select/1` y `merge/1` siguen la regla de los hooks de Capability v2 (K4). Todo fallo da
`RunError{reason: {:callback_failed, :mapping | :select | :merge, r}}`, con `r` igual a la razón del
host acotada, `{:raised, _}`, `{:invalid_return, _}`, `{:unknown_step, id}` (selector) o
`:invalid_json`. El exceso de tamaño sigue siendo `{:retention_limit_exceeded, _}` (K2). Se retiran
`:invalid_composition_input`, `:invalid_flow_selection`, `{:flow_selection_failed, _}`,
`{:flow_merge_failed, _}` y `:unrepresentable_flow_result`. El fallo del mapper no se persiste (el
mapper puede repetirse tras `recover`). El de `select` o `merge` se persiste con `flow_host_failed`,
con el mismo código y mensaje fijo de hoy (`flow.ex:551-562`); `r` nunca se persiste.

```elixir
router = Flow.new(id: "triage", version: "1", kind: :router, select_version: "1",
  select: fn
    %{"lang" => lang} when lang in ["es", "en"] -> {:ok, lang}
    _ -> {:error, :unsupported_language}
  end,
  steps: [branch("es", agent_es), branch("en", agent_en)])

case Flow.run(router, input, continuation: config) do
  {:ok, %{status: :succeeded, output: [%{"output" => text}]}} -> {:ok, text}
  {:ok, %{status: :paused, continuation: ref}} -> {:waiting, ref}
  {:error, %RunError{reason: {:callback_failed, :select, why}}} -> {:rejected, why}
  {:error, %RunError{partial: %{error_phase: :execute, error_step_id: id}}} -> {:failed, id}
end
```

### 2.5 Resultado y errores simétricos

**Raíz.** Se eliminan `model`, `messages`, `new_messages`, `parent_run_id` (un workflow no tiene
padre) y `branches`. Ambas formas tienen `output_omitted`. Sin merge, la salida de Flow sigue siendo
la lista JSON de outcomes, porque es un dato persistido (`"succeeded"` en 3.0, `"completed"` en 2.x).

**Pasos.** Cada paso lleva `error` (el error portable de su nodo), y su estado sale del nodo:
`completed` → `:succeeded`, `failed` → `:failed`, `cancelled` → `:cancelled`, `suspended` con
registro `pending` → `:paused`, `running` → `:running`. Desaparece la rama `"denied"`, código muerto
en 10/11 (`transition.ex:148-151`). Una sola proyección interna, `Coordination.Result`, sirve a las
dos formas; los átomos `composition_*` designan cualquier workflow durable.

**Fases:** `:open` antes del primer ACK de open o claim; `:prepare` al restaurar nodos; `:mapping`,
`:select` y `:merge` según §2.4 (las dos últimas, leídas del `host_error` persistido); `:execute` si
falla un paso o rama (`error_step_id` es el primero en orden declarado); `:checkpoint` por token
pendiente, salida omitida o límite de frame; `nil` solo en éxito o pausa.

| Reanudación (ambas formas) | Retorno en 3.0 |
|---|---|
| Referencia malformada u obsoleta | `:continuation_conflict`, como en `ExAgent.resume/3` |
| `claimed`, `pending` o `uncertain` | `{:continuation_not_ready, :claimed \| :pending \| :uncertain}` |
| `completed` | `{:ok, result}`, solo lectura (sin cambio) |
| `failed` | `{:workflow_failed, portable_error}`, solo lectura, mismo `error_step_id` y `error_phase` |
| `cancelled` o `expired` (K6) | `:cancelled` o `:expired`, con `status: :cancelled`, solo lectura |
| `ready` en una frontera no admitida | `:unsupported_composition_boundary` |

Un consumidor genérico decide con `error_phase` y `error_step_id`, que coinciden en vivo y al
releer; `reason` distingue el fallo vivo (más rico, no persistido) del fallo leído.

### 2.6 Eval exige `:step` en un workflow

Si `outcome.result` tiene `:steps`, `tool_called/2` y `judge/1` sin `:step` registran un error de
calificación (`error: true`, nunca aprueba) y `judge` no llama al revisor; un target sin `:steps` no
cambia. No es `ArgumentError`: al construir no se sabe qué devolverá el target.

```elixir
target = fn input, _ -> Composition.run(pipeline, input, opts) end
Eval.run(target, cases, evaluators: [
  Eval.tool_called("publish", step: "publish", times: 1),
  Eval.judge(model: reviewer, criteria: "Cites the amount.", step: "extract"),
  Eval.tool_called("publish", times: 0)   # sin :step: error de calificación, nunca aprueba
])
```

### 2.7 Latentes y errores de schema en 10/11

**Latentes** (bugfix, sin cambio de contrato). Un paso ausente o un frame distinto de 10/11 da
`{:error, :invalid_composition_restore}`. `Flow.resume` usa la frontera de `safe_restore` y devuelve
`RunError` con `:prepare`, de modo que ninguna excepción sale de `resume/3`.

**Schema.** `reject_tool10` (`malformed_args`, `args_validation_error`, `unknown_tool`) escribe
`details: %{"errors" => [...], "truncated" => n}`, con la lista de Frame3 truncada en orden para
caber en los 4096 B de `error?` (`tool_evidence.ex:132-141`). `host_raw10` construye el contenido
desde `details`, o desde `message` en registros 2.x. No hay versión nueva porque `details` ya se
admite; los lectores 2.x rechazan el registro porque el raw no coincide (compatibilidad direccional,
como K6 §2.6). Al restaurar se vuelve a exigir que el contenido coincida con `details`.

### 2.8 Workflows en código con pasos journalizados: en 3.x (recomendación)

`Workflow.run(def, input, fn wf, input -> … end)`, con `step/agent/await_input` memoizados (como
Temporal, DBOS, LangGraph functional, Vercel o ADK 2.0), debe ir en 3.x como aditivo:

1. **Motor nuevo, no contrato que corregir.** Solo urgiría si sustituyera a Composition y Flow; con
   §2.1 estos pasan a front-ends del núcleo sin una major y conservan la identidad con fingerprint.
2. **El almacenamiento no escala.** Una fila CAS: 8 MiB, 256 efectos, 1024 recibos, y K6 solo compacta
   recibos del agente; un bucle de agentes la agota. Pide journal segmentado o capacidad del Store.
3. **Choca con C7.** LangGraph re-ejecuta la task inacabada y Pydantic AI reintenta la unidad en vuelo;
   ExAgent necesitaría pasos `:pure` frente a pasos con efecto, y K6 deja el `reconcile` estructural fuera.
4. **Riesgo y evidencia.** Frame10/11 ocuparon la 2.x y quedan K5–K7; faltan determinismo (closures,
   `self()`, tiempo) y versionado (`patched/2`); ningún consumidor lo pide; reabre `design.md:1116`.
5. **Precedente.** Pydantic AI, referencia de ergonomía, integra motores externos en vez de uno propio.

**3.0 lo deja preparado:** `result()` y `phase()` sirven sin cambios (la clave del paso es su ID y su
fallo, `:execute`), Eval ya filtra por `:step` y el nombre `ExAgent.Workflow` queda libre.

## 3. Alternativas descartadas

**Experimentales:** dejan sin garantías el único primitivo durable, y Frame10/11 ya son contrato de
lectura. **Código en 3.0:** §2.8, y tres modos durante la migración. **Concatenar historias en la
raíz:** duplica retención y pierde el run de origen. **Raíz con claves `nil`:** conserva la forma de
run. **`:flow_definition_too_large`:** contra K1. **Valores a secas una versión más:** dos semánticas
sin retirada. **Persistir `r`:** persistiría argumentos. **Mantener `branches`:** duplica `steps`.
**Frame12 para `details`:** ya se admite. **`Workflow.new(kind:)`:** rige una forma por flujo.

## 4. Plan por cortes

Orden: W1, W2, W4 y W5 en paralelo con K6 C1/C2; W3 después de K6 C2; W6 después de K6 C3.

- **W1. Superficie y frontera.** (a) `new/1` con `:branches`, una clave desconocida, `select` sin
  versión o más de 64 KiB lanza `ArgumentError` con la ruta y sin valores. (b) `run/3` con un
  `:step_options` no declarado, retención 0 o un Flow en `Composition.run` lanza sin llamadas a un
  Store espía. (c) `Code.fetch_docs`/`fetch_specs`: toda función pública tiene doc y spec. (d) Las
  fixtures 2.3 `sequence` y `flow` se reanudan con `:steps` y el mismo fingerprint.
- **W2. Callbacks.** (a) `select` con `{:error, :no_route}`: `{:callback_failed, :select, :no_route}`
  y registro `failed`; al releer, `{:workflow_failed, _}` con `:select` y el selector ejecutado una
  vez. (b) `merge` con valor a secas: `{:invalid_return, _}`, persistido. (c) Mapper con `{:error, r}`:
  falla en `:mapping` sin `step_input` ni peticiones. (d) La fixture Flow 2.3 se reanuda con el merge
  adaptado sin subir `merge_version`.
- **W3. Resultado y errores.** (a) Raíz y `steps` con exactamente las claves previstas; el paso
  fallido es `:failed` con `error`. (b) `:parallel` `fail_fast` con B fallida: `error_step_id: "B"` y
  `:execute`, en vivo y al releer. (c) Secuencia `failed`: `{:workflow_failed, _}` sin claim ni nueva
  revisión. (d) `uncertain` (`delegation_runtime_failure_test.exs:440`) o `claimed`:
  `{:continuation_not_ready, _}` en ambas; referencia obsoleta: `:continuation_conflict`; Flow
  cancelado por K6: `:cancelled`.
- **W4. Eval.** (a) `tool_called(times: 0)` sin `:step` sobre una Composition es error de
  calificación. (b) `judge` sin `:step` sobre un Flow es error de calificación con 0 peticiones al
  revisor. (c) Un target con `:new_messages` y sin `:steps` puntúa igual que hoy.
- **W5. Latentes.** (a) `prepare_flow_restore` sin la rama da `:invalid_composition_restore`. (b) Un
  Frame11 en `prepare_composition_tree` da el mismo error. (c) Una excepción inyectada en la
  restauración de Flow sale como `RunError` con `:prepare`.
- **W6. Schema en 10/11.** (a) Sequence y Flow: una llamada inválida recibe el `{"errors":…}` de
  Frame3. (b) 60 errores: `details` truncado de forma determinista en ≤4096 B; tras reiniciar la VM
  el raw se reproduce sin repetir la llamada. (c) Fixtures 2.3 con `details: nil`, sin cambio.
  (d) `details` editado en el JSON: la restauración falla antes de cualquier IO.
- **Cierre:** example, guía, recetas, design §9 y §12, migración y changelog.

## 5. Riesgos y preguntas abiertas

**Riesgo principal: registros 2.x en vuelo.** Un registro 2.x `ready` reanudado con un `select` o
`merge` sin adaptar termina en un fallo de host confirmado, que es terminal; subir `*_version` cambia
el fingerprint y da `:composition_definition_changed`. La migración debe decir: adapta la forma sin
subir la versión. W2d lo fija.

**Preguntas, con mi recomendación:**
1. **¿Estables o experimentales?** Estables (§2.1, §3).
2. **¿Código en 3.0?** No, 3.x (§2.8); Composition y Flow serán front-ends, no un tercer modo.
3. **¿`ArgumentError` en `run/3`?** Sí, como K1; la migración avisa a workers Oban con opciones dinámicas.
4. **¿`{:workflow_failed, error}` al releer?** Sí: una cláusula por concepto, distinta del fallo vivo.
5. **¿Struct de resultado?** Seguir a K7: con `%ExAgent.Result{}`, añadir `%Coordination.Result{}`.
6. **Mapper dentro del Writer** (`writer.ex:907,1618`), que uno lento bloquea: 3.x; documentar ya.
7. **Fuera de alcance:** `unknown_tool` termina el run en 10/11 (`tools-and-output.md:156-158`), K3/3.1;
   `step: :all`, Flow anidado, fan-out dinámico y diferidas en workflows, aditivos 3.x.
   *Hecho en 3.0 (2026-11-25):* `unknown_tool` da una corrección en 10/11 como en un run; el lote
   persiste 1 y un lote abierto por 2.x conserva su 0 (design §12).

**Imprescindible para congelar la 3.0: W1–W6** (W6 fija lo que se escribe en 10/11). **3.x:** el
punto 7, el núcleo de §2.8 y sacar el mapper del Writer.

### 5.1 Puntos de contacto con K6 y orden

- **`cancelled`/`expired` en 10/11** (K6 C2, `record.ex:692`): W3 los añade a `flow_preflight`
  (`composition_restore.ex:17`) y al `structural_boundary`; tras C2, mismo archivo, un solo dueño.
- **`host_raw10`/`call_reject`:** K6 C3 añade `"reviewer_denied"` y W6 `details`; una sola regla de
  `details` a contenido (K6 elige su clave). W6 tras C3.
- **Errores:** sin reintroducir lo que K6 sustituye por `:unsupported_operation`;
  `{:continuation_not_ready, _}` usa átomos y Server texto (`server.ex:626`): K6 debería alinearlo.
- **Diferidas:** `{:deferral_unsupported, name}` en una rama se proyecta como `:execute` con
  `error_step_id`. **`Continuation.reference()`:** lo define K6 (o K8 con la forma v1 si llega antes).

## Decisiones del coordinador (2026-11-24)

- Se aceptan las recomendaciones: Composition y Flow **estables con SemVer** desde 3.0.0;
  `ArgumentError` en `new/1`, `run/3` y `resume/3` ante entradas inválidas (coherente con K1);
  `{:workflow_failed, error}` al releer un workflow fallido; el struct de resultado sigue a K7.6
  (`%ExAgent.Result{}`); el mapper dentro del Writer queda para 3.x y se documenta ya en
  `known-limits.md`.
- La guía de migración dice de forma explícita que un registro 2.x en vuelo se reanuda adaptando la
  forma de `select`/`merge` **sin subir `*_version`** (test W2d).
- Los workflows en código con pasos journalizados van a 3.x.
- Orden: W1, W2, W4 y W5 empiezan cuando las correcciones de la revisión de K2 (que tocan
  `step_options` en `composition.ex` y `delegation.ex`) estén en main; W3 tras K6 C2 y W6 tras K6 C3,
  con un solo dueño de `flow_preflight`/`structural_boundary`.
- K6 alinea `{:continuation_not_ready, _}` (átomos) con el texto de Server (`server.ex:626`) si le
  cabe; si no, lo hace W1.
