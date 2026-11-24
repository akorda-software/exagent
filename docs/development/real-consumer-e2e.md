# E2E del consumidor Phoenix con OpenRouter

El consumidor hermano `exAgentTest/chat_app` usa este checkout mediante
`{:exagent, path: "../../exAgent"}`, con su propio lock. Sus **35 escenarios
opt-in** recorren aplicación, API pública, ReqLLM stock y un modelo real, con
datos y efectos sintéticos; la suite habitual los excluye. Resultados por
versión: `E2E-RESULTS.md` del consumidor. Olas fechadas anteriores: el
[historial](../archive/2026-v2-development/real-consumer-e2e-history.md).

## Perfil

| Modelo | Selección y muestreo |
|---|---|
| [GPT-6-Luna](https://openrouter.ai/openai/gpt-6-luna) | `--model openai/gpt-6-luna` (predeterminado), sin temperature ni top_p |
| [DeepSeek V4.1 Flash](https://openrouter.ai/deepseek/deepseek-v4.1-flash) | `--model deepseek/deepseek-v4.1-flash`, top_p 0.01 |

Ambos usan `https://openrouter.ai/api/v1` con `ExAgent.Models.ReqLLM`, protocolo
OpenAI Chat, `chat_tools_v1`, `chat_json_schema_v1`, `reasoning_mode: :none` y
`total_timeout` de 45 s. Los casos de PDF y prompt cache usan el proveedor
`:openrouter` de ReqLLM (`openrouter_chat_tools_v1`, sin salida nativa). El
perfil describe el gateway, no la API nativa de cada fabricante. Otro modelo o
su ledger se rechazan antes de HTTP; `--live` no usa TestModel ni fallback.

## Suites y presupuesto

| Suite | Casos | Máx. admisiones por ledger | Entrada / mensajes |
|---|---|---:|---|
| `smoke` | 01–23 | 60 | 16 KiB / 10 |
| `complex` | 24–27 | 120 | 16 KiB / 10, más PostgreSQL propio |
| `skills` | 28–31 | 100 | 48 KiB / 16 |
| `features` | 32–35 | 40 | 32 KiB / 10 |

El ledger persistente de cada fase y modelo reserva USD 0,025 por petición antes
de enviarla; un fallo consume su reserva. Es una estimación operativa, no una
factura. Salida máxima de 512 tokens, cero retries automáticos de HTTP, output o
tools, plazo del dueño de 900 s y log de 4 MiB con la clave redactada.

## Cómo ejecutar

Desde el consumidor, con dependencias preparadas:

```bash
EXAGENT_OFFLINE=1 MIX_ENV=test mix precommit
mkdir -m 700 /tmp/chat-app-e2e-luna
e2e_source_sha=$(python3 scripts/run_live_e2e.py --fingerprint)
python3 scripts/run_live_e2e.py --live --suite smoke --model openai/gpt-6-luna \
  --env-file .env --source-sha256 "$e2e_source_sha" \
  --phase-ledger /tmp/chat-app-e2e-luna/phase.json \
  --artifacts /tmp/chat-app-e2e-luna/wave-01
```

`--suite skills` y `--suite features` siguen la misma forma, con su propio
ledger. La suite `complex` usa `scripts/run_complex_e2e.py`: primero
`--offline` (TestModel, comprueba el montaje) y después `--live`, ambos con
`--pg-bin` a una instalación PostgreSQL física; el runner crea y para su propio
cluster por socket Unix, sin TCP ni bases del usuario.

El driver rechaza `EXAGENT_OFFLINE=1` en `--live`, una fuente cambiada o un
modelo desconocido antes de leer la clave. Cada ola usa un `--artifacts` nuevo;
una repetición causal usa `--cases 8` o `--test-line` (excluyentes) con el mismo
`--phase-ledger`. La suite para al primer fallo. No reiniciar el ledger ni
repetir casos aceptados por cambiar prosa. `source.json`, `admission.json`,
`cases.json`, `case-NN.json` y `receipt.json` identifican fuente, contadores,
efectos, pases/exclusiones, reserva y cleanup.

## Alcance

| Casos | Frontera |
|---|---|
| 01–09 | Chat sync/stream, herramientas reales con efecto único y tickets texto/JSON nativo/PNG validados por Ecto |
| 10–16 | Server con memoria, PubSub, Session, Router, ramas paralelas, Composition tipada y delegación |
| 17–23 | C7 approve/deny, permisos deny, error de herramienta, busy/abort, presupuesto y Composition con C7 |
| 24–27 | SQL entre VMs: pedido de seis etapas, paralelo con doble delegación, pérdida de ACK del pago y recorrido completo con reinicio |
| 28–31 | Skills: selección entre veinte, desbloqueo de una tool con archivo de referencia, compactación real y un catálogo de terceros |
| 32–35 | `Models.Fallback` ante un 503 simulado, `prompt_cache`, `on_max_steps: :final` y un prompt con imagen y PDF |

Los oráculos de cada caso están en el README del consumidor. El 31 lee skills
de plugins instalados en `~/.codex/.tmp/plugins/plugins`.

## Qué no prueba

- Navegador JavaScript, HA, facturación, todos los modelos de OpenRouter,
  razonamiento activado ni errores de transporte reales (el 503 del 32 lo
  responde un adaptador local).
- `--offline` y la suite habitual no acreditan el proveedor; un caso excluido no
  es un pase. top_p 0.01 no hace determinista a DeepSeek.
- Que pase el schema no demuestra fidelidad de extracción: la aplicación declara
  en su changeset los campos que exige (el 08 usa `ChatApp.E2E.NativeReceipt`,
  con comercio y moneda obligatorios).

**Estado:** la última aceptación real (candidata 2.4, 2026-11-22, Luna) y lo que
falta en `main` constan en [estado](../status.md). Queda abierta la causa del
`invalid_record` del caso 24 en su primer intento; ver
[límites conocidos](known-limits.md).
