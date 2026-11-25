# F4 — Evals para CI: fixtures, runner, estadística y juez calibrado (propuesta de diseño)

Base: `main` tras K4. Depende de K2 (`RequestError` único), K5 (telemetría por petición), K7
(perfiles) y K8 (steps). Investigación: `evals-observability.md` 2–5, `pydantic-ai.md` (testing).

## 1. Problema y objetivo

**Lo que `ExAgent.Eval` ya hace, y se conserva.** `run/3` ejecuta casos × `repeat` bajo
`Task.Supervisor` con timeout por intento y por evaluador (`eval.ex:137-180`, `:169`); evaluadores
`equals`, `contains`, `matches`, `tool_called` y `judge` (`eval.ex:507-812`); el resumen cuenta
tokens, requests y coste con cobertura, desconocido ≠ cero (`report.ex:56-92`); `compare/2` da
deltas puntuales y un delta exacto sobre casos comunes (`report.ex:206-256`); `format/1` imprime.

**Lo que falta.**
- Cada eval llama a modelos reales (design §9, límites). `Models.Test` consume un guion en orden
  sin mirar la petición (`models/test.ex:13-22,114-135`): un guion a mano envejece sin avisar.
- Las fixtures de ReqLLM no son API pública (solo con `ReqLLM.Test.Fixtures` cargado,
  `deps/req_llm/lib/req_llm/step/fixture.ex:1-9`); el stream rechaza inyectar adaptador
  (`req_llm.ex:550`) y `test/support/req_fixture_transport.ex` es soporte de test.
- El informe no se serializa (`report.ex:49-51`), K0 retiró los lectores 2.x
  (`changelog.md:247-250`) y no hay mix task (no existe `lib/mix`): el baseline vive en memoria.
- `compare/2` marca `regressed` ante cualquier caída (`report.ex:213`): con `repeat: 1`, un 1→0 por
  ruido es "regresión". `repeat` solo promedia; no hay `pass^k`.
- El juez da la etiqueta antes de razonar (`eval.ex:824-835`, `judge.ex:260-272`), su uso no entra
  en el informe (`eval.ex:807`, `judge.ex:218-228`) y no hay calibración ni aviso de juez = target.

**Objetivo.** CI gratis y determinista sobre runs reales grabados; informes persistibles con
estadística honesta; juez que razona, cuenta y se calibra. Grabar solo por orden; CI reproduce.

**Prioridad (sin rodeos).** (1) Fixtures + guard de modelos vivos + runner: casi todo el valor.
(2) Informe JSON + gate de baseline. (3) Intervalos y `pass^k`. (4) Calibración. Solo el cambio del
prompt por defecto del juez *exige* 3.0 (cambia comportamiento); el resto es aditivo y puede ir a
3.1. Recomiendo (1)+(2) antes de G1–G4: es lo que hace usable la librería en CI.

## 2. Diseño propuesto

### 2.1 Frontera de grabación: la capa `Model`, nunca el wire

Se graba en el despacho `Model.request/4`/`request_stream/4` (`model.ex:226-262`), que usan el run
(`run/model_request.ex:174`, `run/model_stream.ex:29`) y `Fallback` por hijo (`fallback.ex:166,544`).
Motivos: (a) no toca ReqLLM ni su wire; (b) vale para cualquier proveedor, modelo propio,
`Fallback`, buffered y stream; (c) se guarda `Message` (codec versionado, `message.ex:787,818`), no
HTTP: sin cabeceras ni claves; (d) sobrevive a subir ReqLLM. Las fixtures de wire siguen internas
para cualificar adaptadores (K7, G3) y se graban con autorización.

### 2.2 API pública

```elixir
# ExAgent.Fixture — cassette de un caso; ExAgent.run/3 y run_stream/3 aceptan fixture: Fixture.t()
@type mode :: :replay | :record | :record_missing
@spec open(Path.t(), keyword()) :: {:ok, t()} | {:error, term()}
#   mode:, case:, store_requests:, redact_request:, redact_response:
@spec close(t()) :: {:ok, %{hits: n, recorded: n, misses: n, pruned: n}} | {:error, term()}
@spec deny_live_models(keyword()) :: :ok                          # allow: [module()]
@spec allow_live_models() :: :ok
@spec denials() :: non_neg_integer()        # rechazos del guard desde que se instaló
# ExAgent.Eval — run/3 añade fixtures: [dir:, mode:, redact_request:, redact_response:]
@spec calibration(Report.t(), String.t(), %{String.t() => boolean()}, keyword()) ::
        {:ok, calibration()} | {:error, term()}
# ExAgent.Eval.Report
@spec to_json(t(), keyword()) :: {:ok, map()} | {:error, term()} # output_preview:, reasons:
@spec from_json(map()) :: {:ok, t()} | {:error, term()}
# ExAgent.Eval.Suite (behaviour) — target/1, cases/0, evaluators/0; opcionales options/0, labels/0
```

### 2.3 Cassette: emparejado, modos y redacción

**Huella de petición (v1).** `sha256` del JSON canónico v1 (`continuation/record.ex:987-998`) de
`{v: 1, model: {system, name, binding}, messages, instructions, tools: definition/1 en orden,
output: {mode, schema, allow_text, final_step}, settings}`. `binding` es
`Model.continuation_binding/1`: la configuración estática que cambia la respuesta (en ReqLLM
proveedor, modelo, endpoint, perfil, modo y esfuerzo de razonamiento, capacidades y enrutado),
sin credenciales; un binding inválido falla cerrado como `:invalid_fixture_request`. `settings` son
los `ExAgent.Settings` salvo `timeout`, que solo afecta al transporte.
Los mensajes van por el codec sin `timestamp`, `run_id`, `conversation_id`, `usage`, `model_name`,
`continuation` ni `payload_omitted`. No entran el modo stream ni los deltas: lo grabado en buffered
sirve a `run_stream` y viceversa. Huellas iguales se consumen en orden grabado; distintas casan en
cualquier orden (tolera hijos en paralelo).

**Fallo de emparejado.** En `:replay`, una huella sin grabar devuelve
`{:error, %RequestError{provider: :fixture, reason: {:fixture_miss, %{fingerprint, nearest}}}}`;
`nearest` es el JSON Pointer donde difiere de la grabación más cercana (nunca el contenido). El run
falla `{:model_request_failed, _}` (vocabulario K2). Cambiar prompt, schema de tool o modelo obliga
a regrabar: replay no prueba el modelo, prueba que el código determinista (tools, validadores,
parsing, evaluadores) produce las mismas peticiones y la misma nota. Es la señal correcta; un
emparejado laxo por orden daría respuestas viejas a preguntas nuevas.

**Modos.** `:replay` (por defecto) nunca llama al modelo. `:record` llama a todo y reescribe.
`:record_missing` llama solo en fallos y poda lo no usado. Un request fallido no se graba en 3.0: el
caso no se escribe y el informe lo marca `fixture: :not_written`. Un fallo determinista con todos
los requests correctos (validador agotado, nota que no se puede leer) sí se graba: en replay el gate
de `--min-pass-rate` decide, no la ausencia de cassette. Tampoco se escribe un intento abortado
(timeout o salida del run o de la nota), un límite de entradas, una cassette ilegible en
`:record_missing`, ni un run que admitió más requests de los que pasaron por la fixture
(`:fixture_bypassed`: un target que no reenvía `fixture:`).

**Determinismo.** Con fixture, los `tool_call_id` nulos (hoy aleatorios, `model_request.ex:431`)
pasan a `"call_" <> base64url(primeros 16 bytes de sha256(huella <> índice))`, con la forma y
longitud de los ids vivos, porque reentran en la petición siguiente. El uso
se reproduce tal como se grabó: `UsageLimits` y la contabilidad se comportan igual y la calidad
(K7) se conserva; el informe dice "coste grabado, no gastado". En stream, replay re-trocea texto
por palabras y emite thinking y tool calls como partes completas; no reproduce tiempos.

**Redacción.** `redact_request: (map -> map)` se aplica a la petición canónica al grabar y al
reproducir, antes de la huella (normaliza fechas o IDs y quita secretos de prompts).
`redact_response: (Response -> Response)` se aplica al grabar *antes* de devolver la respuesta al
bucle: el run que graba ve exactamente lo que verá replay. La petición solo se guarda con
`store_requests: true` (para `nearest` legible); por defecto solo la huella.

**Alcance.** La fixture va en el `ExecutionScope`: la usa todo el árbol (raíz y `run_child`:
delegación, `Judge.output_validator`, Advisor). Un workflow la recibe en
`root_options: [fixture: f]` (Composition y Flow; no se persiste y se vuelve a pasar a `resume/3`).
Las runs que un callback `:approve` (`Judge.approver`) o un `summarize` de Compaction arrancan de
forma síncrona con `ExAgent.run/3` heredan la fixture del run que las llama, salvo `fixture: nil`.
Un fallo de fixture en esas revisiones falla cerrado: el approver no escala (`:tool_approval_failed`)
y `output_validator` no acepta aunque tenga `on_error: :accept` (`:judge_failed`). El primer miss de
un intento decide su error aunque un tool, Advisor o validador propio lo absorba. Jobs o Server del
target no: los para el guard.

### 2.4 Formato persistido de fixtures

Un archivo por caso (`<dir>/<slug>-<8 hex>.json`, escritura atómica): `{"format":"exagent.fixture",
"version":1,"exagent","recorded_at","case","attempts":[{"attempt","interactions":[{"fingerprint",
"response","request"?}],"grading":[…]}]}`; `response` usa el codec de `Message`. Lectura estricta
(claves exactas; otra versión → `{:unsupported_fixture_version, v}`); límites 1024 interacciones por
intento y 32 MiB → `{:fixture_limit, _}`. El formato es contrato; el nombre de archivo no.

### 2.5 Integración con Eval y guard de modelos vivos

`Eval.run(target, cases, fixtures: [dir: "evals/fixtures"])` abre una cassette por caso; el
intento *k* reproduce el *k* grabado (pedir más de los grabados es fallo). Para `%ExAgent{}` es
automático; un target función recibe `fixture:` en sus `run_opts` y basta reenviarla a
`ExAgent.run/3`. `judge` usa la misma fixture (`grading`): reproducir una suite cuesta cero.

`deny_live_models(allow: mods)` fija en `:persistent_term` (una vez) que el despacho rechace antes
de cualquier IO todo módulo fuera de `allow` (por defecto `Models.Test` y `Models.Fallback`, cuyos
hijos se comprueban uno a uno) con `%RequestError{provider: :fixture, reason: :live_model_denied}`.
Es el `ALLOW_MODEL_REQUESTS = False` de Pydantic AI: un target que ignora `fixture:` o arranca un
Server falla en vez de gastar. Sirve igual en `test_helper.exs` de las apps. `denials/0` cuenta los
rechazos; `mix exagent.eval` sale con 2 si el replay tuvo alguno, aunque un evaluador propio o un
tool absorba el error.

### 2.6 Informe JSON v1 y `compare/2`

`to_json/1` produce `{"format":"exagent.eval_report","version":1,"exagent","created_at","suite",
"mode":"replay"|"record"|"live"|null,"evaluators":[{name,threshold}],"cases":[{name,digest}],
"results":[…]}`. Cada resultado lleva los campos de `Result` salvo `output`, que pasa a
`output_preview` (≤ 1 KiB; `output_preview: 0` lo omite); el `reason` de cada score se acota a
2 KiB y `reasons: false` lo escribe `null` (el texto del juez puede citar la salida); el error va por
`ErrorProjection.diagnostic/1` (`error_projection.ex:11-37`); cada score lleva `error: boolean`.
`digest` es la huella canónica de input, expected y evaluadores: el informe no guarda inputs.
`from_json/1` es estricto y **recalcula** `summary` desde los resultados, así cambiar fórmulas del
resumen no cambia el formato. Lee claves y valores con tablas explícitas, sin crear ni exigir átomos:
funciona en una VM nueva antes de `app.start` (`mix exagent.eval --baseline`). Persistido = contrato; `summary` en memoria = mapa aditivo.

`compare/2` conserva sus claves y añade `pass_rate_delta_interval: {lo, hi}`, `verdict: :improved |
:regressed | :inconclusive | :no_common_cases`, `significant_regressions`, `changed_cases` (digest
distinto, se comparan pero se señalan) y `method: "beta_paired_v1"`. `regressed`/`improved` siguen
describiendo cambios puntuales; `verdict` es el juicio.

### 2.7 Estadística honesta

Por caso común *i*: posterior `Beta(1 + c, 1 + n − c)` en base y candidato. El intervalo del 95 %
del delta medio usa la aproximación normal de la suma de diferencias (casos independientes):
determinista, sin muestreo ni dependencias. Un caso es `significant_regression` si
`P(p_cand < p_base) ≥ 0.95`, cálculo exacto para parámetros enteros; un solo 1→0 con `n = 1` da
5/6 y no lo es. `summary.reliability` añade, para `k ∈ 1..repeat`, `pass_at_k` (1 − C(n−c,k)/C(n,k))
y `pass_hat_k` (C(c,k)/C(n,k), τ-bench), media por caso; un error cuenta como fallo. La guía dice
la verdad: inferencia sobre *esta* suite fija, no sobre la población de tareas.

### 2.8 Juez: razona, cuenta y se calibra

- **Prompt (3.0, cambio de comportamiento).** `Eval.judge(reasoning: true)` por defecto: razona y
  termina en una línea `VERDICT: PASS|FAIL`; el parser lee la última línea no vacía y tolera
  énfasis Markdown, marca de cita o encabezado, mayúsculas o minúsculas y un punto final (otro texto
  en esa línea no es veredicto); conserva el recordatorio de formato. `reasoning: false` mantiene el prompt actual. `Judge.output_validator`
  y `Judge.approver` siguen con etiqueta primero (están en el bucle; latencia).
- **Uso.** `Judge.verdict` (privado) devuelve también el `%Message.Usage{}`; un evaluador puede
  devolver `{score, reason, %Message.Usage{}}` (aditivo). `Result.grading` y `summary.grading`
  (`tokens`, `requests`, `cost_cents`, cobertura) con desconocido ≠ cero. Las runs del juez llevan
  `observability_operation: "eval.grade"` (`run/config.ex:20`) para separarlas en K5.
- **Aviso.** `summary.warnings` incluye `{:judge_same_model, evaluator}` si el juez y un target
  `%ExAgent{}` comparten `{system, name}`.
- **Calibración.** `Eval.calibration(report, "judge", labels)` cruza los scores de un informe con
  etiquetas humanas y devuelve `%{n, tp, fp, tn, fn, tpr, tnr, balanced_accuracy, tpr_interval,
  tnr_interval, abstained, grading_errors, disagreements}` (intervalos Beta). Es post-hoc: con
  fixtures, recalibrar tras cambiar criterios cuesta una grabación, y verificar después nada. La
  guía pide separar dev/test y ≥ 50 etiquetas; no hay optimizador de prompts (3.x, GEPA).

### 2.9 Suite y `mix exagent.eval`

```elixir
# evals/support_eval.exs
defmodule MyApp.SupportEval do
  use ExAgent.Eval.Suite, name: "support"
  def target(_opts), do: MyApp.Agents.support()
  def cases, do: [ExAgent.Eval.Case.new("refund", "I want my money back", expected: "refund")]
  def evaluators,
    do: [ExAgent.Eval.contains([]), ExAgent.Eval.judge(model: grader(), criteria: "Correct policy.")]
end
# CI:      mix exagent.eval --baseline evals/baseline.json --min-pass-rate 0.9 --format junit
# Local:   mix exagent.eval --record-missing --save evals/baseline.json
```

Descubre `evals/**/*_eval.exs`. Flags: `--suite`, `--only`, `--repeat`, `--fixtures DIR` (por
defecto `evals/fixtures`), `--record`, `--record-missing`, `--live`, `--allow-ci-record`, `--save`,
`--baseline`, `--min-pass-rate`, `--fail-on-regression` (activo con baseline), `--format
text|json|junit`. Sin flag de grabación es replay con `deny_live_models/1`. Con `CI=true`,
`--record*` se rechaza salvo `--allow-ci-record`; `--live` (nightly de pago, sin fixtures) se
imprime en la primera línea. Salida: 0 ok, 1 gate fallido, 2 configuración, cassette ausente
(chequeo previo, antes de gastar), ilegible o no escrita, miss de replay (también dentro de una
revisión de aprobación, salida o nota) o un request vivo rechazado por el guard. La guía recomienda `preferred_envs: ["exagent.eval": :test]`.

### 2.10 Paquete, dependencias y contrato

Todo en `exagent` (Jason, `:crypto`, una `Mix.Task`; sin dependencias nuevas ni romper
`package-isolation`). Un `exagent_eval` aparte necesita el gancho del despacho: versiones en paralelo
sin ahorrar código.
**Contrato:** opción `fixture:`, modos, error `:fixture_miss`/`:live_model_denied`, formatos
`exagent.fixture` v1 y `exagent.eval_report` v1, claves nuevas de `compare/2` y `summary`, flags y
códigos de salida, y el prompt `VERDICT:`. **No contrato:** nombre de archivo, troceado de replay,
texto de `format/1`, precisión del intervalo más allá de su `method`.

## 3. Alternativas descartadas

- **Cassettes HTTP** (ExVCR, `Req.Test`, fixtures internas de ReqLLM): atan el formato al wire y a
  la versión de ReqLLM, no cubren el stream (`req_llm.ex:550`) y guardan cabeceras y claves.
- **`Models.Test.from_fixture!/1` como guion ordenado** (`evals-observability.md` 5): no verifica
  la petición; tras cambiar un prompt sigue en verde con respuestas viejas.
- **Plataforma de vendor** (Langfuse, Braintrust) u **OpenAI Evals** (se cierra el 30-nov-2026):
  se exporta por OTel y JSON; no hay UI propia. **Tribunal/Aludel** cubren ExUnit y workbench.
- **Pydantic Evals** (`Dataset`, `LLMJudge`): se toman `ALLOW_MODEL_REQUESTS` y el juez que razona;
  no graba runs ni da intervalos. **Inspect `eval_set`** (reanudar): 3.x. **LangChain-Elixir** solo
  etiqueta `live_call`; **Ash AI, Sagents, Jido** no traen runner de evals.
- **IC t/CLT, bootstrap o Monte Carlo:** el t falla en 0/1 con n pequeño; los otros no son
  deterministas sin semilla. **Zoo de métricas** (Likert, embeddings): sin calibrar.

## 4. Plan por cortes

Cada corte deja `EXAGENT_OFFLINE=1 MIX_ENV=test mix test` en verde; ningún test llama a la red.

**E1 — Cassette en el despacho y guard.** `ExAgent.Fixture`, opción `fixture:`, huella, modos,
ids deterministas, guard. Tests: (a) grabar con un modelo de test que cuenta llamadas, reproducir
y comprobar 0 llamadas, mismo `Result` y mismo uso, buffered↔stream; (b) cambiar una palabra del
prompt → `:fixture_miss` con `nearest` = `/messages/…`; (c) con `deny_live_models/1`, un target que
ignora la fixture falla `:live_model_denied` sin IO; (d) `redact_response` aplicado: el run que
graba ve la respuesta redactada.
**E2 — Eval con fixtures.** `fixtures:` en `run/3`, sección `grading`, archivo por caso. Tests:
(a) suite con `judge` reproducida sin llamadas al revisor; (b) `repeat: 3` grabado y replay de los
tres intentos; (c) fixture ausente → error de intento `:fixture_missing`.
**E3 — Informe JSON y gate.** `to_json/from_json`, digest, `Suite`, `mix exagent.eval` y salida
junit. Tests: (a) ida y vuelta conserva resultados y recalcula `summary` igual; (b) versión
desconocida o clave extra → error; (c) `--record` con `CI=true` → salida 2 sin llamadas.
**E4 — Estadística.** Intervalo, `verdict`, `significant_regressions`, `reliability`. Tests: (a)
1→0 con n=1 → `:inconclusive`, P = 5/6; (b) 20 casos 5/5→0/5 → `:regressed`; (c) `pass_hat_k`
coincide con C(c,k)/C(n,k) en una tabla.
**E5 — Juez.** Prompt `VERDICT:`, uso de grading, aviso, `calibration/4`. Tests: (a) razonamiento
que contiene "FAIL" y termina `VERDICT: PASS` → pasa; (b) `summary.grading` desconocido no suma 0;
(c) calibración con 4 casos etiquetados da la matriz exacta.
**E6 — Docs.** design §9 (quitar el límite "uso del juez fuera del informe"), §12 (formatos,
prompt), guía `testing.md` (sección de evals, `:86`) y changelog.

**Cierre del criterio F4:** E1–E4 cumplen "grabar y reproducir, `--baseline` con informes
persistibles, intervalos pareados y `pass^k`"; E5 el "juez calibrado". **3.0 imprescindible:**
E5-prompt. **Recomendado antes del freeze:** E1–E3. **Puede ir a 3.1:** E4 y calibración.
**3.x:** `Case.from_history/2`, grabar errores, reanudar `eval_set`, formato GitHub, IC de scores
continuos, `ExAgent.EvalCase` para ExUnit, datasets desde archivo, eval online, Server/Jobs en la
cassette y simulación multiturno.

## 5. Riesgos y preguntas abiertas

1. **Regrabar tras cada cambio de prompt** es intencional. Recomiendo `--record-missing` a diario
   y `store_requests: true` en local; un modo laxo por orden solo con demanda, nunca por defecto.
2. **Tools no deterministas** (hora, aleatorio, red) cambian la petición siguiente y rompen el
   emparejado. Recomiendo documentarlo: tools de eval deterministas o `redact_request`.
3. **Secretos en el contenido grabado.** Sin HTTP no hay claves, pero prompts y respuestas pueden
   llevar datos personales. Recomiendo `redact_*` obligatorio en la guía para datos reales y que el
   task imprima el directorio que escribe; no redactar por heurística en la librería.
4. **¿`fixture:` pública en `run/3`?** Recomiendo sí: la necesitan targets función y ExUnit.
5. **¿Reproducir el uso grabado?** Sí, marcando el modo: uso cero pasaría por medido lo que no lo es.
6. **Juez de razonamiento también en `output_validator`.** Recomiendo no en 3.0 (coste en el
   bucle); opción `reasoning: true` en 3.x si la calibración muestra ganancia.
7. **Dependencias.** K5: `fixture: :replay | :record | nil` en la metadata de
   `[:exagent, :model, :request, *]` y `exagent.fixture.mode` en el span. K7: perfil y
   `accounting_quality` del modelo real. K8: `:step` en resultados de workflow. K6: un intento
   pausado no se reanuda en replay (cuenta en `paused_runs`).

## Decisiones del coordinador (2026-11-24)

- Antes del congelado entran el cambio de prompt del juez, las fixtures con su guard
  (`:live_model_denied`), el runner `mix exagent.eval` y el informe JSON v1. La estadística pareada,
  `pass^k` y `Eval.calibration/4` pueden ir a 3.1 si retrasan la ventana.
- `fixture:` es opción pública de `run/3` y `run_stream/3`, validada con el helper de K1.
- Grabar con un proveedor real tiene coste: solo con una orden explícita del autor; CI solo
  reproduce, y `CI=true` rechaza grabar salvo `--allow-ci-record`.
- El uso reproducido se marca con su modo; nunca pasa por medido (desconocido ≠ cero).
- Se aceptan las demás recomendaciones (emparejado estricto, redacción explícita sin heurística,
  juez con razonamiento solo en `Judge` en 3.0).

## Entró en 3.0: E4 y E5 (2026-11-25)

El titular pidió adelantar a 3.0 lo previsto para 3.1. E4 sigue §2.6 y §2.7 con estos ajustes:

- La estadística se calcula sobre `report.results`, no sobre `summary`: un baseline leído con
  `from_json/1` da el mismo juicio.
- `significant_regressions` lleva `{name, before, after, probability}`; la probabilidad es exacta
  (fracciones enteras) y se convierte a float al final.
- `summary.reliability` es `%{k => %{pass_at_k, pass_hat_k}}` para `k` de 1 al menor número de
  intentos de un caso.
- El gate de `mix exagent.eval --baseline` falla con `verdict == :regressed` o alguna regresión
  significativa; ya no con cualquier bajada puntual.

E5 sigue §2.8 con estos ajustes:

- El evaluador devuelve `{score, reason, uso}` o `{:error, reason, uso}`; `uso` admite
  `%ExAgent.Result{}`, `%RunError{}` (su parcial), `%Message.Usage{}` o una lista. `Result.grading`
  y `summary.grading` tienen la forma `input_tokens`, `output_tokens`, `token_coverage`,
  `requests`, `request_coverage`, `cost_cents` y `known_cost_cents`, o `nil` sin uso de
  calificación.
- `Eval.evaluator/3` gana `:model`. Un evaluador con modelo que no reporta, lanza o agota el
  plazo deja su parte desconocida; uno sin modelo que no reporta cuenta como sin uso.
- En lugar de `observability_operation: "eval.grade"` (opción interna que lleva una operación
  del Server), el agente revisor se llama `"exagent.eval.judge"`: telemetría y spans lo separan.
- `calibration/3` sin opciones (ninguna tenía consumidor). Las etiquetas valen por caso o por
  `{caso, intento}`, porque cada intento vivo tiene su salida. Añade `unscored` y `method:
  "beta_uniform_v1"`; los intervalos son de colas iguales sobre la CDF exacta de Beta con enteros.
- `summary.warnings` y `grading` se persisten en el informe v1 (`warnings` en la raíz y `grading`
  por fila, ambos obligatorios en el formato nuevo de 3.0).
