# Marcador P9 de skills para agentes de código

Cada tarea empieza con una app Mix nueva, una copia del mismo TAR de Hex y
las reglas y skills sincronizadas por UsageRules 1.3.1. Las pruebas viven en
el checkout. Al puntuar, solo se toma `lib/solution.ex` de cada entrega y se
compila en otra copia de la app con su prueba ExUnit.

| Tarea | Qué comprueba ExUnit |
| --- | --- |
| Tool y salida tipadas | La tool convierte el entero y rechaza un argumento inválido. El resultado final es un objeto validado. |
| Chat con aprobación | El Server reabre la pausa desde ETS, rechaza al actor sin permiso e invalida la referencia vieja. La reanudación repetida causa un solo efecto. |
| Agente de fondo | El padre termina mientras el hijo está activo. El ID devuelve el resultado en su propio Jobs y queda fuera del otro scope. |
| Caso Eval | Una respuesta correcta pasa y una incorrecta recibe una nota de fallo. Ambas llegan al evaluador. |
| Tool MCP | Una sesión inicializada anuncia ambos esquemas. El resultado válido llega como contenido estructurado y el argumento inválido produce un error. |

## Ejecutar offline

Usa Python 3.12 o superior y el toolchain Mix/Hex/Rebar que ya utiliza el
checkout. Una caché Hex caliente debe conservar los índices y tarballs de
las dependencias del consumidor, incluido UsageRules 1.3.1. Si falta la
caché, añade `--fetch-deps` a una primera ejecución en un directorio nuevo.
Ese paso accede a Hex. La sincronización y la evaluación usan la caché.

```sh
p9_work=$(mktemp -d)
MIX_ENV=dev mix hex.build --output "$p9_work/exagent.tar"
python3 test/support/skills_scorecard/run.py offline "$p9_work/offline" \
  --tar "$p9_work/exagent.tar"
cat "$p9_work/offline/score.json"
```

La prueba comprueba que UsageRules escribe las reglas y las ocho skills en
los layouts `CLAUDE.md` + `.claude/skills` y `AGENTS.md` + `.agents/skills`.
El fixture lee el código de los cinco ejemplos desde las skills
sincronizadas. Los agentes de la app usan `Models.Test`. El caso MCP invoca
el servidor en proceso. El caso de chat comprueba el contrato offline del
Server. El perfil `gen-live` comprueba la generación de Phoenix con
PostgreSQL y la aprobación tras reiniciar la VM.
[Prueba de la app generada](../framework_integrations/README.md)

`input.json` registra las huellas del TAR y del lock. Usa
`--lock RUTA/starter/mix.lock` para repetir las mismas versiones.
`score.json` recoge cada resultado, la huella de la solución y su log
cuando existe una entrega.
El mínimo offline es 5 de 5. Este resultado mide los ejemplos instalados.

## G3 opcional para medir el primer intento

Prepara cinco apps con el mismo TAR y conserva un único primer envío por
tarea. Da a una sesión nueva de Codex solo su directorio, con `TASK.md`, el
paquete y la guía sincronizada. Usa un perfil limpio sin otras skills de
ExAgent. Los tests de puntuación se incorporan después de la entrega.

```sh
python3 test/support/skills_scorecard/run.py prepare "$p9_work/g3" \
  --tar "$p9_work/exagent.tar"
```

En una ejecución autorizada, este comando abre una sesión nueva por tarea.
Los JSONL quedan disponibles para registrar modelo, uso y fallos.

```sh
mkdir "$p9_work/g3/agent-logs"
for p9_app in "$p9_work/g3/submissions/"*; do
  p9_task=$(basename "$p9_app")
  timeout 300 codex exec --ephemeral --ignore-user-config --skip-git-repo-check \
    --sandbox workspace-write -m gpt-6-luna -c 'model_reasoning_effort="low"' \
    -c 'web_search="disabled"' --json -C "$p9_app" - < "$p9_app/TASK.md" \
    > "$p9_work/g3/agent-logs/$p9_task.jsonl"
done
python3 test/support/skills_scorecard/run.py score "$p9_work/g3"
```

El umbral G3 es 4 de 5 entregas en verde al primer intento. La estimación
del 2026-11-27 es de **0,0225 USD** a tarifa estándar API de GPT-6 Luna
para cinco sesiones con 30.000 tokens de entrada y 3.000 de salida por
tarea. Registra los tokens reales al ejecutar G3.
[Tarifa de GPT-6 Luna](https://developers.openai.com/api/docs/models/gpt-6-luna)

## Hallazgos de instalación y uso

- UsageRules importa las skills publicadas por `skills.package_skills`.
  `skills.deps` genera una skill desde reglas y omite las skills
  preescritas. Usar el directorio convencional del TAR evita un paso de
  copia del consumidor.
- En un proceso sin terminal, `mix usage_rules.sync` pide confirmación
  al aplicar el diff y falla si no hay entrada. Pasar `--yes` al preparar
  la app. Las dos ubicaciones de cliente se verifican con el sync real.
- Los enlaces relativos a la ubicación original de una skill dejan de
  alcanzar las guías cuando UsageRules la copia. Las reglas indican cómo
  localizar la raíz de la dependencia. El marcador extrae el TAR en
  `vendor/exagent`, resuelve esa ruta desde Mix y verifica las guías citadas
  por las reglas y las skills en ambos layouts.
- Una muestra para una tool no basta para salida tipada. TestModel necesita
  una respuesta tras el retorno de la tool. Con `:prompted` esa respuesta
  es texto JSON y la validación devuelve un mapa con claves de cadena.
  El chat requiere el codec del modelo y la referencia que devuelve la
  decisión. Ambos casos se comprueban desde el paquete.
- En ExUnit, `stop_supervised!(ExAgent.Server)` no encuentra el proceso
  iniciado con el child spec por defecto. Usa un ID explícito al iniciarlo
  y al pararlo. Conserva el ID lógico de la conversación al reabrirla.

## Evidencia inicial

El 2026-11-27, la candidata de la ola 39 sobre `c7db3374` sincronizó las
ocho skills y las reglas en ambos layouts y obtuvo **5/5** en el marcador
offline con Elixir 1.20.0 y OTP 29. La prueba de documentación obtuvo
41/41. El manifiesto de API regenerado coincide con el de la base porque los
cambios afectan a documentación, empaquetado y pruebas del consumidor.
Las huellas del TAR y del lock y los cinco resultados quedaron en
`.exagent-local/skills39/p9-final/`.

`bin/check --partitions 9` obtuvo 4.195/4.196 casos. Falló la canaria
ReqLLM porque la copia del script conservó el modo `0700` del checkout.
El caso pasó al restaurar los bits de ejecución en la partición aislada.
ExDoc estricto, los enlaces y las comprobaciones de contenido y aislamiento
del TAR pasaron por separado. El TAR del marcador coincide con el snapshot
del gate en sus miembros, cabeceras y metadatos.

PostgreSQL 17.4, en un clúster privado, obtuvo 409/411. Reprodujo los dos
fallos de cabeceras registrados sobre la base de la ola 38, en
`CatalogTest` y `Store.HeadersTest`. El marcador usa ETS para probar la
reapertura del Server y la API de Jobs para el agente de fondo.
La medición G3 de primer intento sigue pendiente. El coste de modelo
de la verificación offline fue 0 USD.
