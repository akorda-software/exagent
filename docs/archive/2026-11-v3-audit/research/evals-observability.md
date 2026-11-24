# ExAgent 3.0: evals, optimización, observabilidad y fiabilidad

Fuentes primarias, noviembre de 2026; estado de ExAgent comprobado en el código.

## Ranking

**1. Alinear los spans con las convenciones semánticas GenAI de OTel.** ALTA · necesita 3.0
- **Fuente:** los spans se llaman `invoke_agent {gen_ai.agent.name}`, `chat {gen_ai.request.model}` y `execute_tool {gen_ai.tool.name}`. El contenido es opt-in y va en `gen_ai.input.messages`, `gen_ai.output.messages`, `gen_ai.system_instructions` y `gen_ai.tool.call.arguments|result`. Otros atributos: `gen_ai.usage.reasoning.output_tokens`, `gen_ai.conversation.id`, `gen_ai.response.finish_reasons` ([agente](https://github.com/open-telemetry/semantic-conventions-genai/blob/main/docs/gen-ai/gen-ai-agent-spans.md), [tool](https://github.com/open-telemetry/semantic-conventions-genai/blob/main/docs/gen-ai/execute-tool.md), [inferencia](https://github.com/open-telemetry/semantic-conventions-genai/blob/main/docs/gen-ai/client-inference.md)). Todo sigue en estado *Development*.
- **ExAgent: parcial.**
  - Los spans se llaman `exagent.run|model|tool` (`lib/exagent/observability/open_telemetry.ex:211`).
  - El contenido va en `exagent.content.*` (:519) y el razonamiento en `exagent.usage.reasoning_tokens`.
  - No emite `conversation.id` ni `finish_reasons`.
  - Con el contenido activado, Langfuse y Opik no lo ven como input/output.
- **Elixir:**
  - Renombrar spans y atributos, y dejar `exagent.*` para IDs, accounting y estado.
  - Subir el perfil a `exagent.gen_ai.v2`.
  - Conservar `exagent.usage.*` en el run (evita el doble conteo; desviación justificada).

**2. Reports persistibles y runner para CI.** ALTA · aditivo 3.x
- **Fuente:** Braintrust alinea los casos con un baseline y comenta en el PR ([compare](https://www.braintrust.dev/docs/evaluate/compare-experiments)). Inspect `eval_set` reanuda desde `log_dir` y devuelve `success` ([eval sets](https://inspect.aisi.org.uk/eval-sets.html)).
- **ExAgent: parcial.** `Report.compare/2` existe, pero el report no se serializa a JSON y no hay mix task: el baseline solo vive en memoria (`lib/exagent/eval/report.ex`).
- **Elixir:**
  - `Report.to_json/from_json` versionado, que incluya la versión y el umbral de cada evaluador.
  - `mix exagent.eval --baseline base.json --min-pass-rate 0.9 --format junit|github` con código de salida.
  - Un `ExAgent.EvalCase` (ExUnit, `@moduletag :eval`).

**3. Estadística honesta en las comparaciones.** ALTA · aditivo 3.x
- **Fuente:**
  - Diferencias pareadas y errores estándar agrupados por caso ([Miller 2024](https://arxiv.org/abs/2411.00640)).
  - Con menos de unos cientos de puntos, el teorema central del límite (CLT) subestima la incertidumbre; mejor intervalos Beta/bayesianos ([Bowyer et al., ICML 2025](https://arxiv.org/abs/2503.01747)).
  - `pass^k` como medida de fiabilidad de agentes ([τ-bench](https://arxiv.org/abs/2406.12045)).
- **ExAgent: ausente.** `compare` da deltas puntuales; `repeat` solo promedia.
- **Elixir** (puro, sin dependencias):
  - en `compare`, un `delta_ci` pareado por caso (Beta(1,1) para binarios, agrupación por caso con `repeat`);
  - `pass_at_k` y `pass_hat_k` en el summary.

**4. Juez calibrado y contabilizado.** ALTA · aditivo (el cambio de prompt mejor en 3.0)
- **Fuente:**
  - Veredicto binario validado contra etiquetas humanas, con TPR/TNR por separado y split dev/test ([Hamel](https://hamel.dev/blog/posts/llm-judge/)).
  - El juez razona antes de puntuar y es un modelo distinto del evaluado ([Anthropic](https://platform.claude.com/docs/en/test-and-evaluate/develop-tests)).
  - Un juez por criterio ([LLMJudge](https://pydantic.dev/docs/ai/evals/evaluators/llm-judge/)).
- **ExAgent: parcial.**
  - El veredicto ya es binario PASS/FAIL (bien).
  - Pero pide el veredicto antes que la razón (`lib/exagent/judge.ex`).
  - El uso del revisor no entra en el report (`docs/guides/support.md`).
  - No hay calibración.
- **Elixir:**
  - `Eval.Judge.calibrate(judge, labeled)`, que devuelva TPR/TNR y la matriz de confusión.
  - Prompt que razona y luego da el veredicto.
  - `summary.grading_usage` y `grading_cost_cents`.
  - Aviso cuando el juez es el mismo modelo que el evaluado.

**5. Grabar y reproducir runs reales como fixtures.** ALTA · aditivo 3.x
- **Fuente:** Langfuse convierte trazas en datasets versionados y lanza experimentos contra una versión fija ([experiments](https://langfuse.com/docs/evaluation/experiments/experiments-via-sdk)).
- **ExAgent: ausente.** TestModel exige escribir el script a mano; `Message.to_json/1` ya existe.
- **Elixir:**
  - Un `Models.Recorder` que envuelve el modelo y guarda sus respuestas.
  - `Models.Test.from_fixture!/1` para reproducirlas y `Eval.Case.from_run/2`.
  - Regresiones gratis en CI; las evals de pago, al nightly.

**6. Eventos `:telemetry` por petición al modelo.** ALTA · aditivo (quitar `prompt` del metadata necesita 3.0)
- **Fuente:** el triple start/stop/exception de [`:telemetry.span/3`](https://hexdocs.pm/telemetry/telemetry.html#span/3) y las métricas `gen_ai.client.token.usage`/`operation.duration`.
- **ExAgent: parcial.**
  - Hay eventos de run y `tool.stop`, pero ninguno por petición al modelo (`lib/exagent/telemetry.ex`).
  - `run.start` lleva el `prompt` en el metadata, lo que choca con la privacidad por defecto.
- **Elixir:**
  - `[:exagent, :model, :request, :start|:stop|:exception]` con usage cualificado, lectura/escritura de caché y coste.
  - `tool.start` y `tool.exception`.
  - `ExAgent.Telemetry.metrics/0` con definiciones de `Telemetry.Metrics` para LiveDashboard y PromEx.

**7. Caché de prompt portable y verificable.** MEDIA-ALTA · aditivo 3.x
- **Fuente:** todos convergen en prefijo estable, breakpoints, TTL y tokens de escritura/lectura:
  - Anthropic: `cache_control` cuesta 1,25× (5 min) o 2× (1 h) al escribir y ~0,1× al leer ([docs](https://platform.claude.com/docs/en/build-with-claude/prompt-caching)).
  - OpenAI: `prompt_cache_key` y breakpoints explícitos en GPT‑5.6 ([docs](https://developers.openai.com/api/docs/guides/prompt-caching)).
  - Gemini: caché implícita a partir de 2–4K tokens ([docs](https://ai.google.dev/gemini-api/docs/caching)).
- **ExAgent: parcial.** Solo `cache_control` vía OpenRouter y la clave de OpenAI (`docs/guides/models-and-limits.md`).
- **Elixir:**
  - Política declarativa (`breakpoints: [:instructions, :tools, :tail]`, `ttl:`).
  - `cache_hit_ratio` en usage y en Eval.
  - `assert_stable_prefix/1` con TestModel: detecta timestamps en instrucciones, orden de tools inestable o compaction que rompe el prefijo.

**8. Evaluadores de trayectoria y de suite.** MEDIA · aditivo 3.x
- **Fuente:** `TrajectoryMatch` (exact/in_order/any_order), `ArgumentCorrectness`, `MaxToolCalls` y `MaxModelRequests` ([pydantic](https://pydantic.dev/docs/ai/evals/evaluators/agentic/)); modos subset/superset ([agentevals](https://github.com/langchain-ai/agentevals)); evaluadores a nivel de run (Langfuse).
- **ExAgent: parcial, y fuerte.** `tool_called/2` ya filtra por args, status, times y step.
- **Elixir:** `Eval.trajectory/2`, `Eval.max_requests/1`, `Eval.max_cost/1` y `:suite_evaluators` (precision/recall/F1).

**9. Evaluación online muestreada.** MEDIA · aditivo 3.x
- **Fuente:** `@evaluate` con `sample_rate`, background y `max_concurrency` que descarta; cada resultado sale como evento `gen_ai.evaluation.result` ([online](https://pydantic.dev/docs/ai/evals/online-evaluation/), [evento](https://github.com/open-telemetry/semantic-conventions-genai/blob/main/docs/gen-ai/gen-ai-events.md)).
- **ExAgent: ausente.** `Judge` solo emite `[:exagent, :judge, :verdict]`.
- **Elixir:** `Eval.Online` sobre Server/Session:
  - gradúa en un `Task.Supervisor` con concurrencia acotada y descarte al saturarse;
  - emite el evento OTel en el span del run.

**10. Simulación multi-turno.** MEDIA · aditivo 3.x
- **Fuente:** `run_multiturn_simulation` con un usuario simulado por LLM, `max_turns`/`stopping_condition` y evaluadores sobre la trayectoria ([LangSmith](https://docs.langchain.com/langsmith/multi-turn-simulation)).
- **ExAgent: ausente.** Eval es de un solo turno.
- **Elixir:** `Eval.simulate(target, user_agent, max_turns:, stop:)` sobre `Server`, para ejercitar memoria, compaction y aprobaciones.

**11. Salida estructurada en modo strict.** MEDIA · aditivo 3.x
- **Fuente:** modos Tool/Native/Prompted, strict por output tool y validación parcial en streaming ([pydantic-ai](https://pydantic.dev/docs/ai/core-concepts/output/)).
- **ExAgent: parcial.** Ecto + changeset + reintentos (equivale a Instructor), pero el perfil nativo envía `strict: false` (`lib/exagent/models/req_llm.ex`).
- **Elixir:**
  - Transformar el schema al subconjunto strict: todo `required`, nullable vía `anyOf`, `additionalProperties: false`.
  - Strict también en los argumentos de las tools.
  - Ecto sigue siendo la validación autoritativa.
  - Depende de que ReqLLM stock lo exponga.

**12. Optimizador reflexivo tipo GEPA.** MEDIA-BAJA para 3.0 · aditivo 3.x
- **Fuente:** GEPA hace evolucionar textos con un LM que reflexiona sobre trazas y feedback, usando una frontera de Pareto. Supera a MIPROv2 en más de un 10% con prompts hasta 9× más cortos ([paper](https://arxiv.org/abs/2507.19457)). Tiene un adaptador para descripciones de tools MCP ([gepa](https://github.com/gepa-ai/gepa)).
- **ExAgent: ausente**, aunque el `{score, reason}` de los evaluadores ya es el feedback que GEPA necesita.
- **Elixir:** `ExAgent.Optimize.reflect(agent, cases, params: [:instructions, {:tool, "x"}, {:skill, "y"}], budget:)`, que devuelva un diff revisable. Hacerlo después de los puntos 2–4: sin estadística ni juez calibrado, un optimizador sobreajusta ruido.

## Evitar

- **Una plataforma o UI propia de evals, o acoplarse a un vendor.** OpenAI cierra su Evals hospedado y sus graders el 30‑nov‑2026 y deriva a Promptfoo ([deprecations](https://developers.openai.com/api/docs/deprecations)). Mejor OTel y JSON; para workbench y aserciones en ExUnit ya existen [Tribunal](https://github.com/georgeguimaraes/tribunal) y Aludel.
- **Portar DSPy entero** (signatures, modules y teleprompters como segundo modelo de programación):
  - duplicaría `ExAgent.new/1`;
  - ya existen [dsxir](https://github.com/edlontech/dsxir) y dspex;
  - el bootstrapping de few-shot de MIPROv2 aporta poco a agentes con tools.
  - `dspy.Assert` está deprecado, y `Refine` ≈ `output_validators` con `{:retry, feedback}`, que ExAgent ya tiene.
- **Un zoo de métricas genéricas** (Likert de "helpfulness", similitud de embeddings, "hallucination" precocinada): poca señal y sin calibrar. Tampoco perseguir cada cambio de semconv en *Development*: fijar la revisión, como ya se hace.

## Lo que ExAgent ya hace mejor

- **Contabilidad honesta:** cobertura complete/partial/unknown en tokens, requests, tools y coste; desconocido no es cero.
- **Grading de trayectorias real:** estados de retorno, steps de Composition/Flow, marcadores de omisión y pausas duraderas evaluables.
- **OTel privado por defecto:** redactor obligatorio y `BoundedProcessor` con descartes observables, más estricto que pydantic-ai o los SDK de Langfuse.
- **Juez binario reutilizado:** como validador con reintento (≈ `dspy.Refine`) y como aprobador de tools.
