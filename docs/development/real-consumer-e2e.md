# E2E del consumidor Phoenix (G3)

El consumidor hermano `exAgentTest/chat_app` usa este checkout mediante
`{:exagent, path: "../../exAgent"}`, con su propio lock. Sus **35 escenarios
opt-in** recorren aplicación, API pública, ReqLLM stock y un modelo real, con
datos y efectos sintéticos; la suite habitual los excluye. Oráculos, perfiles,
presupuestos y comandos están en el `README.md` del consumidor; resultados por
versión, en su `E2E-RESULTS.md`. Olas anteriores a 3.0 (OpenRouter): el
[historial](../archive/2026-v2-development/real-consumer-e2e-history.md).

## Perfiles

Los perfiles son finitos (`test/support/e2e/profiles.json`), sin fallback ni
sustitución de modelo, y se resuelven offline antes de la primera petición.

| `--model` | Perfil de ExAgent | Clave |
|---|---|---|
| `openai:gpt-6-luna` (por defecto) | `:openai_responses_v1`, effort `low` | `OPENAI_API_KEY` |
| `anthropic:claude-haiku-5-5` (opcional) | `:anthropic_messages_v1`, reasoning desactivado | `ANTHROPIC_API_KEY` |
| `openai/gpt-6-luna`, `deepseek/deepseek-v4.1-flash` (opt-in) | `:openrouter_chat_tools_v1` | `OPENROUTER_API_KEY` |

Sin `temperature`, `top_p` ni penalizaciones; salida máxima de 1024 tokens (512
en Haiku); cero retries automáticos. `--env-file ../../exAgent/.env` lee solo la
clave del perfil elegido (archivo 0600) y el log guarda la clave redactada.

Casos que un perfil no puede expresar quedan `not_applicable`, con el rechazo
real de ExAgent antes de IO, y nunca cuentan como pase: el 08 (JSON nativo) no
aplica a Anthropic.

## Suites y presupuesto

| Suite | Casos | Máx. admisiones por ledger |
|---|---|---:|
| `smoke` | 01–23 | 60 |
| `complex` | 24–27 (PostgreSQL propio) | 120 |
| `skills` | 28–31 | 100 |
| `features` | 32–35 | 40 |

El ledger persistente de cada perfil y suite reserva USD 0,01 por petición
directa (0,025 en OpenRouter) antes de enviarla; un fallo consume su reserva. Es
una estimación operativa, no una factura.

## Cómo ejecutar

Desde el consumidor, tras `EXAGENT_OFFLINE=1 MIX_ENV=test mix precommit`. La
huella cubre ChatApp y ExAgent (incluido `.exagent-local`): calcúlala justo antes
de la ola y no escribas en ninguno de los dos árboles hasta que termine.

```bash
mkdir -m 700 /tmp/g3-openai
e2e_source_sha=$(python3 -I scripts/run_live_e2e.py --fingerprint)
python3 -I scripts/run_live_e2e.py --live --model openai:gpt-6-luna --suite smoke \
  --env-file ../../exAgent/.env --source-sha256 "$e2e_source_sha" \
  --phase-ledger /tmp/g3-openai/smoke-phase.json --artifacts /tmp/g3-openai/smoke-01
```

`--suite skills` y `--suite features` siguen la misma forma, con su propio
ledger. `complex` usa `scripts/run_complex_e2e.py` con `--pg-bin` a una
instalación PostgreSQL física; el runner crea y para su propio cluster por socket
Unix. Una repetición causal usa `--cases` o `--test-line` con el mismo
`--phase-ledger`; la suite para al primer fallo. No reiniciar el ledger ni
repetir casos aceptados por cambiar prosa.

## Alcance

| Casos | Frontera |
|---|---|
| 01–09 | Chat sync/stream, herramientas reales con efecto único y tickets texto/JSON nativo/PNG validados por Ecto |
| 10–16 | Server con memoria, PubSub, Session, Router, ramas paralelas, Composition tipada y delegación |
| 17–23 | C7 approve/deny, permisos deny, error de herramienta, busy/abort, presupuesto y Composition con C7 |
| 24–27 | SQL entre VMs: pedido de seis etapas, paralelo con doble delegación, pérdida de ACK del pago y recorrido completo con reinicio |
| 28–31 | Skills: selección entre veinte, desbloqueo de una tool con archivo de referencia, compactación real y un catálogo de terceros |
| 32–35 | `Models.Fallback` ante un 503 simulado, `prompt_cache`, `on_max_steps: :final` y un prompt con imagen y PDF |

## Qué no prueba

- Navegador JavaScript, HA, facturación, `:chat_tools_v1` ni los perfiles de
  OpenRouter en 3.0, reasoning de Haiku ni errores de transporte reales (el 503
  del 32 lo responde un adaptador local).
- `--offline` y la suite habitual no acreditan el proveedor; un caso excluido o
  no aplicable no es un pase.
- Que pase el schema no demuestra fidelidad de extracción: la aplicación declara
  en su changeset los campos que exige.

**Estado (G3 de 3.0, 2026-11-24):** con una huella única, `openai:gpt-6-luna`
pasó 23/23 smoke, 4/4 skills, 4/4 features y 4/4 complex. `anthropic:claude-haiku-5-5`
pasó 22/22, 4/4, 3/3 y complex 4/4 tras corregir la entrada de los pasos mapeados
del arnés. Los intentos rojos, sus causas (tres defectos de la biblioteca y dos
del arnés) y la reserva de los ledgers constan en el
[roadmap](roadmap.md) y en `.exagent-local/checks/g3-chatapp-20261124T194853Z/`.
En esa ola no se reprodujo el `invalid_record` del caso 24 de 2.4.

**Reproducción offline para 3.2.1 (2026-12-12).** En una copia aislada de
los escenarios del commit `edc0de4`, `run_complex_e2e.py --offline --cases 24`
falló tras 22 pases en bases nuevas. En otra copia se capturó la propuesta
de la revisión 48. La [regresión de plazos](known-limits.md#invalid_record-del-caso-24-de-chatapp)
se comprueba también sin depender del instante de cambio de milisegundo.
Los escenarios 26 y 27 de ese commit aún usan respuestas anteriores a
3.2.0. En el arnés de prueba se leyeron `lease_until`, `page.items` y
`receipt.request_id` y se desempaquetaron las consultas de Server y Session.
Con esas lecturas pasaron los cuatro casos en PostgreSQL 18.7. El checkout
del consumidor quedó intacto. Los modelos fueron simulados.
