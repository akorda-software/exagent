# Dependencias

## LiveView en la demo de aprobaciones — 2026-11-20

La demo distribuida en `examples/approval_demo` usa `~> 1.2.14` para instalar
una revisión de la rama 1.2 que contiene la corrección de autorización de
Phoenix. La aplicación de pruebas del repositorio fija exactamente 1.2.14 y
el verificador comprueba la versión cargada. LiveView es una dependencia de
esas aplicaciones opcionales. [Aviso del mantenedor](https://github.com/phoenixframework/phoenix_live_view/security/advisories/GHSA-v4p7-3pm2-wq6c)

## Actualización de IDNA — 2026-11-20

El TAR anterior resolvía `idna 7.1.0` en una aplicación sin lock. La Erlang
Ecosystem Foundation identifica 8.0.0 como la primera versión corregida para
CVE-2026-117678. JSV 0.28 permite esa versión y también versiones anteriores.
ExAgent exige JSV 0.28.x y declara `idna ~> 8.0` como requisito opcional.
Hex aplica el requisito cuando JSV incorpora IDNA al grafo del consumidor.
Un host que fija 7.x debe actualizar esa restricción y resolver el lock.
[Aviso de la EEF](https://cna.erlef.org/cves/CVE-2026-117678.html)

En `Tool.validate_args/2`, un objeto con una propiedad adicional prohibida
sigue devolviendo errores con `path`, `keyword` y `message`. JSV 0.28 pone la
explicación específica en la ruta de la propiedad. Los consumidores que
comparaban el texto literal deben revisar esa aserción. La prueba de
compatibilidad también cubrió la ausencia de una clave obligatoria, un objeto
válido y el rechazo de un esquema con claves duplicadas en `required`.
[Cambios de JSV 0.28](https://github.com/lud/jsv/blob/v0.28.0/CHANGELOG.md)

## Compatibilidad con Jido Action — 2026-11-18

En una aplicación aislada, Hex rechazó la combinación del TAR de ExAgent con
`jido_action == 2.4.0`. Jido Action pide `zoi ~> 0.18.11` y ReqLLM 1.30.0
pide `zoi ~> 0.19.0`. [Jido Action 2.4.0](https://hex.pm/packages/jido_action/2.4.0)
y [ReqLLM 1.30.0](https://hex.pm/packages/req_llm/1.30.0).

Con `jido_action ~> 2.0` y sin overrides, Hex eligió 2.3.2, ReqLLM 1.30.0 y
Zoi 0.19.0. Una acción aritmética de esa versión, expuesta por `Tool.new/1`,
devolvió 5,0 para 2,0 + 3,0. Un argumento de tipo incorrecto produjo
`:validation_error` antes de invocar la acción. Esta comprobación cubre una
acción pura en ese conjunto de versiones. Se revisará la receta cuando una
versión estable de Jido Action vuelva a compartir el rango de Zoi del backend
de ExAgent, o al cualificar un nuevo ReqLLM.

El 19 de noviembre Hex también rechazó instalar `jido_signal == 2.3.2` junto
con ExAgent por el mismo conflicto de Zoi. En dos VM locales, ExAgent proyectó
`:run_started` y `:run_finished` a un archivo JSON y un suscriptor del bus de
Jido recibió ambos mediante `Jido.Signal.new/1` y `Jido.Signal.Bus.publish/2`,
con sus ID, tiempos y correlación originales. La prueba cubre esos dos avisos
y deja el transporte y la recuperación tras desconexión a la aplicación.
[Jido Signal 2.3.2](https://hex.pm/packages/jido_signal/2.3.2)

## Instalación desde cero — 2026-11-18

La instalación base del TAR con dependencias resueltas desde cero emitió
15 avisos de TOML 0.7.0 en Elixir 1.18.4. En Elixir 1.20 emitió 19 de TOML
y 19 de WebSockex 0.5.1. El perfil exportador añadió avisos de gproc 1.2.0.
TOML entra por llm_db, WebSockex por ReqLLM y gproc por grpcbox. Las
pruebas de ejecución de los cinco perfiles pasaron y el control de
compilación estricta terminó con código 1.

ReqLLM 1.31.0 conserva WebSockex y exige llm_db 2026.11.4, que conserva
TOML. En el TAR oficial, `handle_generation_response/2` sigue construyendo
el error HTTP buffered sin las cabeceras necesarias para `Retry-After`.
El lock del 18 de noviembre pasó `mix hex.audit` y 229 pruebas offline de adaptador,
streaming, contabilidad, fallback y observabilidad con ReqLLM 1.30.0.
En esa revisión se conservó el requisito de 1.30. La revisión de 1.31 fue de código y
metadatos. Al probar esa línea, los cambios relevantes para ExAgent son
los argumentos finales de herramientas, la procedencia del coste y el
plazo total de los reintentos. [Cambios oficiales de ReqLLM 1.31.0](https://github.com/agentjido/req_llm/compare/v1.30.0...v1.31.0).

### Prueba local de ReqLLM 1.31.0 — 2026-11-20

En una copia desechable con Elixir 1.20.0/OTP 29, Hex resolvió ReqLLM 1.31.0,
llm_db 2026.11.4 y Finch 0.25.0. Pasaron 256 de las 261 pruebas seleccionadas.
Las otras cinco fijaban metadatos de 1.30.0. La versión candidata conservó la
firma de Google, marcó como inválida la raíz JSON `[]` y dejó de marcar como
inválidos los argumentos que forman un objeto válido al reunir los fragmentos.
Al ajustar únicamente esas expectativas en la copia pasaron los cinco casos,
incluidas la aprobación, la reanudación y la comprobación de efecto único.
Los controles existentes siguieron rechazando los fragmentos malformados.

En el servidor HTTP local, ambas versiones estimaron 0,2 céntimos por catálogo.
Con un cargo explícito de 0,125 USD en la respuesta, ExAgent obtuvo 0,2 céntimos
con 1.30.0 y 12,5 con 1.31.0. Un cargo explícito de cero dio 0,2 y 0,
respectivamente. ExAgent clasificó los importes como estimados en ambos casos.
Con un presupuesto de cinco céntimos, la primera versión completó dos peticiones
y una invocación de herramienta. La candidata detuvo el run tras la primera
petición, antes del efecto. Ante un 503 y un plazo de 500 ms, con un backoff que
excedía el plazo, ambas enviaron un solo POST. El control con margen completó
el segundo POST. La prueba cubre respuestas locales y los perfiles ensayados.

Ante la diferencia de admisión presupuestaria, el checkout adopta
`req_llm ~> 1.31.0` y llm_db 2026.11.4. El lock conserva Finch 0.24.0.
Se mantienen el sobre de argumentos y los controles de capacidades por perfil.
Con este lock y la regresión presupuestaria pasaron 262 pruebas focalizadas.
Una llamada con argumentos fragmentados se pausó en 1.30 y se reanudó en 1.31,
y se comprobó también el sentido inverso. En ambas direcciones coincidió el
binding y se completó la continuación en dos POST y un efecto. El catálogo
local pasó de 10.276 a 10.282 identificadores de proveedor y modelo, con seis
altas y ninguna baja.

El TAR `1fa352932b5b40bd788b090fe761f9e9010a9ce466f66f529f2d3184ef079598`
pasó los ocho contratos de ejecución en cada uno de los cuatro perfiles de
consumidor con Elixir 1.18.4/OTP 28 y 1.20.0/OTP 29 (64 en total).
La instalación sin lock resolvió Finch 0.25.0. Los dos diagnósticos estrictos
terminaron con código 1 por avisos de dependencias. TOML emitió 15 por perfil
en 1.18.4. En 1.20.0, TOML y WebSockex emitieron 19 cada uno por perfil,
y gproc añadió nueve en el perfil exportador.

## Revisión del lock — 2026-11-17, release 2.3.0

`hex.outdated --all` sobre el lock de 2.2.4: sólo `telemetry` 1.4.2 → 1.4.3 y
`nimble_pool` 1.1.0 → 1.2.0 (transitivas) tienen versión nueva permitida;
`deps.update telemetry nimble_pool` las sube. gproc 1.3 e IDNA 8 siguen fuera
del rango de grpcbox 0.18 y JSV 0.27. `hex.audit`: sin paquetes retirados ni
advisories. Los requisitos públicos de `mix.exs` no cambian; las demás
dependencias ya estaban en su última estable. Verificación: `./bin/check`
completo con el lock nuevo (ver roadmap).

## Revisión anterior — 2026-11-16, patch 2.2.4

Se revisan los 45 paquetes reales del lock contra la API oficial de Hex y
`hex.outdated --all`, incluyendo los alias `ts_chatterbox` y `hpack_erl`.
`deps.update --all` actualiza siete paquetes; 43 quedan en la última estable.

| Paquete | Antes | Después | Decisión |
|---|---|---|---|
| req_llm | 1.29.0 | 1.30.0 | Mínimo publicado `~> 1.30.0`; backend stock. |
| jsv | 0.26.1 | 0.27.0 | Mínimo publicado `~> 0.27.0`; incluye la corrección de seguridad 0.26.2. |
| ecto | 3.14.2 | 3.14.3 | Mínimo publicado `~> 3.14 and >= 3.14.3`; excluye la caché vulnerable. |
| llm_db | 2026.10.7 | 2026.11.2 | Catálogo requerido por ReqLLM 1.30, sin catálogo privado. |
| zoi | 0.18.11 | 0.19.0 | Requisito stock de ReqLLM y LLMDB. |
| nimble_options | 1.1.1 | 1.2.0 | Requisito stock de ReqLLM 1.30. |
| ssl_verify_fun | 1.1.7 | 1.1.9 | Transitiva test-only; correcciones de validación de nombres TLS. |
| gproc | 1.2.0 | 1.2.0 | Grpcbox 0.18 exige `~> 1.2.0`; no permite 1.3. |
| idna | 7.1.0 | 7.1.0 | JSV 0.27 exige `~> 6.0 or ~> 7.0`; no permite 8.0. |

No se añaden overrides ni dependencias directas para fijar transitivas. Elixir
sigue en `~> 1.18`. Tras verificar la actualización, el usuario solicita publicar
el patch 2.2.4 sobre 2.2.3. Las aplicaciones
consumidoras tienen su propio lock: después de adoptar este manifiesto, usar
`mix deps.update exagent req_llm jsv ecto llm_db zoi nimble_options` y revisar
el resultado. No se modifica ninguna aplicación existente. La publicación sigue
el flujo GitHub → Hex y se acredita por separado con lectura del artefacto público.

**Integración y seguridad:** ReqLLM 1.30 reorganiza generación y streaming detrás
de sus APIs públicas. Se conservan las llamadas públicas de ExAgent, retries
backend desactivados, deadlines propios, envelope, guards y codecs. JSV mantiene
`validate/3` y reorganiza campos internos del contexto que nuestra extensión no
consulta; no usamos la nueva ruta `valid?/2`. La regresión nueva verifica el
rechazo `indeterminate_pattern` al agotar una regex, también con `not`, `anyOf`
y `patternProperties`, sin ejecutar el callable. Longitudes Unicode, unicidad
numérica y formatos sin casts siguen cubiertos por sus regresiones existentes.
La corrección de Ecto afecta a consultas interpoladas que ExAgent no construye;
el mínimo declarado evita resolver una versión vulnerable en consumidores.
No hacen falta cambios de fuentes runtime, firmas o formatos persistidos.

El snapshot empaquetado de LLMDB pasa de 10.100 a 10.276 modelos: 434 altas,
258 retiros y 1.802 IDs con metadata modificada. Entre los retiros OpenRouter
están `minimax/minimax-m2`, `inception/mercury-2` y `openai/gpt-4-turbo`.
Se revisan IDs, precios, límites y capabilities; una spec explícita requiere
hechos verificados por la aplicación. No se recupera metadata retirada ni se
relajan los bindings de continuación. Las altas no cualifican transportes.

Fuentes oficiales: [ReqLLM 1.30](https://github.com/agentjido/req_llm/blob/v1.30.0/CHANGELOG.md),
[JSV 0.27](https://github.com/lud/jsv/blob/v0.27.0/CHANGELOG.md),
[advisory JSV](https://github.com/lud/jsv/security/advisories/GHSA-cvmg-hgv6-jqcp),
[advisory Ecto](https://github.com/elixir-ecto/ecto/security/advisories/GHSA-cxjx-vmm2-qr8r),
[LLMDB](https://github.com/agentjido/llmdb/compare/2026.10.7...2026.11.2),
[NimbleOptions](https://github.com/dashbitco/nimble_options/blob/v1.2.0/CHANGELOG.md)
y [SSLVerifyFun](https://hexdocs.pm/ssl_verify_fun/changelog.html).

**Verificación:** 235 pruebas focales pasan con warnings-as-errors en
dos lotes de 66 y 169. `hex.audit` sale 0 sin paquetes retirados ni advisories.
`hex.outdated --all` sale 1 sólo por gproc/IDNA. Cinco consumidores nuevos sin
lock de entrada pasan **40/40 contratos**, sin fallos, skips ni exclusiones:
none/API/SDK/exporter en Elixir 1.20/OTP29 y mínimo en 1.18/OTP28. Todos resuelven
los nuevos mínimos; sus 102 archivos de biblioteca/manifiesto coinciden con
el checkout. El diagnóstico estricto agregado conserva exit 1 por warnings
stock de TOML (15 en 1.18; 19 en 1.20), WebSockex (19 en 1.20) y gproc
(nueve en el grafo exporter de 1.20), sin warnings de ExAgent.

Además, las 27 pruebas de validación de herramientas pasan directamente contra
el paquete instalado en 1.18, incluyendo la nueva regresión de regex en ambos
dialectos. El primer arranque de ese probe apuntaba por error a `_build/test/lib`;
se conserva su fallo previo a cargar ExAgent y el resultado corregido con la
ruta efectiva del runner, `_build/lib`. No se sobrescriben los recibos de los
ocho contratos del consumidor.

`bin/check` pasa sus nueve fases: **2.321 pruebas / 0 fallos / 28 exclusiones**,
seed 37556, en 1.991,4 s de suite. Pasan formato, compilación estricta, harness
finito (incluidos los 19 casos documentados), ExDoc estricto, enlaces HTML/
Markdown/EPUB, TAR y aislamiento. El paquete contiene 186 archivos. El cierre
de este recibo, roadmap y estado sólo cambia documentación interna empaquetada:
se regenera el TAR y se comprueba su identidad de biblioteca/manifiesto contra
los cinco consumidores, sin repetir la suite ni las instalaciones.
Evidencia local: `.exagent-local/dependency-refresh-20261116/`. No se ejecutan
proveedores pagados ni SQL externo; el runner live se alinea con 1.30 para una
futura cualificación, sin atribuir una nueva prueba real.
La rutina completa conserva sus logs y exits en
`.exagent-local/checks/20261116T143616Z-79052/`.

### Preparación 2.2.4

El usuario autoriza el patch y su publicación después de la suite aceptada.
Se alinean versión, changelog, notas de release e introducciones del manual.
El delta posterior sólo cambia metadatos y prosa; 377 archivos de biblioteca,
tests y lock conservan sus identidades verificadas. El manifiesto sólo cambia
`@version` de 2.2.3 a 2.2.4. Pasan 17 guards de release y 17 docs-only, metadatos,
formato, compilación estricta dev/test, 19 ejemplos documentados, ExDoc/enlaces
y TAR/aislamiento. No se repite la suite completa ni las cinco instalaciones
por ese delta de metadatos. El paquete final se regenera tras cerrar este recibo;
sus 101 fuentes de biblioteca coinciden con el TAR y los consumidores aceptados.
Evidencia de esta fase:
`.exagent-local/release-2.2.4/`. La disponibilidad queda pendiente del workflow
y de la lectura pública de Hex/HexDocs.

### Publicación 2.2.4

La [release GitHub v2.2.4](https://github.com/akorda-software/exagent/releases/tag/v2.2.4)
apunta a `d02aaefd9bf59e389e56d732711bdee3707140c7`, integrado en main antes
del tag. El [workflow 43944394382](https://github.com/akorda-software/exagent/actions/runs/43944394382)
termina **success**. [Hex](https://hex.pm/packages/exagent/2.2.4) confirma la
release activa y los mínimos ReqLLM `~> 1.30.0`, JSV `~> 0.27.0` y Ecto
`~> 3.14 and >= 3.14.3`. [HexDocs](https://hexdocs.pm/exagent/2.2.4/)
sirve la versión y su guía de instalación `~> 2.2.4`.

El TAR público coincide byte a byte con el artefacto retenido por GitHub:
SHA256 `dffcdd8bdf23e80801eda91049aac4d27f8bad4650042483220726d340470e7f`.
Los 186 contenidos coinciden byte a byte con el paquete local validado. La
comparación binaria inicial entre hosts falla por el orden de entradas y los
modos de 145 archivos (0600 locales frente a 0644 del checkout Git); el inventario,
bytes y demás metadatos son iguales. Se conservan los hashes originales, el diff
y su comprobación semántica, sin sustituir el paquete. Siete páginas/recursos
HexDocs coinciden con la documentación retenida, normalizando sólo las inserciones
exactas de analytics y footer de HexDocs. La guía de instalación se verifica aparte.

Recibo, API de Hex, TAR público, artefacto remoto y comparaciones en
`.exagent-local/release-2.2.4/`. Este registro posterior no mueve el tag ni cambia
el paquete publicado; no repite las suites aceptadas ni cualifica proveedores.

## Revisión histórica — 2026-10-28, patch 2.2.3

Actualización y publicación solicitadas por el usuario sobre 2.2.2. Se consultan
los 45 paquetes del lock contra la API oficial de Hex y `hex.outdated --all`,
usando el nombre real del paquete cuando difiere de la aplicación OTP.

| Paquete | Antes | Última estable | Decisión |
|---|---|---|---|
| llm_db | 2026.10.6 | 2026.10.7 | Actualizado mediante `deps.update --all`. |
| splode | 0.3.2 | 0.3.3 | Actualizado mediante el mismo resolver. |
| zoi | 0.18.11 | 0.19.0 | Bloqueado por los requisitos stock de ReqLLM/LLMDB. |
| gproc | 1.2.0 | 1.3.0 | Grpcbox sigue requiriendo `~> 1.2.0`; sólo tests. |

Los otros 41 paquetes ya estaban al día. No se añaden overrides ni dependencias
directas para fijar transitivas. Los rangos publicados se conservan; una app
existente adopta las transitivas con `mix deps.update exagent llm_db splode`.
ReqLLM sigue en 1.29.0 y el mínimo Elixir sigue siendo `~> 1.18`.

La comparación de los snapshots empaquetados de LLMDB cuenta 9.992 modelos antes
y 10.100 después: 609 incorporaciones, 501 retiros y 4.674 IDs con metadata
modificada. Entre los retiros de OpenRouter están `deepseek/deepseek-r1` y
`openai/gpt-3.5-turbo`. No se inventan precios ni se recuperan entradas privadas;
la [guía de modelos](../../guides/models-and-limits.md) explica las specs explícitas
y la revisión previa a reanudar trabajo persistido. Las incorporaciones no
cualifican nuevos transportes en ExAgent. Splode 0.3.3 corrige las claves de vars
en `from_json`; ExAgent no llama a ese decoder. No hacen falta cambios runtime.

Fuentes: [LLMDB 2026.10.7](https://hex.pm/packages/llm_db/2026.10.7),
[diff oficial](https://github.com/agentjido/llmdb/compare/2026.10.6...2026.10.7),
[Splode 0.3.3](https://hex.pm/packages/splode/0.3.3) y
[diff oficial](https://github.com/ash-project/splode/compare/v0.3.2...v0.3.3).

Verificación: 76 pruebas focales pasan con warnings-as-errors; `hex.audit` sale
0 sin paquetes retirados ni advisories. `hex.outdated --all` conserva exit 1 por
Zoi/gproc; los otros 43 paquetes están en la última estable consultada.

Dos consumidores mínimos nuevos, **sin lock de entrada**, instalan el TAR con
Elixir 1.18/OTP28 y 1.20/OTP29: **16/16 contratos**, sin fallos, skips ni
exclusiones. Ambos resuelven LLMDB 2026.10.7 y Splode 0.3.3. Todos los comandos
funcionales salen 0; el diagnóstico agregado conserva exit 1 por warnings stock
TOML (15 en 1.18; 19 en 1.20) y WebSockex (19 en 1.20), sin warnings de ExAgent.
El grafo opcional OTel no cambia y no se repite su matriz de consumidores.

Pasan los 17 guards de release, los 17 guards docs-only y el control de metadatos
`release-check v2.2.3 --prepare`. La suite completa pasa **2.320 pruebas / 0
fallos / 28 exclusiones**, seed 37556, en 2.020,9 s. Pasan formato, compilación
estricta, harness finito y generación ExDoc. El primer control documental sale
1 porque interpreta el slug `deepseek-r1` del nuevo ejemplo como una referencia
interna al roadmap. Se sustituye ese ejemplo por otro ID realmente retirado,
`microsoft/wizardlm-2-8x22b`; no se relaja el guard. Se regeneran documentación
y TAR, sin repetir la suite ni los consumidores: runtime, tests, manifiesto y
lock conservan sus hashes verificados.
El cierre pasa ExDoc estricto, enlaces de 108 páginas HTML, 106 Markdown y
106 EPUB, build TAR y aislamiento. Los 102 archivos de biblioteca/manifiesto
del paquete coinciden con los instalados en ambos consumidores. El TAR contiene
186 archivos. Las ediciones finales de este recibo sólo requieren regenerar
el paquete; no cambian ninguna página pública ni repiten pruebas de runtime.
Evidencia: `.exagent-local/release-2.2.3/` y
`.exagent-local/checks/20261028T190855Z-895594/`. No se ejecutan proveedores
pagados ni SQL externo. Los recibos históricos siguientes conservan su alcance.

### Publicación 2.2.3

La [release GitHub v2.2.3](https://github.com/akorda-software/exagent/releases/tag/v2.2.3)
apunta a `e3b1ede9be50a5454ee361a5b30a930de04a0d74`, integrado en main antes
del tag. El [workflow 40757072163](https://github.com/akorda-software/exagent/actions/runs/40757072163)
termina **success**. [Hex](https://hex.pm/packages/exagent/2.2.3) confirma la
release activa y [HexDocs](https://hexdocs.pm/exagent/2.2.3/) sirve ExAgent v2.2.3.
El TAR público coincide byte a byte con el artefacto retenido de GitHub:
SHA256 `2a8b72ee4a295a9f265faf6357bd3af1398870213a9248ddc278a30ad5d22a90`.
Sus 186 contenidos coinciden byte a byte con el paquete final local. El recibo,
la respuesta de Hex, los dos TAR y el artefacto remoto están bajo
`.exagent-local/release-2.2.3/`. Este registro posterior no mueve el tag ni
reemplaza el paquete publicado.

## Revisión histórica — 2026-10-23, patch 2.2.2

El usuario autoriza actualizar dependencias, adaptar la integración y publicar
el siguiente patch. Hex confirma 2.2.1 como última versión de ExAgent. Se revisan
los 45 paquetes del lock contra la API oficial y `hex.outdated --all`.

| Paquete | Antes | Última estable | Decisión |
|---|---|---|---|
| req_llm | 1.28.0 | 1.29.0 | Actualizar lock y mínimo público a `~> 1.29.0`. |
| llm_db | 2026.10.3 | 2026.10.6 | Actualizar con ReqLLM; migración de catálogo explícita. |
| tls_certificate_check | 1.35.0 | 1.36.0 | Actualizar la transitiva de tests del exporter. |
| zoi | 0.18.11 | 0.19.0 | ReqLLM 1.29 y LLMDB 2026.10.6 requieren `~> 0.18.11`. |
| gproc | 1.2.0 | 1.3.0 | Grpcbox 0.18.0 conserva `~> 1.2.0`; sólo tests. |

**Motivo para sustituir la retención anterior de ReqLLM/LLMDB:** el advisory
[GHSA-6vww-5m28-f26v](https://github.com/agentjido/req_llm/security/advisories/GHSA-6vww-5m28-f26v),
publicado el 22 de octubre, afecta a la verificación TLS en WebSockets de
ReqLLM 1.9–1.28; 1.29 es la primera release corregida. El transporte HTTP/Finch
de ExAgent queda fuera del alcance descrito por upstream. Aun así, el mínimo
publicado evita instalar una dependencia vulnerable y protege a consumidores que
también utilicen sus APIs directamente. No hay release 1.28.1.

ReqLLM 1.29 exige LLMDB `~> 2026.10.4`, incompatible con el lock anterior.
10.4 ya retira los 17 modelos que motivaron el aplazamiento; 10.6 retira 57 IDs
y añade 499 respecto de 10.3. Siguen ausentes `openrouter:unbiased/pareto` e
`openrouter:inclusionai/ling-3.0-flash-fin`. No se inventa metadata ni se copia
un catálogo privado para ocultarlo. Se usa la API pública existente de specs
explícitas, con precios/límites/capabilities verificados por la aplicación, y
se documenta la migración. El éxito de resolver un ID desconocido no acredita
metadata ni admisión de tools. Los fingerprints de continuación siguen cerrados.

Fuentes: [ReqLLM 1.29](https://hex.pm/packages/req_llm/1.29.0),
[LLMDB 2026.10.6](https://hex.pm/packages/llm_db/2026.10.6),
[TLS 1.36](https://github.com/g-andrade/tls_certificate_check/blob/1.36.0/CHANGELOG.md),
[Zoi requerido por ReqLLM](https://hex.pm/api/packages/req_llm/releases/1.29.0)
y [gproc requerido por grpcbox](https://hex.pm/api/packages/grpcbox/releases/0.18.0).
El refresh TLS cambia el bundle de CAs, no la API. No se fuerzan overrides de
Zoi/gproc ni se modifican dependencias stock. Se mantiene Elixir `~> 1.18`.

ReqLLM 1.29 también introduce defaults de `provider_options` en configuración
global y metadata del modelo. Se añade una guarda antes de IO/preflight/binding
para impedir que alteren rutas fuera de la allowlist o del binding C7. El error
no refleja sus valores; las opciones permitidas se configuran en la instancia.
La proyección stock de JSON en streaming ahora conserva Text y extrae `object`
por separado; se actualiza ese oráculo sin relajar los guards del adaptador.

Verificación inicial: 101/104 focales pasan. Dos fallos son el oráculo stock
obsoleto de JSON; el tercero es una fixture nueva sin raíz object. Corregidas
ambas causas y añadidas las regresiones de defaults, pasan 22 focales afectadas.
La única revisión independiente del delta de dependencias no encuentra hallazgos;
no reabre la revisión anterior de ETS/Fallback/enums. `hex.audit` sale 0, sin
advisories ni paquetes retirados. `hex.outdated --all` sale 1 por las dos
actualizaciones incompatibles de Zoi/gproc; los otros 43 paquetes están al día.

El TAR candidato se instala **sin lock de entrada** en cinco consumidores
aislados: none/API/SDK/exporter con Elixir 1.20/OTP29 y none con Elixir 1.18/OTP28.
Pasan **40/40 contratos**, ocho por configuración, sin fallos/exclusiones/skips.
Todos los comandos funcionales salen 0. El diagnóstico agregado de los runners
conserva exit 1 por warnings stock: TOML en 1.18 y TOML/WebSockex en 1.20;
no hay warnings de ExAgent ni supresión de avisos. Los 102 archivos de biblioteca
y manifiesto del TAR coinciden byte a byte con las fuentes verificadas.

`bin/check` pasa sus nueve fases: **2.320 pruebas / 0 fallos / 28 exclusiones**
en 2.016,6 s (seed 37556), compile estricto, harness, formato, documentación,
enlaces, TAR y aislamiento. Se comprueban 108 páginas HTML, 106 Markdown y
106 EPUB sin errores de enlaces. Las 28 exclusiones de proveedores/PostgreSQL
no son pases ni nueva cualificación de servicios reales. Log completo:
`.exagent-local/checks/20261023T180415Z-1495710/`.

También pasan los 17 guards de release y los 17 de docs-only, y el control de
metadatos `release-check v2.2.2 --prepare`. Las fuentes de runtime/tests, el
manifiesto y el lock conservan su identidad durante la verificación. El cierre
de prosa regenera únicamente docs/TAR; no repite la suite ni los consumidores.
Evidencia local de preparación y distribución: `.exagent-local/release-2.2.2/`.
Las ejecuciones históricas siguientes conservan su alcance.

### Publicación 2.2.2

La [release GitHub v2.2.2](https://github.com/akorda-software/exagent/releases/tag/v2.2.2)
apunta a `0cb3f5371058951506313833edff84562dce764b`, integrado en main antes del
tag. El [workflow 40005287814](https://github.com/akorda-software/exagent/actions/runs/40005287814)
termina **success** y publica paquete y docs sin repetir las suites largas.
[Hex](https://hex.pm/packages/exagent/2.2.2) confirma release activa y mínimo
ReqLLM `~> 1.29.0`; [HexDocs](https://hexdocs.pm/exagent/2.2.2/) responde con
ExAgent v2.2.2.

El TAR público coincide byte a byte con el artefacto retenido de GitHub:
SHA256 `88b8f0fd240e2caab5562fc928853d997cc257da0a67fab8b2d69f1c17cd6572`.
Sus **186 archivos** coinciden byte a byte con el TAR final local. La comparación
literal de metadata local/remota difiere sólo en el orden de la lista `files`;
se comprueba igualdad de ese inventario ordenado y del resto exacto de metadata.
Por ello el checksum local `29f9c04ab03bba5ae95fb22c086f0f8f00d8e9d6effa1d2d83a5b2f6b9c3d170`
no se atribuye al paquete público. El recibo JSON, API pública, TAR, docs y
artefacto remoto están en `.exagent-local/release-2.2.2/`. Este registro posterior
es sólo documentación del checkout; no reemplaza el paquete ni mueve el tag.

## Revisión histórica — 2026-10-18

Se contrastan los **45 paquetes Hex** del lock raíz con la API oficial y
`mix hex.outdated --all`, incluyendo transitivas, opcionales, tests y docs.
Hay tres releases estables posteriores:

| Paquete | Lock anterior | Última estable | Decisión |
|---|---|---|---|
| jsv | 0.26.0 | 0.26.1 | Actualizado en lock y manifiesto (`~> 0.26.1`) para publicar 2.2.1. |
| llm_db | 2026.10.3 | 2026.10.5 | Se conserva 2026.10.3 por riesgo de regresión del catálogo. |
| gproc | 1.2.0 | 1.3.0 | Bloqueado por `grpcbox 0.18.0`, que exige `~> 1.2.0`; sólo tests. |

JSV 0.26.1 endurece RFC 3339 para `date`, `time` y `date-time`, y rechaza la
coma decimal en fechas. ExAgent no habilita assertions de formatos en ninguno de
sus dos dialectos. La nueva regresión verifica que strings válidos e inválidos
siguen siendo admitidos como anotaciones, sin casts ni cambios en el schema
público; `type` y `required` siguen rechazando entradas inválidas. No hace falta
adaptar runtime. Tras la revisión inicial, el usuario autoriza publicar **2.2.1**
y se eleva el mínimo del manifiesto para que la actualización llegue también a
las aplicaciones Hex. Una app con JSV 0.26.0 debe actualizar su lock, sin migrar
código. Fuente: [changelog JSV 0.26.1](https://github.com/lud/jsv/blob/v0.26.1/CHANGELOG.md).

LLMDB 2026.10.5 añade proveedores/modelos y corrige precios, pero su snapshot
elimina **17 modelos existentes**. Un probe offline con las dos versiones reales
reproduce que `openrouter:unbiased/pareto` y
`openrouter:inclusionai/ling-3.0-flash-fin` dejan de tener precios, límites y
capabilities del catálogo al pasar por `ExAgent.Model.resolve/2`. ReqLLM sigue
resolviendo esos IDs con su fallback de modelo no verificado; no es un error de
resolución, pero sí una pérdida observable de metadata. Se aplaza la actualización
en vez de inventar precios/capabilities, parchear upstream o requerir una migración.
Fuentes: [release](https://hex.pm/packages/llm_db/2026.10.5) y
[cambios oficiales](https://github.com/agentjido/llmdb/compare/2026.10.3...2026.10.5).

**Límite de esta decisión:** una biblioteca Hex no distribuye su lock. No se añade
un pin transitivo ni se estrecha el rango de LLMDB;
ReqLLM ya admite 2026.10.5. Una aplicación que actualice su propio lock debe
comprobar su selección de modelos o usar una spec explícita con la metadata que
necesita. Mantener nuestro lock no bloquea esa resolución en aplicaciones externas.
Se conservan Elixir `~> 1.18`, ReqLLM 1.28.0 y todos los contratos públicos.
La revisión inicial no publica ni sube versión. El usuario autoriza después el
commit/push, tag y publicación de **2.2.1** por GitHub → Hex; las aplicaciones
consumidoras no se modifican desde este encargo.

### Verificación de esta revisión

- Antes del update: la regresión de formatos y el archivo de validación pasan
  **26/26** con JSV 0.26.0; el probe del catálogo conserva la metadata descrita.
- Con el lock final: **95 pruebas focales** pasan con warnings-as-errors.
- `bin/check` pasa sus nueve fases en Elixir 1.20.0/OTP 29: compile estricto,
  harness, **2.307 pases / 0 fallos / 28 exclusiones** (seed 37556; 2.003,1 s),
  formato, ExDoc, enlaces, TAR e aislamiento. Los enlaces de 108 páginas HTML,
  106 Markdown y 106 EPUB no tienen errores. Log:
  `.exagent-local/checks/20261018T135805Z-3308802/`.
- Consumidor mínimo instalado desde el TAR, con el lock final como entrada:
  **8/8 contratos**, sin SDK/exporter/SQL/docs transitivos, y procedencia del
  paquete confirmada para 140 módulos. El primer intento falla porque la fixture
  aún exige `~> 0.25.0`; se alinea con el rango ya publicado `~> 0.26.0` y se
  repite sólo este gate en un consumidor nuevo. Todos sus comandos pasan, pero
  el diagnóstico agregado sigue **exit 1 por warnings stock TOML/WebSockex**;
  no se ocultan ni se presenta como un diagnóstico estricto verde.
- `mix hex.audit`: exit 0, sin paquetes retirados ni advisories en esta consulta.
  `hex.outdated --all`: exit 1 esperado, **43 actuales**, LLMDB aplazado y gproc
  bloqueado. No se fuerza ninguna de las dos actualizaciones restantes.
- No hay nueva matriz 1.18, SDK/exporter, SQL o proveedores reales. Las 28
  exclusiones no son pases. La suite no se repite tras la corrección de la fixture
  ni el cierre de prosa: no cambia ninguna fuente runtime ni el lock verificado.
- Evidencia local ignorada: `.exagent-local/dependency-review-2026-10-18/`
  (consulta de 45 paquetes, diff de fuentes/snapshots, hashes oficiales y probes
  antes/después, `consumer-final/` y sus diagnósticos). La regeneración documental
  final conserva los bytes de `lib/` y `mix.exs` del TAR probado; los resultados
  históricos siguientes no se presentan como nuevos.

### Preparación de publicación 2.2.1

El delta posterior a esos pases cambia sólo versión, mínimo JSV y prosa de
instalación/release. `lib/` y el lock probado permanecen idénticos. Se verifican
los guards de publicación, las fronteras afectadas y el TAR 2.2.1; no se repite
la suite completa ni las pruebas pagadas por este delta de metadatos. Los logs
de preparación y distribución viven en `.exagent-local/release-2.2.1/`.

Preparación verificada: 17 guards de release, 95 focales con warnings-as-errors,
19 casos documentados, compile dev estricto, formato, ExDoc/enlaces, build TAR e
aislamiento pasan. Un consumidor nuevo **sin lock de entrada** resuelve JSV
0.26.1 y LLMDB 2026.10.5 y pasa **8/8 contratos**; su diagnóstico agregado sigue
exit 1 por los warnings upstream conocidos. Esa aceptación acotada no recupera
los modelos retirados ni elimina el riesgo de catálogo documentado arriba.
Se cotejan los hashes del lock/test con la suite completa anterior y los bytes
de `lib/` entre los TAR: no cambian. El cierre de prosa sólo regenera docs/TAR;
no se reutiliza un checksum anterior como identidad del artefacto final.

## Revisión histórica — 2026-10-03

Revisión del **2026-10-03**, solicitada antes de publicar. Se contrastan los
**43 paquetes Hex** del lock raíz con la API pública de Hex y `mix hex.outdated
--all`: producción, dependencias opcionales, tests, documentación y transitivas.
La fecha importa: «última estable» describe esa consulta, no una promesa futura.

El cierre operativo posterior añade dos paquetes oficiales0.6, sin cambiar los
43anteriores: API experimental OTel opcional/runtime false y SDK experimental sólo
test para verificar métricas. El lock tiene ahora45entradas. Sus requisitos públicos
son compatibles con API1.5/SDK1.7; la aplicación consumidora decide instalar/arrancar
su SDK de métricas. No equivale a iniciar dos exporters de tracing. Fuentes:
[API0.6](https://hex.pm/packages/opentelemetry_api_experimental/0.6.0) y
[SDK0.6](https://hex.pm/packages/opentelemetry_experimental/0.6.0).

## Resultado del resolver

Había doce paquetes con una release estable posterior. Se actualizan once y se
mantiene una incompatibilidad explícita: **gproc 1.2.0**, porque grpcbox 0.18.0
requiere `~> 1.2.0`, excluyendo la release 1.3.0. No se fuerza con un override.
Los otros **42 paquetes** quedan en la última estable consultada.

| Paquete | Antes | Ahora | Fuente oficial |
|---|---|---|---|
| earmark_parser | 1.4.45 | 1.4.46 | [Hex](https://hex.pm/packages/earmark_parser/1.4.46) |
| ecto | 3.14.0 | 3.14.2 | [Changelog](https://hexdocs.pm/ecto/changelog.html) |
| ex_doc | 0.40.3 | 0.40.4 | [Changelog](https://hexdocs.pm/ex_doc/changelog.html) |
| finch | 0.22.0 | 0.24.0 | [Changelog](https://hexdocs.pm/finch/changelog.html) |
| hpax | 1.0.4 | 1.1.0 | [Changelog](https://github.com/elixir-mint/hpax/blob/v1.1.0/CHANGELOG.md) |
| jsv | 0.22.0 | 0.25.0 | [Changelog](https://github.com/lud/jsv/blob/main/CHANGELOG.md) |
| makeup | 1.2.1 | 1.2.2 | [Hex](https://hex.pm/packages/makeup/1.2.2) |
| mint | 1.10.2 | 1.11.0 | [Changelog](https://github.com/elixir-mint/mint/blob/v1.11.0/CHANGELOG.md) |
| opentelemetry_exporter | 1.10.0 | 1.11.0 | [Changelog](https://github.com/open-telemetry/opentelemetry-erlang/blob/main/apps/opentelemetry_exporter/CHANGELOG.md) |
| texture | 1.2.1 | 2.0.0 | [Changelog](https://github.com/lud/texture/blob/main/CHANGELOG.md) |
| zoi | 0.18.7 | 0.18.11 | [Changelog](https://github.com/phcurado/zoi/blob/v0.18.11/CHANGELOG.md) |

### Paquetes que ya estaban al día

| Paquete | Última estable consultada |
|---|---|
| abnf_parsec | 2.1.0 |
| acceptor_pool | 1.0.1 |
| ts_chatterbox (app chatterbox) | 0.16.0 |
| ctx | 0.6.0 |
| db_connection | 2.10.2 |
| decimal | 3.1.1 |
| dotenvy | 1.2.1 |
| ecto_sql | 3.14.0 |
| grpcbox | 0.18.0 |
| hpack_erl (app hpack) | 0.3.0 |
| idna | 7.1.0 |
| jason | 1.4.5 |
| llm_db | 2026.9.8 |
| makeup_elixir | 1.0.1 |
| makeup_erlang | 1.1.0 |
| mime | 2.0.7 |
| nimble_options | 1.1.1 |
| nimble_parsec | 1.4.2 |
| nimble_pool | 1.1.0 |
| opentelemetry | 1.7.0 |
| opentelemetry_api | 1.5.0 |
| postgrex | 0.22.4 |
| req | 0.7.4 |
| req_llm | 1.26.0 |
| server_sent_events | 1.1.0 |
| splode | 0.3.2 |
| ssl_verify_fun | 1.1.7 |
| telemetry | 1.4.2 |
| tls_certificate_check | 1.35.0 |
| toml | 0.7.0 |
| websockex | 0.5.1 |

Las versiones y fechas se obtienen de `https://hex.pm/api/packages/<paquete>` y
su endpoint público `releases/<versión>`. No se seleccionan prereleases ni releases
retiradas. El lock no contiene dependencias Git o de path que queden fuera de esa
consulta. Los pins históricos de recetas/fixtures conservan su propia identidad;
esta tabla describe el paquete ExAgent y su lock, no actualiza apps consumidoras.

También se consultan las nueve dependencias declaradas en la fixture de frameworks:
Phoenix1.8.15, LiveView1.2.12, PubSub2.3.0, Oban2.24.1, Ecto SQL3.14.0,
Postgrex0.22.4 y lazy_html0.1.13 ya fijan la última estable. Los rangos declarados
permiten Phoenix HTML4.3.0 y Floki0.38.4. Esta consulta no renombra sus ejecuciones
históricas como una nueva aceptación ni modifica la aplicación hermana.

## Compatibilidad y mínimos publicados

- Finch 0.24, Mint 1.11 y HPAX 1.1 se adoptan juntos. Mint cambia el tratamiento
  del receive timeout; Finch cierra la conexión HTTP/1 tras errores antes de
  devolverla al pool. Sus mínimos en `mix.exs` protegen resoluciones de consumidores;
  cambiar sólo el lock de la biblioteca no lo haría.
- JSV se restringe a `~> 0.25.0`. Su normalización de errores incorpora niveles
  internos y conserva todos por defecto. ExAgent sigue exponiendo path/keyword/
  message y usa los mismos guards de referencias, callbacks, dialectos y datos.
  La redacción de mensajes generados por JSV puede variar; no basar decisiones
  de aplicación en coincidencias literales con su prosa de diagnóstico.
  Se conserva la extensión pública de codepoints/igualdad numérica: upstream
  todavía no satisface esas regresiones. Texture 2 cambia el matching de segmentos
  URI prefijados; no añade resolución de red/file ni habilita formatos en ExAgent.
- Ecto 3.14.2 permanece dentro del rango declarado. Ecto SQL/Postgrex y API/SDK
  OTel ya estaban en la última estable. SDK y exporter siguen siendo opt-in/test;
  una aplicación sin OTel no los instala por actualizar ExAgent.
- Exporter 1.11 corrige los booleanos de spans/resources. Los probes exigen ahora
  protobuf `bool_value`, incluido checkpoint retry y compaction changed. La nueva
  release no certifica recepción durable ni elimina por sí sola los límites de
  HTTP partial_success/ownership.
- ExDoc 0.40.4 y sus parsers/lexers son sólo tooling dev. Mantener verificación
  estricta de HTML, Markdown/llms y EPUB tras actualizar el generador.

Ninguna actualización sube el mínimo Elixir 1.18 declarado. No cambian firmas,
schemas/eventos/snapshots, guards de proveedores o política de reintentos de ExAgent.
Las apps con pins inferiores a los nuevos mínimos deben revisar su lock/constraints;
no se modifica una aplicación original desde esta revisión.

## Verificación de esta revisión

El resolver oficial y `hex.outdated --all` confirman 42 paquetes actuales y gproc
bloqueado; el comando sale 1 por esa diferencia conocida. `mix hex.audit` sale 0:
no encuentra paquetes retirados ni advisories para este lock en esa consulta.
Eso no sustituye pruebas de nuestras fronteras ni constituye una auditoría universal.

Primeras pruebas: 76 casos de schemas/output/MCP HTTP y siete probes nativos OTLP
pasan. El fallo inicial de cuatro probes conserva el pin obsoleto a exporter 1.10;
se mantiene su log y se actualiza la caracterización al comportamiento 1.11.

| Comprobación nueva | Resultado |
|---|---|
| Suite Elixir1.20/OTP29 |2.177 pases /0 fallos /28 exclusiones;2.007,4s |
| Suite Elixir1.18/OTP28 |2.177 pases /0 fallos /28 exclusiones;2.024,7s |
| Rutina local bin/check |Nueve fases exit0;2.073,45s, incluye compile estricto, probes, docs/enlaces y TAR/aislamiento |
| PostgreSQL17.4 |14 fases y cleanup pasan; incluye ACK perdido, dos resumers, fresh VM, recovery y backup |
| TAR en consumidores |Ocho grafos sin lock de entrada,56 contratos pasan y46 comandos exit0 |
| Diagnóstico stock |Los runners de consumidores siguen exit1 por TOML/WebSockex/gproc; sin warnings de compilación ExAgent |

Las28 exclusiones offline son22 tests de proveedores reales y seis de PostgreSQL;
no son pases. La suite1.18 anterior de la revisión ReqLLM conserva su fallo de
readiness y su corrección focal; estas ejecuciones nuevas tienen el lock actualizado
y su propio recibo. No se sustituye aquel resultado por el actual.

G2 real conserva doce escenarios aceptados de la primera ola; el caso de corte
recibe una negativa breve del modelo con terminal `stop`, dejando sin conseguir
el estímulo `length`. Un control causal sustituye sólo el prompt por un párrafo
inofensivo largo, con el mismo límite16/oráculo/guards. Los dos casos sync/stream
pasan con `length` real y cero efectos. Los catorce escenarios quedan cubiertos
con16+2admisiones,3efectos y USD0.45 reservado, sin factura observada. Se conservan
la ola inicial12pases/1fallo/1sin ejecutar y los dos controles posteriores; no se
presenta como una nueva ola completa14/14 ni se vuelve a ejecutar lo ya aceptado.

Durante esta revisión de dependencias, el E2E de la aplicación hermana y la
aceptación API/UI Langfuse/Opik conservaron su evidencia anterior; no hubo una
nueva ola app/cloud en ese objetivo. La [comparación posterior de modelos](../../development/real-consumer-e2e.md)
tiene su propio recibo: 23 escenarios Luna y 22 aceptados de 23 DeepSeek,
sin convertirlo en otra ejecución G2 ni cloud. El cambio del exporter
tiene la nueva aceptación nativa local descrita arriba. Recibos y límites en el
[registro de esta revisión](https://github.com/akorda-software/exagent/blob/codex/v2-candidate-029/docs/orchestration/2026-10-01-v2-codex/DEPENDENCIES.md).

Para revisar versiones antes de otra release, ejecutar `mix hex.outdated --all`
y `mix hex.audit` con el tooling aislado del proyecto. Examinar changelogs y
constraints antes de `mix deps.update`; probar nuestras fronteras y los consumidores
afectados. Una biblioteca publicada no distribuye su lock: los mínimos necesarios
deben estar en el manifiesto. No mezclar una actualización con bump/tag/Hex.

Los avisos stock TOML/WebSockex/gproc siguen siendo un seguimiento separado.
La [investigación posterior](../../development/known-limits.md) identifica cada categoría y su
ruta, la corrección OTP29 publicada en gproc1.3 bloqueada por grpcbox, y el arreglo
de charlists TOML aún sin release compatible. Versiones/lock y diagnóstico intactos.
«Versión actual» no significa «sin avisos». No se suprimen avisos, se parchean
dependencias ni se declara verde el diagnóstico estricto desde pases funcionales.
Consultar [verificación](../../development/verification.md), [estado](../../status.md) y
[roadmap](roadmap-v2.md) para la aceptación vigente y los siguientes pasos de release.
