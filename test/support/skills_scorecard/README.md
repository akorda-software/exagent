# Marcador P9 de skills para agentes de código

Cada tarea empieza con una app Mix nueva, una copia del mismo TAR de Hex y
las reglas y skills sincronizadas por UsageRules 1.3.1. Las pruebas viven en
el checkout. El puntuador copia las fuentes de la entrega a una app limpia
y ejecuta su caso oculto. Los cinco ejemplos originales sirven además de
control offline para el contenido instalado.

| Tarea | Qué comprueba ExUnit |
| --- | --- |
| Tool y salida tipadas | La tool convierte el entero y rechaza un argumento inválido. El resultado final es un objeto validado. |
| Chat con aprobación | El Server reabre la pausa desde ETS, rechaza al actor sin permiso e invalida la referencia vieja. La reanudación repetida causa un solo efecto. |
| Agente de fondo | El padre termina mientras el hijo está activo. El ID devuelve el resultado en su propio Jobs y queda fuera del otro scope. |
| Caso Eval | Una respuesta correcta pasa y una incorrecta recibe una nota de fallo. Ambas llegan al evaluador. |
| Tool MCP | Una sesión inicializada anuncia ambos esquemas. El resultado válido llega como contenido estructurado y el argumento inválido produce un error. |
| Chat generado | LiveView usa la tool de cotización añadida, conserva la de aprobación y valida entradas inválidas y el lock del catálogo. |
| Agente de fondo generado | Oban conserva el input original. La aprobación, la escritura y el resultado aplican la normalización. La consulta de recuperación confirma el recibo y la segunda entrega conserva un solo efecto. |
| Bandeja de revisión | La regla de dominio y la concesión de alcance se aplican a la lista, el enlace y la decisión. El worker existente reanuda la pausa. |
| Conciliación de una escritura | El test de la entrega pasa con el fixture original y falla al retirar el recibo o duplicar el intento de escritura. |
| Cliente MCP con aprobación | Un peer stdio registra el único efecto. Cambiar el principal rechaza la reanudación y el cliente original sigue autorizado tras reiniciar. |
| Upgrade desde 2.3.0 | El TAR publicado escribe el historial y la pausa en un Store personalizado. La candidata conserva las filas, reconstruye cabeceras y reanuda el pedido aprobado una sola vez. |
| Agente con Ollama | Un servidor Ollama simulado en loopback envía una llamada de tool con el sobre requerido. La función recibe exactamente una vez los argumentos pedidos y la segunda petición obtiene la respuesta final. |

## Ejecutar offline

Usa Linux con bubblewrap, un compilador C, Python 3.12 o superior y el toolchain Mix/Hex/Rebar
que ya utiliza el checkout. Usa los binarios directos de Erlang y Elixir en
`PATH` y una caché Hex local bajo `HEX_HOME`. La caché debe conservar
los índices y tarballs de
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

## Ronda ciega de primer intento

Pasa el TAR oficial 2.3.0 para preparar las doce tareas. El perfil de
PostgreSQL usa sockets Unix privados y espera los binarios de PostgreSQL
17 o posterior en `pg_bin`. Usa una ruta de trabajo corta en disco.
Cada sesión nueva de Codex recibe su `TASK.md`, el TAR correspondiente,
los archivos de la app y la guía sincronizada. La sesión usa el inicio de
sesión de ChatGPT del titular con `--ignore-user-config`, búsqueda web
deshabilitada y comandos aislados. Antes del primer envío, el preflight
compila y ejecuta un programa con `cc` dentro del mismo sandbox de Codex.
La puntuación corre con la red aislada
y una copia limpia de las dependencias y de la base de datos.

```sh
python3 test/support/skills_scorecard/run.py prepare "$p9_work/prepared" \
  --tar "$p9_work/exagent.tar" --legacy-tar "$legacy_tar"
```

Para cada modelo, copia las apps antes de abrir la primera sesión. Este
ejemplo usa Luna. Repite los mismos comandos sobre una copia independiente
para `gpt-6.2-sol`. El lanzador fija esfuerzo `low` y `medium`,
respectivamente, y guarda JSONL, código de salida y tokens por tarea.

```sh
mkdir "$p9_work/luna"
cp -a "$p9_work/prepared/submissions" "$p9_work/luna/"
python3 test/support/skills_scorecard/trial.py "$p9_work/luna" \
  --model gpt-6-luna --pg-bin "$pg_bin" --pg-port 55803
python3 test/support/skills_scorecard/run.py score "$p9_work/luna" \
  --prepared "$p9_work/prepared" --pg-bin "$pg_bin" --pg-port 55803
```

El umbral del 80 % son 10 de 12 entregas por modelo. `score.json` guarda
las huellas de las fuentes puntuadas y sus resultados. `score` sale 1
si el número de pases queda por debajo del umbral. Sin `--legacy-tar`,
`prepare` conserva el perfil original de cinco tareas y el umbral de
4 de 5. El oráculo de Ollama usa solo loopback en el namespace de red del
puntuador.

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
El coste de modelo de esta verificación offline fue 0 USD.
